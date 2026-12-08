import Foundation
import MLX

public enum Losses {
    public static func mse(_ preds: MLXArray, _ targets: MLXArray) -> MLXArray {
        mean(square(preds - targets))
    }

    /// Error-to-signal ratio, averaged over the batch. preds/targets: (B, L)
    public static func esr(_ preds: MLXArray, _ targets: MLXArray) -> MLXArray {
        let num = mean(square(preds - targets), axis: 1)
        let den = mean(square(targets), axis: 1)
        return mean(num / den)
    }
}

/// auraloss's `MultiResolutionSTFTLoss()` with default settings, as used by NAM:
/// FFT sizes [1024, 2048, 512], hops [120, 240, 50], windows [600, 1200, 240] (periodic Hann),
/// `torch.stft(center=True, pad_mode="reflect")`, and per resolution
/// spectral convergence + mean |log|X| - log|Y||, averaged across resolutions.
///
/// The STFT is computed as a matmul against a DFT basis so it differentiates on any MLX
/// backend. Only magnitudes are used, so the phase offset of the centered window is irrelevant.
public final class MultiResolutionSTFTLoss {
    struct Resolution {
        let indices: MLXArray   // (frames, win) int32, reflect-padded sample positions
        let window: MLXArray    // (win)
        let cosBasis: MLXArray  // (win, bins)
        let sinBasis: MLXArray  // (win, bins)
    }

    public static let defaultResolutions = [(1024, 120, 600), (2048, 240, 1200), (512, 50, 240)]
    public let length: Int
    let resolutions: [Resolution]
    let eps: Float = 1e-8

    public init(length: Int, resolutions: [(fft: Int, hop: Int, win: Int)] = MultiResolutionSTFTLoss.defaultResolutions) {
        self.length = length
        self.resolutions = resolutions.map { r in
            let (nfft, hop, win) = r
            let frames = 1 + length / hop
            let pad = nfft / 2
            let offset = (nfft - win) / 2
            var idx = [Int32](repeating: 0, count: frames * win)
            for f in 0..<frames {
                for m in 0..<win {
                    var j = f * hop + offset + m - pad
                    if j < 0 { j = -j }
                    if j >= length { j = 2 * (length - 1) - j }
                    idx[f * win + m] = Int32(j)
                }
            }
            let window = (0..<win).map { Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double($0) / Double(win))) }
            let bins = nfft / 2 + 1
            var cosB = [Float](repeating: 0, count: win * bins)
            var sinB = [Float](repeating: 0, count: win * bins)
            for m in 0..<win {
                for k in 0..<bins {
                    let phase = 2.0 * Double.pi * Double((k * m) % nfft) / Double(nfft)
                    cosB[m * bins + k] = Float(cos(phase))
                    sinB[m * bins + k] = Float(-sin(phase))
                }
            }
            return Resolution(indices: MLXArray(idx, [frames, win]), window: MLXArray(window),
                              cosBasis: MLXArray(cosB, [win, bins]), sinBasis: MLXArray(sinB, [win, bins]))
        }
    }

    func magnitude(_ x: MLXArray, _ r: Resolution) -> MLXArray {
        MLXPrecision.ensure()
        let frames = x.take(r.indices, axis: 1) * r.window  // (B, frames, win)
        let re = matmul(frames, r.cosBasis)
        let im = matmul(frames, r.sinBasis)
        return sqrt(maximum(re * re + im * im, MLXArray(eps)))
    }

    /// preds/targets: (B, L) with L == `length`.
    public func callAsFunction(_ preds: MLXArray, _ targets: MLXArray) -> MLXArray {
        var total = MLXArray(Float(0))
        for r in resolutions {
            let xm = magnitude(preds, r)
            let ym = magnitude(targets, r)
            let sc = sqrt(sum(square(ym - xm))) / sqrt(sum(square(ym)))
            let logMag = mean(abs(log(xm) - log(ym)))
            total = total + sc + logMag
        }
        return total / Float(resolutions.count)
    }
}
