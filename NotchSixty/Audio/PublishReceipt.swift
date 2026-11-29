import Foundation

/// E23 G23: proof that a configuration setter's publish step ran to completion before it commits.
///
/// The engine's `commit...` mutators store a value and nothing else, so the order "publish to the render path first, then
/// commit" used to be kept by hand in every setter. Each mutator now takes a `PublishReceipt`, and the only way to get one is
/// `AudioIOEngine.publishing(_:)`, which returns it after its body (the setter's publish region) returns normally. A body
/// that throws yields no receipt, so a failed publish cannot be followed by a commit, and a commit written before its
/// publish region does not compile.
///
/// Control plane only. The receipt is an empty struct: no storage, no allocation, never passed to the audio thread.
/// `publishing` takes a non-escaping closure, so it does not allocate either. A receipt proves the order, not that the body
/// published something; a setter with nothing to publish says so with `publishingNothing(because:)`.
struct PublishReceipt {
    fileprivate init() {}
}

extension AudioIOEngine {
    /// Runs a setter's publish region (graph rebuild and publish or transition on every live session) and returns the receipt
    /// the commit mutators require. Rethrows, and issues no receipt, when the region throws.
    func publishing(_ publishRegion: () throws -> Void) rethrows -> PublishReceipt {
        try publishRegion()
        return PublishReceipt()
    }

    /// A receipt for a commit that has no render-path publish: a mirror of state the render path already holds, a reset on
    /// teardown, or a test fixture. The reason is documentation at the call site.
    func publishingNothing(because reason: StaticString) -> PublishReceipt {
        PublishReceipt()
    }
}
