import Foundation

/// MLX runs float32 matmuls in TF32 on GPUs with neural accelerators (Apple M5 and later)
/// unless MLX_ENABLE_TF32=0. TF32 keeps ~10 mantissa bits, which puts the WaveNet's output
/// ~1e-3 (relative) away from PyTorch's float32 and shifts loudness by ~0.01 dB. NAMKit wants
/// full float32 like the Python trainer, so it turns TF32 off before MLX first reads the
/// setting (MLX caches it). Setting the variable yourself still takes precedence.
enum MLXPrecision {
    static let fullFloat32: Void = {
        setenv("MLX_ENABLE_TF32", "0", 0)
    }()

    @inline(__always) static func ensure() { _ = fullFloat32 }
}
