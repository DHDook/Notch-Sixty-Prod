import Foundation

/// E31 S4: names an undo step after the one field that changed, so the Edit menu reads "Undo Crossover Frequency".
/// Works on any struct by comparing its stored properties (`Mirror`); when more than one changed, the page's
/// own wording is used. The field name doubles as the coalescing key, so a slider drag is one step.
/// Main-thread, off the audio path.
enum EditStepNaming {
    /// Property names that differ between the two values, in declaration order.
    static func changedFields<S>(_ before: S, _ after: S) -> [String] {
        let old = Mirror(reflecting: before).children
        let new = Mirror(reflecting: after).children
        var names: [String] = []
        for (a, b) in zip(old, new) {
            guard let label = a.label, !valuesEqual(a.value, b.value) else { continue }
            names.append(label)
        }
        return names
    }

    /// `crossoverFrequencyHz` becomes "Crossover Frequency Hz".
    static func humanized(_ property: String) -> String {
        var words: [String] = []
        var current = ""
        for character in property.trimmingCharacters(in: CharacterSet(charactersIn: "_")) {
            if character.isUppercase, let last = current.last, last.isLowercase || last.isNumber {
                words.append(current)
                current = ""
            }
            current.append(character)
        }
        if !current.isEmpty { words.append(current) }
        return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// Step name and coalescing key for a struct edit. One changed field gives its name; several give `fallback`.
    static func describe<S>(_ before: S, _ after: S, fallback: String) -> (name: String, key: String?) {
        let fields = changedFields(before, after)
        guard fields.count == 1, let field = fields.first else { return (fallback, nil) }
        return (humanized(field), field)
    }

    private static func valuesEqual(_ a: Any, _ b: Any) -> Bool {
        if let a = a as? any Equatable { return a.isEqualTo(b) }
        return String(describing: a) == String(describing: b)
    }
}

private extension Equatable {
    func isEqualTo(_ other: Any) -> Bool {
        guard let other = other as? Self else { return false }
        return self == other
    }
}

/// E31 S4: wording for a Plug-ins rack step.
enum PluginRackEditNaming {
    static func describe(
        _ before: AudioUnitRackConfiguration,
        _ after: AudioUnitRackConfiguration
    ) -> (name: String, key: String?) {
        let old = before.slots
        let new = after.slots
        func filled(_ slots: [AudioUnitRackSlotState]) -> [AudioUnitRackSlotState.ID] {
            slots.filter { $0.component != nil }.map(\.id)
        }
        let oldIDs = filled(old)
        let newIDs = filled(new)
        if newIDs.count > oldIDs.count { return ("Add Plug-in", nil) }
        if newIDs.count < oldIDs.count { return ("Remove Plug-in", nil) }
        if oldIDs != newIDs { return ("Reorder Plug-ins", nil) }
        guard old.count == new.count else { return ("Edit Plug-in Rack", nil) }
        let changed = zip(old, new).filter { $0.0 != $0.1 }
        guard changed.count == 1, let (a, b) = changed.first else {
            let allBypass = zip(old, new).allSatisfy { $0.0.bypassed != $0.1.bypassed || $0.0 == $0.1 }
            return (allBypass ? "Bypass Rack" : "Edit Plug-in Rack", nil)
        }
        if a.bypassed != b.bypassed { return (b.bypassed ? "Bypass Plug-in" : "Enable Plug-in", nil) }
        if a.wetDryMix != b.wetDryMix { return ("Plug-in Mix", "mix-\(b.id)") }
        if a.channelMode != b.channelMode { return ("Plug-in Channels", nil) }
        if a.opaqueFullState != b.opaqueFullState { return ("Plug-in Settings", "state-\(b.id)") }
        return ("Edit Plug-in", nil)
    }
}

/// E31 S4: after an undo or redo of the Plug-ins rack lands, whole-rack bypass needs its earlier flags again.
enum PluginRackUndoBypass {
    /// The flags to remember when `applied` is the whole-rack bypass of `previous` (a redo of "Bypass Rack"); nil otherwise.
    static func savedFlags(
        previous: AudioUnitRackConfiguration,
        applied: AudioUnitRackConfiguration
    ) -> [UUID: Bool]? {
        let bypassed = AudioUnitRackBypass.bypassing(previous)
        return bypassed.configuration == applied ? bypassed.saved : nil
    }
}
