import Foundation

// E8 S13: the live gain reduction of each routed way's limiter, for the way row in the routing editor. Kept out of
// `AudioIOEngine.swift` (no slice makes it longer).
extension AudioIOEngine {
    /// Gain reduction in dB (0 or more) per physical output, since the last call (read and reset in the core). Empty
    /// when the render is not routed or no way has a limiter. Called by the routing editor only.
    func routedWayGainReductions() -> [PhysicalOutputEndpoint: Float] {
        guard let routing = speakerRoutingConfiguration, routing.enabled,
              let host = transportSession?.unifiedGraphReadback ?? nChannelTransportSession?.unifiedGraphReadback else { return [:] }
        let endpoints = routing.outputEndpoints
        let first = Int(host.outputChannels) - endpoints.count
        guard first >= 0 else { return [:] }
        var out: [PhysicalOutputEndpoint: Float] = [:]
        for (lane, reduction) in host.routedWayGainReductions() {
            let position = lane - first
            if endpoints.indices.contains(position) { out[endpoints[position]] = max(0, reduction) }
        }
        return out
    }

    /// E38 S42 (G168): the published graph of a routed session, for its headroom rows, with the graph lane of each output. The
    /// trims are ahead of the crossover and already in the graph, so nothing is passed for them. nil when the render is not
    /// routed. A rack ahead of the graph is put in, so what it reaches reads incomplete. Control plane (the host lock); the model runs off the main actor on the copy.
    func routedHeadroomSnapshot() -> (spec: UnifiedGraphSpec, lanes: [PhysicalOutputEndpoint: Int])? {
        guard let routing = speakerRoutingConfiguration, routing.enabled,
              let session = nChannelTransportSession, session.routePlan.isRouted, let host = session.unifiedGraphReadback else { return nil }
        let endpoints = routing.outputEndpoints
        let first = Int(host.outputChannels) - endpoints.count
        guard first >= 0 else { return nil }
        let spec = SignalPathModel.effectiveSpec(published: host.currentSpec, rack: signalPathRack)
        return (spec, Dictionary(endpoints.enumerated().map { ($0.element, first + $0.offset) }, uniquingKeysWith: { a, _ in a }))
    }

    /// The Dynamics page shows the routed card (E8 S16 part 4), with Output headroom per crossover output, while this holds.
    var showsRoutedOutputHeadroom: Bool {
        guard FeatureFlags().isEnabled(.activeCommissioning), let routing = speakerRoutingConfiguration else { return false }
        return routing.enabled && !routing.speakers.isEmpty
    }

    /// The programme inputs of the routed session, in graph-lane order: the outputs a saved trim acts on.
    var routedProgrammeLabels: [String] {
        guard let session = nChannelTransportSession, session.routePlan.isRouted else { return [] }
        return session.routePlan.programLayout.roles.map(\.displayName)
    }

    /// E8 S16 (G16): the same for each way's long-term power limit (thermal limit), by physical output.
    func routedWayPowerLimitReductions() -> [PhysicalOutputEndpoint: Float] {
        guard let routing = speakerRoutingConfiguration, routing.enabled,
              let host = transportSession?.unifiedGraphReadback ?? nChannelTransportSession?.unifiedGraphReadback else { return [:] }
        let endpoints = routing.outputEndpoints
        let first = Int(host.outputChannels) - endpoints.count
        guard first >= 0 else { return [:] }
        var out: [PhysicalOutputEndpoint: Float] = [:]
        for (lane, reduction) in host.routedWayPowerLimitReductions() {
            let position = lane - first
            if endpoints.indices.contains(position) { out[endpoints[position]] = max(0, reduction) }
        }
        return out
    }
}
