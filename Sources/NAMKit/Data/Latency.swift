import Foundation

/// Layout of the v3 NAM capture signal (`_V3_DATA_INFO` in nam/train/core.py).
///
/// (0:00-0:09) Validation 1, (0:09-0:10) silence, (0:10-0:12) blips at 10.5 s and 11.5 s,
/// (0:12-0:15) chirps, (0:15-0:17) noise, (0:17-3:00.5) training data, (3:00.5-3:01) silence,
/// (3:01-3:10) Validation 2.
public enum V3DataInfo {
    public static let rate = 48_000
    public static let tBlips = 96_000
    public static let firstBlipsStart = 480_000
    public static let tValidate = 432_000
    public static let trainStart = 480_000
    public static let validationStart = -432_000
    public static let noiseInterval = (492_000, 498_000)
    public static let blipLocations = [504_000, 552_000]
}

public struct LatencyCalibrationWarnings: Codable, Equatable, Sendable {
    public var matches_lookahead: Bool
    public var disagreement_too_high: Bool
    public var not_detected: Bool
}

public struct LatencyCalibration: Codable, Equatable, Sendable {
    public var algorithm_version: Int = 1
    public var delays: [Int]
    public var safety_factor: Int
    /// In samples. Positive values mean that the output lags the input.
    public var recommended: Int?
    public var warnings: LatencyCalibrationWarnings
}

public enum LatencyCalibrator {
    static let absThreshold = 0.0003
    static let relThreshold = 0.001
    static let safetyFactor = 1
    static let lookahead = 1_000
    static let lookback = 10_000

    /// Port of `_calibrate_latency_v_all` for the v3 signal.
    /// - Parameter y: The complete output recording.
    public static func calibrateV3(output y: [Double]) -> LatencyCalibration {
        let s = V3DataInfo.firstBlipsStart
        let window = Array(y[s..<min(y.count, s + V3DataInfo.tBlips)])
        let n0 = V3DataInfo.noiseInterval.0 - s, n1 = V3DataInfo.noiseInterval.1 - s
        var background = 0.0
        for i in n0..<n1 where i < window.count { background = max(background, abs(window[i])) }
        let trigger = max(background + absThreshold, (1.0 + relThreshold) * background)

        let scanLength = lookahead + lookback
        var average = [Double](repeating: 0, count: scanLength)
        var lastStartLooking = 0
        var lastRel = 0
        for iAbs in V3DataInfo.blipLocations {
            let iRel = iAbs - s
            let startLooking = iRel - lookahead
            for j in 0..<scanLength {
                let k = startLooking + j
                average[j] += (k >= 0 && k < window.count) ? window[k] : 0
            }
            lastStartLooking = startLooking
            lastRel = iRel
        }
        let count = Double(V3DataInfo.blipLocations.count)
        for j in 0..<scanLength { average[j] /= count }

        var delays: [Int] = []
        var recommended: Int?
        if let first = average.firstIndex(where: { abs($0) > trigger }) {
            let delay = first + lastStartLooking - lastRel
            delays = [delay]
            recommended = delay - safetyFactor
        }
        let warnings: LatencyCalibrationWarnings
        if delays.isEmpty {
            warnings = .init(matches_lookahead: false, disagreement_too_high: false, not_detected: true)
        } else {
            warnings = .init(
                matches_lookahead: delays.contains(-lookahead),
                disagreement_too_high: (delays.max()! - delays.min()!) >= 20,
                not_detected: false)
        }
        return LatencyCalibration(delays: delays, safety_factor: safetyFactor,
                                  recommended: recommended, warnings: warnings)
    }
}
