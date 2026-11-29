import Foundation
import AetherLibavutil

/// Logs how loud shaped audio is and how hard the limiter works, per minute of the source and per
/// session. What each line holds, and what it costs: docs/formats.md › Audio shaping.
///
/// It reads what `AudioShapingStage` hands its graph. Without a loudness target or a compressor
/// that is exactly what the limiter sees, so the time above the ceiling is the time the limiter
/// acts. Minutes are stamped with the source's own time, because a producer runs minutes ahead of
/// what is playing. Each sample is filtered once, for its minute; a closed minute is added into the
/// session's totals.
///
/// Not thread safe: the stage's owner serialises every call under its own lock.
final class AudioLevelMeter {

    static let ceiling = Float(pow(10, AudioShapingGraph.ceilingDBFS / 20))

    /// The least audio a minute holds before a jump in the source's time starts the next one. A
    /// source whose timestamps jump back and forth then logs a line per this much audio at most,
    /// not one per chunk; a seek after it starts the minute it lands in.
    static let minimumMinuteSeconds: Double = 5

    /// What a span of audio measured.
    struct Span {
        var seconds = 0.0
        var secondsOver = 0.0
        var peak: Float = 0
        var loudness: LoudnessNormalizer

        mutating func add(_ samples: UnsafePointer<Float>, frames count: Int, channels: Int, sampleRate: Int32) {
            var over = 0
            for f in 0..<count {
                var m: Float = 0
                for c in 0..<channels {
                    let v = abs(samples[f * channels + c])
                    if v.isFinite, v > m { m = v }
                }
                if m > AudioLevelMeter.ceiling { over += 1 }
                if m > peak { peak = m }
            }
            seconds += Double(count) / Double(sampleRate)
            secondsOver += Double(over) / Double(sampleRate)
            loudness.measure(samples, frames: count)
        }

        mutating func absorb(_ other: Span) {
            seconds += other.seconds
            secondsOver += other.secondsOver
            peak = max(peak, other.peak)
            loudness.absorb(other.loudness)
        }
    }

    private let summary: String
    private let emit: (String) -> Void
    private var sampleRate: Int32
    private var layout = AVChannelLayout()
    /// The closed minutes, summed. Its loudness only ever absorbs, never measures.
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

    /// Follows the stage to a new rate or layout: the minute in progress closes, the session goes on.
    func rebind(sampleRate newRate: Int32, layout newLayout: UnsafePointer<AVChannelLayout>) {
        guard newRate != sampleRate || av_channel_layout_compare(&layout, newLayout) != 0 else { return }
        closeMinute()
        minuteIndex = nil
        sampleRate = max(newRate, 1)
        av_channel_layout_uninit(&layout)
        av_channel_layout_copy(&layout, newLayout)
        minute = Span(loudness: Self.loudness(sampleRate: sampleRate, layout: newLayout))
    }

    /// Measures `frames` frames of interleaved Float32 that start at `seconds` of the source, or,
    /// without a plausible time, where the last chunk ended.
    func measure(_ samples: UnsafePointer<Float>, frames: Int, channels: Int, seconds: Double?) {
        guard frames > 0, channels == Int(layout.nb_channels), !finished else { return }
        if let seconds, seconds.isFinite, abs(seconds) < SourceTimestampBounds.maxPlausibleSeconds { clock = seconds }
        if firstSeconds == nil { firstSeconds = clock }
        let index = Int((max(clock, 0) / 60).rounded(.down))
        if index != minuteIndex, minuteIndex == nil || minute.seconds >= Self.minimumMinuteSeconds {
            closeMinute()
            minuteIndex = index
        }
        minute.add(samples, frames: frames, channels: channels, sampleRate: sampleRate)
        clock += Double(frames) / Double(sampleRate)
    }

    /// Logs the minute in progress and the session's totals. Later audio is not measured.
    func finish() {
        guard !finished else { return }
        finished = true
        closeMinute()
        guard whole.seconds > 0 else { return }
        emit("[AudioShaping] levels \(Self.clock(firstSeconds ?? 0))-\(Self.clock(clock)) " + Self.describe(whole)
             + String(format: " (%.1f%%)", 100 * whole.secondsOver / whole.seconds) + "; \(summary)")
    }

    private func closeMinute() {
        defer { minute = Span(loudness: Self.loudness(sampleRate: sampleRate, layout: &layout)) }
        guard let index = minuteIndex, minute.seconds > 0 else { return }
        emit("[AudioShaping] levels \(Self.clock(Double(index) * 60)) " + Self.describe(minute))
        whole.absorb(minute)
    }

    private static func describe(_ span: Span) -> String {
        let loudness = span.loudness.integratedLUFS.map { String(format: "%.1f LUFS", $0) } ?? "silent"
        let peak = span.peak > 0 ? String(format: "%+.1f dBFS", 20 * log10(Double(span.peak))) : "silent"
        return String(format: "%.0f s: %@, peak %@, %.2f s over %.0f dBFS",
                      span.seconds, loudness, peak, span.secondsOver, AudioShapingGraph.ceilingDBFS)
    }

    /// A source time as h:mm:ss; anything not a plausible time reads as 0:00:00.
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00:00" }
        let total = Int(min(seconds, SourceTimestampBounds.maxPlausibleSeconds))
        return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }

    /// What `finish` measured, for tests.
    var totals: (seconds: Double, secondsOver: Double, peak: Float, lufs: Double?) {
        (whole.seconds, whole.secondsOver, whole.peak, whole.loudness.integratedLUFS)
    }
}
