import AVFoundation
import Foundation

struct BeatAnalysis: Equatable, Sendable {
    var bpm: Float? = nil
    var confidence: Float = 0
    var beatPhaseMs: Int = 0
    var beatPeriodMs: Int = 0
    var leadingSilenceMs: Int = 0
    var trailingSilenceMs: Int = 0
    var naturalFadeMs: Int = 0
    var key: MixKey? = nil
    var startRmsDb: Float? = nil
    var endRmsDb: Float? = nil
}

enum MixPlanKind: Equatable, Sendable {
    case gaplessSequentialAlbum
    case gaplessRepeatOne
    case beatMatch
    case shortEqualPowerFallback
    case crossfade
    case standardCut
}

struct AutoMixPlan: Equatable, Sendable {
    let kind: MixPlanKind
    let blendMs: Int
    let entrySkipMs: Int
    let initialTempoRatio: Float
    let effectiveBBpm: Float?
    let matched: Bool
}

enum MixLifecycleState: Equatable, Sendable {
    case idle
    case preparing
    case ready
    case mixing
    case completed
    case cancelled
}

struct MixPrepareToken: Equatable, Sendable {
    let fromId: String
    let toId: String
    let queueVersion: UInt64
}

struct FluxBeatResult: Equatable, Sendable {
    let bpm: Float?
    let confidence: Float
    let beatPhaseMs: Int
}

enum AutoMixPlanner {
    static let prepareLeadMs: Int64 = 16_000
    static let silenceDb: Float = -60.0
    static let windowMs: Int = 50

    static func estimateBpmWithConfidence(flux: [Float], windowMs: Int = Self.windowMs) -> FluxBeatResult {
        guard flux.count >= 32, windowMs > 0 else { return FluxBeatResult(bpm: nil, confidence: 0, beatPhaseMs: 0) }
        let minLag = max(2, Int((60_000.0 / (180.0 * Float(windowMs))).rounded()))
        let maxLag = min(flux.count / 2, Int((60_000.0 / (65.0 * Float(windowMs))).rounded()))
        guard maxLag > minLag else { return FluxBeatResult(bpm: nil, confidence: 0, beatPhaseMs: 0) }

        let mean = flux.reduce(0, +) / Float(flux.count)
        let centered = flux.map { max($0 - mean, 0) }
        let totalEnergy = centered.reduce(0) { $0 + $1 * $1 }
        guard totalEnergy > 1e-9 else { return FluxBeatResult(bpm: nil, confidence: 0, beatPhaseMs: 0) }

        var bestLag = 0
        var bestScore: Float = 0
        var secondScore: Float = 0
        for lag in minLag...maxLag {
            var dot: Float = 0
            let count = centered.count - lag
            for i in 0..<count {
                dot += centered[i] * centered[i + lag]
            }
            let scale = Float(centered.count) / Float(max(count, 1))
            let norm = (dot / totalEnergy) * scale.squareRoot()
            if norm > bestScore {
                secondScore = bestScore
                bestScore = norm
                bestLag = lag
            } else if norm > secondScore && abs(lag - bestLag) > 2 {
                secondScore = norm
            }
        }
        guard bestLag > 0, bestScore >= 0.14 else {
            return FluxBeatResult(bpm: nil, confidence: min(max(bestScore, 0), 1), beatPhaseMs: 0)
        }

        var phaseBins = [Float](repeating: 0, count: bestLag)
        for (i, val) in centered.enumerated() {
            phaseBins[i % bestLag] += val
        }
        let bestPhaseBin = phaseBins.enumerated().max(by: { $0.element < $1.element })?.offset ?? 0
        let beatPhaseMs = bestPhaseBin * windowMs

        var bpm = 60_000.0 / Float(bestLag * windowMs)
        while bpm < 75.0 { bpm *= 2.0 }
        while bpm > 175.0 { bpm *= 0.5 }
        let margin = max(bestScore - secondScore, 0)
        let confidence = min(max(bestScore * 0.75 + margin * 0.5, 0), 1)
        return FluxBeatResult(bpm: bpm, confidence: confidence, beatPhaseMs: beatPhaseMs)
    }

    static func analyzePcmLevels(levelsDb: [Float], windowMs: Int = Self.windowMs, silenceDb: Float = Self.silenceDb) -> BeatAnalysis {
        guard !levelsDb.isEmpty, windowMs > 0 else { return BeatAnalysis() }
        var lead = 0
        while lead < levelsDb.count && levelsDb[lead] <= silenceDb { lead += 1 }
        var trail = 0
        while trail < levelsDb.count && levelsDb[levelsDb.count - 1 - trail] <= silenceDb { trail += 1 }

        let activeEnd = max(levelsDb.count - trail, 0)
        var flux = [Float](repeating: 0, count: levelsDb.count)
        var prev: Float = 0
        for (i, db) in levelsDb.enumerated() {
            let amp: Float = db <= -90.0 ? 0 : powf(10.0, db / 20.0)
            flux[i] = max(amp - prev, 0)
            prev = amp
        }

        let res = estimateBpmWithConfidence(flux: flux, windowMs: windowMs)
        let beatPeriodMs = res.bpm.flatMap { $0 > 0 ? Int((60_000.0 / $0).rounded()) : nil } ?? 0

        let activeStart = min(lead, activeEnd)
        let activeLen = max(activeEnd - activeStart, 0)
        let naturalFadeMs: Int
        if activeLen >= 16 {
            let midCount = max(activeLen / 2, 1)
            let bodyAvg = levelsDb[activeStart..<(activeStart + midCount)].reduce(0, +) / Float(midCount)
            let thresh = bodyAvg - 8.0
            var fadedTail = 0
            for db in levelsDb[activeStart..<activeEnd].reversed() {
                if db <= thresh { fadedTail += 1 } else { break }
            }
            naturalFadeMs = fadedTail * windowMs
        } else {
            naturalFadeMs = 0
        }

        let edge = max(1, 3000 / windowMs)
        let active = levelsDb[activeStart..<activeEnd]
        func rms(_ values: ArraySlice<Float>) -> Float? {
            guard !values.isEmpty else { return nil }
            let power = values.reduce(Float.zero) { $0 + powf(10, $1 / 10) }
            return 10 * log10f(max(power / Float(values.count), 1e-10))
        }
        return BeatAnalysis(
            bpm: res.bpm,
            confidence: res.confidence,
            beatPhaseMs: beatPeriodMs > 0 ? res.beatPhaseMs % beatPeriodMs : 0,
            beatPeriodMs: beatPeriodMs,
            leadingSilenceMs: lead * windowMs,
            trailingSilenceMs: trail * windowMs,
            naturalFadeMs: naturalFadeMs,
            startRmsDb: rms(active.prefix(edge)), endRmsDb: rms(active.suffix(edge))
        )
    }

    static func isSequentialAlbumPair(curr: TrackItem?, next: TrackItem?, shuffled: Bool) -> Bool {
        guard !shuffled, let curr, let next, curr.id != next.id else { return false }
        let albA = (curr.album ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let albB = (next.album ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !albA.isEmpty, albA == albB else { return false }
        return curr.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(next.artist.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    static func matchBpmRatio(bpmA: Float, bpmB: Float) -> (ratio: Float, effectiveBpm: Float)? {
        guard (60.0...190.0).contains(bpmA), (60.0...190.0).contains(bpmB) else { return nil }
        let candidates = [bpmA, bpmA * 0.5, bpmA * 2.0]
        var best: (Float, Float, Float)? = nil
        for target in candidates {
            let ratio = target / bpmB
            if (0.92...1.08).contains(ratio) {
                let delta = abs(ratio - 1.0)
                if best == nil || delta < best!.2 {
                    best = (ratio, target, delta)
                }
            }
        }
        return best.map { ($0.0, $0.1) }
    }

    static func automixTransitionMs(baseMs: Int, naturalFadeMs: Int, bpm: Float?) -> Int {
        let target = Float(min(max(baseMs, 3500), 9500))
        if naturalFadeMs >= 4200 {
            return min(max(naturalFadeMs, 3500), 4800)
        }
        if let bpm, (65.0...180.0).contains(bpm) {
            let beatMs = 60_000.0 / bpm
            var bestMs = target
            var bestDist = Float.greatestFiniteMagnitude
            for beats: Float in [4, 8, 12, 16] {
                let cand = beats * beatMs
                if (3800.0...9500.0).contains(cand) {
                    let d = abs(cand - target)
                    if d < bestDist {
                        bestDist = d
                        bestMs = cand
                    }
                }
            }
            return min(max(Int(bestMs.rounded()), 3500), 9500)
        }
        return min(max(Int(target.rounded()), 4000), 8000)
    }

    static func planAutoMix(
        mode: TransitionMode,
        crossfadeSecs: Int,
        repeatOne: Bool,
        sequentialAlbum: Bool,
        tailA: BeatAnalysis?,
        headB: BeatAnalysis?,
        remainingAMs: Int64,
        headBMaxSeekMs: Int = 8000
    ) -> AutoMixPlan {
        if repeatOne {
            return AutoMixPlan(kind: .gaplessRepeatOne, blendMs: 0, entrySkipMs: 0, initialTempoRatio: 1, effectiveBBpm: nil, matched: false)
        }
        switch mode {
        case .OFF:
            return AutoMixPlan(kind: .standardCut, blendMs: 0, entrySkipMs: 0, initialTempoRatio: 1, effectiveBBpm: nil, matched: false)
        case .CROSSFADE:
            let req = min(max(crossfadeSecs, 1), 12) * 1000
            let rem = Int(min(max(remainingAMs, 0), Int64(Int.max)))
            let blendMs = rem <= 0 ? req : min(req, max(rem, 500))
            let skip = min(headB?.leadingSilenceMs ?? 0, headBMaxSeekMs)
            return AutoMixPlan(kind: .crossfade, blendMs: blendMs, entrySkipMs: skip, initialTempoRatio: 1, effectiveBBpm: nil, matched: false)
        case .AUTOMIX:
            if sequentialAlbum {
                return AutoMixPlan(kind: .gaplessSequentialAlbum, blendMs: 0, entrySkipMs: 0, initialTempoRatio: 1, effectiveBBpm: nil, matched: false)
            }
            let rem = Int(min(max(remainingAMs, 0), Int64(Int.max)))
            func capBlend(_ ms: Int) -> Int {
                if rem == 0 { return ms }
                if rem < 1500 { return rem }
                return max(min(ms, rem), 1500)
            }
            let silenceSkip = min(headB?.leadingSilenceMs ?? 0, headBMaxSeekMs)
            let naturalFade = tailA?.naturalFadeMs ?? 0

            if let a = tailA, let b = headB,
               a.confidence >= 0.25, b.confidence >= 0.25,
               let bpmA = a.bpm, let bpmB = b.bpm,
               let (ratio, effBpm) = matchBpmRatio(bpmA: bpmA, bpmB: bpmB) {
                let baseMs = automixTransitionMs(baseMs: 8000, naturalFadeMs: naturalFade, bpm: effBpm)
                let compatible = a.key.flatMap { left in b.key.map { left.compatible(with: $0) } } ?? false
                let jump = (b.startRmsDb ?? 0) - (a.endRmsDb ?? 0)
                let handoff = a.endRmsDb != nil && b.startRmsDb != nil && jump >= 3
                let bar = 240_000 / bpmA
                let limit = compatible && !handoff ? min(max(2 * bar, 2000), 8000) : bar
                // Beat phase is relative to the slice origin, including any leading silence.
                let period = max(1, b.beatPeriodMs)
                let delta = (b.beatPhaseMs - silenceSkip % period + period) % period
                let skip = min(silenceSkip + delta, headBMaxSeekMs)
                return AutoMixPlan(kind: .beatMatch, blendMs: capBlend(min(baseMs, Int(limit.rounded()))), entrySkipMs: skip, initialTempoRatio: ratio, effectiveBBpm: effBpm, matched: true)
            }
            let fallbackMs = naturalFade >= 3500 ? 3500 : 4200
            return AutoMixPlan(kind: .shortEqualPowerFallback, blendMs: capBlend(fallbackMs), entrySkipMs: silenceSkip, initialTempoRatio: 1, effectiveBBpm: tailA?.bpm, matched: false)
        }
    }

    static func automixGains(_ p: Float) -> (gainA: Float, gainB: Float) {
        let t = min(max(p, 0), 1)
        let angle = t * (Float.pi / 2.0)
        let headroom = 1.0 - 0.14 * sinf(t * Float.pi)
        return (cosf(angle) * headroom, sinf(angle) * headroom)
    }

    static func automixTempoAt(_ p: Float, initialRatio: Float) -> Float {
        let r = min(max(initialRatio, 0.92), 1.08)
        if abs(r - 1.0) < 0.002 { return 1.0 }
        let t = min(max(p, 0), 1)
        if t <= 0.55 { return r }
        let u = min(max((t - 0.55) / 0.45, 0), 1)
        let smooth = u * u * (3.0 - 2.0 * u)
        return r + (1.0 - r) * smooth
    }
}

actor AudioPcmAnalyzerActor {
    static let shared = AudioPcmAnalyzerActor()
    private var headCache: [String: BeatAnalysis] = [:]
    private var tailCache: [String: BeatAnalysis] = [:]

    func cachedHead(key: String) -> BeatAnalysis? { headCache[key] }
    func cachedTail(key: String) -> BeatAnalysis? { tailCache[key] }

    func analyzeHead(key: String, url: URL, isHls: Bool) async -> BeatAnalysis? {
        if let hit = headCache[key] { return hit }
        guard !isHls else { return nil }
        guard let analyzed = await Task.detached(priority: .utility, operation: {
            Self.analyzeSlice(url: url, startSec: 0, maxSec: 12.0)
        }).value else { return nil }
        if headCache.count > 128 { headCache.removeAll() }
        headCache[key] = analyzed
        return analyzed
    }

    func analyzeTail(key: String, url: URL, durationMs: Int64, isHls: Bool) async -> BeatAnalysis? {
        if let hit = tailCache[key] { return hit }
        guard !isHls, durationMs > 8000 else { return nil }
        let durSec = Double(durationMs) / 1000.0
        let startSec = max(durSec - 16.0, 0)
        guard let analyzed = await Task.detached(priority: .utility, operation: {
            Self.analyzeSlice(url: url, startSec: startSec, maxSec: 16.0)
        }).value else { return nil }
        if tailCache.count > 128 { tailCache.removeAll() }
        tailCache[key] = analyzed
        return analyzed
    }

    nonisolated private static func analyzeSlice(url: URL, startSec: Double, maxSec: Double) -> BeatAnalysis? {
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": YtmEngine.visionOsUA]
        ])
        guard let track = asset.tracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else {
            return nil
        }
        let startTime = CMTime(seconds: max(startSec, 0), preferredTimescale: 1000)
        let durTime = CMTime(seconds: maxSec, preferredTimescale: 1000)
        reader.timeRange = CMTimeRange(start: startTime, duration: durTime)

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        var tonality = MixTonality()
        let maxWindows = Int(maxSec * 1000.0 / Double(AutoMixPlanner.windowMs))
        var levels: [Float] = []
        levels.reserveCapacity(maxWindows)
        var accSq: Double = 0
        var accCount = 0

        while reader.status == .reading && levels.count < maxWindows {
            guard let sb = output.copyNextSampleBuffer() else { break }
            defer { CMSampleBufferInvalidate(sb) }
            guard let format = CMSampleBufferGetFormatDescription(sb),
                  let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  pcm.mSampleRate >= 8000, pcm.mSampleRate <= 384000, pcm.mChannelsPerFrame > 0,
                  let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            let channels = Int(pcm.mChannelsPerFrame)
            let windowSamples = Int((pcm.mSampleRate * Double(AutoMixPlanner.windowMs) / 1000).rounded()) * channels
            let len = CMBlockBufferGetDataLength(block)
            if len <= 0 { continue }
            var data = Data(count: len)
            data.withUnsafeMutableBytes { rawPtr in
                if let base = rawPtr.baseAddress {
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: base)
                }
            }
            data.withUnsafeBytes { rawPtr in
                let samples = rawPtr.bindMemory(to: Int16.self)
                for (index, sample) in samples.enumerated() {
                    if index % channels == 0 {
                        tonality.add(Float(sample) / 32768, rate: pcm.mSampleRate)
                    }
                    if levels.count >= maxWindows { break }
                    let s = Float(sample) / 32768.0
                    accSq += Double(s * s)
                    accCount += 1
                    if accCount >= windowSamples {
                        let rms = max(sqrtf(Float(accSq / Double(accCount))), 1e-6)
                        levels.append(20.0 * log10f(rms))
                        accSq = 0
                        accCount = 0
                    }
                }
            }
        }
        if reader.status == .reading {
            reader.cancelReading()
        }
        guard levels.count >= 8 else { return nil }
        var result = AutoMixPlanner.analyzePcmLevels(levelsDb: levels)
        result.key = tonality.key
        return result
    }
}
