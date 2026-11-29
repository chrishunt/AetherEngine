import Foundation
import AetherLibavutil

/// How loud shaped audio is and how hard the limiter has to work, logged so a host can compare
/// titles afterwards and tune its shaping (a fold gain, an LFE level) from what was measured.
///
/// It reads what `AudioShapingStage` hands its graph: after the remix and any binaural render, before
/// the loudness target's gain, the compressor and the limiter. With neither of those two in the
/// chain that is exactly what the limiter sees, so the time spent above `AudioShapingGraph.ceilingDBFS`
/// is the time the limiter acts, and the peak says by how much it had to.
///
/// - Every minute of the source: its integrated loudness (ITU-R BS.1770, the measurement
///   `LoudnessNormalizer` runs), its peak, and the seconds above the ceiling. A minute is stamped
///   with the source's own time, since a producer can run minutes ahead of what is playing.
/// - When the owner finishes: the same over everything measured, with the shaping in force.
///
/// About the cost: two biquads, a comparison and a maximum per sample per channel, on the thread
/// that already decodes and encodes this audio, and one log line per minute of audio.
///
/// Not thread safe: the stage's owner serialises every call under its own lock.
final class AudioLevelMeter {

    static let ceiling = Float(pow(10, AudioShapingGraph.ceilingDBFS / 20))

    /// What a span of audio measured.
    struct Span {
        var frames = 0
        var framesOver = 0
        var peak: Float = 0
        var loudness: LoudnessNormalizer

        mutating func add(_ samples: UnsafePointer<Float>, frames count: Int, channels: Int) {
            for f in 0..<count {
                var m: Float = 0
                for c in 0..<channels {
                    let v = abs(samples[f * channels + c])
                    if v.isFinite, v > m { m = v }
                }
                if m > AudioLevelMeter.ceiling { framesOver += 1 }
                if m > peak { peak = m }
            }
            frames += count
            loudness.measure(samples, frames: count)
        }
    }

    private let summary: String
    private let emit: (String) -> Void
    private var sampleRate: Int32
    private var layout = AVChannelLayout()
    private var whole: Span
    private var minute: Span
    /// Which minute of the source `minute` covers, and where the meter's clock stands, in seconds.
    private var minuteIndex: Int?
    private var clock: Double = 0
    private var firstSeconds: Double?
    private var finished = false

    /// `summary` names the shaping in force for the final line. `emit` takes each line; the engine's
    /// log by default.
    init(sampleRate: Int32, layout: UnsafePointer<AVChannelLayout>, summary: String,
         emit: @escaping (String) -> Void = { EngineLog.emit($0, category: .session) }) {
        self.sampleRate = max(sampleRate, 1)
        self.summary = summary
        self.emit = emit
        av_channel_layout_copy(&self.layout, layout)
        whole = Span(loudness: Self.loudness(sampleRate: self.sampleRate, layout: layout))
        minute = Span(loudness: Self.loudness(sampleRate: self.sampleRate, layout: layout))
    }

    deinit { av_channel_layout_uninit(&layout) }

    private static func loudness(sampleRate: Int32, layout: UnsafePointer<AVChannelLayout>) -> LoudnessNormalizer {
        LoudnessNormalizer(targetLUFS: AudioShaping.loudnessTargetRange.lowerBound, maxGainDB: 0,
                           sampleRate: sampleRate, layout: layout)
    }

    /// Follows the stage to a new rate or layout. The whole-session loudness carries on.
    func rebind(sampleRate newRate: Int32, layout newLayout: UnsafePointer<AVChannelLayout>) {
        guard newRate != sampleRate || av_channel_layout_compare(&layout, newLayout) != 0 else { return }
        closeMinute()
        sampleRate = max(newRate, 1)
        av_channel_layout_uninit(&layout)
        av_channel_layout_copy(&layout, newLayout)
        whole.loudness.rebind(sampleRate: sampleRate, layout: newLayout)
        minute = Span(loudness: Self.loudness(sampleRate: sampleRate, layout: newLayout))
    }

    /// Measures `frames` frames of interleaved Float32 that start at `seconds` of the source, or,
    /// without a time, where the last chunk ended.
    func measure(_ samples: UnsafePointer<Float>, frames: Int, channels: Int, seconds: Double?) {
        guard frames > 0, channels == Int(layout.nb_channels), !finished else { return }
        if let seconds, seconds.isFinite { clock = seconds }
        if firstSeconds == nil { firstSeconds = clock }
        let index = Int((max(clock, 0) / 60).rounded(.down))
        if index != minuteIndex {
            closeMinute()
            minuteIndex = index
        }
        minute.add(samples, frames: frames, channels: channels)
        whole.add(samples, frames: frames, channels: channels)
        clock += Double(frames) / Double(sampleRate)
    }

    /// Logs the minute in progress and the session's totals. Later audio is not measured.
    func finish() {
        guard !finished else { return }
        finished = true
        closeMinute()
        guard whole.frames > 0 else { return }
        let start = firstSeconds ?? 0
        emit("[AudioShaping] levels \(Self.clock(start))-\(Self.clock(clock)) " + describe(whole)
             + String(format: " (%.1f%%)", 100 * Double(whole.framesOver) / Double(whole.frames))
             + "; \(summary)")
    }

    private func closeMinute() {
        defer { minute = Span(loudness: Self.loudness(sampleRate: sampleRate, layout: &layout)) }
        guard let index = minuteIndex, minute.frames > 0 else { return }
        emit("[AudioShaping] levels \(Self.clock(Double(index * 60))) " + describe(minute))
    }

    private func describe(_ span: Span) -> String {
        let loudness = span.loudness.integratedLUFS.map { String(format: "%.1f LUFS", $0) } ?? "silent"
        let peak = span.peak > 0 ? String(format: "%+.1f dBFS", 20 * log10(Double(span.peak))) : "silent"
        let over = Double(span.framesOver) / Double(sampleRate)
        return String(format: "%.0f s: %@, peak %@, %.2f s over %.0f dBFS",
                      Double(span.frames) / Double(sampleRate), loudness, peak, over, AudioShapingGraph.ceilingDBFS)
    }

    /// A source time as h:mm:ss.
    static func clock(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds)) : 0
        return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }

    /// What `finish` measured, for tests.
    var totals: (seconds: Double, secondsOver: Double, peak: Float, lufs: Double?) {
        (Double(whole.frames) / Double(sampleRate), Double(whole.framesOver) / Double(sampleRate),
         whole.peak, whole.loudness.integratedLUFS)
    }
}
