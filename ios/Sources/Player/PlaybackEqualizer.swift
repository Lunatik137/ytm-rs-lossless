import AVFoundation
import AudioToolbox
import Foundation
import MediaToolbox

final class PlaybackEqualizer {
    private let lock = NSLock()
    private var enabled = false
    private var gains: [Int] = []
    private var revision = 0

    func update(enabled: Bool, gains: [Int]) {
        lock.lock()
        defer { lock.unlock() }
        self.enabled = enabled
        self.gains = gains
        revision &+= 1
    }

    fileprivate func snapshot(after previous: Int?) -> (Int, Bool, [Int])? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        guard previous != revision else { return nil }
        return (revision, enabled, gains)
    }

    func makeMix(for track: AVAssetTrack) -> AVAudioMix? {
        let state = Unmanaged.passRetained(EqualizerTap(self))
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: state.toOpaque(),
            init: { _, info, storage in storage.pointee = info },
            finalize: { tap in Unmanaged<EqualizerTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                Unmanaged<EqualizerTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue().prepare(format.pointee)
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, produced, flags in
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flags, nil, produced) == noErr else {
                    produced.pointee = 0
                    return
                }
                Unmanaged<EqualizerTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue().process(buffers, frames: Int(produced.pointee))
            }
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else {
            state.release()
            return nil
        }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }
}

private final class EqualizerTap {
    private static let frequencies: [Double] = [60, 230, 910, 3_600, 14_000]
    private let settings: PlaybackEqualizer
    private var revision: Int?
    private var enabled = false
    private var sampleRate = 0.0
    private var coefficients = Array(repeating: PeakFilter(), count: EqualizerTap.frequencies.count)
    private var histories: [History] = []

    init(_ settings: PlaybackEqualizer) { self.settings = settings }

    func prepare(_ format: AudioStreamBasicDescription) {
        let requiredFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & requiredFlags == requiredFlags,
              format.mBitsPerChannel == 32,
              format.mChannelsPerFrame > 0, format.mSampleRate > 0 else {
            sampleRate = 0
            return
        }
        sampleRate = format.mSampleRate
        histories = Array(repeating: History(), count: Int(format.mChannelsPerFrame) * Self.frequencies.count)
        revision = nil
        enabled = false
    }

    func process(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard sampleRate > 0, frames > 0 else { return }
        if let (revision, enabled, gains) = settings.snapshot(after: revision) {
            self.revision = revision
            self.enabled = enabled && gains.contains { $0 != 0 }
            for index in coefficients.indices {
                let gain = gains.indices.contains(index) ? gains[index] : 0
                coefficients[index] = PeakFilter(frequency: Self.frequencies[index], sampleRate: sampleRate, millibels: gain)
            }
            for index in histories.indices { histories[index] = History() }
        }
        guard enabled else { return }

        var channelOffset = 0
        for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
            let channels = Int(buffer.mNumberChannels)
            defer { channelOffset += channels }
            guard channels > 0, let data = buffer.mData,
                  (channelOffset + channels) * coefficients.count <= histories.count else { continue }
            let samples = data.assumingMemoryBound(to: Float.self)
            let count = min(frames * channels, Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride)
            for index in 0..<count {
                var value = samples[index]
                let offset = (channelOffset + index % channels) * coefficients.count
                for band in coefficients.indices {
                    value = histories[offset + band].process(value, filter: coefficients[band])
                }
                samples[index] = value
            }
        }
    }

    private struct History {
        var z1: Float = 0
        var z2: Float = 0

        mutating func process(_ input: Float, filter: PeakFilter) -> Float {
            let output = filter.b0 * input + z1
            z1 = filter.b1 * input - filter.a1 * output + z2
            z2 = filter.b2 * input - filter.a2 * output
            return output
        }
    }

    private struct PeakFilter {
        var b0: Float = 1
        var b1: Float = 0
        var b2: Float = 0
        var a1: Float = 0
        var a2: Float = 0

        init() {}

        init(frequency: Double, sampleRate: Double, millibels: Int) {
            guard millibels != 0, frequency < sampleRate / 2 else { return }
            let angle = 2 * Double.pi * frequency / sampleRate
            let a = pow(10, Double(millibels) / 4_000)
            let alpha = sin(angle) / 2.2
            let denominator = 1 + alpha / a
            b0 = Float((1 + alpha * a) / denominator)
            b1 = Float(-2 * cos(angle) / denominator)
            b2 = Float((1 - alpha * a) / denominator)
            a1 = b1
            a2 = Float((1 - alpha / a) / denominator)
        }
    }
}
