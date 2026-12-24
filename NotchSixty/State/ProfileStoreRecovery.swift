import Foundation

// E39 S6f: what keeps a saved speaker setup from being lost with the profile file. Files only, main actor, never realtime.
//   - G76: a file, or a Playback System in it, that this version cannot read is copied aside before anything is saved.
//   - G71: an older app version rewrites the profile file without the mark that says its crossovers are the user's own.
//     The list beside the file, which older versions never touch, says it for them.

enum ProfileStoreRecovery {
    /// Copies the profile file next to itself and returns the copy's name, or nil when it could not be copied. A launch
    /// that finds the same bytes already copied makes no second copy.
    static func keepCopy(of url: URL, now: Date = Date()) -> String? {
        let files = FileManager.default
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent + ".unreadable-"
        for old in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] where old.hasPrefix(base) {
            if files.contentsEqual(atPath: folder.appendingPathComponent(old).path, andPath: url.path) { return old }
        }
        let stamp = Int(now.timeIntervalSince1970)
        for suffix in ["", "-2", "-3", "-4"] {
            let name = "\(base)\(stamp)\(suffix).json"
            let copy = folder.appendingPathComponent(name)
            guard !files.fileExists(atPath: copy.path) else { continue }
            return (try? files.copyItem(at: url, to: copy)) == nil ? nil : name
        }
        return nil
    }

    static let setCrossoverAgain = "If your speakers use a crossover, set it again before you play."

    static func unreadableNotice(copy: String?) -> String {
        "Your saved Playback Systems and presets could not be read, so Notch Sixty started with its default ones."
            + (copy.map { " The file was kept as “\($0)” in the Notch Sixty folder." } ?? " The file could not be copied.")
            + " \(setCrossoverAgain)"
    }

    static func leftOutNotice(systems: [String], presets: Int, copy: String?) -> String? {
        guard !systems.isEmpty || presets > 0 else { return nil }
        var parts: [String] = []
        if !systems.isEmpty {
            parts.append((systems.count == 1 ? "The Playback System " : "The Playback Systems ") + quoted(systems))
        }
        if presets > 0 { parts.append(presets == 1 ? "one saved preset" : "\(presets) saved presets") }
        let subject = parts.joined(separator: " and ")
        return subject.prefix(1).uppercased() + subject.dropFirst()
            + " could not be used by this version and \(systems.count + presets == 1 ? "was" : "were") left out."
            + (copy.map { " The file was kept as “\($0)” in the Notch Sixty folder." } ?? "")
            + (systems.isEmpty ? "" : " \(setCrossoverAgain)")
    }

    /// G78: `notSaved` are the restored systems whose backup never saved a crossover; `replaced` the systems of this Mac
    /// that had one, when none that was restored has.
    static func restoredWithoutCrossoverNotice(notSaved: [String], replaced: [String]) -> String? {
        if !notSaved.isEmpty {
            return "This backup was made by an earlier version, which did not save crossovers. \(quoted(notSaved)) came back without one."
                + " \(setCrossoverAgain)"
        }
        guard !replaced.isEmpty else { return nil }
        return "\(quoted(replaced)) had a crossover, and none of the restored Playback Systems has one. \(setCrossoverAgain)"
    }

    private static func quoted(_ names: [String]) -> String { names.map { "“\($0)”" }.joined(separator: ", ") }

    // MARK: Crossovers an older version would unmark

    private static func listURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("crossovers.json")
    }

    static func keptCrossoverIDs(for url: URL) -> Set<UUID> {
        guard let data = try? Data(contentsOf: listURL(for: url)) else { return [] }
        return (try? JSONDecoder().decode(Set<UUID>.self, from: data)) ?? []
    }

    /// The systems whose stored crossover `droppingLeftoverSpeakerRouting` would take for a leftover.
    static func crossoverIDsToKeep(_ systems: [PlaybackSystemProfile]) -> Set<UUID> {
        Set(systems.filter { $0.state.droppingLeftoverSpeakerRouting() != $0.state }.map(\.id))
    }

    /// Best effort: without the list only an upgrade after running an older version is worse off.
    static func storeKeptCrossoverIDs(_ ids: Set<UUID>, for url: URL) {
        guard ids != keptCrossoverIDs(for: url) else { return }
        guard let data = try? JSONEncoder().encode(ids.sorted { $0.uuidString < $1.uuidString }) else { return }
        try? data.write(to: listURL(for: url), options: .atomic)
    }
}
