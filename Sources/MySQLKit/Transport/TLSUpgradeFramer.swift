import Foundation
import Network
import os

/// The plaintext start of a connection, before it is known whether TLS follows: what the server sends is kept for the
/// transport, what the transport sends is written as it is. Then either TLS is put on top of the same TCP connection, or the
/// bytes simply pass through, and the framer is out of the way.
final class TLSUpgradeFramer: NWProtocolFramerImplementation {
    static let label = "MySQL"
    static let definition = NWProtocolFramer.Definition(implementation: TLSUpgradeFramer.self)
    private static let negotiationKey = "negotiation"

    private let negotiation: PlaintextNegotiation?

    /// Options of a framer that answers to `negotiation`.
    static func options(_ negotiation: PlaintextNegotiation) -> NWProtocolFramer.Options {
        let options = NWProtocolFramer.Options(definition: definition)
        options[negotiationKey] = negotiation
        return options
    }

    init(framer: NWProtocolFramer.Instance) {
        negotiation = framer.options[Self.negotiationKey] as? PlaintextNegotiation
    }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        negotiation?.didStart(framer)
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        negotiation?.readInput(framer)
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) { negotiation?.didStop() }
}

/// What a `TLSUpgradeFramer` and its transport say to each other.
final class PlaintextNegotiation: @unchecked Sendable {
    // `NWProtocolFramer.Instance` is only used inside its own `async`; everything else lives behind `state`.
    /// More than any server sends before the client has answered.
    static let maxBytes = 1 << 20

    private struct State {
        var framer: NWProtocolFramer.Instance?
        var bytes = Data()
        var isOver = false
        var onInput: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// Called on any thread whenever `take` has something new.
    func onInput(_ handler: @escaping @Sendable () -> Void) {
        state.withLockUnchecked { $0.onInput = handler }
    }

    /// What has arrived so far, or nil.
    func take() -> Data? {
        state.withLockUnchecked { state in
            guard !state.bytes.isEmpty else { return nil }
            defer { state.bytes = Data() }
            return state.bytes
        }
    }

    /// Writes `bytes`; false when the connection is not there (not yet, or no more).
    func send(_ bytes: [UInt8]) -> Bool {
        withFramer { $0.writeOutput(data: bytes) }
    }

    /// Nothing more is read in plaintext: what arrives from now on goes to whatever comes on top. What had arrived but was
    /// not taken is returned.
    func endReading() -> Data? {
        state.withLockUnchecked { $0.isOver = true }
        return take()
    }

    /// Puts TLS on top of the connection (after `endReading`); false when it is not there.
    func startTLS(_ options: NWProtocolTLS.Options, failed: @escaping @Sendable (NWError) -> Void) -> Bool {
        withFramer { framer in
            do {
                try framer.prependApplicationProtocol(options: options)
            } catch {
                return failed((error as? NWError) ?? .posix(.EPROTO))
            }
            framer.passThroughInput()
            framer.passThroughOutput()
            framer.markReady()
        }
    }

    /// Lets every byte pass (after `endReading`); false when the connection is not there.
    func passThrough() -> Bool {
        withFramer { framer in
            framer.passThroughInput()
            framer.passThroughOutput()
            framer.markReady()
        }
    }

    // MARK: The framer's side

    fileprivate func didStart(_ framer: NWProtocolFramer.Instance) {
        state.withLockUnchecked { $0.framer = framer }
    }

    fileprivate func didStop() {
        state.withLockUnchecked { $0.framer = nil }
    }

    fileprivate func readInput(_ framer: NWProtocolFramer.Instance) {
        var arrived = false
        while true {
            let room = state.withLockUnchecked { $0.isOver ? 0 : Self.maxBytes - $0.bytes.count }
            guard room > 0 else { break }
            var read = 0
            // The end of the stream is not told here but to whoever waits in `NWConnection.receive`.
            let parsed = framer.parseInput(minimumIncompleteLength: 1, maximumLength: min(room, 1 << 16)) { buffer, _ in
                read = buffer?.count ?? 0
                if let buffer, read > 0 { self.state.withLockUnchecked { $0.bytes.append(contentsOf: buffer) } }
                return read
            }
            guard parsed, read > 0 else { break }
            arrived = true
        }
        guard arrived else { return }
        state.withLockUnchecked { $0.onInput }?()
    }

    // MARK: Private

    private func withFramer(_ body: @escaping @Sendable (NWProtocolFramer.Instance) -> Void) -> Bool {
        guard let framer = state.withLockUnchecked({ $0.framer }) else { return false }
        let box = Box(framer: framer)
        framer.async { body(box.framer) }
        return true
    }

    private struct Box: @unchecked Sendable {
        let framer: NWProtocolFramer.Instance
    }
}
