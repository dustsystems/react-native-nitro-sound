import Foundation

/// How long voice-command recognition waits before it restarts after a
/// recognition task ends (DUS-2925).
///
/// A recognition task ends on its own all the time: a final result, the
/// recognizer's one-minute cap, a stretch of silence, or an error. Each end
/// restarts recognition. When recognition cannot work at all (the app in the
/// background in the simulator, or a missing speech model: error 1101), every
/// task fails at once, and a fixed 0.25 s wait restarted it 4 times a second
/// all night.
///
/// Rule:
/// - A task that ran normally restarts after `initialDelay`. "Normally" means
///   it delivered at least one result, or it lived at least
///   `healthyLifetime` before it ended.
/// - Each task in a row that did neither doubles the wait, up to `maxDelay`.
///   So even after a long run of failures, recognition is listening again
///   within `maxDelay`, and a command spoken then is heard.
/// - One normal task resets the wait to `initialDelay`.
///
/// Pure: no audio, speech or clock dependencies, so it can be tested on its
/// own. `Sound` owns one, mutates it only on commandControlQueue, and does
/// the logging.
struct CommandRestartBackoff {
    static let initialDelay: TimeInterval = 0.25
    static let maxDelay: TimeInterval = 2.0
    static let healthyLifetime: TimeInterval = 3.0

    /// Tasks in a row that ended without running normally.
    private(set) var consecutiveFailures = 0

    /// Forget earlier failures. Called when recognition starts afresh.
    mutating func reset() {
        consecutiveFailures = 0
    }

    /// Records how a task ended and returns the wait before the next one.
    /// - Parameters:
    ///   - deliveredResult: the task delivered at least one result.
    ///   - lifetime: seconds from the task's start to its end.
    mutating func delayAfterTaskEnded(deliveredResult: Bool, lifetime: TimeInterval) -> TimeInterval {
        if deliveredResult || lifetime >= Self.healthyLifetime {
            consecutiveFailures = 0
        } else {
            consecutiveFailures += 1
        }
        return Self.delay(forConsecutiveFailures: consecutiveFailures)
    }

    /// `initialDelay` for no failures, doubled for each failure, capped at
    /// `maxDelay`.
    static func delay(forConsecutiveFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return initialDelay }
        // Clamp the exponent so a night-long streak cannot overflow.
        let exponent = Double(min(failures, 16))
        return min(initialDelay * pow(2.0, exponent), maxDelay)
    }
}
