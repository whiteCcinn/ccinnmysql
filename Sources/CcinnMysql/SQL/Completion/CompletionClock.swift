import Foundation

/// The time ages and waits of the completion schema are measured in: it goes on while the Mac sleeps and never goes back,
/// whatever happens to the Mac's clock. Only differences mean anything.
enum CompletionClock {
    private static let started = Date()
    private static let start = ContinuousClock.now

    static func now() -> Date { now(elapsed: start.duration(to: .now)) }

    static func now(elapsed: Duration) -> Date {
        let (seconds, attoseconds) = elapsed.components
        return started.addingTimeInterval(max(0, Double(seconds) + Double(attoseconds) * 1e-18))
    }
}
