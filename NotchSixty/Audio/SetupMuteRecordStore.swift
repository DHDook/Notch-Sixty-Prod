import Foundation

// E39 S6f part 2 (G98): what the engine changed on a device for the gap between two sessions, kept on disk, so a crash or
// a force-quit in that gap does not leave the DAC muted or at zero for good. The next launch puts back what is written
// here (`AudioIOEngine+MuteRecovery.swift`). Until the app is opened again the device stays muted.
//
//   - A record is written and synced before the device is touched, and removed once the device reads back restored.
//   - Just before the device is put back the record says so (`restoring`). A crash there leaves a record that cannot tell
//     the engine's mute from one the user made later, so the next launch does not act on it.
//   - A file that cannot be read, or an entry that makes no sense, is dropped: nothing is changed on its word.
//   - A disk that refuses the write does not stop the mute: a tweeter at full range is the worse outcome.
//
// Main actor only: file work of a few milliseconds, between the fade and the stop of a session. Never on an audio
// callback. It reads no flag, because the mute itself has none.
@MainActor
final class SetupMuteRecordStore {
    enum Phase: String, Codable { case muted, restoring }

    struct Entry: Codable, Equatable {
        var restore: ExclusiveOutputAccess.ProtectionRestore
        var phase = Phase.muted
    }

    private struct File: Encodable {
        var version = SetupMuteRecordStore.version
        var devices: [String: Entry]
    }

    /// One bad entry does not lose the others.
    private struct Lossy: Decodable {
        let entry: Entry?
        init(from decoder: any Decoder) throws { entry = try? Entry(from: decoder) }
    }

    private struct StoredFile: Decodable {
        var version: Int
        var devices: [String: Lossy]
    }

    nonisolated static let version = 1

    private let url: URL?
    private(set) var entries: [String: Entry]
    private var lastRun: [String: Entry]?

    /// `url` nil keeps the records in memory only (an XCTest host, which shares the installed app's container).
    init(url: URL?) {
        self.url = url
        entries = url.map(Self.read) ?? [:]
        lastRun = entries
    }

    static func forCurrentProcess() -> SetupMuteRecordStore {
        SetupMuteRecordStore(url: ProductProcessEnvironment.isHostingTests ? nil : defaultURL())
    }

    static func defaultURL() -> URL {
        ProductRecoveryStore.defaultStorageURL().deletingLastPathComponent().appendingPathComponent("setup-mute.json")
    }

    /// What the last run left, once.
    func takeLastRun() -> [String: Entry] {
        defer { lastRun = nil }
        return lastRun ?? [:]
    }

    func set(_ entry: Entry?, for uid: String) {
        guard entries[uid] != entry else { return }
        entries[uid] = entry
        write()
    }

    private static func read(_ url: URL) -> [String: Entry] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        guard let file = try? JSONDecoder().decode(StoredFile.self, from: data), file.version == version else {
            try? FileManager.default.removeItem(at: url)
            return [:]
        }
        return file.devices.compactMapValues(\.entry).filter { uid, entry in
            let restore = entry.restore
            return !uid.isEmpty && restore.uid == uid && restore.forSetupChange && (restore.unmute || restore.volume != nil)
                && [restore.volume, restore.userLevel, restore.levelWhenMuted].allSatisfy { $0.map { (0...1).contains($0) } ?? true }
        }
    }

    /// A new file, synced, then moved over the old one: a crash leaves one or the other, never half of one.
    @discardableResult
    private func write() -> Bool {
        guard let url else { return true }
        let files = FileManager.default
        let folder = url.deletingLastPathComponent()
        do {
            if entries.isEmpty {
                if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
            } else {
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(File(devices: entries))
                let new = url.appendingPathExtension("new")
                try data.write(to: new)
                let handle = try FileHandle(forWritingTo: new)
                defer { try? handle.close() }
                try handle.synchronize()
                guard rename(new.path, url.path) == 0 else { return false }
            }
            let descriptor = open(folder.path, O_RDONLY)
            if descriptor >= 0 {
                fsync(descriptor)
                close(descriptor)
            }
            return true
        } catch {
            return false
        }
    }
}
