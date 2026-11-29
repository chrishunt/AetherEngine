import Testing
import Foundation
import AetherLibavutil
@testable import AetherEngine

/// `AudioLevelMeter`: the level log of shaped audio, per minute of the source and per session.
@Suite("Audio level meter")
struct AudioLevelMeterTests {

    private static let rate: Int32 = 48_000

    /// Interleaved stereo, a 997 Hz sine at `amplitude` on both sides.
    private func tone(seconds: Double, amplitude: Float) -> [Float] {
        let frames = Int(seconds * Double(Self.rate))
        var out = [Float](repeating: 0, count: frames * 2)
        for f in 0..<frames {
            let v = amplitude * Float(sin(2 * .pi * 997 * Double(f) / Double(Self.rate)))
            out[2 * f] = v
            out[2 * f + 1] = v
        }
        return out
    }

    /// Runs `chunks` through a stereo meter in 1024-frame pieces, each stamped with its source time,
    /// and returns the meter and every line it logged.
    private func run(_ chunks: [(start: Double, samples: [Float])], timed: Bool = true) -> (AudioLevelMeter, [String]) {
        var lines: [String] = []
        var layout = AVChannelLayout()
        av_channel_layout_default(&layout, 2)
        defer { av_channel_layout_uninit(&layout) }
        let meter = AudioLevelMeter(sampleRate: Self.rate, layout: &layout, summary: "max 2 ch") { lines.append($0) }
        for chunk in chunks {
            let frames = chunk.samples.count / 2
            var f = 0
            while f < frames {
                let n = min(1024, frames - f)
                chunk.samples.withUnsafeBufferPointer { buf in
                    meter.measure(buf.baseAddress! + 2 * f, frames: n, channels: 2,
                                  seconds: timed ? chunk.start + Double(f) / Double(Self.rate) : nil)
                }
                f += n
            }
        }
        meter.finish()
        return (meter, lines)
    }

    @Test("a steady tone reads its loudness and peak, and nothing over the ceiling")
    func steadyTone() {
        let (meter, lines) = run([(0, tone(seconds: 10, amplitude: 0.1))])
        let t = meter.totals
        #expect(abs(t.seconds - 10) < 0.01)
        #expect(t.secondsOver == 0)
        #expect(abs(20 * log10(Double(t.peak)) - -20) < 0.1)
        // BS.1770: a 997 Hz sine on both fronts reads its peak level in LUFS.
        #expect(abs((t.lufs ?? 0) - -20) < 0.2, "loudness \(String(describing: t.lufs))")
        #expect(lines.last?.contains("0.00 s over -1 dBFS (0.0%); max 2 ch") == true, "\(lines)")
    }

    @Test("time above -1 dBFS is counted, and the peak says by how much")
    func overTheCeiling() {
        let (meter, _) = run([(0, tone(seconds: 4, amplitude: 0.1) + tone(seconds: 4, amplitude: 1.4))])
        let t = meter.totals
        // A sine at 1.4 sits above 0.891 for 1 - 2 asin(0.891 / 1.4) / pi, 56%, of every cycle: 2.25 s of 4.
        #expect(abs(t.secondsOver - 2.25) < 0.05, "over \(t.secondsOver) s")
        #expect(abs(20 * log10(Double(t.peak)) - 20 * log10(1.4)) < 0.1)
    }

    @Test("one line per minute of the source, stamped with the source's time, then the session")
    func perMinuteLines() {
        let (_, lines) = run([(3_590, tone(seconds: 75, amplitude: 0.1))])
        #expect(lines.count == 4, "\(lines)")
        guard lines.count == 4 else { return }
        #expect(lines[0].hasPrefix("[AudioShaping] levels 0:59:00 10 s: "), "\(lines[0])")
        #expect(lines[1].hasPrefix("[AudioShaping] levels 1:00:00 60 s: -"), "\(lines[1])")
        #expect(lines[1].contains("LUFS, peak -20.0 dBFS, 0.00 s over -1 dBFS"), "\(lines[1])")
        #expect(lines[2].hasPrefix("[AudioShaping] levels 1:01:00 5 s: "), "\(lines[2])")
        #expect(lines[3].hasPrefix("[AudioShaping] levels 0:59:50-1:01:05 75 s: "), "\(lines[3])")
    }

    @Test("a seek starts the minute it lands in; without times the clock runs on")
    func seeksAndUntimedChunks() {
        let (_, seeked) = run([(0, tone(seconds: 6, amplitude: 0.1)), (600, tone(seconds: 5, amplitude: 0.1))])
        #expect(seeked.map { String($0.prefix(29)) } == ["[AudioShaping] levels 0:00:00", "[AudioShaping] levels 0:10:00",
                                                        "[AudioShaping] levels 0:00:00"], "\(seeked)")
        let (_, untimed) = run([(0, tone(seconds: 65, amplitude: 0.1))], timed: false)
        #expect(untimed.count == 3 && untimed[1].hasPrefix("[AudioShaping] levels 0:01:00 5 s"), "\(untimed)")
    }

    @Test("silence reads as silent, and finishing twice logs once")
    func silenceAndFinish() {
        let (meter, lines) = run([(0, [Float](repeating: 0, count: 48_000 * 2))])
        #expect(lines.count == 2)
        #expect(lines[0].contains("silent, peak silent"), "\(lines[0])")
        meter.finish()
        #expect(lines.count == 2)
    }

    @Test("the session's loudness, summed from its minutes, matches one measurement of the whole")
    func sessionMatchesOneMeasurement() {
        let samples = tone(seconds: 60, amplitude: 0.05) + tone(seconds: 60, amplitude: 0.3)
            + tone(seconds: 30, amplitude: 0.1)
        let (meter, _) = run([(0, samples)])
        var layout = AVChannelLayout()
        av_channel_layout_default(&layout, 2)
        defer { av_channel_layout_uninit(&layout) }
        let reference = LoudnessNormalizer(targetLUFS: -36, maxGainDB: 0, sampleRate: Self.rate, layout: &layout)
        samples.withUnsafeBufferPointer { reference.measure($0.baseAddress!, frames: samples.count / 2) }
        let t = meter.totals
        #expect(abs((t.lufs ?? 0) - (reference.integratedLUFS ?? 99)) < 0.1,
                "summed \(String(describing: t.lufs)), measured whole \(String(describing: reference.integratedLUFS))")
        #expect(abs(t.seconds - 150) < 0.01)
        #expect(abs(20 * log10(Double(t.peak)) - 20 * log10(0.3)) < 0.1)
    }

    @Test("timestamps that jump back and forth fold into the minute in progress instead of a line per chunk")
    func jitterDoesNotFlood() {
        let chunk = tone(seconds: 1024.0 / 48_000, amplitude: 0.1)
        let chunks = (0..<1_000).map { (start: $0 % 2 == 0 ? 0.0 : 600.0, samples: chunk) }
        let (meter, lines) = run(chunks)
        // About 21 s of audio: a line per 5 s at most, and the session.
        #expect(lines.count <= 6, "\(lines.count) lines")
        #expect(abs(meter.totals.seconds - 1_000 * 1024.0 / 48_000) < 0.01)
    }

    @Test("an implausible time is ignored and never traps")
    func implausibleTimes() {
        #expect(AudioLevelMeter.clock(1e19) == "1111111:06:40")
        #expect(AudioLevelMeter.clock(-1e19) == "0:00:00")
        #expect(AudioLevelMeter.clock(.infinity) == "0:00:00")
        let (_, lines) = run([(1e19, tone(seconds: 1, amplitude: 0.1))])
        #expect(lines.count == 2 && lines[0].hasPrefix("[AudioShaping] levels 0:00:00 1 s"), "\(lines)")
    }
}
