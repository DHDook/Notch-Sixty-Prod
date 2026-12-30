import SwiftUI

/// E38 S56: the processing status line both menu bar panels show. One mapping from the lifecycle state (Safe Launch wins)
/// to the words, the icon and the colour. Failed has its own icon, so colour is never the only cue.
struct ProcessingStatusPresentation: Equatable {
    enum Tone: Equatable {
        /// Processing runs.
        case on
        /// Stopped or failed.
        case off
        /// Anything on the way, waiting, or held back.
        case changing

        var color: Color {
            switch self {
            case .on: return StatusLevel.good.color
            case .off: return StatusLevel.problem.color
            case .changing: return StatusLevel.attention.color
            }
        }
    }

    let label: String
    let symbol: String
    let tone: Tone

    init(_ state: AudioLifecycleState, safeLaunch: Bool) {
        if safeLaunch {
            (label, symbol, tone) = ("Safe Launch", "lifepreserver.fill", .changing)
            return
        }
        let changing = "arrow.triangle.2.circlepath.circle"
        switch state {
        case .idle: (label, symbol, tone) = ("Stopped", "stop.circle", .off)
        case .running: (label, symbol, tone) = ("Processing", "waveform.circle.fill", .on)
        case .failed: (label, symbol, tone) = ("Failed", "exclamationmark.triangle.fill", .off)
        case .requestingPermission: (label, symbol, tone) = ("Requesting Permission", changing, .changing)
        case .creatingTap, .creatingAggregate, .openingOutput, .starting: (label, symbol, tone) = ("Starting", changing, .changing)
        case .reconfiguring: (label, symbol, tone) = ("Reconfiguring", changing, .changing)
        case .switchingInput: (label, symbol, tone) = ("Switching Input", changing, .changing)
        case .waitingForInputDevice: (label, symbol, tone) = ("Waiting for Input", changing, .changing)
        case .outputHeldByAnotherApp: (label, symbol, tone) = ("Output in Use by Another App", changing, .changing)
        case .recoveringOutput: (label, symbol, tone) = ("Recovering Output", changing, .changing)
        case .stopping: (label, symbol, tone) = ("Stopping", changing, .changing)
        }
    }
}
