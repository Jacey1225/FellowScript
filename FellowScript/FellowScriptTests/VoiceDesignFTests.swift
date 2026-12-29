// VoiceDesignFTests.swift -- task 20261204-voice-design-f. Design F "Stillness"
// on iOS: the pure rules (waveform validation, fallback, peak binning, ring and
// scrub geometry, level smoothing, swipe threshold), the wire meta, lenient
// decoding of the waveform, the temp-file sweep, and source pins for the
// wiring that cannot be exercised without a simulator and a microphone.
//
// Written without Xcode on the build server; compiled and run on the Mac
// (step 9, serialized). Nothing here touches the microphone or the network.
import XCTest
import SwiftUI
import Foundation
@testable import FellowScript

@MainActor
final class VoiceDesignFTests: XCTestCase {

    // MARK: Source helpers

    private func source(_ relative: String) throws -> String {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("FellowScript/\(relative)")
        return try String(contentsOf: file, encoding: .utf8)
    }

    // MARK: Waveform validation

    func test_valid_acceptsExactly48IntsInRange() {
        let ok = Array(repeating: 128, count: 48)
        XCTAssertEqual(FSVoiceWave.valid(ok), ok)
        XCTAssertEqual(FSVoiceWave.valid(Array(repeating: 0, count: 48))?.count, 48)
        XCTAssertEqual(FSVoiceWave.valid(Array(repeating: 255, count: 48))?.count, 48)
    }

    func test_valid_rejectsWrongLengthRangeAndNil() {
        XCTAssertNil(FSVoiceWave.valid(nil))
        XCTAssertNil(FSVoiceWave.valid([]))
        XCTAssertNil(FSVoiceWave.valid(Array(repeating: 10, count: 47)))
        XCTAssertNil(FSVoiceWave.valid(Array(repeating: 10, count: 49)))
        var high = Array(repeating: 10, count: 48); high[5] = 256
        XCTAssertNil(FSVoiceWave.valid(high))
        var low = Array(repeating: 10, count: 48); low[0] = -1
        XCTAssertNil(FSVoiceWave.valid(low))
    }

    // MARK: Fallback ring

    func test_fallback_isDeterministicPerSeed_andInRange() {
        let a = FSVoiceWave.fallback(seed: "message-1")
        XCTAssertEqual(a, FSVoiceWave.fallback(seed: "message-1"))
        XCTAssertNotEqual(a, FSVoiceWave.fallback(seed: "message-2"))
        XCTAssertEqual(a.count, FSVoiceWave.barCount)
        XCTAssertTrue(a.allSatisfy { (60...200).contains($0) }, "fallback stays in 60...200: \(a)")
        XCTAssertNotNil(FSVoiceWave.valid(a), "a fallback ring is itself a valid waveform")
    }

    func test_fallback_emptySeedStillProducesARing() {
        XCTAssertEqual(FSVoiceWave.fallback(seed: "").count, 48)
    }

    // MARK: Peak binning

    func test_bins_normalisesLoudestWindowTo255_andFloorsAt8() {
        // 96 samples: first half silent-ish, second half loud.
        let samples = Array(repeating: 0.01, count: 48) + Array(repeating: 0.5, count: 48)
        let bins = FSVoiceWave.bins(from: samples)
        XCTAssertEqual(bins?.count, 48)
        XCTAssertEqual(bins?.max(), 255)
        XCTAssertTrue(bins?.allSatisfy { $0 >= FSVoiceWave.floorValue && $0 <= 255 } ?? false)
        XCTAssertEqual(bins?.first, FSVoiceWave.floorValue, "a near-silent window still draws a short bar")
    }

    func test_bins_fewerSamplesThanBars_stillFills48() {
        let bins = FSVoiceWave.bins(from: [0.2, 0.9, 0.4])
        XCTAssertEqual(bins?.count, 48)
        XCTAssertEqual(bins?.max(), 255)
    }

    func test_bins_silenceAndEmptyGiveNil() {
        XCTAssertNil(FSVoiceWave.bins(from: []))
        XCTAssertNil(FSVoiceWave.bins(from: Array(repeating: 0, count: 200)))
    }

    func test_bins_resultIsAValidWireWaveform() {
        let samples = (0..<500).map { Double($0 % 37) / 37 }
        XCTAssertNotNil(FSVoiceWave.valid(FSVoiceWave.bins(from: samples)))
    }

    // MARK: Bar geometry

    func test_barLength_mapsRange() {
        XCTAssertEqual(FSVoiceWave.barLength(0, minLength: 6, maxLength: 28), 6, accuracy: 0.001)
        XCTAssertEqual(FSVoiceWave.barLength(255, minLength: 6, maxLength: 28), 28, accuracy: 0.001)
        XCTAssertEqual(FSVoiceWave.barLength(999, minLength: 6, maxLength: 28), 28, accuracy: 0.001, "clamped")
    }

    func test_playedBars_sweepLikeAClockHand() {
        XCTAssertEqual(FSVoiceWave.playedBars(progress: 0), 0)
        XCTAssertEqual(FSVoiceWave.playedBars(progress: 0.001), 1, "the bar under the hand is lit")
        XCTAssertEqual(FSVoiceWave.playedBars(progress: 0.5), 24)
        XCTAssertEqual(FSVoiceWave.playedBars(progress: 1), 48)
        XCTAssertEqual(FSVoiceWave.playedBars(progress: 7), 48)
        XCTAssertEqual(FSVoiceWave.playedBars(progress: .nan), 0)
    }

    // MARK: Angle scrub

    func test_fraction_isClockwiseFromTwelveOClock() {
        let c = CGPoint(x: 110, y: 110)
        XCTAssertEqual(FSVoiceWave.fraction(for: CGPoint(x: 110, y: 10), center: c), 0, accuracy: 0.001)       // 12
        XCTAssertEqual(FSVoiceWave.fraction(for: CGPoint(x: 210, y: 110), center: c), 0.25, accuracy: 0.001)   // 3
        XCTAssertEqual(FSVoiceWave.fraction(for: CGPoint(x: 110, y: 210), center: c), 0.5, accuracy: 0.001)    // 6
        XCTAssertEqual(FSVoiceWave.fraction(for: CGPoint(x: 10, y: 110), center: c), 0.75, accuracy: 0.001)    // 9
    }

    func test_fraction_slightlyLeftOfTwelveIsNearOne_notZero() {
        let f = FSVoiceWave.fraction(for: CGPoint(x: 100, y: 10), center: CGPoint(x: 110, y: 110))
        XCTAssertGreaterThan(f, 0.95)
        XCTAssertLessThanOrEqual(f, 1)
    }

    func test_scrubZone_isTheAnnulusAroundTheRing() {
        XCTAssertFalse(FSVoiceWave.inScrubZone(distance: 30), "the play button is excluded")
        XCTAssertTrue(FSVoiceWave.inScrubZone(distance: 44))
        XCTAssertTrue(FSVoiceWave.inScrubZone(distance: 92))
        XCTAssertTrue(FSVoiceWave.inScrubZone(distance: 110))
        XCTAssertFalse(FSVoiceWave.inScrubZone(distance: 111))
    }

    func test_stepped_clampsToTheTake() {
        XCTAssertEqual(FSVoiceWave.stepped(position: 3, by: -5, total: 42), 0)
        XCTAssertEqual(FSVoiceWave.stepped(position: 40, by: 5, total: 42), 42)
        XCTAssertEqual(FSVoiceWave.stepped(position: 10, by: 5, total: 42), 15)
    }

    func test_progress_guardsBadInput() {
        XCTAssertEqual(FSVoiceWave.progress(position: 5, total: 10), 0.5, accuracy: 0.0001)
        XCTAssertEqual(FSVoiceWave.progress(position: 5, total: nil), 0)
        XCTAssertEqual(FSVoiceWave.progress(position: 5, total: 0), 0)
        XCTAssertEqual(FSVoiceWave.progress(position: 50, total: 10), 1)
    }

    func test_actionRowWidths_splitOneToOnePointFour() {
        let w = VoiceActionRow.widths(total: 340, count: 2, spacing: 12)
        XCTAssertEqual(w.count, 2)
        XCTAssertEqual(w[0] + w[1] + 12, 340, accuracy: 0.001)
        XCTAssertEqual(w[1] / w[0], 1.4, accuracy: 0.001)
        XCTAssertEqual(VoiceActionRow.widths(total: 340, count: 1, spacing: 12), [340], "Discard alone fills the row")
    }

    // MARK: Level, rings, swipe

    func test_level_mapsMinus50ToZeroDb() {
        XCTAssertEqual(FSVoiceWave.level(fromPower: -160), 0)
        XCTAssertEqual(FSVoiceWave.level(fromPower: -50), 0, accuracy: 0.0001)
        XCTAssertEqual(FSVoiceWave.level(fromPower: -25), 0.5, accuracy: 0.0001)
        XCTAssertEqual(FSVoiceWave.level(fromPower: 0), 1, accuracy: 0.0001)
        XCTAssertEqual(FSVoiceWave.level(fromPower: .nan), 0)
    }

    func test_ringScale_outerRingsSwellLess() {
        let s = (0..<3).map { FSVoiceWave.ringScale(index: $0, level: 1) }
        XCTAssertEqual(s[0], 1.10, accuracy: 0.0001)
        XCTAssertEqual(s[1], 1.07, accuracy: 0.0001)
        XCTAssertEqual(s[2], 1.04, accuracy: 0.0001)
        XCTAssertEqual(FSVoiceWave.ringScale(index: 0, level: 0), 1)
        XCTAssertEqual(FSVoiceWave.ringOpacityBoost(level: 1), 0.1, accuracy: 0.0001)
    }

    func test_smoother_attackIsFasterThanRelease() {
        var rising = VoiceLevelSmoother()
        let up = rising.next(1, dt: 0.06)
        var falling = VoiceLevelSmoother()
        _ = falling.next(1, dt: 5)             // settle at ~1
        let down = 1 - falling.next(0, dt: 0.06)
        XCTAssertGreaterThan(up, down, "60 ms attack moves further than a 250 ms release in the same time")
        XCTAssertGreaterThan(up, 0.5)
        XCTAssertLessThan(down, 0.3)
    }

    func test_swipe_thresholds() {
        XCTAssertTrue(FSVoiceWave.shouldDiscardSwipe(translation: 130, predictedEnd: 130))
        XCTAssertFalse(FSVoiceWave.shouldDiscardSwipe(translation: 60, predictedEnd: 120))
        XCTAssertTrue(FSVoiceWave.shouldDiscardSwipe(translation: 60, predictedEnd: 500), "a fast flick counts")
        XCTAssertFalse(FSVoiceWave.shouldDiscardSwipe(translation: 10, predictedEnd: 900), "a tap-sized move never discards")
    }

    func test_secondsLeft_startsAtTheLastThirtySeconds() {
        XCTAssertNil(FSVoiceWave.secondsLeft(elapsed: 120))
        XCTAssertNil(FSVoiceWave.secondsLeft(elapsed: 269.9))
        XCTAssertEqual(FSVoiceWave.secondsLeft(elapsed: 271), 29)
        XCTAssertEqual(FSVoiceWave.secondsLeft(elapsed: 300), 0)
    }

    // MARK: Wire meta

    func test_outgoingMeta_includesWaveformOnlyWhenValid() {
        let bars = Array(repeating: 100, count: 48)
        let withBars = StagedAttachment(kind: .voice, contentType: FSVoice.contentType, durationMs: 14_000, waveform: bars)
        let meta = withBars.outgoingMeta
        XCTAssertEqual(meta["duration_ms"] as? Int, 14_000)
        XCTAssertEqual(meta["waveform"] as? [Int], bars)

        let none = StagedAttachment(kind: .voice, contentType: FSVoice.contentType, durationMs: 14_000)
        XCTAssertNil(none.outgoingMeta["waveform"])
        XCTAssertEqual(Set(none.outgoingMeta.keys), ["duration_ms"], "unchanged shape for a take with no peaks")

        let bad = StagedAttachment(kind: .voice, contentType: FSVoice.contentType, durationMs: 14_000,
                                   waveform: Array(repeating: 100, count: 12))
        XCTAssertNil(bad.outgoingMeta["waveform"], "a wrong-length array is never sent")
    }

    // MARK: Lenient decode

    private func decodeMeta(_ json: String) throws -> FSAttachmentMeta {
        try JSONDecoder().decode(FSAttachmentMeta.self, from: Data(json.utf8))
    }

    func test_decode_validWaveform() throws {
        let bars = Array(repeating: 77, count: 48)
        let list = bars.map(String.init).joined(separator: ",")
        let meta = try decodeMeta("{\"duration_ms\": 9000, \"waveform\": [\(list)]}")
        XCTAssertEqual(meta.durationMs, 9000)
        XCTAssertEqual(meta.waveform?.valid, bars)
    }

    func test_decode_oldMessageHasNoWaveform() throws {
        let meta = try decodeMeta("{\"duration_ms\": 9000}")
        XCTAssertNil(meta.waveform)
    }

    func test_decode_badWaveformNeverFailsTheMessage() throws {
        for bad in ["\"nope\"", "[1, 2, 3]", "[\"a\", \"b\"]", "[1.5, 2.5]", "{\"x\": 1}", "null"] {
            let meta = try decodeMeta("{\"duration_ms\": 9000, \"waveform\": \(bad)}")
            XCTAssertEqual(meta.durationMs, 9000, "duration survives a bad waveform: \(bad)")
            XCTAssertNil(meta.waveform?.valid, "bad waveform is ignored: \(bad)")
        }
    }

    func test_waveform_roundTripsThroughEncoding() throws {
        let bars = (0..<48).map { $0 * 5 }
        let meta = FSAttachmentMeta(durationMs: 1000, waveform: FSWaveform(bars))
        let data = try JSONEncoder().encode(meta)
        XCTAssertEqual(try JSONDecoder().decode(FSAttachmentMeta.self, from: data).waveform?.valid, bars)
    }

    func test_fsWaveformInit_rejectsInvalid() {
        XCTAssertNil(FSWaveform(nil))
        XCTAssertNil(FSWaveform([1, 2, 3]))
        XCTAssertNotNil(FSWaveform(Array(repeating: 1, count: 48)))
    }

    // MARK: Temp-directory audio cleanup

    func test_sweepStaleRecordings_removesOnlyOldM4A() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voice-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("old.m4a")
        let fresh = dir.appendingPathComponent("fresh.m4a")
        let other = dir.appendingPathComponent("keep.txt")
        for url in [old, fresh, other] { try Data([1]).write(to: url) }
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-48 * 3600)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: fresh.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-48 * 3600)], ofItemAtPath: other.path)

        let removed = VoiceFiles.sweepStaleRecordings(in: dir, olderThan: 24 * 3600, now: now)

        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), "a recent take is kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "only .m4a takes are swept")
    }

    func test_sweepStaleRecordings_missingDirectoryIsHarmless() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID().uuidString)")
        XCTAssertEqual(VoiceFiles.sweepStaleRecordings(in: missing), 0)
    }

    // MARK: Orb and review text rules

    func test_timeText_restingAndStarted() {
        XCTAssertEqual(VoicePlayUI.timeText(position: 0, total: 14, status: .idle), "0:14")
        XCTAssertEqual(VoicePlayUI.timeText(position: 5, total: 14, status: .paused), "0:05 / 0:14")
        XCTAssertEqual(VoicePlayUI.timeText(position: 0, total: nil, status: .idle), "--:--")
    }

    func test_playLabels_andSeekValue() {
        XCTAssertEqual(VoicePlayUI.label(.idle, total: 42), "Play voice message, 42 seconds")
        XCTAssertEqual(VoicePlayUI.label(.playing, total: 42), "Pause voice message")
        XCTAssertEqual(VoicePlayUI.label(.failed("x"), total: 42), "Retry voice message")
        XCTAssertEqual(VoicePlayUI.seekValue(position: 12, total: 42), "12 seconds of 42 seconds")
        XCTAssertEqual(VoicePlayUI.seekValue(position: 0, total: nil), "Duration unknown")
        XCTAssertEqual(VoicePlayUI.icon(.failed("x")), "arrow.clockwise")
    }

    // MARK: Source pins: style rules

    func test_voiceGold_isOneAliasOfTheThemeToken() throws {
        let style = try source("Chat/VoiceFStyle.swift")
        XCTAssertTrue(style.contains("static let voiceGold = Theme.gold"))
        XCTAssertEqual(style.components(separatedBy: "static let voiceGold").count - 1, 1, "exactly one alias")
        XCTAssertFalse(style.contains("FFB000"), "no one-off colour until Jacey decides")
    }

    func test_newVoiceViews_areFlat_noGradientShadowOrGlow() throws {
        for file in ["VoiceRecorderScreen", "VoiceReviewScreen", "VoiceOrbView", "VoiceRingShape"] {
            let src = try source("Chat/\(file).swift")
            XCTAssertFalse(src.contains("goldGradient"), "\(file): no gradient on voice controls")
            XCTAssertFalse(src.contains(".shadow("), "\(file): no shadow")
            XCTAssertFalse(src.contains(".blur("), "\(file): no blur or halo")
            XCTAssertFalse(src.contains("topEdgeHighlight"), "\(file): no glow edge")
            XCTAssertFalse(src.contains("LinearGradient"), "\(file): flat fills only")
            XCTAssertTrue(src.contains("voiceGold"), "\(file): uses the one gold alias")
            XCTAssertFalse(src.contains("Theme.gold"), "\(file): reaches gold only through voiceGold")
        }
    }

    // MARK: Source pins: wiring

    func test_recorderScreen_discardPaths_andFocus() throws {
        let src = try source("Chat/VoiceRecorderScreen.swift")
        XCTAssertTrue(src.contains("VoiceCloseButton(label: \"Close recorder\") { recorder.discard() }"))
        XCTAssertTrue(src.contains("FSVoiceWave.shouldDiscardSwipe"))
        XCTAssertTrue(src.contains(".accessibilityAction(.escape)"), "a non-gesture VoiceOver way out besides the X")
        XCTAssertTrue(src.contains("Say what's on your heart"))
        XCTAssertTrue(src.contains("Swipe down to discard"))
        XCTAssertTrue(src.contains("accessibilityLabel(\"Stop recording\")"))
        XCTAssertTrue(src.contains("accessibilityFocused($stopFocused)"), "recorder focus starts on Stop")
        XCTAssertTrue(src.contains("accessibilityReduceMotion"))
        XCTAssertTrue(src.contains(".accessibilityHidden(true)   // the level is never announced"))
    }

    func test_reviewScreen_scrubKeepsPlayFocused_andNeverFocusesSend() throws {
        let src = try source("Chat/VoiceReviewScreen.swift")
        XCTAssertTrue(src.contains("accessibilityFocused($playFocused)"))
        XCTAssertFalse(src.contains("sendFocused"))
        XCTAssertTrue(src.contains("highPriorityGesture"))
        XCTAssertTrue(src.contains("VoiceAnnulus(inner: VoiceFSize.scrubInner, outer: VoiceFSize.scrubOuter), eoFill: true"))
        XCTAssertTrue(src.contains("accessibilityAdjustableAction"))
        XCTAssertTrue(src.contains("accessibilityLabel(\"Seek\")"))
        XCTAssertTrue(src.contains("\"Discard recording\""))
        XCTAssertTrue(src.contains("Retry sending voice message"))
        XCTAssertTrue(src.contains("if recorder.canRetry { sendButton }"), "too large: Discard only")
    }

    func test_orb_isOneRoundTapTarget_withAdjustableSeek_andNoScrubGesture() throws {
        let src = try source("Chat/VoiceOrbView.swift")
        XCTAssertFalse(src.contains("DragGesture"), "the orb never scrubs by drag (long-press, swipe-to-reply, scroll stay free)")
        XCTAssertTrue(src.contains("accessibilityAdjustableAction"))
        XCTAssertTrue(src.contains(".contentShape(Circle())"))
        XCTAssertTrue(src.contains("VoiceFSize.orbMaxScale"))
        XCTAssertTrue(src.contains("Not sent"))
        XCTAssertTrue(src.contains("Sending"))
        XCTAssertTrue(src.contains("FSVoice.Copy.removed"))
    }

    func test_bubbleChrome_isDroppedForVoice_andKeptContainForVoiceOver() throws {
        let row = try source("Chat/MessageGroupRow.swift")
        XCTAssertTrue(row.contains("let isVoice = message.attachmentKindEnum == .voice"))
        XCTAssertTrue(row.contains("if !isVoice {\n                Color.clear.noteCardSurface("), "no bubble behind the orb")
        XCTAssertTrue(row.contains(".fsBubbleAccessibility(isVoice: message.attachmentKindEnum == .voice"))
        let views = try source("Chat/VoiceMessageViews.swift")
        XCTAssertTrue(views.contains("accessibilityElement(children: .contain).accessibilityLabel(label)"))
    }

    func test_composerPresentsTheCover_andOldPresentationIsGone() throws {
        let views = try source("Chat/VoiceMessageViews.swift")
        XCTAssertTrue(views.contains(".fullScreenCover(isPresented:"))
        XCTAssertTrue(views.contains(".interactiveDismissDisabled(true)"))
        XCTAssertFalse(views.contains("struct VoicePlayerView"))
        XCTAssertFalse(views.contains("struct VoiceScrubber"))
        XCTAssertFalse(views.contains("struct VoiceRecorderBar"))
        let thread = try source("Chat/ChatThreadView.swift")
        XCTAssertFalse(thread.contains("VoiceRecorderBar"))
        XCTAssertTrue(thread.contains("onSend: sendVoiceMessage"))
        XCTAssertTrue(thread.contains("VoiceMicButton(action: startVoiceRecording)"), "mic placement unchanged")
        let attachments = try source("Chat/MessageAttachments.swift")
        XCTAssertTrue(attachments.contains("VoiceOrbView("))
    }

    func test_dismissedMidUpload_usesTheAppLevelBanner() throws {
        let views = try source("Chat/VoiceMessageViews.swift")
        XCTAssertTrue(views.contains("VoiceNoticeCenter.shared.show(FSVoice.Copy.notSent)"))
        XCTAssertTrue(views.contains(".onDisappear { coverGone() }"))
        let content = try source("ContentView.swift")
        XCTAssertTrue(content.contains(".modifier(VoiceNoticeBanner())"), "the banner lives above the chat, so it outlives it")
    }

    func test_recorderModel_metersAndSendsPeaks_withoutGatingRecording() throws {
        let model = try source("Chat/VoiceRecorderModel.swift")
        XCTAssertTrue(model.contains("r.isMeteringEnabled = true"))
        XCTAssertTrue(model.contains("FSVoiceWave.bins(from: peakSamples)"))
        XCTAssertTrue(model.contains("waveform: current.waveform"))
        XCTAssertTrue(model.contains("VoiceFiles.sweepStaleRecordings()"))
        XCTAssertFalse(model.contains("try r.updateMeters"), "metering is non-throwing and never gates recording")
    }

    func test_audioSession_usesNonDeprecatedBluetoothOption() throws {
        let coordinator = try source("Chat/VoiceAudioCoordinator.swift")
        XCTAssertTrue(coordinator.contains(".allowBluetoothHFP"))
        XCTAssertFalse(coordinator.contains(".allowBluetooth]"), "the deprecated spelling is gone")
    }

    func test_disconnectOnDisappear_skippedOnlyWhileTheRecorderCoverIsUp() throws {
        XCTAssertTrue(FSVoice.shouldDisconnectOnDisappear(recorderActive: false))
        XCTAssertFalse(FSVoice.shouldDisconnectOnDisappear(recorderActive: true))
        let thread = try source("Chat/ChatThreadView.swift")
        XCTAssertTrue(thread.contains(".onDisappear { if FSVoice.shouldDisconnectOnDisappear(recorderActive: voice.isActive) { vm.disconnect() } }"))
    }

    func test_networkLayer_stillInItsOwnFile() throws {
        let net = try source("Services/NetworkService+Voice.swift")
        XCTAssertTrue(net.contains("func fetchVoiceURL"))
        XCTAssertTrue(net.contains("func reportMessage"))
    }

    func test_newFilesAreInTheSynchronizedFolder() throws {
        // The target uses file-system synchronized groups (objectVersion 77), so
        // a new .swift file under FellowScript/ joins the app target by being
        // there; there is no per-file entry to forget.
        let pbx = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("FellowScript.xcodeproj/project.pbxproj")
        let text = try String(contentsOf: pbx, encoding: .utf8)
        XCTAssertTrue(text.contains("PBXFileSystemSynchronizedRootGroup"))
        for name in ["VoiceFStyle", "VoiceRingShape", "VoiceRecorderScreen", "VoiceReviewScreen", "VoiceOrbView"] {
            let file = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("FellowScript/Chat/\(name).swift")
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), name)
        }
    }
}
