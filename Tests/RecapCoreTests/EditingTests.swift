import Foundation
import Testing
@testable import RecapCore

func words(_ spec: [(String, Double, Double)]) -> Transcript {
    Transcript(words: spec.map { TranscriptWord(text: $0.0, start: $0.1, end: $0.2) })
}

@Suite struct EditDecisionListTests {
    @Test func keptSegmentsApplyTrimAndCuts() {
        let edl = EditDecisionList(
            duration: 60,
            trim: TimeRange(start: 2, end: 50),
            cuts: [TimeRange(start: 10, end: 12), TimeRange(start: 11, end: 15), TimeRange(start: 48, end: 70)]
        )
        #expect(edl.keptSegments == [TimeRange(start: 2, end: 10), TimeRange(start: 15, end: 48)])
        #expect(edl.editedDuration == 41)
    }

    @Test func timeMappingRoundTrips() {
        let edl = EditDecisionList(duration: 30, cuts: [TimeRange(start: 5, end: 10)])
        #expect(edl.editedTime(forRaw: 4) == 4)
        #expect(edl.editedTime(forRaw: 7) == nil)
        #expect(edl.editedTime(forRaw: 12) == 7)
        #expect(edl.rawTime(forEdited: 7) == 12)
        #expect(edl.rawTime(forEdited: 100) == 30)
    }

    @Test func noEditsKeepsEverything() {
        let edl = EditDecisionList(duration: 12.5)
        #expect(edl.keptSegments == [TimeRange(start: 0, end: 12.5)])
    }
}

@Suite struct FillerDetectorTests {
    let transcript = words([
        ("So", 0.5, 0.7), ("um,", 0.8, 1.1), ("this", 1.2, 1.4), ("is", 1.45, 1.6),
        ("the", 1.65, 1.8), ("demo.", 1.85, 2.2),
        ("Uh", 5.0, 5.3), ("next", 5.4, 5.7), ("you", 5.8, 5.9), ("know", 5.9, 6.1), ("slide.", 6.2, 6.6),
    ])

    @Test func findsFillersAndLongPauses() {
        let cuts = FillerDetector.detect(in: transcript, duration: 9, options: FillerOptions(fillerPhrases: ["you know"]))
        let fillers = cuts.filter { $0.reason == .filler }
        #expect(fillers.map(\.label) == ["um,", "Uh", "you know"])
        // "um," is cut from the end of "So" to the start of "this".
        #expect(fillers[0].range == TimeRange(start: 0.7, end: 1.2))

        let silences = cuts.filter { $0.reason == .silence }
        // Gap 2.2→5.0 shortened to 0.4s; trailing 6.6→9 cut to 0.2s after the last word.
        #expect(silences.contains { abs($0.range.start - 2.4) < 1e-9 && abs($0.range.end - 4.8) < 1e-9 })
        #expect(silences.contains { $0.range.end == 9 && abs($0.range.start - 6.8) < 1e-9 })
        // Leading 0.5s isn't over the 1s threshold.
        #expect(!silences.contains { $0.range.start == 0 })
    }

    @Test func respectsToggles() {
        let none = FillerDetector.detect(
            in: transcript, duration: 9, options: FillerOptions(removeFillers: false, removeSilences: false)
        )
        #expect(none.isEmpty)
    }

    @Test func transcriptRemapsOntoEditedTimeline() {
        let cuts = FillerDetector.detect(in: transcript, duration: 9).map(\.range)
        let edl = EditDecisionList(duration: 9, cuts: cuts)
        let remapped = transcript.remapped(to: edl)
        #expect(remapped.plainText == "So this is the demo. next you know slide.")
        // Times stay monotonic and within the edited duration.
        let starts = remapped.words.map(\.start)
        #expect(starts == starts.sorted())
        #expect(remapped.words.last!.end <= edl.editedDuration + 1e-9)
    }

    @Test func segmentsSplitOnSentencesAndPauses() {
        let segs = transcript.segments()
        #expect(segs.map(\.text) == ["So um, this is the demo.", "Uh next you know slide."])
        #expect(transcript.timestampedText().hasPrefix("[0:00] So um,"))
    }
}

@Suite struct ScriptAlignerTests {
    let script = """
    Hi team — quick walkthrough of the new onboarding flow. First, the welcome screen \
    now asks for your role. Then we pre-fill the workspace settings based on that role. \
    Finally, the checklist on the right tracks setup progress.
    """

    @Test func followsSpeechThroughScript() {
        var a = ScriptAligner(script: script)
        #expect(a.update(recognized: "hi") == 1)
        a.update(recognized: "hi team quick walkthrough")
        #expect(a.position > 0 && a.scriptTokens[a.position - 1] == "walkthrough")
        a.update(recognized: "hi team quick walkthrough of the new onboarding flow first the welcome")
        #expect(a.scriptTokens[a.position - 1] == "welcome")
    }

    @Test func toleratesRecognitionErrors() {
        var a = ScriptAligner(script: script)
        a.update(recognized: "hi team quick walk through of the new on boarding flow")
        #expect(a.position > 0 && a.scriptTokens[a.position - 1] == "flow")
        a.update(recognized: "first the welcome screen now ask four your roll")
        #expect(a.scriptTokens[a.position - 1] == "role")
    }

    @Test func holdsPositionWhenOffScript() {
        var a = ScriptAligner(script: script)
        a.update(recognized: "hi team quick walkthrough of the new onboarding flow")
        let before = a.position
        a.update(recognized: "oh sorry let me grab some water real quick")
        #expect(a.position == before)
        // A lone common word mustn't teleport the prompter.
        a.update(recognized: "the")
        #expect(a.position <= before + 3)
        a.update(recognized: "okay first the welcome screen now asks")
        #expect(a.scriptTokens[a.position - 1] == "asks")
    }

    @Test func tokenRangesAlignWithTokens() {
        let ranges = ScriptAligner.tokenRanges(in: script)
        let a = ScriptAligner(script: script)
        #expect(ranges.count == a.scriptTokens.count)
        #expect(TextNormalizer.normalize(String(script[ranges[2]])) == a.scriptTokens[2])
    }
}
