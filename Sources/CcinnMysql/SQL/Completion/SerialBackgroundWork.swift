import Foundation

/// Background work of which at most one piece runs, the newest one counting. Starting a piece, or ending the current
/// one, lets the running piece finish its current step and then stop (it asks `isCurrent` between steps); the next piece
/// starts only when that has happened.
@MainActor
final class SerialBackgroundWork {
    private var task: Task<Void, Never>?
    /// The piece `task` runs.
    private var started: UInt64 = 0
    /// The piece that may go on.
    private var current: UInt64 = 0

    /// A piece of work is running, or waiting to run, and has not been ended.
    var isRunning: Bool { task != nil && started == current }

    func isCurrent(_ piece: UInt64) -> Bool { piece == current }

    func start(_ work: @escaping @MainActor (_ piece: UInt64) async -> Void) {
        current &+= 1
        let piece = current
        started = piece
        let previous = task
        task = Task(priority: .utility) { [weak self] in
            await previous?.value
            if self?.isCurrent(piece) == true { await work(piece) }
            if let self, self.started == piece { self.task = nil }
        }
    }

    /// Ends the current piece after its current step.
    func end() {
        current &+= 1
    }

    /// Ends the current piece now: its step is cancelled too.
    func cancel() {
        end()
        task?.cancel()
        task = nil
    }
}
