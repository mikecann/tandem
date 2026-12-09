import XCTest
@testable import TandemCore
@testable import TandemRender

final class SourcePrivacyTimingTests: XCTestCase {
    let media = MediaItem(id: "med_timing", path: "timing.mov", kind: .video, role: .screen, duration: t(4), frameRate: .fps30)

    func testFastBoundarySlicesContainOneActualSourceSample() throws {
        let samples = (0..<8).map { Time.frames(Int64($0), at: FrameRate(2000)) }
        let timing = SourcePrivacyTiming(samples)
        let available = TimeRange(start: .zero, end: t(0.004))
        let first = try XCTUnwrap(timing.slice(at: .zero, within: available))
        let last = try XCTUnwrap(timing.slice(at: available.end - Time(flicks: 1), within: available))
        XCTAssertEqual(first, TimeRange(start: .zero, end: t(0.0005)))
        XCTAssertEqual(last, TimeRange(start: t(0.0035), end: t(0.004)))
        XCTAssertEqual(samples.filter(first.contains), [.zero])
        XCTAssertEqual(samples.filter(last.contains), [t(0.0035)])
    }

    func testAmbiguousSourceSlicesRetainTheConservativeRenderFallback() {
        let tables: [[Time]?] = [nil, [], [t(-1), .zero], [.zero, .zero], [t(1), .zero]]
        for times in tables {
            let timing = SourcePrivacyTiming(times)
            XCTAssertTrue(timing.protectsEveryFrame)
            XCTAssertNil(timing.slice(at: .zero, within: TimeRange(start: .zero, end: t(1))))
        }
    }

    func testDroppedSamplesExtendProtectionToTheActualDisplayedFrame() {
        let timing = SourcePrivacyTiming.samples([t(29.0 / 30), t(31.0 / 30), t(32.0 / 30)])
        let ranges = timing.expanding([TimeRange(start: t(1), end: t(1.04))], media: media, frame: FrameRate.fps30.frameDuration)
        XCTAssertEqual(timing.source(at: t(1.01), delay: .zero), t(29.0 / 30))
        XCTAssertEqual(timing.source(at: t(0.98), delay: .zero), t(29.0 / 30))
        XCTAssertTrue(ranges.contains { $0.contains(t(29.0 / 30)) })
    }

    func testReadsOutsideTheFilesSamplesStillProtectItsHeldBoundaryFrame() {
        let timing = SourcePrivacyTiming.samples([t(0.77), t(1), t(1.2)])
        for range in [TimeRange(start: .zero, end: t(0.01)), TimeRange(start: t(5), end: t(5.1))] {
            let expanded = timing.expanding([range], media: media, frame: FrameRate.fps30.frameDuration)
            let shown = timing.source(at: range.start, delay: .zero)!
            XCTAssertTrue(expanded.contains { $0.contains(shown) })
        }
    }

    func testAnExactSampleBoundaryDoesNotIncludeTheFollowingFrame() {
        let timing = SourcePrivacyTiming.samples((0..<120).map { Time.frames(Int64($0), at: .fps30) })
        let range = TimeRange(start: t(1), end: t(2))
        XCTAssertEqual(timing.expanding([range], media: media, frame: FrameRate.fps30.frameDuration), [range])
        XCTAssertFalse(range.contains(timing.source(at: t(2), delay: .zero)!))
    }

    func testDuplicateInitialTimestampsCannotExcludeAHeldBoundaryFrame() {
        let timing = SourcePrivacyTiming.samples([t(0.77), t(0.77), t(1)])
        let ranges = timing.expanding([TimeRange(start: .zero, end: t(0.01))], media: media, frame: FrameRate.fps30.frameDuration)
        let shown = timing.source(at: t(0.9), delay: .zero)!
        XCTAssertTrue(ranges.contains { $0.contains(shown) })
    }

    /// A picture at another speed goes on just late enough in its file that
    /// its frames land inside the file frames they show, not on their
    /// starts, where a reader shows the frame before. At 1.5x a 30 fps file
    /// in a 30 fps project lands on a start every other frame, and the
    /// smallest lead clears them all; a 29.97 fps file lands all over its
    /// frames, so a lead may not clear every one, and any left near an
    /// edge are the compositor's to decode.
    func testAPictureAtAnotherSpeedLandsInsideItsFileFrames() {
        func landing(_ fileRate: FrameRate, speed: Double) -> (lead: Time, near: Int) {
            let timing = SourcePrivacyTiming((0..<150).map { Time(flicks: Int64($0) * fileRate.frameDuration.flicks) })
            let segment = PlannedSegment(clipID: "clip_a", mediaID: "med_a", role: .picture, timeline: TimeRange(start: .zero, end: t(2)), sourceStart: .zero, speed: speed, freeze: false)
            let lead = CompositionAssembler.speedLead(for: segment, timing: timing, frameDuration: FrameRate.fps30.frameDuration)
            let placement = CompositionAssembler.SpeedPlacement(timeline: segment.timeline, sourceStart: .zero, speed: speed, lead: lead, timing: timing)
            let near = (0..<60).filter { !placement.landsInside(at: Time.frames(Int64($0), at: .fps30)) }.count
            return (lead, near)
        }
        XCTAssertEqual(landing(.fps30, speed: 1.5).lead, CompositionAssembler.speedMargin)
        XCTAssertEqual(landing(.fps30, speed: 1.5).near, 0)
        XCTAssertEqual(landing(.fps30, speed: 0.75).near, 0)
        let ntsc = landing(FrameRate(30000, 1001), speed: 1.5)
        XCTAssertLessThanOrEqual(ntsc.near, 3)
        XCTAssertEqual(landing(.fps30, speed: 1).lead, .zero)
    }
}
