import Foundation
@testable import NotchSixty

// E23 S9: moved from the app target (no app caller); the virtual-microphone tests use it to make phasors.

enum QuietZoneTonePhasor {
    /// Lock-in demodulation of `samples` at `frequencyHz`: the phasor A e^{jφ} of A cos(2π f t + φ),
    /// with t = 0 at the first sample, using a Hann window so a partial cycle count does not bias it.
    static func measure(samples: [Float], frequencyHz: Double, sampleRate: Double) -> ActiveQuietZoneComplex? {
        let n = samples.count
        guard n >= 16, frequencyHz > 0, sampleRate > 0, frequencyHz < sampleRate / 2 else { return nil }
        var re = 0.0, im = 0.0, wsum = 0.0
        let w = 2 * Double.pi * frequencyHz / sampleRate
        for i in 0..<n {
            let win = 0.5 - 0.5 * cos(2 * Double.pi * (Double(i) + 0.5) / Double(n))
            let x = Double(samples[i]) * win
            re += x * cos(w * Double(i))
            im -= x * sin(w * Double(i))
            wsum += win
        }
        guard wsum > 0 else { return nil }
        let scale = 2 / wsum
        return ActiveQuietZoneComplex(real: re * scale, imaginary: im * scale)
    }
}
