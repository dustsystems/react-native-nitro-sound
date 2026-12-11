import Foundation

/// The alarm's voice commands, as hints for the speech recognizer (DUS-2804).
///
/// Without hints iOS has no reason to expect a short single word such as "snooze", and an
/// older phone can hear it as something else. `contextualStrings` tells the recognizer
/// these phrases are likely.
///
/// Keep in step with `COMMAND_PHRASES` in the app's
/// `apps/mobile/src/services/VoiceCommandService.ts`, which decides what a transcript means.
/// A phrase there that is missing here still matches; it only gets no hint.
enum CommandVocabulary {
    static let contextualStrings: [String] = [
        "snooze",
        "go back to sleep",
        "wake up",
        "wake me up",
        "I'm awake",
        "record",
        "record dream",
        "record my dream",
        "record a dream",
    ]
}
