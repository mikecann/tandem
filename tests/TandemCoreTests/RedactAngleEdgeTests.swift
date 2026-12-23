import XCTest
@testable import TandemCore

/// `redact` on the angles of one take. Redacting the first file cuts every
/// linked angle at that file's frames, which land partway through the
/// frames of an angle synced at another point. Redacting that angle then
/// found its edge already cut, left it splitting a frame, and showing the
/// angle there was refused for good (sf-dev-nicolas, 23 Dec 2026).
final class RedactAngleEdgeTests: XCTestCase {
    private static let ntsc = FrameRate(30000, 1001)
    private static let rect = Rect(x: 0.16, y: 0, width: 0.54, height: 0.66)
    private static let hidden = TimeRange(start: t(129.40), end: t(205.41))

    /// A wide camera take at 0 with a screen recording and a close-up
    /// synced to it, off, as `tandem sync` leaves them.
    private func take(screenAt: Double = 22.595, closeAt: Double = 115.474,
                      screenRate: FrameRate = .fps30, closeRate: FrameRate = ntsc) throws -> ProjectCoordinator {
        func item(_ id: String, _ role: MediaRole, offset: Double, rate: FrameRate) -> MediaItem {
            MediaItem(id: id, path: "\(id).mov", kind: .video, role: role, takeID: "take1", takeOffset: t(offset),
                      duration: t(900), frameRate: rate, width: 3840, height: 2560, hasVideo: true)
        }
        var project = Project.standard(name: "Angles")
        project.settings.frameRate = Self.ntsc
        project.media = [item("med_wide", .camera, offset: 200, rate: Self.ntsc),
                         item("med_screen", .screen, offset: 200 - screenAt, rate: screenRate),
                         item("med_close", .camera, offset: 200 - closeAt, rate: closeRate)]
        let c = ProjectCoordinator(project: project)
        try c.run("Take", .placeMedia(mediaIDs: ["med_wide"], at: .zero, duration: t(700)))
        try c.run("Sync", .placeSynced(mediaID: "med_close"))
        try c.run("Sync", .placeSynced(mediaID: "med_screen"))
        return c
    }

    private func pictures(_ media: String, in p: Project) -> [Clip] {
        p.videoTracks.flatMap(\.clips).filter { $0.mediaID == media && !$0.isRedaction }
    }

    private func track(_ media: String, in p: Project) throws -> String {
        try XCTUnwrap(p.videoTracks.first { $0.clips.contains { $0.mediaID == media && !$0.isRedaction } }?.id)
    }

    private func redact(_ media: String, _ range: TimeRange = hidden) -> EditCommand {
        .redact(range: range, rect: Self.rect, mediaID: media, style: .pixelate, size: 70)
    }

    /// Works out from frame numbers alone, without the safety code or its
    /// tolerance, that every frame of the file the range shows is under a
    /// copy wherever a picture that's on shows it.
    private func assertHidden(_ media: String, _ range: TimeRange = hidden, in p: Project, _ note: String = "",
                              file: StaticString = #filePath, line: UInt = #line) {
        guard let rate = p.media(media)?.frameRate else { return XCTFail("no rate", file: file, line: line) }
        let all = pictures(media, in: p)
        let copies = p.videoTracks.flatMap(\.clips).filter { $0.mediaID == media && $0.isRedaction && $0.enabled }
        let step = p.settings.frameRate
        // The file's frames in the range, and any the project remembers.
        var secret = Set<Int64>()
        for clip in all {
            guard let part = clip.range.intersection(range) else { continue }
            secret.formUnion(clip.sourceTime(atTimelineTime: part.start).frameIndex(at: rate)...clip.sourceTime(atTimelineTime: part.end - Time(flicks: Time.flicksPerSample48k)).frameIndex(at: rate))
        }
        for source in RedactionSafety.protections(in: p).filter({ $0.mediaID == media }).flatMap(\.sources) {
            var index = source.start.frameIndex(at: rate)
            while Time.frames(index, at: rate) < source.end {
                if source.contains(Time.frames(index, at: rate)) { secret.insert(index) }
                index += 1
            }
        }
        var n = Int64(0)
        n = range.start.frameIndex(at: step) - 60
        while Time.frames(n, at: step) < range.end + t(2) {
            let time = Time.frames(n, at: step)
            for clip in all where clip.enabled && clip.range.contains(time) && secret.contains(clip.sourceTime(atTimelineTime: time).frameIndex(at: rate)) {
                XCTAssertTrue(copies.contains { $0.range.contains(time) }, "\(note) \(media) shows a hidden frame at \(time)", file: file, line: line)
            }
            n += 1
        }
    }

    func testAnAngleRedactedAfterTheOthersCanBeShown() throws {
        let c = try take()
        for media in ["med_wide", "med_screen", "med_close"] { try c.run("Hide", redact(media)) }
        try c.run("Screen", .showAngle(range: TimeRange(start: t(95), end: t(700)), trackID: track("med_screen", in: c.project)))
        try c.run("Close-up", .showAngle(range: TimeRange(start: t(95), end: t(300)), trackID: track("med_close", in: c.project)))
        XCTAssertTrue(pictures("med_close", in: c.project).filter { $0.start >= t(94.9) && $0.end <= t(300.1) }.allSatisfy(\.enabled))
        for media in ["med_wide", "med_screen", "med_close"] { assertHidden(media, in: c.project) }
        assertValid(c.project)
    }

    /// Every order of redacting the three files, over sync offsets anywhere
    /// in a frame and other file rates: each angle can then be shown.
    func testEveryAngleCanBeShownWhateverTheOrderAndOffset() throws {
        let orders = [["med_wide", "med_screen", "med_close"], ["med_close", "med_screen", "med_wide"], ["med_screen", "med_close", "med_wide"]]
        let offsets: [(Double, Double)] = [(22.595, 115.474), (22.6, 115.48), (0.011, 40.003), (17.017, 99.099), (63.3331, 8.0212)]
        for (screenAt, closeAt) in offsets {
            for (screenRate, closeRate) in [(FrameRate.fps30, Self.ntsc), (.fps60, .fps25)] {
                for order in orders {
                    let note = "\(screenAt) \(closeAt) \(closeRate) \(order)"
                    let c = try take(screenAt: screenAt, closeAt: closeAt, screenRate: screenRate, closeRate: closeRate)
                    for media in order { try c.run("Hide", redact(media)) }
                    let created = c.project.videoTracks.flatMap(\.clips).filter(\.isRedaction)
                    XCTAssertTrue(created.allSatisfy { $0.start > Self.hidden.start - t(0.5) && $0.end < Self.hidden.end + t(0.5) }, "\(note) hides about what was asked")
                    for media in ["med_screen", "med_close", "med_wide", "med_close"] {
                        XCTAssertNoThrow(try c.run("Show", .showAngle(range: TimeRange(start: t(95), end: t(300)), trackID: track(media, in: c.project))), "\(note) \(media)")
                        for shown in order { assertHidden(shown, in: c.project, note) }
                    }
                    assertValid(c.project)
                }
            }
        }
    }

    /// The copies over the split frames belong to the request too: the
    /// frame they hide can't be shown without them.
    func testASplitFrameCannotBeShownWithoutItsCopy() throws {
        let c = try take()
        for media in ["med_wide", "med_close"] { try c.run("Hide", redact(media)) }
        try c.run("Close-up", .showAngle(range: TimeRange(start: t(95), end: t(300)), trackID: track("med_close", in: c.project)))
        let copies = c.project.videoTracks.flatMap(\.clips).filter { $0.mediaID == "med_close" && $0.isRedaction }.sorted { $0.start < $1.start }
        XCTAssertGreaterThan(copies.count, 1)
        for (a, b) in zip(copies, copies.dropFirst()) { XCTAssertEqual(a.end, b.start) }
        XCTAssertTrue(copies.allSatisfy { $0.duration >= Self.ntsc.frameDuration }, "no copy under a frame")
        let scopes = RedactionSafety.protections(in: c.project)
        XCTAssertNoThrow(try RedactionSafety.requireCoverage(c.project, protecting: scopes))
        for copy in copies {
            var bare = c.project
            for i in bare.videoTracks.indices { bare.videoTracks[i].clips.removeAll { $0.id == copy.id } }
            XCTAssertThrowsError(try RedactionSafety.requireCoverage(bare, protecting: scopes), "without the copy at \(copy.start)")
        }
    }

    /// The project it was found in already has a copy that ends partway
    /// through a frame. Removing it and redacting again puts it right.
    func testRedactingAgainRepairsACopyThatSplitsAFrame() throws {
        let c = try take()
        for media in ["med_wide", "med_screen", "med_close"] { try c.run("Hide", redact(media)) }
        // As older versions left it: only the copy over the range itself.
        let slivers = c.project.videoTracks.flatMap(\.clips).filter { $0.mediaID == "med_close" && $0.isRedaction && $0.duration < t(1) }.map(\.id)
        XCTAssertFalse(slivers.isEmpty)
        try c.run("Old", .removeClips(clipIDs: slivers, includeLinked: false))
        let show = EditCommand.showAngle(range: TimeRange(start: t(95), end: t(300)), trackID: try track("med_close", in: c.project))
        XCTAssertThrowsError(try c.run("Close-up", show))
        let old = c.project.videoTracks.flatMap(\.clips).filter { $0.mediaID == "med_close" && $0.isRedaction }.map(\.id)
        try c.run("Repair", .removeClips(clipIDs: old, includeLinked: false), redact("med_close"))
        try c.run("Close-up", show)
        assertHidden("med_close", in: c.project)
        assertValid(c.project)
    }

    /// A take on show, cut by hand partway through a frame of its file,
    /// redacted up to that cut: slowed down, a file frame lasts longer.
    func testRedactingUpToACutPartwayThroughAFrame() throws {
        for speed in [1.0, 0.5, 2.0] {
            for cut in [10.0, 10.0005, 10.01, 10.02, 10.033] {
                let item = MediaItem(id: "med_a", path: "a.mov", kind: .video, role: .screen, duration: t(100), frameRate: .fps25, width: 1280, height: 720, hasVideo: true)
                let clip = Clip(id: "clip_a", content: .media(mediaID: item.id), start: .zero, duration: t(30), sourceStart: t(1), speed: speed)
                let c = ProjectCoordinator(project: Project(name: "Cut", media: [item], videoTracks: [Track(id: "trk_a", kind: .video, name: "Screen", clips: [clip])]))
                try c.run("Cut", .blade(at: t(cut)), .blade(at: t(cut + 5)))
                let range = TimeRange(start: t(cut), end: t(cut + 5))
                XCTAssertNoThrow(try c.run("Hide", redact("med_a", range)), "\(speed)x at \(cut)")
                assertHidden("med_a", range, in: c.project, "\(speed)x at \(cut)")
                assertValid(c.project)
            }
        }
    }

    // MARK: - What the reviews of this fix found

    private func screen(rate: FrameRate, _ tracks: [Track]) -> ProjectCoordinator {
        let item = MediaItem(id: "med_a", path: "a.mov", kind: .video, role: .screen, duration: t(100), frameRate: rate, width: 1280, height: 720, hasVideo: true)
        return ProjectCoordinator(project: Project(name: "Cut", media: [item], videoTracks: tracks))
    }

    private func clip(_ id: String, _ start: Double, _ end: Double, from source: Double, speed: Double = 1, enabled: Bool = true, link: String? = nil) -> Clip {
        var clip = Clip(id: id, content: .media(mediaID: "med_a"), start: t(start), duration: t(end) - t(start), sourceStart: t(source), speed: speed, linkGroup: link)
        clip.enabled = enabled
        return clip
    }

    private func copies(in p: Project) -> [Clip] { p.videoTracks.flatMap(\.clips).filter(\.isRedaction) }

    /// A run of one-frame pieces, each edge splitting a frame of the file:
    /// hiding one doesn't run on along the track. The piece after can't be
    /// shown then, and the edit says so.
    func testHidingOneShortPieceDoesNotHideTheWholeRun() throws {
        let run = (0..<60).map { i in clip("clip_\(i)", Double(i) / 30, Double(i + 1) / 30, from: Double(i) / 30 + 0.01, enabled: false) }
        let c = screen(rate: .fps30, [Track(id: "trk_a", kind: .video, name: "Screen", clips: run)])
        let result = try c.run("Hide", redact("med_a", TimeRange(start: run[30].start, end: run[30].end)))
        let hidden = copies(in: c.project)
        XCTAssertGreaterThan(hidden.map(\.start).min()!, t(28.0 / 30))
        XCTAssertLessThan(hidden.map(\.end).max()!, t(33.0 / 30))
        XCTAssertTrue(result.warnings.contains { $0.contains("can't be shown there") }, "\(result.warnings)")
        XCTAssertThrowsError(try c.run("Show", .updateClip(clipID: "clip_31", patch: .object(["enabled": .bool(true)]))))
        XCTAssertNoThrow(try c.run("Show", .updateClip(clipID: "clip_30", patch: .object(["enabled": .bool(true)]))))
        assertValid(c.project)
    }

    /// One file on two linked tracks, at different points in its frames:
    /// no cut suits both split frames, but what was asked is still hidden.
    func testLinkedTracksOfOneFileAreStillRedacted() throws {
        for whole in [false, true] {
            let top = whole ? [clip("d", 0, 15, from: 0.02, enabled: false, link: "l1")]
                : [clip("d", 0, 10, from: 0.02, enabled: false, link: "l1"), clip("e", 10, 15, from: 10.02, enabled: false, link: "l2")]
            let c = screen(rate: .fps25, [
                Track(id: "trk_a", kind: .video, name: "A", clips: [clip("a", 0, 10, from: 0.01, enabled: false, link: "l1"), clip("b", 10, 15, from: 10.01, enabled: false, link: "l2")]),
                Track(id: "trk_b", kind: .video, name: "B", clips: top)])
            try c.run("Hide", redact("med_a", TimeRange(start: t(10), end: t(15))))
            for id in ["trk_a", "trk_b"] {
                XCTAssertTrue(copies(in: c.project).contains { copy in copy.start <= t(10) && copy.end >= t(15) && c.project.track(id)!.clips.contains { $0.range == copy.range && $0.linkGroup == copy.linkGroup } }, id)
            }
            assertValid(c.project)
        }
    }

    /// At 2x from an odd sample no cut lands on a frame of the file, so the
    /// split frame can't be hidden: the rest is, and showing it is refused.
    func testASplitFrameNoCutReachesDoesNotStopTheRedaction() throws {
        let source = 481.0 / 48000
        let c = screen(rate: .fps30, [Track(id: "trk_a", kind: .video, name: "Screen", clips: [
            clip("a", 0, 10, from: source, speed: 2, enabled: false), clip("b", 10, 15, from: source + 20, speed: 2, enabled: false)])])
        let result = try c.run("Hide", redact("med_a", TimeRange(start: t(10), end: t(15))))
        XCTAssertTrue(result.warnings.contains { $0.contains("can't be shown there") }, "\(result.warnings)")
        XCTAssertEqual(copies(in: c.project).count, 1)
        XCTAssertThrowsError(try c.run("Show", .updateClip(clipID: "a", patch: .object(["enabled": .bool(true)]))))
    }

    /// A sliver whose crop hides the region doesn't end the look: the piece
    /// before it shows the same frame.
    func testACroppedSliverDoesNotHideTheSplitFrameBeforeIt() throws {
        var cropped = clip("b", 9.995, 10, from: 10.005)
        cropped.video = VideoProperties(crop: Crop(left: 0.8, top: 0, right: 0, bottom: 0))
        let c = screen(rate: .fps25, [Track(id: "trk_a", kind: .video, name: "Screen", clips: [clip("a", 0, 9.995, from: 0.01), cropped, clip("c", 10, 15, from: 10.01)])])
        try c.run("Hide", redact("med_a", TimeRange(start: t(10), end: t(15))))
        XCTAssertTrue(copies(in: c.project).contains { $0.end == t(9.995) })
        assertValid(c.project)
    }

    /// An older copy moved under its picture hides nothing there.
    func testACopyUnderThePictureDoesNotCount() throws {
        let c = screen(rate: .fps25, [Track(id: "trk_a", kind: .video, name: "Screen", clips: [
            clip("a", 0, 10, from: 0.01, enabled: false), clip("b", 10, 15, from: 10.01, enabled: false)])])
        try c.run("Before", redact("med_a", TimeRange(start: t(5), end: t(10))))
        let under = try XCTUnwrap(c.project.videoTracks.first(where: \.isPrivacy)?.id)
        try c.run("Under", .moveTrack(trackID: under, index: 0))
        try c.run("Hide", redact("med_a", TimeRange(start: t(10), end: t(15))))
        let picture = try XCTUnwrap(c.project.videoTracks.firstIndex { $0.id == "trk_a" })
        XCTAssertTrue(c.project.videoTracks.dropFirst(picture + 1).flatMap(\.clips).contains { $0.isRedaction && $0.end == t(10) })
    }

    /// Angles that started recording after the camera, so they're placed
    /// partway along it, on a 29.97 fps frame that's between samples.
    func testAnglesThatStartedAfterTheCameraCanBeShown() throws {
        for (screenAt, closeAt) in [(-5.05, -9.3), (-3.3337, 12.4), (-0.71, -44.0101)] {
            for closeRate in [Self.ntsc, .fps25, .fps60] {
                for order in [["med_wide", "med_screen", "med_close"], ["med_close", "med_wide", "med_screen"]] {
                    let note = "\(screenAt) \(closeAt) \(closeRate) \(order)"
                    let c = try take(screenAt: screenAt, closeAt: closeAt, closeRate: closeRate)
                    for media in order { try c.run("Hide", redact(media)) }
                    for media in order {
                        XCTAssertNoThrow(try c.run("Show", .showAngle(range: TimeRange(start: t(95), end: t(300)), trackID: track(media, in: c.project))), "\(note) \(media)")
                        for shown in order { assertHidden(shown, in: c.project, note) }
                    }
                    assertValid(c.project)
                }
            }
        }
    }

    /// A sliver under a millisecond by the cut is hidden like any clip.
    func testASubMillisecondSliverIsHiddenToo() throws {
        let c = screen(rate: .fps30, [Track(id: "trk_a", kind: .video, name: "Screen", clips: [
            clip("a", 0, 10.0095, from: 0), clip("s", 10.0095, 10.01, from: 10.0095), clip("b", 10.01, 15.01, from: 10.01),
            clip("u", 15.01, 15.0105, from: 15.01), clip("z", 15.0105, 20, from: 15.0105)])])
        let range = TimeRange(start: t(10.01), end: t(15.01))
        try c.run("Hide", redact("med_a", range))
        let hidden = copies(in: c.project).sorted { $0.start < $1.start }
        for (a, b) in zip(hidden, hidden.dropFirst()) { XCTAssertEqual(a.end, b.start) }
        XCTAssertLessThanOrEqual(hidden.first!.start, t(10))
        XCTAssertGreaterThanOrEqual(hidden.last!.end, t(15.0333))
        assertHidden("med_a", range, in: c.project)
        assertValid(c.project)
    }

    /// A linked smaller picture of the same file, hidden before the cut: its
    /// copy doesn't line up with this one, so it isn't cover for it, and it
    /// can't be cut with two pictures linked. What was asked is still hidden.
    func testACopyPlacedElsewhereDoesNotCount() throws {
        var small = [clip("c", 0, 10, from: 0.01, enabled: false, link: "l1"), clip("d", 10, 15, from: 10.01, enabled: false, link: "l2")]
        for i in small.indices { small[i].video = VideoProperties(transform: Transform(scale: 0.5)) }
        let c = screen(rate: .fps25, [
            Track(id: "trk_a", kind: .video, name: "A", clips: [clip("a", 0, 10, from: 0.01, enabled: false, link: "l1"), clip("b", 10, 15, from: 10.01, enabled: false, link: "l2")]),
            Track(id: "trk_b", kind: .video, name: "B", clips: small)])
        try c.run("Small", .redact(range: TimeRange(start: .zero, end: t(10)), rect: Self.rect, trackID: "trk_b", style: .pixelate, size: 70))
        let result = try c.run("Large", .redact(range: TimeRange(start: t(10), end: t(15)), rect: Self.rect, trackID: "trk_a", style: .pixelate, size: 70))
        XCTAssertTrue(result.warnings.contains { $0.contains("can't be shown there") }, "\(result.warnings)")
        let large = TimeRange.union(copies(in: c.project).filter { $0.video?.transform.scale == 1 }.map(\.range))
        XCTAssertEqual(large, [TimeRange(start: t(10), end: t(15))])
        XCTAssertThrowsError(try c.run("Show", .updateClip(clipID: "a", patch: .object(["enabled": .bool(true)]))))
        assertValid(c.project)
    }

    /// A camera and an angle 10 ms into its frames, cut together at 10 s
    /// and 15 s, the angle off.
    private func pair(also extra: [Track] = [], camera: (inout Clip) -> Void = { _ in }) -> ProjectCoordinator {
        let item = { (id: String) in MediaItem(id: id, path: "\(id).mov", kind: .video, role: .camera, duration: t(100), frameRate: .fps25, width: 1280, height: 720, hasVideo: true, hasAudio: true) }
        func pieces(_ media: String, _ source: Double, enabled: Bool) -> [Clip] {
            [(0.0, 10.0), (10, 15), (15, 20)].enumerated().map { i, edges in
                var clip = Clip(id: "\(media)_\(i)", content: .media(mediaID: media), start: t(edges.0), duration: t(edges.1 - edges.0), sourceStart: t(edges.0 + source), linkGroup: "lnk_\(i)")
                clip.enabled = enabled
                return clip
            }
        }
        var wide = pieces("med_w", 0, enabled: true)
        camera(&wide[0])
        return ProjectCoordinator(project: Project(name: "Pair", media: [item("med_w"), item("med_a")], videoTracks: [
            Track(id: "trk_w", kind: .video, name: "Camera", clips: wide),
            Track(id: "trk_a", kind: .video, name: "Angle 2", clips: pieces("med_a", 0.01, enabled: false))] + extra))
    }
    private static let middle = TimeRange(start: t(10), end: t(15))

    /// Cutting the split frame would part a linked picture from its locked
    /// copy. What was asked is hidden all the same.
    func testALockedCopyOfALinkedPictureDoesNotStopIt() throws {
        let c = pair()
        try c.run("Camera", redact("med_w", TimeRange(start: .zero, end: t(10))))
        let privacy = try XCTUnwrap(c.project.videoTracks.first(where: \.isPrivacy)?.id)
        try c.run("Lock", .updateTrack(trackID: privacy, patch: .object(["locked": .bool(true)])))
        let result = try c.run("Angle", redact("med_a", Self.middle))
        XCTAssertTrue(result.warnings.contains { $0.contains("can't be shown there") }, "\(result.warnings)")
        let hidden = copies(in: c.project).filter { $0.mediaID == "med_a" }
        XCTAssertEqual(hidden.map(\.start).min(), t(10), "nothing cut under the locked copy")
        XCTAssertTrue(hidden.contains { $0.range == Self.middle })
        XCTAssertThrowsError(try c.run("Show", .updateClip(clipID: "med_a_0", patch: .object(["enabled": .bool(true)]))))
        assertValid(c.project)
    }

    /// The copy goes out to a frame another shot of the file freezes on.
    func testAnotherShotOfTheFrameBeforeDoesNotStopIt() throws {
        var freeze = Clip(id: "freeze", content: .media(mediaID: "med_a"), start: t(30), duration: t(2), sourceStart: t(9.98))
        freeze.freezeFrame = true
        let c = pair(also: [Track(id: "trk_f", kind: .video, name: "Freeze", clips: [freeze])])
        let result = try c.run("Angle", redact("med_a", Self.middle))
        XCTAssertTrue(result.warnings.contains { $0.contains("can't be shown there") }, "\(result.warnings)")
        XCTAssertEqual(copies(in: c.project).map(\.range), [Self.middle])
    }

    /// A fade on a linked clip isn't squeezed into the few ms cut off it.
    func testAFadeAtTheCutIsKept() throws {
        let c = pair { $0.audio = AudioProperties(fadeOut: t(1)) }
        let result = try c.run("Angle", redact("med_a", Self.middle))
        XCTAssertTrue(result.warnings.contains { $0.contains("can't be shown there") }, "\(result.warnings)")
        XCTAssertEqual(c.project.clip("med_w_0")?.end, t(10))
        XCTAssertEqual(c.project.clip("med_w_0")?.audio?.fadeOut, t(1))
    }

    /// An edit an older Tandem journaled replays as it did then, so the
    /// clips later edits name are whole; one made now replays as it is now.
    func testAnOlderJournaledRedactReplaysWithoutTheExtraCopies() throws {
        let start = pair().project
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("redact-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let batches = [EditBatch(label: "Hide", commands: [redact("med_a", Self.middle)]),
                       EditBatch(label: "Delete", commands: [.removeClips(clipIDs: ["med_w_0"], includeLinked: false)])]
        func recovered(older: Bool) throws -> Project {
            let url = folder.appendingPathComponent(older ? "old.jsonl" : "new.jsonl")
            let journal = ProjectJournal(url: url)
            for (i, batch) in batches.enumerated() { journal.append(batch: batch, revision: i + 1, seed: UInt64(i)) }
            XCTAssertEqual(journal.entries(after: 0).count, 2)
            if older {
                let text = try String(contentsOf: url, encoding: .utf8)
                XCTAssertTrue(text.contains("redactsWholeFrames"))
                try text.replacingOccurrences(of: "\"redactsWholeFrames\"", with: "\"unknown\"").write(to: url, atomically: true, encoding: .utf8)
            }
            return try XCTUnwrap(ProjectJournal(url: url).recover(project: start, revision: 0)).project
        }
        let old = try recovered(older: true)
        XCTAssertEqual(old.track("trk_w")?.clips.first?.start, t(10), "nothing of the deleted clip is left")
        XCTAssertEqual(copies(in: old).count, 1)
        XCTAssertGreaterThan(copies(in: try recovered(older: false)).count, 1)
    }

    /// Hiding the camera's split frame leaves the angle a piece under a
    /// frame long. Inside a later range, that piece is hidden too.
    func testAPieceUnderAFrameInsideTheRangeIsHidden() throws {
        let first = 299.0 / 30
        func item(_ id: String, _ rate: FrameRate) -> MediaItem { MediaItem(id: id, path: "\(id).mov", kind: .video, role: .camera, duration: t(100), frameRate: rate, width: 1280, height: 720, hasVideo: true) }
        func pieces(_ media: String) -> [Clip] {
            [(first, 10.0), (10, 15)].enumerated().map { i, edges in
                Clip(id: "\(media)_\(i)", content: .media(mediaID: media), start: t(edges.0), duration: t(edges.1) - t(edges.0), sourceStart: t(edges.0) + t(0.01), linkGroup: "lnk_\(i)")
            }
        }
        let c = ProjectCoordinator(project: Project(name: "Short", media: [item("med_w", .fps25), item("med_a", .fps30)], videoTracks: [
            Track(id: "trk_w", kind: .video, name: "Camera", clips: pieces("med_w")), Track(id: "trk_a", kind: .video, name: "Angle 2", clips: pieces("med_a"))]))
        try c.run("Camera", redact("med_w", Self.middle))
        let range = TimeRange(start: t(first), end: t(15))
        try c.run("Angle", redact("med_a", range))
        XCTAssertEqual(TimeRange.union(copies(in: c.project).filter { $0.mediaID == "med_a" }.map(\.range)), [range])
        assertHidden("med_a", range, in: c.project)
        assertValid(c.project)
    }

    /// A batch that makes room later is judged at its end.
    func testABatchIsRetriedAsAWhole() throws {
        var freezes = [Clip(id: "f1", content: .media(mediaID: "med_a"), start: t(30), duration: t(2), sourceStart: t(9.98)),
                       Clip(id: "f2", content: .media(mediaID: "med_a"), start: t(35), duration: t(2), sourceStart: t(12))]
        for i in freezes.indices { freezes[i].freezeFrame = true }
        let c = pair(also: [Track(id: "trk_f", kind: .video, name: "Freeze", clips: freezes)])
        XCTAssertThrowsError(try c.run("Alone", redact("med_a", Self.middle)))
        try c.run("Together", redact("med_a", Self.middle), .removeClips(clipIDs: ["f2"]))
        XCTAssertEqual(copies(in: c.project).map(\.range), [Self.middle])
    }

    /// Nor is a fade the other side of a short clip, or a voice clip on a
    /// locked track left whole while the pictures over it are cut.
    func testALinkedVoiceIsNotSpoiltByTheExtraCut() throws {
        for locked in [false, true] {
            var p = pair().project
            var voice = Clip(id: "voice", content: .media(mediaID: "med_w"), start: .zero, duration: t(10), linkGroup: "lnk_0")
            voice.audio = AudioProperties(fadeIn: locked ? .zero : t(9.99))
            var track = Track(id: "trk_v", kind: .audio, name: "Voice", clips: [voice])
            track.locked = locked
            p.audioTracks = [track]
            let c = ProjectCoordinator(project: p)
            let result = try c.run("Angle", redact("med_a", Self.middle))
            XCTAssertTrue(result.warnings.contains { $0.contains("can't be shown there") }, "\(result.warnings)")
            XCTAssertEqual(c.project.clip("voice"), voice)
            XCTAssertEqual(c.project.clip("med_a_0")?.end, t(10))
        }
    }

    /// A short clip the range only reaches part of is still left alone.
    func testAShortClipTheRangeGrazesIsLeftAlone() throws {
        let c = screen(rate: .fps30, [Track(id: "trk_a", kind: .video, name: "Screen", clips: [clip("s", 9.99, 10.01, from: 50), clip("m", 10.01, 15, from: 10.01)])])
        let result = try c.run("Hide", redact("med_a", Self.middle))
        XCTAssertTrue(result.warnings.contains { $0.contains("under a frame") }, "\(result.warnings)")
        XCTAssertFalse(copies(in: c.project).contains { $0.start < t(10.01) })
        // Nor when rounding the range to a frame takes in all of it.
        let d = screen(rate: .fps30, [Track(id: "trk_a", kind: .video, name: "Screen", clips: [clip("s", 10, 10.02, from: 50), clip("m", 10.02, 15, from: 20), clip("o", 30, 31, from: 50)])])
        try d.run("Hide", redact("med_a", TimeRange(start: t(10.01), end: t(15))))
        XCTAssertFalse(copies(in: d.project).contains { $0.start < t(10.02) })
    }

    /// A share of a sample or less counts too: with the redacted stretch
    /// still off, its copy isn't there to round it into.
    func testAnAngleASampleIntoItsFramesCanBeShownUpToTheRedaction() throws {
        for (screenRate, samples) in [(FrameRate.fps30, 48_001.0), (Self.ntsc, 6407), (Self.ntsc, 1)] {
            let c = try take(closeAt: samples / 48000, screenRate: screenRate)
            for media in ["med_wide", "med_close"] { try c.run("Hide", redact(media)) }
            let edge = try XCTUnwrap(pictures("med_wide", in: c.project).map(\.start).filter { $0 > .zero && $0 < Self.hidden.start }.max())
            XCTAssertNoThrow(try c.run("Before", .showAngle(range: TimeRange(start: .zero, end: edge), trackID: track("med_close", in: c.project))), "\(samples)")
            XCTAssertNoThrow(try c.run("Across", .showAngle(range: TimeRange(start: t(95), end: t(300)), trackID: track("med_close", in: c.project))), "\(samples)")
            assertHidden("med_close", in: c.project)
            assertValid(c.project)
        }
    }
}
