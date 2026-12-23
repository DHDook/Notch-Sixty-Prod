import Foundation

// E39 S6f (G84): the one rule for whether an enabled speaker routing can run beside the rest of the setup. The engine's
// setter and `SpeakerSetupPlanner` both ask it, so a check can never accept what the setter then refuses.

extension SpeakerRoutingConfiguration {
    /// Throws the reason this routing (taken as enabled) cannot run with these settings.
    func requireActivation(bassOn: Bool, headphoneProfileOn: Bool, legacyRoutingOn: Bool) throws {
        if headphoneProfileOn { throw HeadphoneDeviceProfileError.speakerProfileConflict }
        if legacyRoutingOn { throw OutputDeviceProfileError.legacyPhysicalRoutingConflict }
        let subs = subwooferSourceCount
        if subs > UnifiedGraphConfiguration.maxSubwoofers {
            throw LiveNChannelTransportError.routingRefused("it reads \(subs) subwoofer sources and the limit is \(UnifiedGraphConfiguration.maxSubwoofers).")
        }
        if subs > 0, !bassOn {
            throw LiveNChannelTransportError.routingRefused("it reads subwoofer sources, so bass management must be on.")
        }
        if subs == 0, bassOn {
            throw LiveNChannelTransportError.routingRefused("bass management is on but no speaker reads a subwoofer source.")
        }
    }
}
