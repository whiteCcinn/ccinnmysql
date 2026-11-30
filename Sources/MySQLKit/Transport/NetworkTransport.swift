import Foundation
import Network
import os
import Security

/// `ByteTransport` over `NWConnection` (design D1): plaintext until `startTLS` or `continueInPlaintext`, then TLS, or nothing
/// more, on the same TCP connection. Deadlines and cancellation belong to the connection layer, which calls `close()`.
///
/// Not `URLSessionStreamTask`: cancelled while a read or write is outstanding, it sets a timer it has let go of when that call
/// ends, which writes the time into memory that belongs to someone else by then. An `NWConnection` may be cancelled whenever.
final class NetworkTransport: ByteTransport {
    /// What a read brought; a write brings nothing.
    private typealias Answer = (data: Data?, atEnd: Bool)

    private enum Phase {
        /// The server's greeting is read and TLS asked for in plaintext, below the connection's own protocols.
        case negotiating
        case encrypted
        case plaintext
    }

    private struct State {
        var phase = Phase.negotiating
        /// No decrypted byte has arrived since `startTLS`: transport errors are TLS handshake failures.
        var tlsPending = false
        var closed = false
        /// Why the connection failed by itself.
        var failure: NWError?
        var trustFailure: String?
        var nextCall: UInt64 = 0
        /// The callers still waiting.
        var callers: [UInt64: CheckedContinuation<Answer, any Error>] = [:]
        /// Those of them that read, the first first.
        var readers: [UInt64] = []
        /// A `receive` of the connection is under way: one at a time, and only ahead of a reader while negotiating, when
        /// nothing else tells that the server has gone.
        var isReceiving = false
        /// Received, not read yet.
        var arrived: Data?
        /// After `arrived` nothing more comes.
        var end: End?

        mutating func takeCallers() -> [CheckedContinuation<Answer, any Error>] {
            defer {
                callers = [:]
                readers = []
            }
            return Array(callers.values)
        }

        /// What a reader gets now, or nil when it has to wait.
        mutating func nextAnswer(_ negotiation: PlaintextNegotiation) -> Result<Answer, any Error>? {
            if phase == .negotiating, let bytes = negotiation.take() { return .success((bytes, false)) }
            if let bytes = arrived {
                arrived = nil
                return .success((bytes, false))
            }
            switch end {
            case .closed: return .success((nil, true))
            case let .failed(error): return .failure(error)
            case nil: return failure.map { _ in .failure(Abandoned.failed) }
            }
        }
    }

    private enum End {
        case closed
        case failed(NWError)
    }

    /// Why a call ended that the connection has not answered.
    private enum Abandoned: Error { case closed, failed }

    private let connection: NWConnection
    private let negotiation: PlaintextNegotiation
    private let endpoint: Endpoint
    private let host: String
    private let legacyTLS: Bool
    private let queue: DispatchQueue
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// Starts connecting; the first read waits for the server (bounded by the caller's deadline).
    static func connect(to endpoint: Endpoint, options: TransportOptions) throws -> NetworkTransport {
        if Task.isCancelled { throw MySQLError.cancelled() }
        guard (1...65_535).contains(endpoint.port), let port = NWEndpoint.Port(rawValue: UInt16(endpoint.port)) else {
            throw MySQLError(.invalidArgument, "Invalid port \(endpoint.port)")
        }
        let host = endpoint.host.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { throw MySQLError(.invalidArgument, "Enter a host name") }
        let transport = NetworkTransport(endpoint: endpoint, host: host, port: port, legacyTLS: options.allowLegacyTLS)
        transport.start()
        return transport
    }

    private init(endpoint: Endpoint, host: String, port: NWEndpoint.Port, legacyTLS: Bool) {
        self.endpoint = endpoint
        self.host = host
        self.legacyTLS = legacyTLS
        negotiation = PlaintextNegotiation()
        queue = DispatchQueue(label: "io.github.whiteccinn.mysql.transport", qos: .userInitiated)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.defaultProtocolStack.applicationProtocols.insert(TLSUpgradeFramer.options(negotiation), at: 0)
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
    }

    private func start() {
        negotiation.onInput { [weak self] in self?.answerReaders() }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            // Waiting: no route, refused, a TLS handshake that failed. This attempt is over; the pool makes another.
            case let .waiting(error), let .failed(error): self?.fail(error)
            default: break
            }
        }
        connection.start(queue: queue)
        state.withLockUnchecked { $0.isReceiving = true }
        receiveNext()
    }

    deinit {
        connection.stateUpdateHandler = nil
        connection.forceCancel()
    }

    // MARK: TLS

    var tlsHandshakePending: Bool { state.withLockUnchecked { $0.tlsPending } }

    func startTLS(_ options: TLSOptions) throws {
        let protocolOptions = try tlsProtocol(options)
        let starts = try state.withLockUnchecked { state -> Bool in
            guard !state.closed, state.failure == nil else { throw MySQLError(.connectionClosed, "The connection to \(endpoint) is closed") }
            switch state.phase {
            case .negotiating: break
            case .encrypted: return false
            // Never quietly without: what follows is meant to be encrypted.
            case .plaintext: throw MySQLError(.tls, "The connection to \(endpoint) goes on in plaintext and cannot be encrypted any more")
            }
            state.phase = .encrypted
            state.tlsPending = true
            return true
        }
        guard starts else { return }
        // Bytes sent before TLS must never be taken for bytes that came through it.
        guard negotiation.endReading() == nil else {
            throw MySQLError(.protocolViolation, "\(endpoint) sent data between its greeting and TLS; the connection was not used")
        }
        guard negotiation.startTLS(protocolOptions, failed: { [weak self] in self?.fail($0) }) else {
            throw MySQLError(.connectionClosed, "The connection to \(endpoint) is closed")
        }
    }

    func continueInPlaintext() throws {
        let starts = try state.withLockUnchecked { state -> Bool in
            guard !state.closed, state.failure == nil else { throw MySQLError(.connectionClosed, "The connection to \(endpoint) is closed") }
            guard state.phase == .negotiating else { return false }
            state.phase = .plaintext
            return true
        }
        guard starts else { return }
        if let bytes = negotiation.endReading() { state.withLockUnchecked { $0.arrived = bytes + ($0.arrived ?? Data()) } }
        guard negotiation.passThrough() else { throw MySQLError(.connectionClosed, "The connection to \(endpoint) is closed") }
    }

    private func tlsProtocol(_ options: TLSOptions) throws -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, legacyTLS ? (tls_protocol_version_t(rawValue: 0x0301) ?? .TLSv12) : .TLSv12)
        // A resumed session skips certificate evaluation, and connections may differ in their trust policies.
        sec_protocol_options_set_tls_resumption_enabled(security, false)
        sec_protocol_options_set_tls_tickets_enabled(security, false)
        if !HostnameMatcher.isIPAddress(host) { sec_protocol_options_set_tls_server_name(security, host) }
        if let data = options.clientIdentity {
            let identity = try TLSTrust.identity(pkcs12: data, passphrase: options.clientIdentityPassphrase)
            guard let local = sec_identity_create(identity) else { throw MySQLError(.tls, "The client certificate could not be used") }
            sec_protocol_options_set_local_identity(security, local)
        }
        sec_protocol_options_set_verify_block(security, { [weak self] _, trust, complete in
            let failure = TLSTrust.evaluate(sec_trust_copy_ref(trust).takeRetainedValue(), options: options)
            if let failure { self?.state.withLockUnchecked { $0.trustFailure = failure } }
            complete(failure == nil)
        }, queue)
        return tls
    }

    // MARK: Bytes

    func send(_ bytes: [UInt8]) async throws {
        do {
            _ = try await withCheckedThrowingContinuation { caller in
                guard let (call, phase) = register(caller) else { return }
                switch phase {
                case .negotiating:
                    finish(call, negotiation.send(bytes) ? .success((nil, false)) : .failure(Abandoned.failed))
                case .encrypted, .plaintext:
                    connection.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
                        self?.finish(call, error.map { .failure($0) } ?? .success((nil, false)))
                    })
                }
            }
        } catch {
            throw describe(error, receiving: false)
        }
    }

    func receive() async throws -> [UInt8] {
        let received: Answer
        do {
            received = try await withCheckedThrowingContinuation { caller in
                let (answer, receives) = state.withLockUnchecked { state -> (Result<Answer, any Error>?, Bool) in
                    if state.closed { return (.failure(Abandoned.closed), false) }
                    // What arrived comes before why nothing more does: the server may have said what is wrong.
                    if let answer = state.nextAnswer(negotiation) { return (answer, false) }
                    state.callers[state.nextCall] = caller
                    state.readers.append(state.nextCall)
                    state.nextCall &+= 1
                    defer { state.isReceiving = true }
                    return (nil, !state.isReceiving)
                }
                if let answer { caller.resume(with: answer) }
                if receives { receiveNext() }
            }
        } catch {
            throw describe(error, receiving: true)
        }
        if let data = received.data, !data.isEmpty {
            state.withLockUnchecked { $0.tlsPending = false }
            return [UInt8](data)
        }
        if received.atEnd {
            let (tlsPending, trustFailure) = state.withLockUnchecked { ($0.tlsPending, $0.trustFailure) }
            if tlsPending {
                throw MySQLError(.tls, "\(endpoint) closed the connection during the TLS handshake\(trustFailure.map { ": \($0)" } ?? "")")
            }
            throw MySQLError(.connectionClosed, "\(endpoint) closed the connection")
        }
        throw MySQLError(.network, "Connection to \(endpoint) returned no data")
    }

    func close() {
        let (callers, first) = state.withLockUnchecked { state in
            defer { state.closed = true }
            return (state.takeCallers(), !state.closed)
        }
        for caller in callers { caller.resume(throwing: Abandoned.closed) }
        guard first else { return }
        // Nobody waits: what was sent last (COM_QUIT) still goes out. Otherwise a call is cut short, so is the connection.
        if callers.isEmpty { connection.cancel() } else { connection.forceCancel() }
    }

    // MARK: Private

    /// The number of a new call and how to make it, or nil (its caller answered) when the connection is no more.
    private func register(_ caller: CheckedContinuation<Answer, any Error>) -> (call: UInt64, phase: Phase)? {
        let (call, refusal) = state.withLockUnchecked { state -> ((UInt64, Phase)?, Abandoned?) in
            if state.closed { return (nil, .closed) }
            if state.failure != nil { return (nil, .failed) }
            if case .failed = state.end { return (nil, .failed) }
            let call = state.nextCall
            state.nextCall &+= 1
            state.callers[call] = caller
            return ((call, state.phase), nil)
        }
        if let refusal { caller.resume(throwing: refusal) }
        return call
    }

    /// A call was answered; its caller may be gone.
    private func finish(_ call: UInt64, _ result: Result<Answer, any Error>) {
        state.withLockUnchecked { $0.callers.removeValue(forKey: call) }?.resume(with: result)
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let goesOn = state.withLockUnchecked { state -> Bool in
                if let data, !data.isEmpty { state.arrived = (state.arrived ?? Data()) + data }
                if let error { state.end = .failed(error) } else if isComplete { state.end = .closed }
                // Nothing at all, and no end: only a reader that waits asks again.
                state.isReceiving = state.arrived == nil && state.end == nil && !state.readers.isEmpty
                return state.isReceiving
            }
            answerReaders()
            if goesOn { receiveNext() }
        }
    }

    /// Hands out what arrived, then receives for the readers that are left.
    private func answerReaders() {
        while true {
            let answered = state.withLockUnchecked { state -> (CheckedContinuation<Answer, any Error>?, Result<Answer, any Error>)? in
                guard !state.readers.isEmpty, let answer = state.nextAnswer(negotiation) else { return nil }
                return (state.callers.removeValue(forKey: state.readers.removeFirst()), answer)
            }
            guard let (caller, answer) = answered else { break }
            caller?.resume(with: answer)
        }
        let receives = state.withLockUnchecked { state -> Bool in
            guard !state.readers.isEmpty, !state.isReceiving, !state.closed else { return false }
            state.isReceiving = true
            return true
        }
        if receives { receiveNext() }
    }

    /// The connection failed by itself.
    private func fail(_ error: NWError) {
        let callers = state.withLockUnchecked { state in
            if state.failure == nil { state.failure = error }
            return state.takeCallers()
        }
        connection.forceCancel()
        for caller in callers { caller.resume(throwing: Abandoned.failed) }
    }

    private func describe(_ error: any Error, receiving: Bool) -> MySQLError {
        let (closed, tlsPending, failure, end, trustFailure) = state.withLockUnchecked { state -> (Bool, Bool, NWError?, NWError?, String?) in
            var end: NWError?
            if case let .failed(error) = state.end { end = error }
            return (state.closed, state.tlsPending, state.failure, end, state.trustFailure)
        }
        if closed { return Task.isCancelled ? MySQLError.cancelled() : MySQLError(.connectionClosed, "The connection to \(endpoint) was closed") }
        // What ended the connection says more than what its end did to a call.
        let cause = failure ?? end ?? (error as? NWError)
        var isTLS = tlsPending
        if case .tls = cause { isTLS = true }
        if isTLS {
            if let trustFailure { return MySQLError(.tls, "The server certificate of \(endpoint) was rejected: \(trustFailure)") }
            let failed = "TLS handshake with \(endpoint) failed: \(cause.map(Self.reason) ?? "the connection ended")"
            return MySQLError(.tls, tlsPending ? "\(failed). \(MySQLConnection.tlsAdvice(allowsLegacy: legacyTLS))" : failed)
        }
        return cause.map { Self.describe($0, endpoint: endpoint) } ?? MySQLError(.connectionClosed, "The connection to \(endpoint) was closed")
    }

    private static func reason(_ error: NWError) -> String {
        switch error {
        case let .posix(code): String(cString: strerror(code.rawValue))
        case let .tls(status): (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
        default: error.localizedDescription
        }
    }

    static func describe(_ error: NWError, endpoint: Endpoint) -> MySQLError {
        switch error {
        case .dns:
            return MySQLError(.dns, "Could not resolve host \(endpoint.host)")
        case let .posix(code):
            switch code {
            case .ECONNREFUSED: return MySQLError(.network, "Connection refused by \(endpoint). Is the server running and listening on port \(endpoint.port)?")
            case .ETIMEDOUT: return MySQLError(.timeout, "Timed out connecting to \(endpoint)")
            case .EHOSTUNREACH, .ENETUNREACH, .ENETDOWN, .EHOSTDOWN: return MySQLError(.network, "\(endpoint) is unreachable from this network")
            case .ECONNRESET, .EPIPE, .ECONNABORTED: return MySQLError(.connectionClosed, "\(endpoint) reset the connection")
            case .ENOTCONN, .ECANCELED: return MySQLError(.connectionClosed, "The connection to \(endpoint) was lost")
            default: break
            }
        default: break
        }
        return MySQLError(.network, "Connection to \(endpoint) failed: \(reason(error))")
    }
}
