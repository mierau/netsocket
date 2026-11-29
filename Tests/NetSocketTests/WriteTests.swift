import Foundation
@testable import NetSocket
import Testing

@Suite("Writing", .timeLimit(.minutes(1)))
struct WriteTests {
  @Test func integersInBothByteOrders() async throws {
    try await withConnectedSocket { socket, peer throws in
      #expect(try await socket.write(UInt16(0x1234)) == 2)
      #expect(try await socket.write(UInt32(0x1234_5678), endian: .little) == 4)
      #expect(try await socket.write(Int8(-1)) == 1)
      #expect(try await peer.receive(7) == Data([0x12, 0x34, 0x78, 0x56, 0x34, 0x12, 0xFF]))
    }
  }

  @Test func boolsFloatsAndDoubles() async throws {
    try await withConnectedSocket { socket, peer in
      try await socket.write(true)
      try await socket.write(false)
      try await socket.write(Float(1.5))
      try await socket.write(Double(-2.25), endian: .little)

      var expected = Data([0x01, 0x00])
      expected += withUnsafeBytes(of: Float(1.5).bitPattern.bigEndian) { Data($0) }
      expected += withUnsafeBytes(of: Double(-2.25).bitPattern.littleEndian) { Data($0) }
      #expect(try await peer.receive(expected.count) == expected)
    }
  }

  @Test func strings() async throws {
    try await withConnectedSocket { socket, peer throws in
      #expect(try await socket.write("héllo") == 6)
      #expect(try await socket.write("é", encoding: .macOSRoman) == 1)
      #expect(try await peer.receive(7) == Data("héllo".utf8) + Data([0x8E]))
    }
  }

  @Test func unencodableStringThrows() async throws {
    try await withConnectedSocket { socket, _ in
      await expect(.stringEncodingFailed(.ascii)) { try await socket.write("日本", encoding: .ascii) }
    }
  }

  @Test func roundTrip() async throws {
    try await withConnectedSocket { socket, peer in
      let payload = patternData(count: 300_000)
      try await socket.write(payload)
      let echoed = try await peer.receive(payload.count)
      try await peer.send(echoed)
      #expect(try await socket.read(payload.count) == payload)
    }
  }

  @Test func sendQueuesInOrderWithWrites() async throws {
    try await withConnectedSocket { socket, peer in
      let first = patternData(count: 100_000)
      socket.send(first)
      try await socket.write(Data([0x01, 0x02]))
      socket.send(Data([0x03]))
      #expect(try await peer.receive(first.count + 3) == first + Data([0x01, 0x02, 0x03]))
    }
  }

  @Test func sendSaysWhenItsGoneOrWhyNot() async throws {
    try await withConnectedSocket { socket, _ in
      let gone = await withCheckedContinuation { (cont: CheckedContinuation<NetSocketError?, Never>) in
        socket.send(Data([0x01])) { cont.resume(returning: $0) }
      }
      #expect(gone == nil)
      await socket.close()
      let refused = await withCheckedContinuation { (cont: CheckedContinuation<NetSocketError?, Never>) in
        socket.send(Data([0x02])) { cont.resume(returning: $0) }
      }
      #expect(refused != nil)
    }
  }

  @Test func closeSendsWhatsQueuedFirst() async throws {
    try await withConnectedSocket { socket, peer throws in
      let payload = patternData(count: 500_000)
      socket.send(payload)
      await socket.close()
      #expect(try await peer.receive(payload.count) == payload)
    }
  }

  @Test func forceCloseCutsShortACloseStillSending() async throws {
    try await withConnectedSocket { socket, _ in
      // More than the network holds for a peer that isn't reading, so close() is still sending.
      let (sent, told) = AsyncStream.makeStream(of: NetSocketError?.self)
      socket.send(Data(count: 32 * 1024 * 1024)) { told.yield($0) }
      await socket.close()
      await socket.forceClose()
      // What hadn't gone is dropped, rather than waiting on the peer to read it.
      var results = sent.makeAsyncIterator()
      let result = await results.next()
      #expect(result != nil && result! != nil)
    }
  }

  @Test func closeThatFinishesInTimeEndsTheStream() async throws {
    var config = NetSocket.Config()
    config.closeTimeout = .milliseconds(200)
    // Sockets at both ends: a raw connection that gets the end of the stream with the last of the
    // data fails its next receive, rather than seeing the end again.
    let listener = try await NetSocket.listen(config: config, interface: .loopback)
    var sockets = listener.makeAsyncIterator()
    let client = try await NetSocket.connect(host: "127.0.0.1", port: listener.port)
    let socket = try #require(await sockets.next())

    let payload = patternData(count: 500_000)
    socket.send(payload)
    await socket.close()
    #expect(try await client.read(payload.count) == payload)
    // The end of the stream, not a cut, which the other end might never see.
    await expect(.closed) {
      try await client.read(1)
    }
    // The limit passing after it's ended leaves it be.
    try await Task.sleep(for: .milliseconds(400))

    await client.close()
    await listener.stop()
  }

  @Test func closeCutsAConnectionThePeerWontTakeEvenOnceItsLetGo() async throws {
    var config = NetSocket.Config()
    config.closeTimeout = .milliseconds(300)
    let server = try await TestServer.start()
    defer { server.stop() }
    let (sent, told) = AsyncStream.makeStream(of: NetSocketError?.self)
    let closed: ContinuousClock.Instant
    do {
      let socket = try await NetSocket.connect(host: "127.0.0.1", port: server.port, config: config)
      // More than the network holds for a peer that isn't reading, so the close can't finish.
      socket.send(Data(count: 32 * 1024 * 1024)) { told.yield($0) }
      await socket.close()
      closed = .now
    }
    let peer = await server.accept()
    defer { peer.connection.cancel() }
    // With nothing holding the socket, and no forceClose(), it's still cut once the limit's up,
    // dropping what hadn't gone.
    var results = sent.makeAsyncIterator()
    let result = await results.next()
    #expect(result != nil && result! != nil)
    #expect(ContinuousClock.now - closed >= .milliseconds(300))
  }

  @Test func closeCutsShortAWriteThePeerWontTake() async throws {
    var config = NetSocket.Config()
    config.closeTimeout = .milliseconds(300)
    try await withConnectedSocket(config: config) { socket, _ in
      let writing = Task {
        try await socket.write(Data(count: 32 * 1024 * 1024))
      }
      // Long enough for the write to be handed over, and stuck on the peer.
      try await Task.sleep(for: .milliseconds(100))
      await socket.close()
      await #expect(throws: NetSocketError.self) {
        try await writing.value
      }
    }
  }
}
