import Foundation

public struct AudioDriftEstimate: Equatable, Sendable {
    /// Positive means more local time elapsed than the source sample clock
    /// predicts; those input samples must fill a slightly longer output span.
    public let ppm: Int
    public let confidence: Double
    public let spanNanos: UInt64
    public let isReliable: Bool

    public static let insufficient = AudioDriftEstimate(
        ppm: 0,
        confidence: 0,
        spanNanos: 0,
        isReliable: false
    )
}

/// Endpoint regression over a bounded window. It deliberately uses only the
/// oldest/newest observations: a noisy per-packet slope would move the
/// resampler on Wi-Fi jitter. The result is clamped to ±0.5% and reset on any
/// clock/source discontinuity.
public struct AudioDriftEstimator {
    public static let maximumPPM = 5_000
    public static let minimumObservations = 8
    public static let minimumSpanNanos: UInt64 = 500_000_000
    public static let maximumSpanNanos: UInt64 = 30_000_000_000

    private struct Observation {
        let sourceSample: UInt64
        let localNanos: UInt64
    }

    private let windowSize: Int
    private var observations: [Observation] = []
    private var head = 0
    private var itemCount = 0
    private var clock = AudioClockGuard()

    public init(windowSize: Int = 512) {
        self.windowSize = min(max(windowSize, 32), 1_024)
        self.observations.reserveCapacity(self.windowSize)
    }

    public var count: Int { itemCount }

    private var firstObservation: Observation? {
        guard itemCount > 0 else { return nil }
        return observations[head]
    }

    private var lastObservation: Observation? {
        guard itemCount > 0 else { return nil }
        return observations[(head + itemCount - 1) % observations.count]
    }

    public mutating func observe(
        sourceSample: UInt64,
        localNanos: UInt64
    ) -> AudioDriftEstimate {
        guard sourceSample <= AudioPacket.maximumTimestampSamples,
              clock.observe(localNanos)
        else {
            reset()
            return .insufficient
        }
        if lastObservation?.sourceSample == sourceSample { return currentEstimate() }
        if let last = lastObservation,
           sourceSample < last.sourceSample,
           last.sourceSample - sourceSample <= UInt64(AudioSessionParameters.sampleRate) * 5 {
            // Small source timestamp regression is a malformed stream, not a
            // new clock epoch. Do not fold it into the estimate.
            return currentEstimate()
        }
        if let last = lastObservation, sourceSample < last.sourceSample { reset() }
        if let last = lastObservation,
           sourceSample > last.sourceSample,
           sourceSample - last.sourceSample > UInt64(AudioSessionParameters.sampleRate) * 2 {
            // A long source gap (pause, reconnect or sender clock jump) is not
            // drift evidence. Start a fresh window.
            reset()
        }
        let next = Observation(sourceSample: sourceSample, localNanos: localNanos)
        if observations.count < windowSize {
            observations.append(next)
            itemCount += 1
        } else {
            observations[head] = next
            head = (head + 1) % windowSize
            itemCount = windowSize
        }
        return currentEstimate()
    }

    public mutating func reset() {
        observations.removeAll(keepingCapacity: true)
        head = 0
        itemCount = 0
        clock.reset()
    }

    public func currentEstimate() -> AudioDriftEstimate {
        guard itemCount >= Self.minimumObservations,
              let first = firstObservation,
              let last = lastObservation,
              last.sourceSample > first.sourceSample,
              last.localNanos > first.localNanos
        else {
            return .insufficient
        }
        let sourceSamples = last.sourceSample - first.sourceSample
        let expectedNanos = AudioTime.samplesToNanos(sourceSamples)
        let localSpan = last.localNanos - first.localNanos
        guard expectedNanos > 0,
              localSpan <= Self.maximumSpanNanos,
              localSpan <= AudioTime.saturatingAdd(expectedNanos, expectedNanos / 20)
        else {
            return .insufficient
        }
        let ppmDouble = (Double(localSpan) - Double(expectedNanos)) / Double(expectedNanos) * 1_000_000
        guard ppmDouble.isFinite else { return .insufficient }
        let ppm = Int(ppmDouble.rounded())
        let clamped = min(max(ppm, -Self.maximumPPM), Self.maximumPPM)
        let confidence = min(1, Double(localSpan) / Double(Self.minimumSpanNanos * 4))
        return AudioDriftEstimate(
            ppm: clamped,
            confidence: confidence,
            spanNanos: localSpan,
            isReliable: localSpan >= Self.minimumSpanNanos
        )
    }
}

/// Streaming linear resampler with a hard ±0.5% ratio bound and slew limiting.
/// Output can lag input by up to eight frames, never more.
public struct AudioBoundedResampler {
    public static let maximumCorrectionPPM = 5_000
    public static let maximumSlewPerCall = 50
    public static let maximumPendingFrames = 8_192

    public let channelCount: Int
    public let sampleRate: Int

    private var pending: [Float] = []
    private var positionFrames: Double = 0
    private var step: Double = 1
    private var targetStep: Double = 1
    private var droppedForOverflow: Int = 0

    public init(sampleRate: Int = AudioSessionParameters.sampleRate, channelCount: Int) throws {
        guard sampleRate == AudioSessionParameters.sampleRate,
              (1 ... 2).contains(channelCount)
        else {
            throw AudioDomainError.invalidParameters("重采样器只支持 48 kHz 单/双声道")
        }
        self.sampleRate = sampleRate
        self.channelCount = channelCount
    }

    public var correctionPPM: Int {
        Int(((1 - step) * 1_000_000).rounded())
    }

    public var pendingFrameCount: Int { pending.count / channelCount }

    public var overflowDroppedFrames: Int { droppedForOverflow }

    public mutating func setCorrection(ppm: Int) {
        let clamped = min(max(ppm, -Self.maximumCorrectionPPM), Self.maximumCorrectionPPM)
        // Positive elapsed-time drift needs more output samples, hence a
        // smaller input step. First-order ppm keeps the ratio within ±0.5%.
        targetStep = 1 - Double(clamped) / 1_000_000
    }

    public mutating func process(_ input: AudioPCMFrame) -> AudioPCMFrame? {
        guard input.sampleRate == sampleRate, input.channelCount == channelCount else {
            return nil
        }
        slew()
        appendSanitized(input)
        guard pending.count / channelCount >= 2 else { return nil }

        let maxFrames = min(input.frameCount + 8, AudioPCMFrame.maximumSamples / channelCount)
        var output: [Float] = []
        output.reserveCapacity(maxFrames * channelCount)
        var produced = 0

        if step == 1.0 && positionFrames == 0.0 {
            let available = pending.count / channelCount
            let directFrames = min(maxFrames, max(0, available - 1))
            if directFrames > 0 {
                output.append(contentsOf: pending[0..<(directFrames * channelCount)])
                positionFrames = Double(directFrames)
                produced = directFrames
            }
        } else {
            while produced < maxFrames {
                let base = Int(positionFrames.rounded(.down))
                let fraction = positionFrames - Double(base)
                let available = pending.count / channelCount
                guard base >= 0, base + 1 < available else { break }
                let lower = base * channelCount
                let upper = (base + 1) * channelCount
                for channel in 0 ..< channelCount {
                    let a = pending[lower + channel]
                    let b = pending[upper + channel]
                    output.append(a + (b - a) * Float(fraction))
                }
                positionFrames += step
                produced += 1
            }
        }

        trimConsumed()
        guard produced > 0 else { return nil }
        return try? AudioPCMFrame(
            sampleRate: sampleRate,
            channelCount: channelCount,
            samples: output
        )
    }

    /// Emits the final lookahead frames. Used only when closing a session, so
    /// it is bounded and cannot become a regular latency source.
    public mutating func flush() -> AudioPCMFrame? {
        let available = pending.count / channelCount
        guard available >= 1 else { return nil }
        let frames = min(available, 2)
        var output: [Float] = []
        output.reserveCapacity(frames * channelCount)
        let lastFrame = available - 1
        for index in 0 ..< frames {
            let frame = min(index, lastFrame)
            for channel in 0 ..< channelCount {
                output.append(pending[frame * channelCount + channel])
            }
        }
        pending.removeAll(keepingCapacity: true)
        positionFrames = 0
        return try? AudioPCMFrame(
            sampleRate: sampleRate,
            channelCount: channelCount,
            samples: output
        )
    }

    public mutating func reset() {
        pending.removeAll(keepingCapacity: true)
        positionFrames = 0
        step = 1
        targetStep = 1
    }

    private mutating func slew() {
        let delta = targetStep - step
        let limit = Double(Self.maximumSlewPerCall) / 1_000_000
        if abs(delta) <= limit {
            step = targetStep
        } else {
            step += delta > 0 ? limit : -limit
        }
        step = min(max(step, 1 - Double(Self.maximumCorrectionPPM) / 1_000_000),
                   1 + Double(Self.maximumCorrectionPPM) / 1_000_000)
    }

    private mutating func appendSanitized(_ input: AudioPCMFrame) {
        var samples = input.samples
        for index in samples.indices where !samples[index].isFinite {
            samples[index] = 0
        }
        pending.append(contentsOf: samples)
        let maximumSamples = Self.maximumPendingFrames * channelCount
        if pending.count > maximumSamples {
            let overflow = pending.count - maximumSamples
            droppedForOverflow += overflow / channelCount
            pending.removeFirst(overflow)
            positionFrames = max(0, positionFrames - Double(overflow / channelCount))
        }
    }

    private mutating func trimConsumed() {
        let whole = Int(positionFrames.rounded(.down))
        guard whole > 0 else { return }
        let available = pending.count / channelCount
        // Keep one frame of lookahead for the next interpolation step.
        let removable = min(whole, max(available - 1, 0))
        guard removable > 0 else { return }
        pending.removeFirst(removable * channelCount)
        positionFrames -= Double(removable)
    }
}

public struct AudioDriftCompensator {
    public private(set) var estimator: AudioDriftEstimator
    public private(set) var resampler: AudioBoundedResampler
    public private(set) var lastEstimate: AudioDriftEstimate = .insufficient

    public init(channelCount: Int) throws {
        estimator = AudioDriftEstimator()
        resampler = try AudioBoundedResampler(channelCount: channelCount)
    }

    public mutating func observe(
        sourceSample: UInt64,
        localNanos: UInt64
    ) -> AudioDriftEstimate {
        let estimate = estimator.observe(sourceSample: sourceSample, localNanos: localNanos)
        lastEstimate = estimate
        if estimate.isReliable {
            resampler.setCorrection(ppm: estimate.ppm)
        }
        return estimate
    }

    public mutating func process(_ decoded: AudioPCMFrame) -> AudioPCMFrame? {
        resampler.process(decoded)
    }

    public mutating func reset() {
        estimator.reset()
        resampler.reset()
        lastEstimate = .insufficient
    }
}
