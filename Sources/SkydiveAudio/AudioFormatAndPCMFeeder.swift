import AVFAudio
import Foundation
import SkydiveCore
import Synchronization
import os

// MARK: - Monotonic & Simulated Audio Clock Seam

public protocol AudioClock: Sendable {
    func nowTicks() -> UInt64
    func sleep(nanoseconds: UInt64) async throws
}

public struct LiveAudioClock: AudioClock, Sendable {
    public init() {}
    public func nowTicks() -> UInt64 { MonotonicTime.nowTicks() }
    public func sleep(nanoseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}

// MARK: - Hardware Format Guard & Sendable Realtime PCM Payload

/// Pure `Sendable` hardware format descriptor enabling deterministic offline unit tests for the
/// 0-channel / 0-Hz hardware guard even on Macs with physical microphones.
public struct AudioHardwareInputFormat: Sendable, Equatable {
    public var sampleRateHz: Double
    public var channelCount: UInt32

    public init(sampleRateHz: Double, channelCount: UInt32) {
        self.sampleRateHz = sampleRateHz
        self.channelCount = channelCount
    }
}

/// Strict-concurrency `Sendable` PCM payload copied out of realtime `AVReadOnlyAudioPCMBuffer` /
/// `AVAudioPCMBuffer` inside the tap closure so non-`Sendable` buffers never cross actor boundaries.
public struct CapturedPCMChunk: Sendable, Equatable {
    public var monoFloat32Samples: [Float]
    public var sampleRateHz: Double
    public var rmsDBFS: Float
    public var capturedAtContinuousTicks: UInt64

    public init(
        monoFloat32Samples: [Float],
        sampleRateHz: Double,
        rmsDBFS: Float,
        capturedAtContinuousTicks: UInt64
    ) {
        self.monoFloat32Samples = monoFloat32Samples
        self.sampleRateHz = sampleRateHz
        self.rmsDBFS = rmsDBFS
        self.capturedAtContinuousTicks = capturedAtContinuousTicks
    }

    public static func computeRMSDBFS<S: Collection>(_ samples: S) -> Float where S.Element == Float {
        guard !samples.isEmpty else { return -120.0 }
        var sumSquares = 0.0
        var count = 0
        for sample in samples {
            if sample.isFinite {
                let d = Double(sample)
                sumSquares += d * d
            }
            count += 1
        }
        guard count > 0, sumSquares > 0.0 else { return -120.0 }
        let rms = (sumSquares / Double(count)).squareRoot()
        guard rms > 1.0e-6 else { return -120.0 }
        return min(0.0, max(-120.0, Float(20.0 * log10(rms))))
    }
}

// MARK: - Audio Input Tap & Microphone Driver Seams

public protocol AudioInputNodeTapInstalling: Sendable {
    func currentHardwareInputFormat() -> AudioHardwareInputFormat
    func installAudioTap(
        chunkDurationMs: Int,
        enableVoiceProcessingAEC: Bool,
        onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
    ) throws
    func removeAudioTapAndStop()
}

public protocol AudioMicrophoneCapturing: Sendable {
    func startCapture(
        chunkDurationMs: Int,
        enableVoiceProcessingAEC: Bool,
        onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
    ) throws
    func stopCapture()
}

/// Deterministic evaluation driver wired for `--eval-*` runs: never touches `AVAudioEngine` (`0` hardware chunks)
/// and throws `SpeechInputFailure.engineFailure` if `startCapture` is ever invoked.
public struct DisabledEvalMicrophoneDriver: AudioMicrophoneCapturing, Sendable {
    public init() {}

    public func startCapture(
        chunkDurationMs: Int,
        enableVoiceProcessingAEC: Bool,
        onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
    ) throws {
        throw SpeechInputFailure.engineFailure("Live microphone capture is disabled in PCM evaluation mode.")
    }

    public func stopCapture() {}
}

// MARK: - Production AVAudioEngine Input Tap Installer

private struct LiveEngineTapState {
    var engine: AVAudioEngine?
    var tapInstalled: Bool = false
}

public final class LiveAVAudioEngineTapInstaller: AudioInputNodeTapInstalling, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(uncheckedState: LiveEngineTapState())

    public init() {}

    public func currentHardwareInputFormat() -> AudioHardwareInputFormat {
        let probeEngine = AVAudioEngine()
        let inputNode = probeEngine.inputNode
        let inputScope = inputNode.inputFormat(forBus: 0)
        let outputScope = inputNode.outputFormat(forBus: 0)
        return AudioHardwareInputFormat(
            sampleRateHz: min(inputScope.sampleRate, outputScope.sampleRate),
            channelCount: min(inputScope.channelCount, outputScope.channelCount)
        )
    }

    public func installAudioTap(
        chunkDurationMs: Int,
        enableVoiceProcessingAEC: Bool,
        onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
    ) throws {
        try lock.withLockUnchecked { state in
            Self.teardownUnlocked(&state)

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let preIn = inputNode.inputFormat(forBus: 0)
            let preOut = inputNode.outputFormat(forBus: 0)
            try AVAudioEngineMicrophoneDriver.validateHardwareInputFormat(
                AudioHardwareInputFormat(
                    sampleRateHz: min(preIn.sampleRate, preOut.sampleRate),
                    channelCount: min(preIn.channelCount, preOut.channelCount)
                )
            )

            if enableVoiceProcessingAEC {
                try? inputNode.setVoiceProcessingEnabled(true)
            }

            let tapFormat = inputNode.outputFormat(forBus: 0)
            try AVAudioEngineMicrophoneDriver.validateHardwareInputFormat(
                AudioHardwareInputFormat(sampleRateHz: tapFormat.sampleRate, channelCount: tapFormat.channelCount)
            )

            let clampedMs = max(20, min(400, chunkDurationMs))
            let bufferFrames = AVAudioFrameCount(
                max(256, Int((tapFormat.sampleRate * Double(clampedMs) / 1_000.0).rounded()))
            )

            try inputNode.installAudioTap(onBus: 0, bufferSize: bufferFrames, format: tapFormat) { readOnlyBuffer, _ in
                let capturedTicks = MonotonicTime.nowTicks()
                let pcmCopy = AVAudioPCMBuffer(copying: readOnlyBuffer)
                let monoSamples = PCMBufferFormatConverter.extractMonoFloat32Samples(from: pcmCopy)
                guard !monoSamples.isEmpty else { return }
                onCapturedChunk(
                    CapturedPCMChunk(
                        monoFloat32Samples: monoSamples,
                        sampleRateHz: pcmCopy.format.sampleRate,
                        rmsDBFS: CapturedPCMChunk.computeRMSDBFS(monoSamples),
                        capturedAtContinuousTicks: capturedTicks
                    )
                )
            }

            do {
                engine.prepare()
                try engine.start()
                state.engine = engine
                state.tapInstalled = true
            } catch {
                inputNode.removeTap(onBus: 0)
                engine.stop()
                throw SpeechInputFailure.engineFailure(error.localizedDescription)
            }
        }
    }

    public func removeAudioTapAndStop() {
        lock.withLockUnchecked { state in
            Self.teardownUnlocked(&state)
        }
    }

    private static func teardownUnlocked(_ state: inout LiveEngineTapState) {
        if let existing = state.engine {
            if state.tapInstalled { existing.inputNode.removeTap(onBus: 0) }
            existing.stop()
        }
        state.engine = nil
        state.tapInstalled = false
    }
}

// MARK: - Lock-Synchronized AVAudioEngineMicrophoneDriver

private struct MicrophoneDriverLifecycleState: Sendable {
    var tapInstaller: any AudioInputNodeTapInstalling
    var isCapturing: Bool = false
}

/// Wraps `AVAudioEngine` / `AudioInputNodeTapInstalling` behind an `OSAllocatedUnfairLock` owning engine lifecycle
/// paired with a lock-free `Atomic<UInt64>` generation gate so CoreAudio realtime callbacks never block on a mutex
/// and stale post-`stopCapture()` chunks are dropped immediately.
public final class AVAudioEngineMicrophoneDriver: AudioMicrophoneCapturing, @unchecked Sendable {
    private let lifecycleLock: OSAllocatedUnfairLock<MicrophoneDriverLifecycleState>
    private let activeGeneration = Atomic<UInt64>(0)
    private let nextGeneration = Atomic<UInt64>(0)

    public init(tapInstaller: (any AudioInputNodeTapInstalling)? = nil) {
        let resolvedInstaller = tapInstaller ?? LiveAVAudioEngineTapInstaller()
        self.lifecycleLock = OSAllocatedUnfairLock(
            initialState: MicrophoneDriverLifecycleState(tapInstaller: resolvedInstaller)
        )
    }

    /// Throws `SpeechInputFailure.noAudioInputDevice` whenever `channelCount == 0` or `sampleRateHz <= 0`.
    public static func validateHardwareInputFormat(_ format: AudioHardwareInputFormat) throws {
        guard format.channelCount > 0, format.sampleRateHz.isFinite, format.sampleRateHz > 0.0 else {
            throw SpeechInputFailure.noAudioInputDevice
        }
    }

    public func startCapture(
        chunkDurationMs: Int,
        enableVoiceProcessingAEC: Bool,
        onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
    ) throws {
        try lifecycleLock.withLock { [self] state in
            if state.isCapturing {
                self.activeGeneration.store(0, ordering: .releasing)
                state.isCapturing = false
                state.tapInstaller.removeAudioTapAndStop()
            }

            let hardwareFormat = state.tapInstaller.currentHardwareInputFormat()
            try Self.validateHardwareInputFormat(hardwareFormat)

            let generation = self.nextGeneration.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
            self.activeGeneration.store(generation, ordering: .releasing)

            do {
                try state.tapInstaller.installAudioTap(
                    chunkDurationMs: max(10, chunkDurationMs),
                    enableVoiceProcessingAEC: enableVoiceProcessingAEC
                ) { [weak self] chunk in
                    guard let self, self.activeGeneration.load(ordering: .acquiring) == generation else {
                        return
                    }
                    onCapturedChunk(chunk)
                }
                state.isCapturing = true
            } catch {
                self.activeGeneration.store(0, ordering: .releasing)
                state.isCapturing = false
                if let typed = error as? SpeechInputFailure { throw typed }
                throw SpeechInputFailure.engineFailure(error.localizedDescription)
            }
        }
    }

    public func stopCapture() {
        activeGeneration.store(0, ordering: .releasing)
        lifecycleLock.withLock { [self] state in
            self.activeGeneration.store(0, ordering: .releasing)
            guard state.isCapturing else { return }
            state.isCapturing = false
            state.tapInstaller.removeAudioTapAndStop()
        }
    }
}

// MARK: - AVAudioConverter PCM Resampling & Downmixing Helper

public enum PCMBufferFormatConverter: Sendable {
    public static func makeMonoFloat32Format(sampleRateHz: Double) throws -> AVAudioFormat {
        guard sampleRateHz.isFinite, sampleRateHz > 0.0,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: sampleRateHz,
                  channels: 1,
                  interleaved: false
              ) else {
            throw SpeechInputFailure.engineFailure("Unable to create mono Float32 AVAudioFormat at \(sampleRateHz) Hz.")
        }
        return format
    }

    public static func makeMonoFloat32Buffer(samples: ArraySlice<Float>, sampleRateHz: Double) throws -> AVAudioPCMBuffer {
        let format = try makeMonoFloat32Format(sampleRateHz: sampleRateHz)
        let frameCount = AVAudioFrameCount(samples.count)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channel0 = buffer.floatChannelData?[0] else {
            throw SpeechInputFailure.engineFailure("Unable to allocate PCM buffer for \(samples.count) frames.")
        }
        var writeIdx = 0
        for sample in samples {
            channel0[writeIdx] = sample.isFinite ? sample : 0.0
            writeIdx += 1
        }
        buffer.frameLength = frameCount
        return buffer
    }

    /// Converts an arbitrary PCM `AVAudioPCMBuffer` (`48 kHz` stereo, `44.1 kHz`, `16-bit` int, etc.) into
    /// `destinationFormat` via `AVAudioConverter`.
    public static func convert(_ sourceBuffer: AVAudioPCMBuffer, to destinationFormat: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard sourceBuffer.frameLength > 0 else {
            guard let empty = AVAudioPCMBuffer(pcmFormat: destinationFormat, frameCapacity: 1) else {
                throw SpeechInputFailure.engineFailure("Failed to allocate empty converted PCM buffer.")
            }
            empty.frameLength = 0
            return empty
        }
        if sourceBuffer.format == destinationFormat {
            return AVAudioPCMBuffer(copying: sourceBuffer)
        }
        guard let converter = AVAudioConverter(from: sourceBuffer.format, to: destinationFormat) else {
            throw SpeechInputFailure.engineFailure("AVAudioConverter unavailable from \(sourceBuffer.format) to \(destinationFormat).")
        }
        converter.downmix = (sourceBuffer.format.channelCount > destinationFormat.channelCount)
        converter.primeMethod = .normal

        let rateRatio = destinationFormat.sampleRate / max(1.0, sourceBuffer.format.sampleRate)
        let capacity = AVAudioFrameCount(max(64, Int(ceil(Double(sourceBuffer.frameLength) * rateRatio)) + 64))
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: destinationFormat, frameCapacity: capacity) else {
            throw SpeechInputFailure.engineFailure("Failed to allocate destination AVAudioPCMBuffer.")
        }

        var didSupplySource = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if !didSupplySource {
                didSupplySource = true
                outStatus.pointee = .haveData
                return sourceBuffer
            }
            outStatus.pointee = .endOfStream
            return nil
        }
        if status == .error || conversionError != nil {
            throw SpeechInputFailure.engineFailure(
                conversionError?.localizedDescription ?? "AVAudioConverter failed with status \(status.rawValue)."
            )
        }
        return outputBuffer
    }

    public static func extractMonoFloat32Samples(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return [] }
        let channels = Int(max(1, buffer.format.channelCount))
        let isInterleaved = buffer.format.isInterleaved
        let stride = max(1, buffer.stride)

        if let floatChannels = buffer.floatChannelData {
            var out = [Float](repeating: 0.0, count: frames)
            if channels == 1 && !isInterleaved {
                let ptr = floatChannels[0]
                for idx in 0..<frames {
                    let v = ptr[idx]
                    out[idx] = v.isFinite ? v : 0.0
                }
                return out
            }
            let inv = 1.0 / Float(channels)
            for frame in 0..<frames {
                var sum: Float = 0.0
                for ch in 0..<channels {
                    let v = isInterleaved ? floatChannels[0][frame * stride + ch] : floatChannels[ch][frame]
                    if v.isFinite { sum += v }
                }
                out[frame] = sum * inv
            }
            return out
        }

        if let int16Channels = buffer.int16ChannelData {
            var out = [Float](repeating: 0.0, count: frames)
            let scale: Float = 1.0 / (32_768.0 * Float(channels))
            for frame in 0..<frames {
                var sum: Float = 0.0
                for ch in 0..<channels {
                    let raw = isInterleaved ? int16Channels[0][frame * stride + ch] : int16Channels[ch][frame]
                    sum += Float(raw)
                }
                out[frame] = sum * scale
            }
            return out
        }

        if let int32Channels = buffer.int32ChannelData {
            var out = [Float](repeating: 0.0, count: frames)
            let scale: Double = 1.0 / (2_147_483_648.0 * Double(channels))
            for frame in 0..<frames {
                var sum = 0.0
                for ch in 0..<channels {
                    let raw = isInterleaved ? int32Channels[0][frame * stride + ch] : int32Channels[ch][frame]
                    sum += Double(raw)
                }
                out[frame] = Float(sum * scale)
            }
            return out
        }

        return []
    }
}

// MARK: - Deterministic 100 ms PCM / WAV Evaluation Feeder

public struct PCMChunkFeeder: Sendable {
    private let clock: any AudioClock

    public init(clock: any AudioClock = LiveAudioClock()) {
        self.clock = clock
    }

    public func loadMonoFloat32Samples16kHz(from request: PCMChunkFeedRequest) throws -> [Float] {
        if let inlineSamples = request.monoFloat32Samples16kHz {
            guard !inlineSamples.isEmpty else {
                throw SpeechInputFailure.engineFailure("PCMChunkFeedRequest supplied an empty 16 kHz sample array.")
            }
            return inlineSamples.map { $0.isFinite ? $0 : 0.0 }
        }
        guard let wavFileURL = request.wavFileURL else {
            throw SpeechInputFailure.engineFailure("PCMChunkFeedRequest requires either wavFileURL or monoFloat32Samples16kHz.")
        }
        guard FileManager.default.fileExists(atPath: wavFileURL.path) else {
            throw SpeechInputFailure.engineFailure("PCM audio file does not exist at \(wavFileURL.lastPathComponent).")
        }

        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: wavFileURL)
        } catch {
            throw SpeechInputFailure.engineFailure("Failed to open PCM audio file: \(error.localizedDescription)")
        }

        let totalFrames = audioFile.length
        guard totalFrames > 0, totalFrames <= Int64(AVAudioFrameCount.max) else {
            throw SpeechInputFailure.engineFailure("PCM audio file contains zero readable frames.")
        }

        let frameCapacity = AVAudioFrameCount(totalFrames)
        guard let sourceBuffer = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: frameCapacity) else {
            throw SpeechInputFailure.engineFailure("Failed to allocate source buffer for \(totalFrames) frames.")
        }
        do {
            try audioFile.read(into: sourceBuffer, frameCount: frameCapacity)
        } catch {
            throw SpeechInputFailure.engineFailure("Failed reading PCM frames: \(error.localizedDescription)")
        }

        let canonicalFormat = try PCMBufferFormatConverter.makeMonoFloat32Format(
            sampleRateHz: PCMChunkFeedRequest.canonicalSampleRateHz
        )
        let convertedBuffer = try PCMBufferFormatConverter.convert(sourceBuffer, to: canonicalFormat)
        let samples = PCMBufferFormatConverter.extractMonoFloat32Samples(from: convertedBuffer)
        guard !samples.isEmpty else {
            throw SpeechInputFailure.engineFailure("Converted 16 kHz mono PCM buffer yielded zero samples.")
        }
        return samples
    }

    public func streamChunks(
        samples16kHz: [Float],
        chunkDurationMs: Int,
        realTimePaced: Bool,
        clause1EndOffsetMs: Int?,
        onChunk: @Sendable (_ chunkSamples: ArraySlice<Float>, _ chunkIndex: Int, _ emittedTicks: UInt64) async throws -> Void
    ) async throws -> (speechStartTicks: UInt64, clause1EndTicks: UInt64?, feedCompletedTicks: UInt64) {
        guard !samples16kHz.isEmpty else {
            throw SpeechInputFailure.engineFailure("Cannot stream an empty 16 kHz PCM sample array.")
        }
        let effectiveChunkMs = max(10, chunkDurationMs)
        let framesPerChunk = max(
            1,
            Int((PCMChunkFeedRequest.canonicalSampleRateHz * Double(effectiveChunkMs) / 1_000.0).rounded())
        )
        let speechStartTicks = clock.nowTicks()
        let clause1EndTicks = clause1EndOffsetMs.map { offsetMs in
            speechStartTicks &+ MonotonicTime.nanosecondsToTicks(UInt64(max(0, offsetMs)) * 1_000_000)
        }

        var startFrame = 0
        var chunkIndex = 0
        while startFrame < samples16kHz.count {
            try Task.checkCancellation()
            if realTimePaced && chunkIndex > 0 {
                let targetOffsetNs = UInt64(chunkIndex) * UInt64(effectiveChunkMs) * 1_000_000
                let elapsedNs = MonotonicTime.elapsedNanoseconds(from: speechStartTicks, to: clock.nowTicks())
                if targetOffsetNs > elapsedNs {
                    try await clock.sleep(nanoseconds: targetOffsetNs - elapsedNs)
                }
            }
            let endFrame = min(startFrame + framesPerChunk, samples16kHz.count)
            let emittedTicks = (chunkIndex == 0) ? speechStartTicks : clock.nowTicks()
            try await onChunk(samples16kHz[startFrame..<endFrame], chunkIndex, emittedTicks)
            startFrame = endFrame
            chunkIndex += 1
        }

        return (
            speechStartTicks: speechStartTicks,
            clause1EndTicks: clause1EndTicks,
            feedCompletedTicks: clock.nowTicks()
        )
    }
}
