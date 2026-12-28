import Foundation

// E36 (G66, G67; owner, 28 Dec 2026): changes of output made outside the Dashboard's picker while processing is off and
// the Mac is being kept silent: leaving a DAC group, the setup flow's commit and Cancel, a Playback System switch or
// restore, and the Clock Doctor. Each is made behind the holding tap, in the order of `LiveOutputSwitch`: hold, change,
// move the Mac's output, release once the silent session runs there. The change is not undone; whatever fails leaves the
// Mac silent with the hold's message. In every other state the change runs as it always did.

struct SilentOutputChangeRefused: LocalizedError {
    var errorDescription: String?
    static let notSilenced = SilentOutputChangeRefused(
        errorDescription: "Notch Sixty could not silence other apps first, so nothing was changed.")
}

@MainActor
enum SilentOutputChange {
    /// Whether a change that will select `uid` has to be made behind the hold. `pick`: the user chose an output, so the
    /// Mac's output moves even when the selection stays the same.
    static func isNeeded(to uid: String?, engine: AudioIOEngine, pick: Bool = false) -> Bool {
        guard let uid, engine.transport.macOutputHold != nil, engine.outputDevices.contains(where: { $0.uid == uid }),
              pick || uid != engine.routeConfiguration.selectedOutputUID else { return false }
        return OutputSwitchEngineTransport.keepsMacSilentWhileOff(engine)
    }

    /// Runs `change`, behind the hold where `isNeeded`. Throws, with nothing changed, when it cannot begin; otherwise
    /// whatever `change` throws.
    @discardableResult
    static func perform<T>(
        to uid: String?, engine: AudioIOEngine, pick: Bool = false, change: () throws -> T
    ) async throws -> T {
        try await perform(to: uid, engine: engine, pick: pick, change: change, then: { $0 })
    }

    /// As above, with `then` finishing the change before the Mac's output is moved: a setup change starts its silent
    /// session again only there.
    @discardableResult
    static func perform<T, U>(
        to uid: String?, engine: AudioIOEngine, pick: Bool = false, change: () throws -> T, then finish: @MainActor (T) async -> U
    ) async throws -> U {
        guard isNeeded(to: uid, engine: engine, pick: pick), let hold = engine.transport.macOutputHold else {
            return await finish(try change())
        }
        let transport = OutputSwitchEngineTransport(engine: engine)
        if let blocker = transport.blocker { throw SilentOutputChangeRefused(errorDescription: blocker) }
        let previous = engine.routeConfiguration.selectedOutputUID
        // A Mac already kept silent by an earlier failure still owes a move, whatever becomes of this change.
        let owedMove = hold.isKeeping
        transport.beginSwitch()
        defer { transport.finishSwitch() }
        guard await hold.raise() else { throw SilentOutputChangeRefused.notSilenced }
        if hold.isShutDown { throw SilentOutputChangeRefused.notSilenced }  // Quit began meanwhile: nothing is changed
        // The change must not refuse itself as one made during a switch. It does not suspend, so nothing else gets in.
        engine.transport.setOutputSwitchInProgress(false)
        let result = Result { try change() }
        engine.transport.setOutputSwitchInProgress(true)
        var finished: U?
        if case .success(let value) = result { finished = await finish(value) }
        let cancelled = if case .failure(let error) = result { error is CancellationError } else { false }
        await settle(
            previous: previous, pick: pick && finished != nil, owedMove: owedMove, cancelled: cancelled,
            transport: transport, hold: hold, engine: engine)
        guard let finished else { _ = try result.get(); preconditionFailure("a change without a value threw") }
        return finished
    }

    /// For a caller that cannot wait: `change` and `finished` run at once, as before, unless the hold is needed; then in
    /// the returned task.
    @discardableResult
    static func run<T>(
        to uid: String?, engine: AudioIOEngine, pick: Bool = false, change: @escaping () throws -> T,
        finished: @escaping (Result<T, Error>) -> Void
    ) -> Task<Void, Never>? {
        guard isNeeded(to: uid, engine: engine, pick: pick) else {
            finished(Result { try change() })
            return nil
        }
        return Task {
            do {
                finished(.success(try await perform(to: uid, engine: engine, pick: pick, change: change)))
            } catch { finished(.failure(error)) }
        }
    }

    /// The change is made: the Mac's output follows it and the hold closes once the silent session runs there.
    private static func settle(
        previous: String?, pick: Bool, owedMove: Bool, cancelled: Bool, transport: OutputSwitchEngineTransport,
        hold: MacOutputHold, engine: AudioIOEngine
    ) async {
        /// Nothing is left to keep muted: silencing was turned off, Quit began, or no output is selected.
        func nothingToKeep() -> Bool {
            hold.isShutDown || transport.silencingWithdrawn || engine.routeConfiguration.selectedOutputUID == nil
        }
        func fail() {
            if nothingToKeep() { hold.releaseNow() } else { hold.keep(whileOff: true) }
        }
        if nothingToKeep() { return hold.releaseNow() }
        if cancelled, owedMove { return fail() }  // a change given up leaves a Mac kept silent as it was
        try? await transport.startProcessing()  // the silent session, where the change left none coming
        guard await transport.waitUntilRunning(), let selected = engine.routeConfiguration.selectedOutputUID else { return fail() }
        if pick || owedMove || selected != previous, !(await hold.move(to: selected)) { return fail() }
        if owedMove, hold.macPlaysElsewhere { return fail() }
        // G70: the Mac's output never moves for a group and only the leader's apps are silenced, so anywhere else
        // (another member, a device outside the group, an output that cannot be read) it stays held.
        if engine.activeOutputGroup != nil, !hold.macIsOn(selected) { return fail() }
        guard await hold.release(onto: selected, whileOff: true) else { return fail() }
    }
}
