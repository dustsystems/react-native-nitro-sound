// Checks for ios/CommandRestartBackoff.swift (DUS-2925, DUS-4292).
//
// The fork has no Xcode test target, so this compiles the pure unit on its own
// with swiftc. It lives outside ios/ because the podspec compiles every Swift
// file under ios/ into the app. Run: npm run test:ios (needs Xcode's swiftc)
import Foundation

@main
struct CommandRestartBackoffTests {
    static var failed = 0

    static func check(_ condition: Bool, _ message: String) {
        print((condition ? "PASS " : "FAIL ") + message)
        if !condition { failed += 1 }
    }

    static func main() {
        typealias B = CommandRestartBackoff

        // Fast failures: the wait doubles up to the cap.
        var b = B()
        var seq: [TimeInterval] = []
        for _ in 0..<8 { seq.append(b.delayAfterTaskEnded(deliveredResult: false, lifetime: 0.02)) }
        check(seq == [0.5, 1, 2, 2, 2, 2, 2, 2], "doubles from 0.25 to the 2 s cap")
        check(b.consecutiveFailures == 8, "counts failures")

        // A long streak never passes the cap and never overflows.
        for _ in 0..<10_000 { _ = b.delayAfterTaskEnded(deliveredResult: false, lifetime: 0) }
        check(b.delayAfterTaskEnded(deliveredResult: false, lifetime: 0) == B.maxDelay, "night-long streak stays at the cap")
        check(B.delay(forConsecutiveFailures: Int.max) == B.maxDelay, "Int.max failures capped")

        // A result resets.
        check(b.delayAfterTaskEnded(deliveredResult: true, lifetime: 0.1) == 0.25, "a result resets to 0.25")
        check(b.consecutiveFailures == 0, "counter reset by result")

        // Living long enough without a result resets.
        _ = b.delayAfterTaskEnded(deliveredResult: false, lifetime: 0)
        _ = b.delayAfterTaskEnded(deliveredResult: false, lifetime: 0)
        check(b.delayAfterTaskEnded(deliveredResult: false, lifetime: 3.0) == 0.25, "living 3 s resets")
        check(b.delayAfterTaskEnded(deliveredResult: false, lifetime: 2.99) == 0.5, "2.99 s without a result is a failure")

        b.reset()
        check(b.consecutiveFailures == 0 && B.delay(forConsecutiveFailures: 0) == 0.25, "reset() clears")

        var n = B()
        check((0..<5).allSatisfy { _ in n.delayAfterTaskEnded(deliveredResult: true, lifetime: 60) == 0.25 }, "healthy tasks restart at 0.25")

        // "No speech detected" counts as a working recognizer.
        var q = B()
        _ = q.delayAfterTaskEnded(deliveredResult: false, lifetime: 0)
        _ = q.delayAfterTaskEnded(deliveredResult: false, lifetime: 0)
        check(q.delayAfterTaskEnded(deliveredResult: false, heardNoSpeech: true, lifetime: 0.5) == 0.25, "a quick no-speech end resets")
        check(B.isNoSpeechError(domain: "kAFAssistantErrorDomain", code: 1110), "1110 is no speech")
        check(!B.isNoSpeechError(domain: "kAFAssistantErrorDomain", code: 1101), "1101 is a failure")

        // Logging throttle.
        let logged = (1...100).filter { B.shouldLog(consecutiveFailures: $0, previousFailures: $0 - 1) }
        check(logged == [1, 2, 3, 30, 60, 90], "logs growth then every 30th")
        check(B.shouldLog(consecutiveFailures: 0, previousFailures: 5), "logs the reset")
        check(!B.shouldLog(consecutiveFailures: 0, previousFailures: 0), "quiet when healthy")

        // lastEndLogged follows shouldLog for each task end (DUS-4292).
        var l = B()
        check(l.lastEndLogged, "the first task of a start is logged")
        var endsLogged: [Int] = []
        for i in 1...100 {
            _ = l.delayAfterTaskEnded(deliveredResult: false, lifetime: 0)
            if l.lastEndLogged { endsLogged.append(i) }
        }
        check(endsLogged == [1, 2, 3, 30, 60, 90], "a failure streak logs its ends at 1, 2, 3, 30, 60, 90")
        _ = l.delayAfterTaskEnded(deliveredResult: true, lifetime: 1)
        check(l.lastEndLogged, "the end that resets the streak is logged")
        _ = l.delayAfterTaskEnded(deliveredResult: true, lifetime: 60)
        check(!l.lastEndLogged, "healthy ends after that are quiet")
        _ = l.delayAfterTaskEnded(deliveredResult: false, lifetime: 0)
        _ = l.delayAfterTaskEnded(deliveredResult: false, lifetime: 0)
        _ = l.delayAfterTaskEnded(deliveredResult: false, lifetime: 0)
        _ = l.delayAfterTaskEnded(deliveredResult: false, lifetime: 0)
        l.reset()
        check(l.lastEndLogged, "reset() logs the next start")

        print(failed == 0 ? "ALL PASS" : "\(failed) FAILED")
        exit(failed == 0 ? 0 : 1)
    }
}
