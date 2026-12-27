import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import RecapCore

@Suite struct OutputSpecTests {
    @Test func fitsInsideTheBoxWithoutUpscaling() {
        // 4K landscape screen recording → 1080p for YouTube.
        let yt = OutputSpec.make(for: .youtube, quality: .high, sourceSize: CGSize(width: 3840, height: 2160))
        #expect(yt.width == 1920 && yt.height == 1080)
        #expect(abs(yt.videoBitrate - 9_953_280) < 10)   // ≈ 10 Mbps

        // Vertical stays vertical (the old 1920×1080 export preset shrank it).
        let shorts = OutputSpec.make(for: .shorts, quality: .standard, sourceSize: CGSize(width: 1080, height: 1920))
        #expect(shorts.width == 1080 && shorts.height == 1920)

        // Best on YouTube is 1440p, even from a 1080p recording (YouTube
        // treats 1440p uploads better). Nothing else is ever enlarged.
        let hd = CGSize(width: 1920, height: 1080)
        #expect(OutputSpec.make(for: .youtube, quality: .best, sourceSize: hd).height == 1440)
        #expect(OutputSpec.make(for: .youtube, quality: .high, sourceSize: hd).height == 1080)
        #expect(OutputSpec.make(for: .linkedIn, quality: .best, sourceSize: hd).height == 1080)
        #expect(OutputSpec.make(for: .youtube, quality: .best, sourceSize: CGSize(width: 1280, height: 720)).height == 720)
        #expect(OutputSpec.make(for: .shorts, quality: .best, sourceSize: CGSize(width: 1080, height: 1920)).height == 1920)
        let best = OutputSpec.make(for: .youtube, quality: .best, sourceSize: CGSize(width: 5120, height: 2880))
        #expect(best.width == 2560 && best.height == 1440)
        let small = OutputSpec.make(for: .x, quality: .best, sourceSize: CGSize(width: 607, height: 1080))
        #expect(small.width == 606 && small.height == 1080)  // even dimensions

        // Chat is the small one.
        let chat = OutputSpec.make(for: .chat, quality: .best, sourceSize: CGSize(width: 1920, height: 1080))
        #expect(chat.videoBitrate < yt.videoBitrate)
        #expect(chat.estimatedBytes(duration: 60) > 0)
    }

    @Test func platformWarnings() {
        let landscape = CGSize(width: 1920, height: 1080), vertical = CGSize(width: 1080, height: 1920)
        #expect(OutputSpec.warnings(for: .shorts, sourceSize: landscape, duration: 30, estimatedBytes: 0).count == 1)
        #expect(OutputSpec.warnings(for: .shorts, sourceSize: vertical, duration: 30, estimatedBytes: 0).isEmpty)
        #expect(OutputSpec.warnings(for: .shorts, sourceSize: vertical, duration: 200, estimatedBytes: 0).first?.contains("3 min") == true)
        #expect(OutputSpec.warnings(for: .x, sourceSize: landscape, duration: 150, estimatedBytes: 600_000_000).count == 2)
        #expect(OutputSpec.warnings(for: .linkedIn, sourceSize: landscape, duration: 600, estimatedBytes: 0).isEmpty)
    }

    @Test func aspects() {
        #expect(VideoAspect.matching(CGSize(width: 1214, height: 2160)) == .vertical)
        #expect(VideoAspect.matching(CGSize(width: 1920, height: 1080)) == .landscape)
        #expect(VideoAspect.matching(CGSize(width: 1000, height: 700)) == nil)
        for a in VideoAspect.allCases {
            let s = a.outputSize
            #expect(abs(Double(s.width / s.height) - a.ratio) < 0.01)
        }
    }
}

@Suite struct FramingTests {
    let frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    @Test func verticalCropFollowsTheFace() {
        let centered = StudioFraming.crop(frame: frame, ratio: 9.0 / 16.0, focus: nil)
        #expect(abs(centered.height - 1080) < 0.01 && abs(centered.width - 607.5) < 0.01)
        #expect(abs(centered.midX - 960) < 0.01)

        let left = StudioFraming.crop(frame: frame, ratio: 9.0 / 16.0, focus: CGPoint(x: 500, y: 700))
        #expect(abs(left.midX - 500) < 0.01)
        // Stays inside the frame when the face is near an edge.
        let edge = StudioFraming.crop(frame: frame, ratio: 9.0 / 16.0, focus: CGPoint(x: 50, y: 700))
        #expect(edge.minX == 0)
        // Same aspect as the camera: the whole frame.
        #expect(StudioFraming.crop(frame: frame, ratio: 16.0 / 9.0, focus: CGPoint(x: 100, y: 100)) == frame)
    }

    @Test func easingGlidesAndIgnoresJitter() {
        let a = CGRect(x: 0, y: 0, width: 600, height: 1080)
        let b = CGRect(x: 400, y: 0, width: 600, height: 1080)
        let half = StudioFraming.ease(a, toward: b, amount: 0.5)
        #expect(half.minX == 200)
        let tiny = CGRect(x: 5, y: 0, width: 600, height: 1080)
        #expect(StudioFraming.ease(a, toward: tiny, amount: 0.5) == a)
    }
}

@Suite struct CameraEffectsTests {
    /// Brightness after auto mode has settled on a picture this bright.
    private func settled(_ luma: Double, isFace: Bool = true) -> (ev: Double, result: Double) {
        var auto = ExposureController()
        for _ in 0..<120 { auto.update(luma: luma, isFace: isFace, mode: .auto) }
        return (auto.ev, LowLightCurve.apply(luma, ev: auto.ev))
    }

    @Test func autoLeavesNormalRoomsAloneAndLiftsDarkOnes() {
        // A normally exposed face is 0.45–0.65 as displayed: no change at all.
        for luma in [0.42, 0.5, 0.65, 0.9] { #expect(settled(luma).ev == 0) }
        #expect(settled(0.32, isFace: false).ev == 0)
        // A dim face comes up to the target, not past it.
        let dim = settled(0.25)
        #expect(dim.ev > 1 && abs(dim.result - ExposureController.faceTarget) < 0.01)
        // Very dark is capped, so noise isn't blown up without limit.
        #expect(settled(0.05).ev <= ExposureController.maxEV)
        #expect(settled(0.05).ev > 1.95)

        var manual = ExposureController()
        #expect(manual.update(luma: 0.9, mode: .manual(0.5)) == 1)
        #expect(manual.noise == 0.5)
        #expect(manual.update(luma: 0.1, mode: .off) == 0)
    }

    @Test func lowLightCurveKeepsBlackAndWhite() {
        let t = LowLightCurve.table(ev: 1.5)
        #expect(t.count == 256 && abs(t[0]) < 1e-6 && abs(t[255] - 1) < 1e-5)
        #expect(zip(t, t.dropFirst()).allSatisfy { $0 < $1 })          // never flattens detail
        #expect(LowLightCurve.apply(0.95, ev: 1.5) < 1)                // highlights aren't clipped
        #expect(abs(LowLightCurve.apply(0.37, ev: 0) - 0.37) < 1e-9)   // no boost, no change
    }

    @Test func picksTheSharpestSmoothCameraMode() {
        // A typical cheap webcam: big modes that crawl, and a proper 1080p30.
        let formats = [
            CameraFormat(width: 640, height: 480, maxFrameRate: 30),
            CameraFormat(width: 1280, height: 720, maxFrameRate: 30),
            CameraFormat(width: 1920, height: 1080, maxFrameRate: 5),
            CameraFormat(width: 1920, height: 1080, maxFrameRate: 30),
            CameraFormat(width: 2592, height: 1944, maxFrameRate: 2),
        ]
        #expect(CameraFormat.best(of: formats) == 3)
        // 1440p and 4K are used when they're smooth.
        #expect(CameraFormat.best(of: formats + [CameraFormat(width: 2560, height: 1440, maxFrameRate: 30)]) == 5)
        // The user's choice wins, if the camera has it.
        #expect(CameraFormat.best(of: formats, preferred: "1280×720") == 1)
        #expect(CameraFormat.best(of: formats, preferred: "3840×2160") == 3)
        #expect(CameraFormat.best(of: []) == nil)
        // Nothing reaches 24 fps: take the fastest.
        #expect(CameraFormat.best(of: [formats[2], formats[4]]) == 0)
    }

    @Test func originalsKeepQualityWithoutFillingTheDisk() {
        #expect(OutputSpec.captureBitrate(width: 1080, height: 1920, frameRate: 30) == 12_000_000)
        #expect((19_000_000...21_000_000).contains(OutputSpec.captureBitrate(width: 2560, height: 1440, frameRate: 30)))
        #expect(OutputSpec.captureBitrate(width: 3840, height: 2160, frameRate: 30) == 30_000_000)
    }

    @Test func slowMacsGiveUpGrainRemoval() {
        var fast = ProcessingBudget()
        for _ in 0..<500 { fast.record(milliseconds: 15) }
        // Slow moments now and then (opening a window, say) don't count.
        for i in 0..<500 { fast.record(milliseconds: i % 60 == 0 ? 90 : 15) }
        #expect(fast.allowsGrainRemoval)

        var slow = ProcessingBudget()
        for _ in 0..<60 { slow.record(milliseconds: 45) }
        #expect(!slow.allowsGrainRemoval)
        // It doesn't flip back and forth while recording.
        for _ in 0..<500 { slow.record(milliseconds: 15) }
        #expect(!slow.allowsGrainRemoval)
    }

    @Test func effectsRoundTripAndTolerateUnknownKeys() throws {
        var e = CameraEffects()
        e.background = .gradient(index: 2)
        e.touchUp = 0.4
        e.lowLight = .manual(0.3)
        e.look = .warm
        let data = try JSONEncoder().encode(e)
        #expect(try JSONDecoder().decode(CameraEffects.self, from: data) == e)

        let partial = try JSONDecoder().decode(CameraEffects.self, from: Data(#"{"touchUp":0.7,"futureThing":1}"#.utf8))
        #expect(partial.touchUp == 0.7 && partial.lowLight == .auto && partial.background == .none)

        var settings = RecapSettings()
        settings.cameraEffects = e
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recap-fx-\(UUID().uuidString).json")
        try SettingsStore(url: url).save(settings)
        #expect(SettingsStore(url: url).load().cameraEffects == e)
    }
}

@Suite struct SubtitleTests {
    let transcript = words([
        ("Hey", 0.0, 0.3), ("everyone.", 0.35, 0.8),
        ("Today", 1.0, 1.3), ("I'll", 1.35, 1.5), ("show", 1.55, 1.8), ("you", 1.85, 1.95),
        ("um", 2.0, 2.3), ("three", 2.4, 2.7), ("quick", 2.75, 3.0), ("tips", 3.05, 3.4),
        ("for", 5.0, 5.2), ("better", 5.25, 5.6), ("videos.", 5.65, 6.1),
    ])

    @Test func cuesSplitOnSentencesAndPauses() {
        let cues = Subtitles.cues(for: transcript)
        #expect(cues.map(\.text) == ["Hey everyone.", "Today I'll show you um three quick tips", "for better videos."])
        #expect(cues[0].start == 0 && cues[0].end == 0.8)
    }

    @Test func respectsEditsAndLineLength() {
        let edits = EditDecisionList(duration: 7, cuts: [TimeRange(start: 1.95, end: 2.4)])  // cut "um"
        let cues = Subtitles.cues(for: transcript, edits: edits, maxCharacters: 20)
        #expect(!cues.map(\.text).joined(separator: " ").contains("um"))
        #expect(cues.allSatisfy { $0.text.count <= 24 })
        for (a, b) in zip(cues, cues.dropFirst()) { #expect(a.end <= b.start) }
    }

    @Test func srtFormat() {
        let srt = Subtitles.srt(for: transcript)
        #expect(srt.hasPrefix("1\n00:00:00,000 --> 00:00:00,800\nHey everyone.\n\n2\n00:00:01,000 --> "))
        #expect(Subtitles.timestamp(3725.5) == "01:02:05,500")
    }
}
