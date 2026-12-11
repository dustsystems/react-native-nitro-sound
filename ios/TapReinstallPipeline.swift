import Foundation
import AVFoundation

/// Which recorder pipeline a sleep-capture tap reinstall hands its block
/// (DUS-3366).
///
/// After an audio route change (headphones in or out) the microphone's
/// hardware format can differ from the one the recorder's pipeline was built
/// for, and its converter would then read buffers in the wrong format. So a
/// reinstall builds a fresh pipeline for the new format. It never drops the
/// pipeline it has: a failed build, or an unusable format, keeps the current
/// one, because a nil pipeline makes the next dream recording refuse to start
/// ("no recorder pipeline").
///
/// Pure: it only decides. `Sound` publishes the result on tapControlQueue and
/// does the logging. Allocates, so never call it on the real-time thread.
enum TapReinstallPipeline {
    enum Outcome {
        /// No recorder pipeline exists, so there is nothing to follow.
        case noPipeline
        /// The format has not changed; reuse the current pipeline.
        case unchanged(TapPipeline)
        /// The format changed and a pipeline for it was built.
        case rebuilt(from: TapPipeline, to: TapPipeline)
        /// The format changed but no usable pipeline could be built for it;
        /// the current one is kept.
        case kept(TapPipeline, reason: String)

        /// The pipeline the reinstalled tap should write to.
        var pipeline: TapPipeline? {
            switch self {
            case .noPipeline: return nil
            case .unchanged(let p): return p
            case .rebuilt(_, let p): return p
            case .kept(let p, _): return p
            }
        }
    }

    static func resolve(
        current: TapPipeline?,
        hardwareFormat: AVAudioFormat,
        build: (AVAudioFormat) -> TapPipeline? = { TapPipeline(inputFormat: $0) }
    ) -> Outcome {
        guard let current else { return .noPipeline }
        if current.inputFormat == hardwareFormat { return .unchanged(current) }
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            return .kept(current, reason: "invalid format \(hardwareFormat)")
        }
        guard let fresh = build(hardwareFormat) else {
            return .kept(current, reason: "converter init failed for \(hardwareFormat)")
        }
        return .rebuilt(from: current, to: fresh)
    }
}
