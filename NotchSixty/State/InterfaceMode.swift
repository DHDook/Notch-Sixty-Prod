import Foundation

extension FeatureFlag {
    /// E12 S8: simple and expert modes. Graduated in E12 S31b. E38 I11 (owner, 11 Dec 2026): simple mode is withdrawn
    /// from v1 and every user gets the full app; no code reads this flag any more. It stays registered in
    /// `FeatureFlag.all` only as a graduated flag until the flag-cleanup phase (FC) removes it.
    static let simpleExpertModes = FeatureFlag(
        id: "e12.simple-expert-modes",
        title: "Simple and expert modes",
        epic: "E12",
        graduated: true
    )
}
