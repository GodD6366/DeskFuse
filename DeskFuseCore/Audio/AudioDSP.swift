import Foundation

public enum AudioDSP {
    public static func sanitize(_ samples: [Float], limit: Float = 1) -> [Float] {
        let bound = max(limit, 0.0001)
        return samples.map { value in
            guard value.isFinite else { return 0 }
            return min(max(value, -bound), bound)
        }
    }

    public static func linearGain(fromDBFS value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(pow(10, min(max(value, -120), 0) / 20), 0.000001), 1)
    }

    public static func rmsDBFS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return -120 }
        var sum: Double = 0
        for value in samples {
            let finite = value.isFinite ? Double(value) : 0
            sum += finite * finite
        }
        let rms = (sum / Double(samples.count)).squareRoot()
        guard rms > 0 else { return -120 }
        return Float(20 * log10(rms))
    }
}

/// Frame-level silence detector with hangover. The hangover prevents DTX from
/// chopping the tail of a word.
public struct AudioSilenceDetector {
    public let thresholdDBFS: Float
    public let hangoverFrames: Int
    private var quietFrames = 0

    public init(thresholdDBFS: Float = -60, hangoverFrames: Int = 3) {
        self.thresholdDBFS = min(max(thresholdDBFS, -90), 0)
        self.hangoverFrames = min(max(hangoverFrames, 0), 100)
    }

    public mutating func isSilent(_ frame: AudioPCMFrame) -> Bool {
        let level = AudioDSP.rmsDBFS(frame.samples)
        if level < thresholdDBFS {
            quietFrames = min(quietFrames + 1, 1_000_000)
        } else {
            quietFrames = 0
        }
        return quietFrames > hangoverFrames
    }

    public mutating func reset() {
        quietFrames = 0
    }
}

/// Peak-driven gate with hysteresis, attack and release. Gain moves by a
/// bounded increment per sample; it never jumps, so opening/closing the gate
/// cannot create a click larger than the configured ramp.
public struct AudioNoiseGate {
    public let thresholdDBFS: Float
    public let hysteresisDB: Float
    public let attackMilliseconds: Int
    public let releaseMilliseconds: Int
    public let isEnabled: Bool

    private var gain: Float
    private var isOpen: Bool
    private(set) var lastPeakDBFS: Float = -120

    public init(
        enabled: Bool = true,
        thresholdDBFS: Float = -55,
        hysteresisDB: Float = 6,
        attackMilliseconds: Int = 5,
        releaseMilliseconds: Int = 60
    ) {
        self.isEnabled = enabled
        self.thresholdDBFS = min(max(thresholdDBFS, -90), 0)
        self.hysteresisDB = min(max(hysteresisDB, 0), 40)
        self.attackMilliseconds = min(max(attackMilliseconds, 1), 200)
        self.releaseMilliseconds = min(max(releaseMilliseconds, 1), 1_000)
        gain = enabled ? 0 : 1
        isOpen = false
    }

    public var currentGain: Float { gain }

    public mutating func process(_ frame: AudioPCMFrame) -> AudioPCMFrame {
        let samples = AudioDSP.sanitize(frame.samples, limit: 1.5)
        guard isEnabled else {
            gain = 1
            isOpen = true
            return (try? AudioPCMFrame(
                sampleRate: frame.sampleRate,
                channelCount: frame.channelCount,
                samples: samples
            )) ?? frame
        }

        var peak: Float = 0
        for value in samples {
            peak = max(peak, abs(value))
        }
        let peakDBFS = peak > 0 ? 20 * log10(peak) : -120
        lastPeakDBFS = peakDBFS
        if isOpen {
            if peakDBFS < thresholdDBFS - hysteresisDB {
                isOpen = false
            }
        } else if peakDBFS > thresholdDBFS {
            isOpen = true
        }

        let target: Float = isOpen ? 1 : 0
        let rampFrames: Float = isOpen
            ? Float(attackMilliseconds) * Float(frame.sampleRate) / 1000
            : Float(releaseMilliseconds) * Float(frame.sampleRate) / 1000
        let increment = max(1 / max(rampFrames, 1), 0.000001)
        var output = samples
        for index in output.indices {
            if gain < target {
                gain = min(gain + increment, target)
            } else if gain > target {
                gain = max(gain - increment, target)
            }
            output[index] *= gain
        }
        return (try? AudioPCMFrame(
            sampleRate: frame.sampleRate,
            channelCount: frame.channelCount,
            samples: output
        )) ?? frame
    }

    public mutating func reset() {
        gain = isEnabled ? 0 : 1
        isOpen = false
        lastPeakDBFS = -120
    }
}

/// Linear fade used at session start/stop and when the render path resumes.
public struct AudioFader {
    public let maximumFadeMilliseconds: Int
    private var gain: Float
    private var target: Float
    private var stepPerSample: Float

    public init(maximumFadeMilliseconds: Int = 20, startsMuted: Bool = true) {
        self.maximumFadeMilliseconds = min(max(maximumFadeMilliseconds, 1), 100)
        gain = startsMuted ? 0 : 1
        target = startsMuted ? 0 : 1
        stepPerSample = 0
    }

    public var currentGain: Float { gain }

    public mutating func fadeIn(sampleRate: Int) {
        let samples = max(sampleRate * maximumFadeMilliseconds / 1000, 1)
        target = 1
        stepPerSample = max((1 - gain) / Float(samples), 0.000001)
    }

    public mutating func fadeOut(sampleRate: Int) {
        let samples = max(sampleRate * maximumFadeMilliseconds / 1000, 1)
        target = 0
        stepPerSample = max(gain / Float(samples), 0.000001)
    }

    public mutating func process(_ frame: AudioPCMFrame) -> AudioPCMFrame {
        var output = frame.samples
        for index in output.indices {
            if gain < target {
                gain = min(gain + stepPerSample, target)
            } else if gain > target {
                gain = max(gain - stepPerSample, target)
            }
            output[index] *= gain
        }
        return (try? AudioPCMFrame(
            sampleRate: frame.sampleRate,
            channelCount: frame.channelCount,
            samples: output
        )) ?? frame
    }

    public mutating func reset(startsMuted: Bool) {
        gain = startsMuted ? 0 : 1
        target = gain
        stepPerSample = 0
    }
}

/// Fallback PLC: fade the last decoded frame toward zero. It is intentionally
/// not presented as Opus PLC; a real injected codec can provide native
/// concealment, and this fallback keeps the output bounded and click-free when
/// it cannot.
public struct AudioPacketLossConcealer {
    public let maximumFrames: Int
    private let decay: Float
    private var lastFrame: AudioPCMFrame?
    private var consecutive = 0

    public init(maximumFrames: Int = 6, decay: Float = 0.85) {
        self.maximumFrames = min(max(maximumFrames, 0), 12)
        self.decay = min(max(decay, 0.5), 0.99)
    }

    public var concealedFrames: Int { consecutive }

    public mutating func accept(_ frame: AudioPCMFrame) {
        lastFrame = frame
        consecutive = 0
    }

    public mutating func conceal(
        frameCount: Int,
        channelCount: Int,
        sampleRate: Int = AudioSessionParameters.sampleRate
    ) throws -> AudioPCMFrame {
        guard frameCount > 0,
              (1 ... 2).contains(channelCount),
              frameCount <= AudioPCMFrame.maximumSamples / channelCount
        else {
            throw AudioDomainError.invalidParameters("PLC 帧长度无效")
        }
        guard consecutive < maximumFrames, let lastFrame, lastFrame.channelCount == channelCount else {
            consecutive = min(consecutive + 1, maximumFrames + 1)
            return try AudioPCMFrame.silence(
                frames: frameCount,
                channelCount: channelCount,
                sampleRate: sampleRate
            )
        }
        consecutive = min(consecutive + 1, maximumFrames + 1)
        let fade = pow(decay, Float(consecutive))
        let output: [Float]
        if lastFrame.frameCount == frameCount {
            output = lastFrame.samples.map { $0 * fade }
        } else {
            output = [Float](repeating: 0, count: frameCount * channelCount)
        }
        return try AudioPCMFrame(
            sampleRate: sampleRate,
            channelCount: channelCount,
            samples: output
        )
    }

    public mutating func reset() {
        lastFrame = nil
        consecutive = 0
    }
}

/// Capture-side chain: sanitize → DTX decision → gate → fade.
public struct AudioCaptureProcessor {
    public private(set) var silenceDetector: AudioSilenceDetector
    public private(set) var gate: AudioNoiseGate
    public private(set) var fader: AudioFader
    private var started = false

    public init(silence: AudioSilenceDetector, gate: AudioNoiseGate, fader: AudioFader) {
        silenceDetector = silence
        self.gate = gate
        self.fader = fader
    }

    /// Returns nil when the frame is suppressed by DTX. The caller transmits an
    /// explicit silence marker instead of a fake Opus payload.
    public mutating func process(_ frame: AudioPCMFrame) -> AudioPCMFrame? {
        if !started {
            started = true
            fader.fadeIn(sampleRate: frame.sampleRate)
        }
        if silenceDetector.isSilent(frame) {
            return nil
        }
        let gated = gate.process(frame)
        let faded = fader.process(gated)
        guard let normalized = try? AudioPCMFrame(
            sampleRate: faded.sampleRate,
            channelCount: faded.channelCount,
            samples: AudioDSP.sanitize(faded.samples)
        ) else {
            return nil
        }
        return normalized
    }

    public mutating func reset() {
        silenceDetector.reset()
        gate.reset()
        fader.reset(startsMuted: true)
        started = false
    }
}

/// Render-side chain: sanitize → fade → gate → remember a PLC source.
public struct AudioRenderProcessor {
    public private(set) var gate: AudioNoiseGate
    public private(set) var fader: AudioFader
    public private(set) var concealer: AudioPacketLossConcealer
    private var started = false

    public init(gate: AudioNoiseGate, fader: AudioFader, concealer: AudioPacketLossConcealer) {
        self.gate = gate
        self.fader = fader
        self.concealer = concealer
    }

    public mutating func process(_ frame: AudioPCMFrame) -> AudioPCMFrame {
        if !started {
            started = true
            fader.fadeIn(sampleRate: frame.sampleRate)
        }
        let sanitized = (try? AudioPCMFrame(
            sampleRate: frame.sampleRate,
            channelCount: frame.channelCount,
            samples: AudioDSP.sanitize(frame.samples)
        )) ?? frame
        let gated = gate.process(sanitized)
        let faded = fader.process(gated)
        concealer.accept(gated)
        return faded
    }

    public mutating func conceal(
        frameCount: Int,
        channelCount: Int,
        sampleRate: Int = AudioSessionParameters.sampleRate
    ) throws -> AudioPCMFrame {
        try concealer.conceal(
            frameCount: frameCount,
            channelCount: channelCount,
            sampleRate: sampleRate
        )
    }

    /// Starts the closing fade. Returns true while more output should be pulled
    /// to finish the ramp, and false once silence may be emitted safely.
    public mutating func beginClose(sampleRate: Int) -> Bool {
        guard started else { return false }
        fader.fadeOut(sampleRate: sampleRate)
        return fader.currentGain > 0
    }

    public mutating func resetConcealer() {
        concealer.reset()
    }

    public mutating func reset() {
        gate.reset()
        fader.reset(startsMuted: true)
        concealer.reset()
        started = false
    }
}
