import AVFoundation

/// The `routeChange` engine event's detail (DUS-1799): which routing event iOS reported and
/// the outputs before and after it, for the night trail.
///
/// Port types, not names: the names carry the owner's name ("Jane's AirPods").
enum RouteChangeEvent {
    static let name = "routeChange"

    /// `reason=<name>;from=<port types>;to=<port types>`, the same shape as the other engine
    /// events' details.
    static func detail(
        reason: AVAudioSession.RouteChangeReason?,
        rawReason: UInt?,
        from previous: AVAudioSessionRouteDescription?,
        to current: AVAudioSessionRouteDescription
    ) -> String {
        let fromTypes = previous.map(outputTypes) ?? "unknown"
        return "reason=\(reasonName(reason, rawReason));from=\(fromTypes);to=\(outputTypes(current))"
    }

    static func reasonName(_ reason: AVAudioSession.RouteChangeReason?, _ rawReason: UInt?) -> String {
        guard let reason = reason else {
            return rawReason.map { "unknown_\($0)" } ?? "unknown"
        }
        switch reason {
        case .unknown:                    return "unknown"
        case .newDeviceAvailable:         return "newDeviceAvailable"
        case .oldDeviceUnavailable:       return "oldDeviceUnavailable"
        case .categoryChange:             return "categoryChange"
        case .override:                   return "override"
        case .wakeFromSleep:              return "wakeFromSleep"
        case .noSuitableRouteForCategory: return "noSuitableRouteForCategory"
        case .routeConfigurationChange:   return "routeConfigurationChange"
        @unknown default:                 return "unknown_\(reason.rawValue)"
        }
    }

    private static func outputTypes(_ route: AVAudioSessionRouteDescription) -> String {
        let types = route.outputs.map { $0.portType.rawValue }
        return types.isEmpty ? "none" : types.joined(separator: ",")
    }
}
