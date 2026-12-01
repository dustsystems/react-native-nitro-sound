import Foundation

/// Says which voice-command recognition task is the current one (DUS-2804).
///
/// `SFSpeechRecognitionTask.cancel()` still delivers one late callback (an
/// error, about 40 ms later in the simulator). Without an identity check, that
/// callback of a cancelled task restarted recognition on top of its
/// replacement, whose own late callback did the same, forever.
///
/// Contract:
/// - `begin()` replaces the current task and returns the new task's token.
/// - `end()` leaves no current task (recognition stopped).
/// - A callback acts only while its token is current. A task that ended by
///   itself stays current until its replacement begins, so its error or final
///   result still restarts recognition.
/// - The first ignored callback of each task is logged, the rest are silent.
///
/// Threading: callers may be on any thread; state lives behind `lock`.
final class CommandTaskGate {
    /// Identity of one recognition task. Held by that task's callback.
    final class Token {
        fileprivate var ignoredLogged = false
    }

    private let lock = NSLock()
    private var current: Token?
    /// Set once by HybridSound.init, before any other call.
    var log: (String) -> Void = { _ in }

    func begin() -> Token {
        let token = Token()
        lock.lock()
        current = token
        lock.unlock()
        return token
    }

    func end() {
        lock.lock()
        current = nil
        lock.unlock()
    }

    /// True while `token` is the current task. False for a cancelled or
    /// replaced task, whose callback must then do nothing.
    func accepts(_ token: Token) -> Bool {
        lock.lock()
        let accepted = current === token
        let logNow = !accepted && !token.ignoredLogged
        if logNow { token.ignoredLogged = true }
        lock.unlock()
        if logNow {
            log("🎙️ [VC] late callback of an old recognition task ignored")
        }
        return accepted
    }
}
