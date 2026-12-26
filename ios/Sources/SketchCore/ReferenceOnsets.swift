import Foundation

/// Streaming, constant-memory onset front end. Positive changes in four bands
/// keep a sustained bass note from masking the attack of a quieter snare.
public struct ReferenceOnsets {
    private let gains: SIMD4<Float>
    private let hop: Int
    public let framesPerSecond: Double
    private var low = SIMD4<Float>.zero
    private var energy = SIMD4<Float>.zero
    private var previous = SIMD4<Float>.zero
    private var count = 0
    public private(set) var values: [Float] = []

    public init(sampleRate: Double) {
        hop = max(1, Int((sampleRate / 100).rounded()))
        framesPerSecond = sampleRate / Double(hop)
        func pole(_ hz: Double) -> Float { Float(1 - exp(-2 * .pi * hz / sampleRate)) }
        gains = SIMD4(pole(150), pole(700), pole(3200), 1)
    }

    public mutating func append(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>? = nil) {
        for i in left.indices {
            let sample = right.map { (left[i] + $0[i]) * 0.5 } ?? left[i]
            low += (SIMD4(repeating: sample) - low) * gains
            let band = low - SIMD4(0, low.x, low.y, low.z)
            energy += band * band
            count += 1
            if count == hop {
                var flux: Float = 0
                for b in 0..<4 {
                    let level = log1p(100 * sqrt(energy[b] / Float(hop)))
                    flux += max(0, level - previous[b])
                    previous[b] = level
                }
                values.append(flux)
                energy = .zero
                count = 0
            }
        }
    }
}
