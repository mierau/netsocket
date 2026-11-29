// NetSocket
// Dustin Mierau • @mierau
// MIT License

import Foundation
import Network

/// A TCP connection with buffered async reads and writes
///
/// Reads wait until enough data has arrived, so binary protocols can be parsed one field at a
/// time. There are reads and writes for integers, strings, delimited records,
/// ``NetSocketDecodable``/``NetSocketEncodable`` types, and whole files.
///
/// ```swift
/// let socket = try await NetSocket.connect(host: "example.com", port: 80)
/// try await socket.write("GET / HTTP/1.0\r\n\r\n")
/// let status = try await socket.read(until: .carriageReturnLineFeed)
/// ```
public actor NetSocket {
  /// Socket options
  public struct Config: Sendable {
    /// Most bytes to take from the network per receive (default: 64 KB)
    public var receiveChunk: Int = 64 * 1024
    /// Stop receiving once this many unread bytes are buffered (default: 1 MB)
    ///
    /// Receiving resumes when reads drain the buffer below half of this, or when a read needs
    /// more than is buffered. While paused, TCP flow control slows the sender.
    public var receiveHighWaterMark: Int = 1024 * 1024
    /// Disconnect if more than this many unread bytes are buffered (default: 8 MB)
    ///
    /// Backpressure keeps the buffer near ``receiveHighWaterMark``, so this only happens for a
    /// single read larger than the limit, or a delimiter that never arrives.
    public var maxBufferBytes: Int = 8 * 1024 * 1024
    /// Turn on TCP keepalive to detect dead connections (default: false)
    public var enableKeepAlive: Bool = false
    /// Seconds of idle time before the first keepalive probe (default: 60)
    public var keepAliveIdleTime: Int = 60
    /// Send each write at once, rather than holding a small one back to gather it with what comes
    /// next, as Nagle's algorithm does, which can wait on the other end's delayed acknowledgment
    /// (default: false)
    ///
    /// A server that sends many small messages, like a chat server, gets them out sooner with this on.
    public var noDelay: Bool = false
    /// The priority the socket's work runs at, from its connection's events and TLS to the tasks
    /// it starts for itself (default: nil, which takes it from whoever's using the socket)
    ///
    /// A server can choose `.utility`, so the work its connections make gives way to the app
    /// around it.
    public var priority: TaskPriority?
    /// How long `close()` has to finish before it cuts the connection. Not public, as there's
    /// nothing to tune, but tests shorten it.
    var closeTimeout: Duration = .seconds(30)
    public init() {}

    /// The quality of service of the socket's queues, to match ``priority``
    var dispatchQoS: DispatchQoS {
      guard let priority = self.priority else {
        return .unspecified
      }
      switch priority.rawValue {
      case TaskPriority.high.rawValue...:
        return .userInitiated
      case TaskPriority.medium.rawValue...:
        return .default
      case TaskPriority.low.rawValue...:
        return .utility
      default:
        return .background
      }
    }
  }

  // Connection + state
  private let connection: NWConnection
  private let queue: DispatchQueue
  private var ready = false
  private var isClosed = false  // Set once by shutdown(); the connection has been cancelled

  // Buffer with compaction
  private var buffer = Data()
  private var head = 0 // start of unread bytes
  private let config: Config
  private var receivePaused = false // no receive outstanding because the buffer is full
  private var inputDiscarded = false // set by our own close(); data that arrives after is dropped

  // Waiters for data/ready, keyed by ID so a cancelled task can remove its own
  private var dataWaiters: [Int: CheckedContinuation<Void, Error>] = [:]
  private var readyWaiters: [Int: CheckedContinuation<Void, Error>] = [:]
  private var nextWaiterID = 0

  // Serialized state update stream
  private var stateContinuation: AsyncStream<NWConnection.State>.Continuation?
  private var stateTask: Task<Void, Never>?

  // MARK: Init

  private init(connection: NWConnection, config: Config) {
    self.connection = connection
    self.config = config
    self.queue = DispatchQueue(label: "NetSocket.NWConnection", qos: config.dispatchQoS)
  }

  deinit {
    // Safety net for owners that drop the socket without closing it.
    if !self.isClosed {
      self.stateContinuation?.finish()
      self.connection.cancel()
    }
  }

  // MARK: Connect

  /// Connect to a host and wait until the connection is ready
  ///
  /// - Parameters:
  ///   - host: For example `.name("example.com", nil)` or an IP address
  ///   - port: The port to connect to
  ///   - config: Buffering, keepalive and no-delay options
  ///   - parameters: Plain TCP by default. Keepalive and no-delay settings from `config` are
  ///     applied to a copy.
  /// - Throws: ``NetSocketError/failed(underlying:)`` if the connection is refused or fails, or
  ///   `CancellationError` if the task is cancelled first
  public static func connect(host: NWEndpoint.Host, port: NWEndpoint.Port, config: Config = .init(), parameters: NWParameters = .tcp) async throws -> NetSocket {
    let parameters = parameters.copy()
    self.applyTCPOptions(config, to: parameters)
    let conn = NWConnection(host: host, port: port, using: parameters)
    let socket = NetSocket(connection: conn, config: config)
    do {
      try await socket.start()
    } catch {
      // Network keeps a refused (.waiting) connection alive and retries it, so cancel it here.
      await socket.close()
      throw error
    }
    return socket
  }

  /// Connect using a host name or IP address string
  ///
  /// - Parameters:
  ///   - host: A host name like `"example.com"`, or an IPv4 or IPv6 address
  ///   - port: The port to connect to
  ///   - tls: Plain TCP by default. See ``TLSPolicy``.
  ///   - config: Buffering and keepalive options
  /// - Throws: ``NetSocketError/failed(underlying:)`` if the connection is refused or fails, or
  ///   `CancellationError` if the task is cancelled first
  public static func connect(host: String, port: UInt16, tls: TLSPolicy = .disabled, config: Config = .init()) async throws -> NetSocket {
    guard let nwPort = NWEndpoint.Port(rawValue: port) else {
      throw NetSocketError.invalidPort
    }

    return try await self.connect(host: NWEndpoint.Host(host), port: nwPort, config: config, parameters: tls.makeParameters())
  }

  // MARK: Accept

  /// Take a connection that arrived at a ``Listener``, and wait until it's ready
  ///
  /// The connection is passed just as `newConnectionHandler` hands it over, before it's started:
  /// this starts it. Over TLS, it's ready once the handshake is done. Keepalive and no-delay come
  /// from the listener's parameters, which the connection already has, rather than from `config`.
  ///
  /// - Throws: ``NetSocketError/failed(underlying:)`` if the connection fails before it's ready, or
  ///   `CancellationError` if the task is cancelled first. Either way the connection is closed.
  static func accept(_ connection: NWConnection, config: Config = .init()) async throws -> NetSocket {
    let socket = NetSocket(connection: connection, config: config)
    do {
      try await socket.start()
    } catch {
      await socket.close()
      throw error
    }
    return socket
  }

  /// The other end: the host and port connected to, or for an accepted connection, the address
  /// and port it came from
  public nonisolated var remoteEndpoint: NWEndpoint {
    self.connection.endpoint
  }

  /// Turn on TCP keepalive, and sending each write at once, in `parameters`, as `config` asks
  static func applyTCPOptions(_ config: Config, to parameters: NWParameters) {
    guard let tcpOptions = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options else {
      return
    }
    if config.enableKeepAlive {
      tcpOptions.enableKeepalive = true
      tcpOptions.keepaliveIdle = config.keepAliveIdleTime
    }
    if config.noDelay {
      tcpOptions.noDelay = true
    }
  }

  // MARK: Close

  /// Close the connection, after sending what's still queued
  ///
  /// It returns straight away. What's still on its way, from ``send(_:sent:)`` or a write that
  /// hasn't returned, goes first, in the background, and then the stream and the connection end.
  /// Over TLS, Network can end the connection before it's sent everything, so if the other end is
  /// slow to read, the last of it can be lost. Over either, if the other end is still sending when
  /// the connection ends, it can be reset before it's read the last of it. When the other end has to
  /// get it all, have it close first: read until it does, which throws ``NetSocketError/closed``,
  /// then close.
  ///
  /// If it hasn't finished within 30 seconds, as when the other end has stopped reading, the
  /// connection's cut, and anything unsent dropped, as ``forceClose()`` does. So a closed socket
  /// can't stay open for good, even once it's been let go of.
  ///
  /// Pending reads fail with ``NetSocketError/closed``, and unread data is discarded. Calling it
  /// again does nothing.
  public func close() {
    self.shutdown(.closed, gracefully: true)
    self.discardBuffer()
  }

  /// Close the connection immediately, without waiting for unsent data
  ///
  /// It also cuts short a ``close()`` that's still sending what was queued. Otherwise the same as
  /// ``close()``.
  public func forceClose() {
    self.shutdown(.closed, force: true)
    self.discardBuffer()
  }

  // MARK: Send Data

  /// Send bytes, returning once the network stack has taken them
  ///
  /// - Returns: The number of bytes sent
  @discardableResult
  public func write(_ data: Data) async throws -> Int {
    try await self.ensureReady()
    return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
      self.connection.send(content: data, completion: .contentProcessed { error in
        if let error { cont.resume(throwing: NetSocketError.failed(underlying: error)) }
        else { cont.resume(returning: data.count) }
      })
    }
  }

  /// Queue bytes to send, without waiting for the network stack to take them
  ///
  /// They go in the order they're queued, after anything written before, and nothing waits, so
  /// sending to many connections at once costs no more than the sends themselves. Use it once the
  /// socket is ready, as one from `connect` or a ``Listener`` is. `sent` is called on the socket's
  /// queue once the bytes have been taken, or with why they couldn't be, as when the socket's
  /// closed. ``close()`` sends what's queued before it closes, giving it up to 30 seconds.
  public nonisolated func send(_ data: Data, sent: (@Sendable (NetSocketError?) -> Void)? = nil) {
    self.connection.send(content: data, completion: .contentProcessed { error in
      sent?(error.map { NetSocketError.failed(underlying: $0) })
    })
  }

  /// Send a fixed-width integer in the given byte order
  @discardableResult
  public func write<T: FixedWidthInteger>(_ value: T, endian: Endian = .big) async throws -> Int {
    var data = Data()
    data.append(value, endian: endian)
    return try await self.write(data)
  }

  /// Send a Bool as one byte, 1 or 0
  @discardableResult
  public func write(_ value: Bool) async throws -> Int {
    return try await self.write(UInt8(value ? 0x01 : 0x00))
  }

  /// Send a Float's IEEE 754 bit pattern
  @discardableResult
  public func write(_ value: Float, endian: Endian = .big) async throws -> Int {
    return try await self.write(value.bitPattern, endian: endian)
  }

  /// Send a Double's IEEE 754 bit pattern
  @discardableResult
  public func write(_ value: Double, endian: Endian = .big) async throws -> Int {
    return try await self.write(value.bitPattern, endian: endian)
  }

  /// Send a string's bytes in the given encoding, with no length prefix or terminator
  ///
  /// - Throws: ``NetSocketError/stringEncodingFailed(_:)`` if the string can't be represented
  ///   in `encoding` and `allowLossyConversion` is false
  @discardableResult
  public func write(_ string: String, encoding: String.Encoding = .utf8, allowLossyConversion: Bool = false) async throws -> Int {
    guard let data = string.data(using: encoding, allowLossyConversion: allowLossyConversion) else {
      throw NetSocketError.stringEncodingFailed(encoding)
    }
    return try await self.write(data)
  }

  // MARK: Receive Data

  /// Read up to the next occurrence of `delimiter`
  ///
  /// - Parameters:
  ///   - delimiter: The bytes that end the record
  ///   - maxBytes: Throw ``NetSocketError/framingExceeded(max:)`` if this many bytes arrive
  ///     without a delimiter
  ///   - includeDelimiter: Whether the result ends with the delimiter. It's consumed either way.
  public func read(past delimiter: Data, maxBytes: Int? = nil, includeDelimiter: Bool = false) async throws -> Data {
    while true {
      try Task.checkCancellation()
      if let r = self.search(delimiter: delimiter) {
        let consumeLen = r.upperBound - self.head
        let data = try await self.read(consumeLen)
        return includeDelimiter ? data : data.dropLast(delimiter.count)
      }
      if let maxBytes, self.availableBytes >= maxBytes {
        throw NetSocketError.framingExceeded(max: maxBytes)
      }
      // Throws once the connection has closed and no more data can arrive.
      try await self.waitForData()
    }
  }

  /// Read exactly `count` bytes, waiting for them to arrive if needed
  ///
  /// - Throws: ``NetSocketError/closed`` or ``NetSocketError/insufficientData(expected:got:)``
  ///   if the connection closes before `count` bytes are available
  public func read(_ count: Int) async throws -> Data {
    try await self.ensureReadable(count)
    let start = self.head
    let end = self.head + count
    let slice = self.buffer[start..<end]
    self.head = end
    self.didConsume()
    return Data(slice)
  }

  /// Read up to `count` bytes, as soon as any are available, without waiting for all of them
  ///
  /// - Throws: ``NetSocketError/closed`` once the connection has closed and everything that
  ///   came before has been read
  public func read(upTo count: Int) async throws -> Data {
    precondition(count > 0, "count must be > 0")
    try await self.ensureReadable(1)
    let amount = min(count, self.availableBytes)
    let slice = self.buffer[self.head..<(self.head + amount)]
    self.head += amount
    self.didConsume()
    return Data(slice)
  }

  /// Read a fixed-width integer in the given byte order
  public func read<T: FixedWidthInteger>(_ type: T.Type = T.self, endian: Endian = .big) async throws -> T {
    let size = MemoryLayout<T>.size
    let data = try await self.read(size)
    let value: T = data.withUnsafeBytes { raw in
      raw.loadUnaligned(as: T.self)
    }
    switch endian {
    case .big: return T(bigEndian: value)
    case .little: return T(littleEndian: value)
    }
  }

  /// Read one byte as a Bool, where anything other than 0 is true
  public func read(_ type: Bool.Type) async throws -> Bool {
    return try await self.read(UInt8.self) != 0
  }

  /// Read a Float from its IEEE 754 bit pattern
  public func read(_ type: Float.Type, endian: Endian = .big) async throws -> Float {
    return Float(bitPattern: try await self.read(UInt32.self, endian: endian))
  }

  /// Read a Double from its IEEE 754 bit pattern
  public func read(_ type: Double.Type, endian: Endian = .big) async throws -> Double {
    return Double(bitPattern: try await self.read(UInt64.self, endian: endian))
  }

  /// Read `length` bytes and decode them as a string
  ///
  /// - Throws: ``NetSocketError/stringDecodingFailed(_:)`` if the bytes aren't valid in `encoding`
  public func read(_ length: Int, encoding: String.Encoding = .utf8) async throws -> String {
    let data = try await self.read(length)
    guard let s = String(data: data, encoding: encoding) else {
      throw NetSocketError.stringDecodingFailed(encoding)
    }
    return s
  }

  /// Read a string up to the next `delimiter`
  ///
  /// The delimiter and `maxBytes` work the same as in ``read(past:maxBytes:includeDelimiter:)``.
  ///
  /// - Throws: ``NetSocketError/stringDecodingFailed(_:)`` if the bytes aren't valid in `encoding`
  public func read(until delimiter: Delimiter, maxBytes: Int? = nil, includeDelimiter: Bool = false, encoding: String.Encoding = .utf8) async throws -> String {
    let bytes = try await self.read(past: delimiter.data, maxBytes: maxBytes, includeDelimiter: includeDelimiter)
    guard let s = String(data: bytes, encoding: encoding) else {
      throw NetSocketError.stringDecodingFailed(encoding)
    }
    return s
  }

  /// Read exactly `count` bytes in chunks, calling `progress` with (bytes so far, total) after each one
  ///
  /// ```swift
  /// let data = try await socket.read(1_000_000) { received, total in
  ///   print("\(received) of \(total)")
  /// }
  /// ```
  public func read(
    _ count: Int,
    chunkSize: Int = 8192,
    progress: (@Sendable (Int, Int) -> Void)? = nil
  ) async throws -> Data {
    var data = Data()
    data.reserveCapacity(count)
    var received = 0

    while received < count {
      try Task.checkCancellation()
      let toRead = min(chunkSize, count - received)
      let chunk = try await self.read(toRead)
      data.append(chunk)
      received += chunk.count
      progress?(received, count)
    }

    return data
  }

  // MARK: Peek Data

  /// Bytes received but not read yet
  public var availableBytes: Int { self.buffer.count - self.head }

  /// The next `count` bytes without consuming them, or nil if fewer are buffered
  public func peek(_ count: Int) -> Data? {
    guard self.availableBytes >= count else {
      return nil
    }

    let slice = self.buffer[self.head..<(self.head + count)]
    return Data(slice) // Don't advance head
  }

  /// Up to `count` buffered bytes, without consuming them
  public func peek(upTo count: Int) -> Data {
    let amount = min(self.availableBytes, count)
    guard amount > 0 else {
      return Data()
    }

    let slice = self.buffer[self.head..<(self.head + amount)]
    return Data(slice)
  }

  /// The next `count` bytes without consuming them, waiting for them to arrive if needed
  public func peek(awaiting count: Int) async throws -> Data {
    try await self.ensureReadable(count)
    let slice = self.buffer[self.head..<(self.head + count)]
    return Data(slice) // Don't advance head
  }

  // MARK: Skip Data

  /// Discard exactly `count` bytes
  ///
  /// Bytes are dropped as they arrive, so `count` can be larger than
  /// ``Config/maxBufferBytes``.
  ///
  /// - Throws: ``NetSocketError/closed`` if the connection closes before `count` bytes arrive
  public func skip(_ count: Int) async throws {
    var skipped = 0
    while skipped < count {
      try await self.ensureReadable(1)
      // Only advance over bytes that are already buffered, same as read.
      let n = min(count - skipped, self.availableBytes)
      self.head += n
      skipped += n
      self.didConsume()
    }
  }

  /// Discard everything up to and including the next occurrence of `delimiter`
  public func skip(past delimiter: Data) async throws {
    while true {
      try Task.checkCancellation()
      if let r = self.search(delimiter: delimiter) {
        self.head = r.upperBound  // Skip to end of delimiter
        self.didConsume()
        return
      }
      // Throws once the connection has closed and no more data can arrive.
      try await self.waitForData()
    }
  }

  // MARK: Internals

  private func start() async throws {
    let (stream, continuation) = AsyncStream.makeStream(of: NWConnection.State.self)
    self.stateContinuation = continuation

    self.connection.stateUpdateHandler = { state in
      continuation.yield(state)
    }

    self.stateTask = Task(priority: self.config.priority) { [weak self] in
      for await state in stream {
        // Bind self per update so this task never keeps the socket alive between updates.
        guard let self else { return }
        await self.handleStateUpdate(state)
      }
    }

    // Kick off receive loop after .start
    self.connection.start(queue: self.queue)
    try await self.waitUntilReady()
    self.receiveNext()
  }

  /// Ask the connection for the next chunk. Only one receive is ever outstanding.
  private func receiveNext() {
    guard !self.isClosed else { return }
    let priority = self.config.priority
    self.connection.receive(minimumIncompleteLength: 1, maximumLength: self.config.receiveChunk) { [weak self] data, _, isComplete, error in
      Task(priority: priority) {
        await self?.handleReceive(data: data, isComplete: isComplete, error: error)
      }
    }
  }

  private func handleReceive(data: Data?, isComplete: Bool, error: NWError?) {
    // Buffer data before handling an error or EOF so it can still be read.
    if let data, !data.isEmpty, !self.inputDiscarded {
      self.append(data)
    }
    if let error {
      self.shutdown(.failed(underlying: error))
      return
    }
    if isComplete {
      self.shutdown(.closed)
      return
    }

    // Backpressure: stop pulling from the network while the reader catches up.
    if self.availableBytes >= self.config.receiveHighWaterMark {
      self.receivePaused = true
    } else {
      self.receiveNext()
    }
  }

  /// Resume receiving after a pause. `force` is for a read that needs more than is buffered.
  private func resumeReceivingIfNeeded(force: Bool = false) {
    guard self.receivePaused else { return }
    guard force || self.availableBytes < self.config.receiveHighWaterMark / 2 else { return }
    self.receivePaused = false
    self.receiveNext()
  }

  private func handleStateUpdate(_ state: NWConnection.State) {
    switch state {
    case .ready:
      self.ready = true
      self.resumeReadyWaiters(with: .success(()))
    case .failed(let error):
      self.shutdown(.failed(underlying: error))
    case .waiting(let error):
      // Fails a pending connect() or accept(), which then closes the socket.
      self.resumeReadyWaiters(with: .failure(NetSocketError.failed(underlying: error)))
    case .cancelled:
      self.shutdown(.closed)
    default:
      break
    }
  }

  /// End the connection: cancel it, stop state updates, and fail anything waiting on it
  ///
  /// Every way a connection ends goes through here: close(), the peer closing, a receive error,
  /// a failed state, or a buffer overflow. Later calls do nothing, except to force a graceful
  /// close that's still sending to end now.
  ///
  /// - Parameter gracefully: Whether what's been sent goes first, as for our own close(). See
  ///   ``finish(_:within:on:)``.
  private func shutdown(_ error: NetSocketError, force: Bool = false, gracefully: Bool = false) {
    guard !self.isClosed else {
      if force {
        self.connection.forceCancel()
      }
      return
    }
    self.isClosed = true
    self.stateContinuation?.finish()
    self.stateContinuation = nil
    self.stateTask?.cancel()
    self.stateTask = nil
    if force {
      self.connection.forceCancel()
    } else if gracefully, self.ready {
      Self.finish(self.connection, within: self.config.closeTimeout, on: self.queue)
    } else {
      // Not ready, as a refused connect isn't, which Network would otherwise keep retrying.
      self.connection.cancel()
    }
    self.failAllWaiters(error)
  }

  /// Ends `connection`'s stream after what's been sent, and cancels it once Network has taken that
  /// end. Over TCP, Network takes it once everything before it has gone to the system, which sends
  /// the rest. Over TLS, it can take it sooner, while some of what's before it is still waiting to
  /// go, which cancelling then drops.
  ///
  /// TCP never gives up on a peer that keeps acknowledging but won't read, which leaves cutting
  /// that short to whoever closed it, as systems do with the sockets apps have closed, so it's cut
  /// after `timeout`. None of it needs the socket, which can be let go of while it finishes.
  private static func finish(_ connection: NWConnection, within timeout: Duration, on queue: DispatchQueue) {
    connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
      connection.cancel()
    })
    // Weak, so a connection that's ended isn't kept until then, and on its queue, where its state
    // changes.
    let (seconds, attoseconds) = timeout.components
    queue.asyncAfter(deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18) { [weak connection] in
      guard let connection, connection.state != .cancelled else {
        return
      }
      connection.forceCancel()
    }
  }

  func ensureReady() async throws {
    if self.isClosed {
      throw NetSocketError.closed
    }
    if !self.ready {
      try await self.waitUntilReady()
    }
  }

  private func ensureReadable(_ count: Int) async throws {
    // Check the buffer before the connection state: bytes the peer sent before closing stay readable.
    while self.availableBytes < count {
      try Task.checkCancellation()
      if self.isClosed {
        // Closed with nothing buffered is a clean end of stream; anything less than `count` was cut short.
        if self.availableBytes == 0 {
          throw NetSocketError.closed
        }
        throw NetSocketError.insufficientData(expected: count, got: self.availableBytes)
      }
      try await self.ensureReady()
      do {
        try await self.waitForData()
      } catch NetSocketError.closed {
        // Closed while waiting: go around again so what arrived before the close is reported.
        continue
      }
    }
  }

  private func waitForData() async throws {
    // A read needs more than is buffered, so make sure data is flowing even above the high-water mark.
    self.resumeReceivingIfNeeded(force: true)
    try await self.suspend(.data)
  }

  /// Call after advancing `head`.
  private func didConsume() {
    self.compactIfNeeded()
    self.resumeReceivingIfNeeded()
  }

  private func compactIfNeeded() {
    // Everything's been read: let go of the buffer, so a burst doesn't keep its memory for as long
    // as the connection's open.
    if self.head == self.buffer.count {
      self.buffer = Data()
      self.head = 0
      return
    }
    // Avoid unbounded memory as head advances
    if self.head > 64 * 1024 && self.head > self.buffer.count / 2 {
      self.buffer.removeSubrange(0..<self.head)
      self.head = 0
    }
  }

  /// Drop unread data, and anything still arriving, so nothing more can be read after our own close().
  private func discardBuffer() {
    self.buffer = Data()
    self.head = 0
    self.inputDiscarded = true
  }

  private func search(delimiter: Data) -> Range<Int>? {
    guard !delimiter.isEmpty, self.availableBytes >= delimiter.count else { return nil }
    let hay = self.buffer[self.head..<self.buffer.count]

    // Fast path for single-byte delimiters
    if delimiter.count == 1, let byte = delimiter.first {
      if let idx = hay.firstIndex(of: byte) {
        return idx..<(idx + 1)
      }
      return nil
    }

    // General case
    if let r = hay.firstRange(of: delimiter) {
      return r.lowerBound..<r.upperBound
    }

    return nil
  }

  private func waitUntilReady() async throws {
    guard !self.ready else { return }
    try await self.suspend(.ready)
  }

  private enum WaitReason {
    case data
    case ready
  }

  /// Suspend until data arrives or the connection becomes ready.
  ///
  /// Throws `CancellationError` as soon as the calling task is cancelled, and
  /// `NetSocketError.closed` if the connection has already closed.
  private func suspend(_ reason: WaitReason) async throws {
    let id = self.nextWaiterID
    self.nextWaiterID += 1

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        if Task.isCancelled {
          cont.resume(throwing: CancellationError())
        } else if self.isClosed {
          cont.resume(throwing: NetSocketError.closed)
        } else {
          switch reason {
          case .data: self.dataWaiters[id] = cont
          case .ready: self.readyWaiters[id] = cont
          }
        }
      }
    } onCancel: {
      // Runs off the actor, so hop back on. A no-op if the waiter was already resumed.
      Task { await self.cancelWaiter(id) }
    }
  }

  private func cancelWaiter(_ id: Int) {
    let waiter = self.dataWaiters.removeValue(forKey: id) ?? self.readyWaiters.removeValue(forKey: id)
    waiter?.resume(throwing: CancellationError())
  }

  private func resumeReadyWaiters(with result: Result<Void, Error>) {
    let waiters = self.readyWaiters.values
    self.readyWaiters.removeAll()
    for w in waiters {
      w.resume(with: result)
    }
  }

  private func failAllWaiters(_ error: Error) {
    self.resumeReadyWaiters(with: .failure(error))
    let waiters = self.dataWaiters.values
    self.dataWaiters.removeAll()
    for w in waiters {
      w.resume(throwing: error)
    }
  }

  private func append(_ data: Data) {
    self.buffer.append(data)
    if self.buffer.count - self.head > self.config.maxBufferBytes {
      // Hard stop: drop connection rather than OOM'ing.
      self.shutdown(.framingExceeded(max: self.config.maxBufferBytes))
      return
    }
    self.resumeDataWaiters()
  }

  private func resumeDataWaiters() {
    let waiters = self.dataWaiters.values
    self.dataWaiters.removeAll()
    for w in waiters { w.resume() }
  }
}
