import CoreAudio
import Foundation

// The Core Audio and transport error types. The transport session, its value types and the hardware event
// monitor moved to `CoreAudioTransportSession.swift`, `AudioTransportValues.swift` and `AudioHardwareEvents.swift`
// (E23 S9 part 2).

enum CoreAudioOperation: String, Equatable, Sendable {
    case enumerateDevices
    case readOutputStreams
    case readOutputChannelCount
    case readDeviceUID
    case readDeviceName
    case readNominalSampleRate
    case readAvailableSampleRates
}

struct CoreAudioError: Error, Equatable, Sendable, LocalizedError {
    let operation: CoreAudioOperation
    let status: OSStatus
    let objectID: AudioObjectID

    var errorDescription: String? {
        "Core Audio \(operation.rawValue) failed for object \(objectID) with status \(status)."
    }
}

enum CoreAudioTransportError: Error, LocalizedError, Equatable {
    case processObjectUnavailable
    case operationFailed(operation: String, status: OSStatus)
    case unsupportedFormat(role: String, format: AudioStreamFormatDescription)
    case sampleRateMismatch(tap: Double, output: Double)
    case adaptiveSampleRateConfigurationFailed(tap: Double, output: Double)
    case realtimeBridgeAllocationFailed
    case dspGraphPublicationFailed
    case convolutionProgramPreparationFailed
    case roomCorrectionProgramPreparationFailed
    case speakerIRProgramPreparationFailed
    case ioProcUnavailable(role: String)
    case outputBufferExceedsBridgeCapacity(bufferFrames: UInt32, capacityFrames: UInt32)
    case captureBufferSizeMismatch(capture: UInt32, output: UInt32)
    case sameDeviceOutputMapCompilationFailed
    case aggregateDeviceNotReady
    case speakerBusSplitterConfigurationFailed
    case speakerDriverProcessingConfigurationFailed
    case headphoneDSPConfigurationFailed
    case audioUnitRackConfigurationFailed
    case programFoldFailed(ProgramFoldDownError)
    /// E7 S1 (Q6): v1 is tested, and protection and plug-ins are limited, to 384 kHz; a faster device is refused by name.
    case sampleRateAboveSupportedMaximum(rate: Double, maximum: Double)

    var errorDescription: String? {
        switch self {
        case .processObjectUnavailable:
            return "Unable to resolve Notch Sixty's Core Audio process object for tap self-exclusion."
        case .operationFailed(let operation, let status):
            return "Core Audio \(operation) failed with status \(status)."
        case .programFoldFailed(let error):
            return error.errorDescription
        case .sampleRateAboveSupportedMaximum(let rate, let maximum):
            return "This output is running at \(Int(rate)) Hz. Notch Sixty supports rates up to \(Int(maximum)) Hz; set the device to \(Int(maximum)) Hz or lower in Audio MIDI Setup."
        case .unsupportedFormat(let role, let format):
            return "Unsupported \(role) format: \(format.sampleRate) Hz, \(format.channelCount) channels, \(format.bitsPerChannel)-bit."
        case .sampleRateMismatch(let tap, let output):
            return "Native sample-rate mismatch: tap \(tap) Hz, output \(output) Hz is not supported by this aggregate-clock transport."
        case .adaptiveSampleRateConfigurationFailed(let tap, let output):
            return "Unable to prepare adaptive sample-rate conversion from \(tap) Hz to \(output) Hz."
        case .realtimeBridgeAllocationFailed:
            return "Unable to allocate the preallocated realtime audio bridge."
        case .dspGraphPublicationFailed:
            return "Unable to publish the render-ready DSP graph."
        case .convolutionProgramPreparationFailed:
            return "Unable to prepare an inactive convolution program slot."
        case .roomCorrectionProgramPreparationFailed:
            return "Unable to prepare an inactive room-correction FIR program slot."
        case .speakerIRProgramPreparationFailed:
            return "Unable to prepare an inactive Speaker IR FIR program slot."
        case .ioProcUnavailable(let role):
            return "Core Audio created the \(role) IOProc without returning a usable callback identifier."
        case .outputBufferExceedsBridgeCapacity(let bufferFrames, let capacityFrames):
            return "Startup gate requires \(bufferFrames) buffered frames but realtime bridge capacity is \(capacityFrames) frames."
        case .captureBufferSizeMismatch(let capture, let output):
            return "Tap aggregate callback quantum is \(capture) frames; expected \(output) frames to match the physical output."
        case .sameDeviceOutputMapCompilationFailed:
            return "Unable to compile the validated physical output map."
        case .aggregateDeviceNotReady:
            return "Core Audio created the private multi-output aggregate device but it did not become ready for IO."
        case .speakerBusSplitterConfigurationFailed:
            return "Unable to configure the immutable physical speaker crossover before audio callbacks start."
        case .speakerDriverProcessingConfigurationFailed:
            return "Unable to configure immutable per-driver speaker processing before audio callbacks start."
        case .headphoneDSPConfigurationFailed:
            return "Unable to configure the immutable headphone correction stage before audio callbacks start."
        case .audioUnitRackConfigurationFailed:
            return "Unable to configure the immutable live Audio Unit rack before audio callbacks start."
        }
    }
}
