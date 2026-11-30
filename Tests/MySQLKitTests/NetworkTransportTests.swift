import Foundation
import os
import Testing
@testable import MySQLKit
@testable import MySQLWire

/// A TCP server on the loopback interface that does with each connection what the test says.
private final class LoopbackServer: @unchecked Sendable {
    /// One accepted connection; blocking calls on a thread of its own.
    struct Peer {
        let descriptor: Int32

        func send(_ bytes: [UInt8]) {
            var sent = 0
            while sent < bytes.count {
                let count = bytes[sent...].withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
                guard count > 0 else { return }
                sent += count
            }
        }

        /// The next bytes; empty once the client has gone.
        func receive() -> [UInt8] {
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            let count = read(descriptor, &buffer, buffer.count)
            return count > 0 ? Array(buffer[..<count]) : []
        }

        func receiveAll() -> [UInt8] {
            var all: [UInt8] = []
            while true {
                let next = receive()
                if next.isEmpty { return all }
                all += next
            }
        }

        /// Ends the connection with RST instead of FIN.
        func reset() {
            var option = linger(l_onoff: 1, l_linger: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size))
        }
    }

    let endpoint: Endpoint
    private let listener: Int32
    private let open = OSAllocatedUnfairLock(initialState: (now: 0, ever: 0))

    /// Connections not closed yet by either side, and all there ever were.
    var connections: (now: Int, ever: Int) { open.withLock { $0 } }

    /// Writing to a client that has gone must not end the test process. (SO_NOSIGPIPE cannot be set on a socket the client
    /// has already reset.)
    private static let ignoresBrokenPipes: Void = { _ = signal(SIGPIPE, SIG_IGN) }()

    init(_ serve: @escaping @Sendable (Peer) -> Void) throws {
        Self.ignoresBrokenPipes
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let descriptor = listener
        let port = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic -> UInt16? in
                guard bind(descriptor, generic, length) == 0, listen(descriptor, 128) == 0, getsockname(descriptor, generic, &length) == 0 else { return nil }
                return pointer.pointee.sin_port.bigEndian
            }
        }
        endpoint = Endpoint(host: "127.0.0.1", port: Int(try #require(port)))
        let open = open
        Thread.detachNewThread {
            while true {
                let accepted = accept(descriptor, nil, nil)
                guard accepted >= 0 else { return }
                open.withLock { $0 = ($0.now + 1, $0.ever + 1) }
                Thread.detachNewThread {
                    serve(Peer(descriptor: accepted))
                    Darwin.close(accepted)
                    open.withLock { $0.now -= 1 }
                }
            }
        }
    }

    deinit { Darwin.close(listener) }

    func transport() throws -> NetworkTransport { try NetworkTransport.connect(to: endpoint, options: TransportOptions()) }

    func configuration(_ tls: TLSMode, timeout: Double = 20) -> ConnectionConfiguration {
        ConnectionConfiguration(endpoint: endpoint, username: "u", password: "p", connectTimeout: timeout, tls: TLSOptions(mode: tls))
    }
}

/// The transport over real sockets. (It replaced `URLSessionStreamTask`, which crashed the app when a connection was cancelled
/// while something was read: pressing Refresh again and again did that.)
@Suite("Network transport", .timeLimit(.minutes(2)))
struct NetworkTransportTests {
    private static func kind(_ body: @Sendable () async throws -> Void) async -> MySQLError.Kind? {
        do {
            try await body()
            return nil
        } catch {
            return (error as? MySQLError)?.kind
        }
    }

    private static func greeting(tls: Bool) -> [UInt8] {
        PacketCodec.frame(FakeMySQLServer.greeting(connectionID: 7, version: "8.0.33", offersTLS: tls, plugin: "mysql_native_password"), sequence: 0)
    }

    private static func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test func bytesPassBothWaysUntilTheServerEnds() async throws {
        let large = [UInt8](repeating: 7, count: 3_000_000)
        let server = try LoopbackServer { peer in
            peer.send([1, 2, 3])
            let echoed = peer.receive()
            peer.send(echoed + large)
        }
        let transport = try server.transport()
        #expect(try await transport.receive() == [1, 2, 3])
        try transport.continueInPlaintext()
        try await transport.send([9, 8])
        var received: [UInt8] = []
        while received.count < large.count + 2 { received += try await transport.receive() }
        #expect(received == [9, 8] + large)
        #expect(await Self.kind { _ = try await transport.receive() } == .connectionClosed)
        transport.close()
    }

    /// What was sent before the transport knew how to go on is neither lost nor out of order.
    @Test func bytesOfTheNegotiationAreReadFirst() async throws {
        let server = try LoopbackServer { peer in
            peer.send([1])
            _ = peer.receive()
            peer.send([4, 5])
            _ = peer.receiveAll()
        }
        let transport = try server.transport()
        #expect(try await transport.receive() == [1])
        try await transport.send([2])
        try transport.continueInPlaintext()
        #expect(try await transport.receive() == [4, 5])
        transport.close()
        #expect(await Self.eventually { server.connections.now == 0 })
    }

    @Test(arguments: [false, true])
    func anEndBeforeTheGreetingIsNoticed(reset: Bool) async throws {
        let server = try LoopbackServer { if reset { $0.reset() } }
        let transport = try server.transport()
        #expect(await Self.kind { _ = try await transport.receive() } == .connectionClosed)
        if reset { #expect(await Self.kind { try await transport.send([1]) } == .connectionClosed) }
        transport.close()
    }

    /// A server that refuses says why and hangs up.
    @Test func theLastWordsComeBeforeTheEnd() async throws {
        let server = try LoopbackServer { $0.send([0xFF, 1, 2]) }
        let transport = try server.transport()
        #expect(await Self.eventually { server.connections == (0, 1) })
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await transport.receive() == [0xFF, 1, 2])
        #expect(await Self.kind { _ = try await transport.receive() } == .connectionClosed)
        transport.close()
    }

    @Test func closingEndsAPendingReadAndTheConnection() async throws {
        let server = try LoopbackServer { peer in
            peer.send([1])
            _ = peer.receiveAll()
        }
        for negotiating in [true, false] {
            let transport = try server.transport()
            #expect(try await transport.receive() == [1])
            if !negotiating { try transport.continueInPlaintext() }
            let read = Task { try await transport.receive() }
            try await Task.sleep(for: .milliseconds(20))
            transport.close()
            transport.close()
            #expect(await Self.kind { _ = try await read.value } == .connectionClosed)
            #expect(await Self.kind { _ = try await transport.receive() } == .connectionClosed)
            #expect(await Self.kind { try await transport.send([1]) } == .connectionClosed)
            #expect(throws: MySQLError.self) { try transport.startTLS(.disabled) }
            #expect(throws: MySQLError.self) { try transport.continueInPlaintext() }
        }
        #expect(await Self.eventually { server.connections == (0, 2) })
    }

    @Test func whatWasSentLastGoesOut() async throws {
        let received = OSAllocatedUnfairLock<[UInt8]>(initialState: [])
        let server = try LoopbackServer { peer in
            peer.send([1])
            let all = peer.receiveAll()
            received.withLock { $0 = all }
        }
        let transport = try server.transport()
        #expect(try await transport.receive() == [1])
        try transport.continueInPlaintext()
        try await transport.send([1, 0, 0, 0, 1])
        transport.close()
        #expect(await Self.eventually { server.connections == (0, 1) })
        #expect(received.withLock { $0 } == [1, 0, 0, 0, 1])
    }

    @Test func aTransportNobodyClosedEnds() async throws {
        let server = try LoopbackServer { _ = $0.receiveAll() }
        do {
            let transport = try server.transport()
            #expect(await Self.eventually { server.connections.now == 1 })
            _ = transport.tlsHandshakePending
        }
        #expect(await Self.eventually { server.connections == (0, 1) })
    }

    @Test func aRefusedConnectionSaysSo() async throws {
        let transport = try NetworkTransport.connect(to: Endpoint(host: "127.0.0.1", port: 1), options: TransportOptions())
        await #expect { _ = try await transport.receive() } throws: { error in
            (error as? MySQLError)?.kind == .network && (error as? MySQLError)?.message.contains("refused") == true
        }
    }

    // MARK: TLS

    /// Bytes an attacker slips in before TLS must not be read as if they had come through it.
    @Test func nothingSentBeforeTLSIsTakenForEncrypted() async throws {
        let received = OSAllocatedUnfairLock<[UInt8]>(initialState: [])
        let injected = PacketCodec.frame([0, 0, 0, 2, 0, 0, 0], sequence: 2)
        let server = try LoopbackServer { peer in
            peer.send(Self.greeting(tls: true) + injected)
            let all = peer.receiveAll()
            received.withLock { $0 = all }
        }
        #expect(await Self.kind { _ = try await MySQLConnection.connect(server.configuration(.required)) } == .protocolViolation)
        #expect(await Self.eventually { server.connections == (0, 1) })
        #expect(received.withLock { $0 }.isEmpty, "no user name, no password")
    }

    @Test func encryptionIsNeverSkippedInSilence() async throws {
        let server = try LoopbackServer { peer in
            peer.send([1])
            _ = peer.receiveAll()
        }
        let transport = try server.transport()
        #expect(try await transport.receive() == [1])
        try transport.continueInPlaintext()
        #expect(await Self.kind { try transport.startTLS(TLSOptions(mode: .required)) } == .tls)
        transport.close()
    }

    @Test func aResetDuringTheHandshakeIsATLSFailureAtOnce() async throws {
        let server = try LoopbackServer { peer in
            peer.send(Self.greeting(tls: true))
            // The request for TLS (36 bytes) and the start of the handshake, in however many pieces.
            var received = 0
            while received <= 36 {
                let next = peer.receive().count
                guard next > 0 else { break }
                received += next
            }
            peer.reset()
        }
        for mode in [TLSMode.preferred, .required] {
            #expect(await Self.kind { _ = try await MySQLConnection.connect(server.configuration(mode, timeout: 60)) } == .tls)
        }
    }

    @Test func aServerThatNeverAnswersTLSIsToldFromOneThatCannot() async throws {
        let server = try LoopbackServer { peer in
            peer.send(Self.greeting(tls: true))
            _ = peer.receiveAll()
        }
        await #expect { _ = try await MySQLConnection.connect(server.configuration(.required, timeout: 1)) } throws: { error in
            guard let error = error as? MySQLError else { return false }
            return error.kind == .tls && error.message.contains("within 1 s") && error.message.contains("not responding")
                && error.message.contains("TLS 1.0/1.1")
        }
        #expect(await Self.eventually { server.connections.now == 0 })
    }

    // MARK: Cancelling

    /// The crash: connections given up at any moment of their setup, others being made meanwhile.
    @Test(arguments: [TLSMode.disabled, .required])
    func connectionsCancelledAtAnyMomentLeaveNothingBehind(mode: TLSMode) async throws {
        let server = try LoopbackServer { peer in
            Thread.sleep(forTimeInterval: 0.01)
            peer.send(Self.greeting(tls: true))
            _ = peer.receive()
            Thread.sleep(forTimeInterval: 0.01)
            // A TLS alert, or half a packet: nothing a client can go on with.
            peer.send([0x15, 0x03])
            _ = peer.receiveAll()
        }
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for round in 0..<60 {
                        let connect = Task { try await MySQLConnection.connect(server.configuration(mode)) }
                        try? await Task.sleep(for: .microseconds((worker * 7_919 + round * 104_729) % 45_000))
                        connect.cancel()
                        #expect(await connect.result.isFailure)
                    }
                }
            }
        }
        #expect(await Self.eventually { server.connections.now == 0 }, "every connection ended: \(server.connections)")
        #expect(server.connections.ever > 200)
    }
}

private extension Result {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}
