import SwiftUI

/// E22 S0b (G2): the frames of the bench cards' SwiftUI rows, in the card's own coordinate space. SwiftUI draws
/// pickers, buttons and text rows without AppKit controls a hosted test can walk, so each row reports its frame
/// through this preference and a layout test reads it (AGENTS.md section 13). Reporting is cheap and changes nothing.
struct BenchRowFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

extension View {
    /// Reports this row's frame under `name` in the `benchCard` coordinate space.
    func benchRow(_ name: String) -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: BenchRowFramesKey.self, value: [name: proxy.frame(in: .named("benchCard"))])
        })
    }

    /// Marks the card root that rows measure against.
    func benchCardSpace() -> some View { coordinateSpace(name: "benchCard") }
}
