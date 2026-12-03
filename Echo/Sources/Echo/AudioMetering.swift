import Foundation

///Shared RMS/peak amplitude calculation for live audio metering and diagnostics.
///
///this loop - sum of squares plus running peak,
///then sqrt(sumSquares / count) - was written out five times across AudioCapture,
///AudioRingBuffer, and the former SystemAudioCapture, each a verbatim copy with only the
///variable names changed. One recipe, one place. Generic over Collection so it
///works for both `[Float]` (tap callbacks) and `ArraySlice<Float>`
///(AudioRingBuffer's windowed energy checks) without a second copy.
public enum AudioMetering {
 ///Computes RMS and peak (max absolute value) over a buffer of Float32 samples.
 ///Returns (0.0, 0.0) for an empty buffer.
    public static func calculate<C: Collection>(_ samples: C) -> (rms: Float, peak: Float) where C.Element == Float {
        guard !samples.isEmpty else { return (0.0, 0.0) }
        var sumSquares: Float = 0.0
        var peak: Float = 0.0
        for s in samples {
            let absS = abs(s)
            if absS > peak { peak = absS }
            sumSquares += s * s
        }
        let rms = sqrt(sumSquares / Float(samples.count))
        return (rms, peak)
    }
}
