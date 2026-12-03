import XCTest
@testable import TandemAPI
@testable import TandemCore
import TandemMedia
import TandemRender

final class ServiceTests: XCTestCase {
    func testStatusDescribesTheProject() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let status = h.service.status()
        XCTAssertEqual(status.name, "Decision Models")
        XCTAssertEqual(status.revision, 1)
        XCTAssertEqual(status.duration, t(60))
        XCTAssertEqual(status.tracks, 8)
        XCTAssertEqual(status.clips, 9)
        XCTAssertEqual(status.media, 4)
        XCTAssertFalse(status.dirty)
        XCTAssertFalse(status.headless)
        XCTAssertEqual(status.openIn?.owner, "cli")
        XCTAssertEqual(status.openIn?.pid, getpid())
        XCTAssertTrue(status.readableText.contains("revision 1, saved, 01:00.000 long"), status.readableText)
    }

    func testApplyCreditsTheCallerAndReportsWhatChanged() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let result = try h.apply(.blade(at: t(10)))
        XCTAssertEqual(result.revision, 2)
        XCTAssertEqual(result.author, "claude")
        XCTAssertEqual(result.label, "Cut at 00:10.000")
        XCTAssertEqual(result.added.count, 4, "the right-hand pieces of screen, camera, voice and music")
        XCTAssertEqual(Set(result.changed), ["clip_scr1", "clip_cam1", "clip_voc1", "clip_mus1"])
        XCTAssertEqual(result.createdIDs.count, result.added.count)
        XCTAssertEqual(h.service.coordinator.undoLabel, "Cut at 00:10.000")
        XCTAssertTrue(result.readableText.hasPrefix("Applied \"Cut at 00:10.000\" by claude as revision 2."), result.readableText)
    }

    func testDryRunChangesNothing() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let before = h.service.coordinator.project
        let result = try h.service.apply(ApplyRequest(commands: [.rippleDeleteRange(range: TimeRange(start: t(3.7), end: t(4.9)))], dryRun: true), context: h.context)
        XCTAssertTrue(result.dryRun)
        XCTAssertEqual(result.revision, 1)
        XCTAssertEqual(result.duration, t(58.8))
        XCTAssertEqual(h.service.coordinator.project, before)
        XCTAssertEqual(h.service.coordinator.revision, 1)
    }

    func testStaleRevisionIsAServiceError() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        try h.apply(.blade(at: t(10)))
        assertServiceError(.staleRevision) {
            _ = try h.service.apply(ApplyRequest(commands: [.blade(at: t(20))], expectedRevision: 1), context: h.context)
        }
    }

    private func mediaScan(_ h: ServiceHarness, _ id: String) throws {
        let item = MediaItem(id: id, path: "\(id).mp4", kind: .video, role: .broll, duration: t(5), hasVideo: true)
        try h.service.coordinator.apply(EditBatch(label: EditBatch.mediaScanLabel, author: EditAuthor.system, commands: [.addMedia(item: item)]))
    }

    func testAMediaScanDoesntBreakExpectedRevision() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        try mediaScan(h, "med_new1")
        let dry = try h.service.apply(ApplyRequest(commands: [.blade(at: t(20))], expectedRevision: 1, dryRun: true), context: h.context)
        XCTAssertEqual(dry.revision, 2)
        let applied = try h.service.apply(ApplyRequest(commands: [.blade(at: t(20))], expectedRevision: 1), context: h.context)
        XCTAssertEqual(applied.revision, 3)
        // Undo stays strict: the step on top of the stack would be the scan,
        // not the edit the caller read.
        try mediaScan(h, "med_new2")
        assertServiceError(.staleRevision) { _ = try h.service.undo(expectedRevision: 3) }
    }

    func testUndoSeveralStepsInOneCall() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let before = h.service.coordinator.project
        try h.apply(.blade(at: t(10)), label: "Cut")
        try h.apply(.blade(at: t(20)), label: "Second cut")
        let undone = try h.service.undo(expectedRevision: 3, count: 2)
        XCTAssertEqual(undone.revision, 5)
        XCTAssertEqual(undone.count, 2)
        XCTAssertEqual(undone.labels, ["Second cut", "Cut"])
        XCTAssertEqual(undone.label, "Cut")
        XCTAssertEqual(h.service.coordinator.project, before)
        XCTAssertTrue(undone.readableText.contains("Second cut"), undone.readableText)

        let redone = try h.service.redo(expectedRevision: 5, count: 2)
        XCTAssertEqual(redone.labels, ["Cut", "Second cut"])

        // Asking for more steps than there are undoes nothing and says how many there are.
        XCTAssertThrowsError(try h.service.undo(expectedRevision: nil, count: 5)) { error in
            XCTAssertEqual((error as? ServiceError)?.code, "nothingToUndo")
            XCTAssertEqual((error as? ServiceError)?.message, "There are only 2 steps to undo, not 5, so nothing was done. `tandem history` shows them.")
        }
        XCTAssertEqual(h.service.coordinator.revision, 7)
        let all = try h.service.undo(expectedRevision: nil, count: 2)
        XCTAssertEqual(all.count, 2)
        assertServiceError(.nothingToUndo) { _ = try h.service.undo(expectedRevision: nil, count: 2) }
        assertServiceError(.nothingToRedo) { _ = try h.service.redo(expectedRevision: nil, count: 3) }
        XCTAssertEqual(h.service.coordinator.revision, 9)
        assertServiceError(.badRequest) { _ = try h.service.undo(expectedRevision: nil, count: 0) }
    }

    /// A caller that names itself only undoes its own edits: on 3 Dec 2026
    /// an agent ran `undo --count 6` meaning its own, and the app's stack
    /// only held Mike's comment, which it undid.
    func testUndoRefusesSomeoneElsesEdit() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        try h.apply(.blade(at: t(10)), label: "Cut")
        try h.service.coordinator.apply(EditBatch(label: "Add comment", author: EditAuthor.person, commands: [.addMarker(marker: Marker(id: "mk_mike", time: t(5), name: "Note"))]))
        let mikes = h.service.coordinator.project

        XCTAssertThrowsError(try h.service.undo(expectedRevision: 3, author: "claude")) { error in
            XCTAssertEqual((error as? ServiceError)?.code, "notYours")
            XCTAssertEqual((error as? ServiceError)?.message, "The undo would change \"Add comment\", made by user, not you (claude), so nothing was done. Pass --others (MCP and HTTP `others`) to undo it anyway.")
        }
        // The request is checked against whoever is calling. Whose it is
        // comes before how many there are: 6 asked for, 2 there.
        await assertServiceErrorAsync(.notYours) { _ = try await UndoRequest(count: 6).run(on: h.service, context: CallContext(author: "claude")) }
        await assertServiceErrorAsync(.notYours) { _ = try await UndoRequest(count: 2).run(on: h.service, context: CallContext(author: "claude")) }
        XCTAssertEqual(h.service.coordinator.project, mikes)
        XCTAssertEqual(h.service.coordinator.revision, 3)

        // With others it can; then its own edit is its own.
        let undone = try await UndoRequest(others: true).run(on: h.service, context: CallContext(author: "claude"))
        XCTAssertEqual(undone.label, "Add comment")
        XCTAssertEqual(try h.service.undo(expectedRevision: nil, author: "claude").label, "Cut")

        // Redo checks the same way: the top redo step is Cut, then Mike's comment.
        assertServiceError(.notYours) { _ = try h.service.redo(expectedRevision: nil, count: 2, author: "claude") }
        XCTAssertEqual(h.service.coordinator.revision, 5)
        XCTAssertEqual(try h.service.redo(expectedRevision: nil, author: "claude").label, "Cut")
        let redone = try await RedoRequest(others: true).run(on: h.service, context: CallContext(author: "claude"))
        XCTAssertEqual(redone.label, "Add comment")
        XCTAssertEqual(h.service.coordinator.project, mikes)

        // Mike's own, credited as "" in old files, is his.
        try h.service.coordinator.apply(EditBatch(label: "Old cut", author: "", commands: [.blade(at: t(20))]))
        XCTAssertThrowsError(try h.service.undo(expectedRevision: nil, author: "claude")) { error in
            XCTAssertTrue((error as? ServiceError)?.message.contains("\"Old cut\", made by user, not you (claude)") == true, "\(error)")
        }
        XCTAssertEqual(try h.service.undo(expectedRevision: nil, author: EditAuthor.person).label, "Old cut")
    }

    /// Tandem's media scans between a caller's edits aren't someone else's.
    func testUndoTakesMediaScansAmongTheCallersEdits() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let before = h.service.coordinator.project
        try h.apply(.blade(at: t(10)), label: "Cut")
        try mediaScan(h, "med_new1")
        try h.apply(.blade(at: t(20)), label: "Second cut")
        let undone = try h.service.undo(expectedRevision: 4, count: 3, author: h.context.author)
        XCTAssertEqual(undone.labels, ["Second cut", EditBatch.mediaScanLabel, "Cut"])
        XCTAssertNil(undone.stopped)
        XCTAssertEqual(h.service.coordinator.project, before)
    }

    /// An agent backing out several of its edits stops at one Mike made in
    /// between, rather than undoing his with them (recorded as his own
    /// undo). Tandem's media scans don't stop it.
    func testUndoSeveralStepsStopsAtSomeoneElsesEdit() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        try h.apply(.blade(at: t(10)), label: "Cut")
        try h.service.coordinator.apply(EditBatch(label: "Mike's marker", author: EditAuthor.person, commands: [
            .addMarker(marker: Marker(id: "mk_mike", time: t(5), name: "Mike"))
        ]))
        try mediaScan(h, "med_new1")
        try h.apply(.blade(at: t(20)), label: "Second cut")
        let undone = try h.service.undo(expectedRevision: 5, count: 3)
        XCTAssertEqual(undone.labels, ["Second cut", EditBatch.mediaScanLabel])
        XCTAssertEqual(undone.count, 2)
        XCTAssertTrue(h.service.coordinator.project.markers.contains { $0.id == "mk_mike" }, "Mike's edit stays")
        XCTAssertEqual(h.service.coordinator.undoLabel, "Mike's marker")
        XCTAssertTrue(undone.readableText.contains("Stopped at an edit by user"), undone.readableText)

        // Asked for one step, it's whatever is on top, as before.
        let single = try h.service.undo(expectedRevision: nil)
        XCTAssertEqual(single.label, "Mike's marker")
        XCTAssertNil(single.stopped)

        // A media scan on top doesn't lead it into an edit of Mike's under it.
        try h.service.coordinator.apply(EditBatch(label: "Mike's second marker", author: EditAuthor.person, commands: [
            .addMarker(marker: Marker(id: "mk_mike2", time: t(6), name: "Mike again"))
        ]))
        try mediaScan(h, "med_new2")
        let scanFirst = try h.service.undo(expectedRevision: nil, count: 2)
        XCTAssertEqual(scanFirst.labels, [EditBatch.mediaScanLabel])
        XCTAssertTrue(h.service.coordinator.project.markers.contains { $0.id == "mk_mike2" }, "Mike's edit stays")
    }

    func testHeadlessUndoSeveralSteps() throws {
        let folder = TempFolder()
        let url = try APIFixture.write(to: folder.url)
        let original = try ProjectFile.load(from: url).project
        try headless(url) { service in
            _ = try service.apply(ApplyRequest(label: "Cut", commands: [.blade(at: t(10))]), context: CallContext(author: "claude"))
        }
        try headless(url) { service in
            _ = try service.apply(ApplyRequest(label: "Marker", commands: [.addMarker(marker: Marker(id: "mk_new", time: t(5), name: "New"))]), context: CallContext(author: "claude"))
        }
        // The same checks on the history kept on disk.
        assertServiceError(.notYours) { _ = try headless(url) { try $0.undo(expectedRevision: nil, count: 2, author: "codex") } }
        assertServiceError(.nothingToUndo) { _ = try headless(url) { try $0.undo(expectedRevision: nil, count: 3, author: "claude") } }
        let undone = try headless(url) { try $0.undo(expectedRevision: nil, count: 2, author: "claude") }
        XCTAssertEqual(undone.labels, ["Marker", "Cut"])
        XCTAssertEqual(try ProjectFile.load(from: url).project, original)
    }

    func testFailedEditKeepsEditErrorWording() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        XCTAssertThrowsError(try h.apply(.removeClips(clipIDs: ["clip_nope"]))) { error in
            let service = error as? ServiceError
            XCTAssertEqual(service?.code, "notFound")
            XCTAssertEqual(service?.message, "Not found: clip clip_nope")
        }
    }

    func testUndoAndRedoInMemory() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let before = h.service.coordinator.project
        try h.apply(.blade(at: t(10)), label: "Cut")
        let undone = try h.service.undo(expectedRevision: 2)
        XCTAssertEqual(undone.label, "Cut")
        XCTAssertEqual(undone.revision, 3)
        XCTAssertEqual(h.service.coordinator.project, before)
        let redone = try h.service.redo(expectedRevision: nil)
        XCTAssertEqual(redone.label, "Cut")
        assertServiceError(.nothingToRedo) { _ = try h.service.redo(expectedRevision: nil) }
        assertServiceError(.staleRevision) { _ = try h.service.undo(expectedRevision: 1) }
    }

    func testHeadlessUndoWorksAcrossSessions() throws {
        let folder = TempFolder()
        let url = try APIFixture.write(to: folder.url)
        let original = try ProjectFile.load(from: url).project

        try headless(url) { service in
            _ = try service.apply(ApplyRequest(label: "Cut", commands: [.blade(at: t(10))]), context: CallContext(author: "claude"))
        }
        try headless(url) { service in
            _ = try service.apply(ApplyRequest(label: "Marker", commands: [.addMarker(marker: Marker(id: "mk_new", time: t(5), name: "New"))]), context: CallContext(author: "codex"))
        }
        let history = try headless(url) { $0.history(limit: 10) }
        XCTAssertEqual(history.undo.map(\.label), ["Marker", "Cut"])
        XCTAssertEqual(history.undo.map(\.author), ["codex", "claude"])

        let first = try headless(url) { try $0.undo(expectedRevision: nil) }
        XCTAssertEqual(first.label, "Marker")
        XCTAssertEqual(try ProjectFile.load(from: url).project.markers.map(\.id), ["mk_s2"])
        let second = try headless(url) { try $0.undo(expectedRevision: nil) }
        XCTAssertEqual(second.label, "Cut")
        XCTAssertEqual(try ProjectFile.load(from: url).project, original)
        try headless(url) { service in
            XCTAssertThrowsError(try service.undo(expectedRevision: nil))
        }
        let redone = try headless(url) { try $0.redo(expectedRevision: nil) }
        XCTAssertEqual(redone.label, "Cut")
        XCTAssertEqual(try ProjectFile.load(from: url).project.track(named: "Camera")?.clips.count, 3)
    }

    func testHeadlessHistoryGoesStaleWhenTheProjectMovesOn() throws {
        let folder = TempFolder()
        let url = try APIFixture.write(to: folder.url)
        try headless(url) { service in
            _ = try service.apply(ApplyRequest(label: "Cut", commands: [.blade(at: t(10))]), context: CallContext(author: "claude"))
        }
        // An edit made somewhere that doesn't record headless history (the app).
        let session = try ProjectSession.open(url, owner: .app)
        try session.coordinator.apply(EditBatch(label: "Mike's edit", commands: [.blade(at: t(20))]))
        session.close()
        try headless(url) { service in
            assertServiceError(.nothingToUndo) { _ = try service.undo(expectedRevision: nil) }
        }
    }

    func testHeadlessIdempotencySurvivesReopening() throws {
        let folder = TempFolder()
        let url = try APIFixture.write(to: folder.url)
        let request = ApplyRequest(label: "Cut", commands: [.blade(at: t(10))], idempotencyKey: "cut-10")
        let first = try headless(url) { try $0.apply(request, context: CallContext()) }
        let second = try headless(url) { try $0.apply(request, context: CallContext()) }
        XCTAssertFalse(first.repeated)
        XCTAssertTrue(second.repeated)
        XCTAssertEqual(second.revision, first.revision)
        XCTAssertEqual(try ProjectFile.load(from: url).project.track(named: "Camera")?.clips.count, 3)
    }

    func testIdempotencyKeysHoldBetweenTheAppAndTheCLI() throws {
        let folder = TempFolder()
        let url = try APIFixture.write(to: folder.url)
        func hosted<R>(_ body: (TandemService) throws -> R) throws -> R {
            let session = try ProjectSession.open(url, owner: .app)
            let service = TandemService(session: session, mode: .hosted, analysis: FakeAnalysis(), renderer: FakeRenderer())
            defer {
                service.shutdown()
                session.close()
            }
            return try body(service)
        }
        // Applied through the app, which quits before the agent hears back;
        // the agent's retry reaches the CLI.
        let cut = ApplyRequest(label: "Cut", commands: [.moveClips(clipIDs: ["clip_brl1"], delta: t(1), includeLinked: false)], idempotencyKey: "move-broll")
        let first = try hosted { try $0.apply(cut, context: CallContext()) }
        let retried = try headless(url) { try $0.apply(cut, context: CallContext()) }
        XCTAssertTrue(retried.repeated)
        XCTAssertEqual(retried.revision, first.revision)
        // And the other way round.
        let again = ApplyRequest(label: "Again", commands: [.moveClips(clipIDs: ["clip_brl1"], delta: t(1), includeLinked: false)], idempotencyKey: "move-broll-2")
        _ = try headless(url) { try $0.apply(again, context: CallContext()) }
        XCTAssertTrue(try hosted { try $0.apply(again, context: CallContext()) }.repeated)
        XCTAssertEqual(try ProjectFile.load(from: url).project.clip("clip_brl1")?.start, t(22), "each move once")
    }

    func testValidateReportsMissingFiles() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        try FileManager.default.createDirectory(at: h.folder.file("music"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: h.folder.file("music/bed.m4a").path, contents: Data())
        let result = h.service.validate()
        XCTAssertFalse(result.ok)
        let missing = result.issues.filter { $0.message.contains("is missing") }
        XCTAssertEqual(Set(missing.compactMap(\.objectID)), ["med_camera", "med_screen", "med_broll"])
    }

    /// A LUT that can't be read, and a still that's there but isn't a
    /// picture (a failed download's error page), are reported; a still
    /// that's simply gone is reported once, as missing media.
    func testValidateReportsUnreadableLUTsAndStills() throws {
        var project = APIFixture.project()
        project.media.append(MediaItem(id: "med_logo", path: "graphics/logo.png", kind: .image, role: .image, width: 8, height: 8))
        project.media.append(MediaItem(id: "med_gone", path: "graphics/gone.png", kind: .image, role: .image, width: 8, height: 8))
        let graphics = try XCTUnwrap(project.videoTracks.firstIndex { $0.id == "trk_graphics" })
        project.videoTracks[graphics].clips = [
            Clip(id: "clip_logo", content: .media(mediaID: "med_logo"), start: t(1), duration: t(2),
                 video: VideoProperties(effects: [Effect(type: "lut", params: ["path": .string("assets/lut/gone.cube")])])),
            Clip(id: "clip_gone", content: .media(mediaID: "med_gone"), start: t(4), duration: t(2))
        ]
        let h = try ServiceHarness(project: project)
        defer { h.close() }
        try FileManager.default.createDirectory(at: h.folder.file("graphics"), withIntermediateDirectories: true)
        try Data("<html>404</html>".utf8).write(to: h.folder.file("graphics/logo.png"))
        let issues = h.service.validate().issues
        XCTAssertTrue(issues.contains { $0.message.contains("assets/lut/gone.cube") && $0.objectID == "clip_logo" }, "\(issues)")
        XCTAssertTrue(issues.contains { $0.message.contains("graphics/logo.png") && $0.objectID == "clip_logo" }, "\(issues)")
        XCTAssertEqual(issues.filter { $0.message.contains("graphics/gone.png") }.count, 1, "\(issues)")
    }

    func testMediaListsUsageAndAnalysis() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let result = try await h.service.media(refresh: false)
        let camera = try XCTUnwrap(result.items.first { $0.id == "med_camera" })
        XCTAssertEqual(camera.clips, 4)
        XCTAssertFalse(camera.exists)
        XCTAssertEqual(camera.analysis["transcript"]?.state, "ready")
        XCTAssertEqual(camera.analysis["matte"]?.state, "none")
        XCTAssertNil(result.items.first { $0.id == "med_music" }?.analysis["matte"])
    }

    func testLoudnessShowsTheLevellingGain() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        h.analysis.measured["med_camera"] = Loudness(integratedLUFS: -21.5, truePeakDBTP: -3, loudnessRange: 6)
        let result = try h.service.loudness(mediaID: nil)
        XCTAssertEqual(result.target, -14)
        XCTAssertEqual(result.speechLoudness, -20)
        let voice = try XCTUnwrap(result.clips.first { $0.clipID == "clip_voc1" })
        XCTAssertEqual(voice.normalizeGainDB ?? 0, 7.5, accuracy: 1e-9)
        XCTAssertTrue(voice.speech)
        XCTAssertEqual(result.clips.first { $0.clipID == "clip_mus1" }?.speech, false)
        XCTAssertEqual(result.media.first { $0.mediaID == "med_music" }?.state, "none")
        // The fixture's voice is on the old -14 default, not the speech level.
        XCTAssertTrue(result.readableText.contains("2 of 2 speech clips aren't at the speech level"), result.readableText)

        // The same sum the render makes: at most 30 dB, nothing for silence.
        h.analysis.measured["med_camera"] = Loudness(integratedLUFS: -60, truePeakDBTP: -40, loudnessRange: 6)
        XCTAssertEqual(try h.service.loudness(mediaID: "med_camera").clips.first?.normalizeGainDB, 30)
        h.analysis.measured["med_camera"] = Loudness(integratedLUFS: -.infinity, truePeakDBTP: -.infinity, loudnessRange: 0)
        XCTAssertEqual(try h.service.loudness(mediaID: "med_camera").clips.first?.normalizeGainDB, 0)
    }

    /// A quiet mic with a bump at full scale: levelling would put it 23 dB
    /// over, so normalising holds it, and the loudness report says which
    /// clips a limiter holds and which nothing holds yet.
    func testNormalizeSpeechHoldsAQuietMicsPeaksAndLoudnessSaysSo() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        h.analysis.measured["med_camera"] = Loudness(integratedLUFS: -43.5, truePeakDBTP: -0.1, loudnessRange: 7)
        var report = try h.service.loudness(mediaID: nil)
        XCTAssertEqual(report.clips.first { $0.clipID == "clip_voc1" }?.peakDBTP ?? 0, 29.4, accuracy: 1e-9, "at the fixture's old -14 LUFS")
        XCTAssertTrue(report.readableText.contains("2 speech clips peak over the -1.0 dBTP ceiling once levelled (up to +29.4 dBTP), which export's limiter squashes; normalizeSpeech holds them with a compressor and a limiter."), report.readableText)

        let result = try h.apply(try CommandJSON.decode(try json(#"{"normalizeSpeech": {}}"#)))
        XCTAssertTrue(result.warnings.contains { $0.hasPrefix("Levelled to -20 LUFS, 2 speech clips would peak at up to +23.4 dBTP") }, "\(result.warnings)")
        let voice = try XCTUnwrap(h.service.coordinator.project.clip("clip_voc1")?.audio)
        XCTAssertEqual(voice.effects.map(\.type), ["compressor", "limiter"])
        report = try h.service.loudness(mediaID: nil)
        XCTAssertEqual(report.clips.first { $0.clipID == "clip_voc1" }?.limiterCeiling, -1)
        XCTAssertTrue(report.readableText.contains("Limiters hold 2 clips on Voice (they'd peak at up to +23.4 dBTP) under -1.0 dBFS."), report.readableText)
        XCTAssertFalse(report.readableText.contains("normalizeSpeech holds them"), report.readableText)
    }

    func testNormalizeSpeechFromJSONLevelsTheVoiceAndLeavesTheMusic() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let command = try CommandJSON.decode(try json(#"{"normalizeSpeech": {}}"#))
        XCTAssertEqual(command, .normalizeSpeech())
        let result = try h.apply(command)
        XCTAssertEqual(result.label, "Normalise speech clips")
        XCTAssertEqual(Set(result.changed), ["clip_voc1", "clip_voc2"])
        let project = h.service.coordinator.project
        XCTAssertEqual(project.clip("clip_voc1")?.audio?.normalizeTo, -20)
        XCTAssertEqual(project.clip("clip_mus1")?.audio?.gainDB, -31)

        // Changing the speech level moves them.
        let moved = try h.apply(.updateSettings(patch: .object(["speechLoudness": .number(-18)])))
        XCTAssertEqual(Set(moved.changed), ["clip_voc1", "clip_voc2"])
        XCTAssertEqual(h.service.coordinator.project.clip("clip_voc2")?.audio?.normalizeTo, -18)
    }

    func testTimelineJSONFiltersToTheRange() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let result = try h.service.timeline(from: t(21), to: t(24), format: .json, words: false)
        let project = try XCTUnwrap(result.project)
        XCTAssertEqual(project.track(named: "B-roll")?.clips.map(\.id), ["clip_brl1"])
        XCTAssertEqual(project.track(named: "Camera")?.clips.map(\.id), ["clip_cam1"])
        XCTAssertEqual(project.track(named: "Camera")?.transitions, [], "the dissolve needs clip_cam2, which is outside")
        XCTAssertEqual(project.track(named: "Text")?.clips, [])
        XCTAssertEqual(project.markers, [])
    }

    func testFrameWritesAFileOrReturnsBase64() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let inline = try await FrameRequest(time: t(12)).run(on: h.service, context: h.context)
        XCTAssertEqual(inline.png, FakeRenderer.png.base64EncodedString())
        XCTAssertNil(inline.path)
        let written = try await FrameRequest(time: t(12), output: "frames/f.png").run(on: h.service, context: h.context)
        XCTAssertEqual(written.path, h.folder.file("frames/f.png").standardizedFileURL.path)
        XCTAssertEqual(try Data(contentsOf: h.folder.file("frames/f.png")), FakeRenderer.png)
    }

    func testFramesAndScreenshotsNeverOverwriteTheProjectOrItsMedia() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        h.service.screenshotProvider = { FakeRenderer.png }
        try FileManager.default.createDirectory(at: h.folder.file("source"), withIntermediateDirectories: true)
        let take = h.folder.file("source/take1-camera.mov")
        try Data("camera take".utf8).write(to: take)
        let projectBytes = try Data(contentsOf: h.url)

        for output in ["source/take1-camera.mov", h.folder.file("source/take1-camera.mov").path, "Decision Models.tandem", "Other version.tandem"] {
            do {
                _ = try await FrameRequest(time: t(12), output: output).run(on: h.service, context: h.context)
                XCTFail("a frame shouldn't be written to \(output)")
            } catch {
                XCTAssertEqual((error as? ServiceError)?.code, "invalid", "\(error)")
            }
            do {
                _ = try await ScreenshotRequest(output: output).run(on: h.service, context: h.context)
                XCTFail("a screenshot shouldn't be written to \(output)")
            } catch {
                XCTAssertEqual((error as? ServiceError)?.code, "invalid", "\(error)")
            }
        }
        // Exports and review clips say so before they start, whatever renders them.
        assertServiceError(.invalid) { _ = try h.service.prepareExport(ExportRequest(output: "source/take1-camera.mov")) }
        assertServiceError(.invalid) { _ = try h.service.prepareClip(ClipRequest(start: t(0), end: t(1), output: take.path)) }
        XCTAssertEqual(try Data(contentsOf: take), Data("camera take".utf8))
        XCTAssertEqual(try Data(contentsOf: h.url), projectBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.folder.file("Other version.tandem").path))
        // Anywhere else is fine, including over an earlier frame.
        _ = try await FrameRequest(time: t(12), output: "frames/f.png").run(on: h.service, context: h.context)
        _ = try await FrameRequest(time: t(13), output: "frames/f.png").run(on: h.service, context: h.context)
    }

    func testRenderWarningsAreTheOnesThatMatterHere() async throws {
        // The renderer warns about the whole project; a frame keeps the lines
        // about what plays at its time, once each.
        let warnings = [
            "No cutout matte for source/take1-camera.mov yet (clip clip_cam1), showing the full frame.",
            "No loudness measurement for music/bed.m4a yet, so it isn't normalised.",
            "No cutout matte for source/take1-camera.mov yet (clip clip_cam1), showing the full frame.",
            "Couldn't place servers.mp4 for clip clip_brl1: gone",
            "Graphic clips aren't rendered yet (remotion:BarChart).",
            // The same take's second clip, still being matted: it plays from 30 s.
            "No cutout matte for source/take1-camera.mov yet (clip clip_cam2), showing the full frame."
        ]
        let h = try ServiceHarness(renderer: FakeRenderer(warnings: warnings))
        defer { h.close() }
        let early = try await FrameRequest(time: t(2)).run(on: h.service, context: h.context)
        XCTAssertEqual(early.warnings, [
            "No cutout matte for source/take1-camera.mov yet (clip clip_cam1), showing the full frame.",
            "No loudness measurement for music/bed.m4a yet, so it isn't normalised.",
            "Graphic clips aren't rendered yet (remotion:BarChart)."
        ], "the B-roll clip at 20 s doesn't play at 2 s")
        let broll = try await FrameRequest(time: t(21)).run(on: h.service, context: h.context)
        XCTAssertTrue(broll.warnings.contains("Couldn't place servers.mp4 for clip clip_brl1: gone"))
        XCTAssertTrue(broll.readableText.contains("\nWarning: No cutout matte for source/take1-camera.mov yet (clip clip_cam1), showing the full frame."), broll.readableText)
        let later = try await FrameRequest(time: t(31)).run(on: h.service, context: h.context)
        XCTAssertEqual(later.warnings.filter { $0.contains("No cutout matte") }, ["No cutout matte for source/take1-camera.mov yet (clip clip_cam2), showing the full frame."],
                       "only the clip in the frame, though the same file plays in both")
        let clip = try await ClipRequest(start: t(0), end: t(10)).run(on: h.service, context: h.context)
        XCTAssertEqual(clip.warnings.count, 3)
        let whole = try await ExportRequest(preset: "review").run(on: h.service, context: h.context)
        XCTAssertEqual(whole.warnings.count, 5, "no range: every line, once")
        XCTAssertTrue(whole.readableText.contains("Warning: Couldn't place servers.mp4"), whole.readableText)
        // Old results without warnings still decode.
        let old = try ServiceJSON.decoder().decode(ImageResult.self, from: Data(#"{"bytes": 3, "path": "/x.png"}"#.utf8))
        XCTAssertEqual(old.warnings, [])
    }

    func testExportReportsProgressAndResult() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let events = h.service.events.subscribe()
        let outcome = try await ExportRequest(preset: "review", from: t(10), to: t(20)).run(on: h.service, context: h.context)
        XCTAssertEqual(outcome.preset, "Review 720p")
        XCTAssertEqual(outcome.duration, t(10))
        XCTAssertTrue(outcome.path.hasSuffix("exports/Decision Models r1.mp4"), outcome.path)
        // Cancelled, the stream ends, so a missing done event fails below
        // rather than waiting forever.
        let watching = Task {
            var seen: [ExportJob] = []
            for await event in events {
                if let job = event.export { seen.append(job) }
                if event.export?.state == .done { break }
            }
            return seen
        }
        let watchdog = Task {
            try await Task.sleep(nanoseconds: 10_000_000_000)
            watching.cancel()
        }
        let seen = await watching.value
        watchdog.cancel()
        XCTAssertEqual(seen.last?.state, .done, "no done event within 10 s")
        XCTAssertEqual(seen.first?.state, .running)
        XCTAssertEqual(seen.last?.progress, 1)
        XCTAssertTrue(h.service.status().exports.isEmpty)
        assertServiceError(.notFound) { _ = try h.service.prepareExport(ExportRequest(preset: "vhs")) }
    }

    /// What reached the fake renderer: preset, size, codec, bitrate, format.
    func rendered(_ outcome: ExportOutcome) throws -> String {
        try String(contentsOfFile: outcome.path, encoding: .utf8)
    }

    /// Presets set the quality and the canvas sets the shape, so a native
    /// portrait project exports 1080x1920 at the 1080p rate, by default and
    /// with the short preset, and the result says what it used.
    func testExportFollowsAPortraitCanvas() async throws {
        var project = APIFixture.project()
        project.settings.width = 1080
        project.settings.height = 1920
        let h = try ServiceHarness(project: project)
        defer { h.close() }

        let standard = try await ExportRequest(output: "exports/default.mp4", unreviewed: true).run(on: h.service, context: h.context)
        XCTAssertEqual(standard.preset, "YouTube 1080p")
        XCTAssertEqual(standard.width, 1080)
        XCTAssertEqual(standard.height, 1920)
        XCTAssertEqual(standard.codec, .h264)
        XCTAssertEqual(standard.videoBitrate, 20_000_000)
        XCTAssertEqual(standard.audioBitrate, 320_000)
        XCTAssertNil(standard.format)
        XCTAssertEqual(standard.warnings, [])
        XCTAssertEqual(try rendered(standard), "fake movie YouTube 1080p 1080x1920 h264 20000000 main")
        XCTAssertTrue(standard.readableText.hasPrefix("Wrote \(standard.path) (YouTube 1080p: 1080x1920 H.264 at 20 Mbps, 01:00.000 long) in "), standard.readableText)

        let short = try await ExportRequest(preset: "short", output: "exports/short.mp4", unreviewed: true).run(on: h.service, context: h.context)
        XCTAssertEqual(short.preset, "Short 9:16")
        XCTAssertNil(short.format, "the canvas is the short")
        XCTAssertEqual(try rendered(short), "fake movie Short 9:16 1080x1920 h264 20000000 main")

        let hd = try await ExportRequest(preset: "youtube1080", output: "exports/1080.mp4").run(on: h.service, context: h.context)
        XCTAssertEqual(try rendered(hd), "fake movie YouTube 1080p 1080x1920 h264 20000000 main", "still portrait")

        let uhd = try await ExportRequest(preset: "youtube4k", output: "exports/4k.mp4").run(on: h.service, context: h.context)
        XCTAssertEqual(try rendered(uhd), "fake movie YouTube 4K 2160x3840 hevc 80000000 main")
        XCTAssertEqual(uhd.warnings, ["YouTube 4K upscales the 1080x1920 canvas to 2160x3840, so it's no sharper than the canvas."])
        XCTAssertTrue(uhd.readableText.contains("\nWarning: YouTube 4K upscales"), uhd.readableText)

        // A review clip keeps the shape too.
        let clip = try await ClipRequest(start: t(0), end: t(5)).run(on: h.service, context: h.context)
        XCTAssertEqual(try rendered(clip), "fake movie Review 720p 720x1280 h264 5000000 main")

        // Frames of the portrait format are frames of the canvas.
        let frame = try await FrameRequest(time: t(1), format: "portrait").run(on: h.service, context: h.context)
        XCTAssertEqual(frame.bytes, FakeRenderer.png.count)
    }

    func testTheShortPresetNeedsAPortraitFrame() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        XCTAssertThrowsError(try h.service.prepareExport(ExportRequest(preset: "short", unreviewed: true))) { error in
            let failure = error as? ServiceError
            XCTAssertEqual(failure?.code, ServiceError.Code.notFound.rawValue)
            XCTAssertTrue(failure?.message.contains("`tandem short --apply`") ?? false, "\(error)")
            XCTAssertTrue(failure?.message.hasSuffix("use --preset youtube4k.") ?? false, "\(error)")
        }
        // The landscape project's default is still 4K.
        let standard = try await ExportRequest(output: "exports/default.mp4", unreviewed: true).run(on: h.service, context: h.context)
        XCTAssertEqual(try rendered(standard), "fake movie YouTube 4K 3840x2160 hevc 80000000 main")

        // Once the short is laid out, the short preset renders its format.
        _ = try h.service.short(ShortRequest(apply: true), context: h.context)
        let short = try await ExportRequest(preset: "short", output: "exports/short.mp4", unreviewed: true).run(on: h.service, context: h.context)
        XCTAssertEqual(short.format, "portrait")
        XCTAssertEqual(try rendered(short), "fake movie Short 9:16 1080x1920 h264 20000000 portrait")
        XCTAssertTrue(short.readableText.contains("(Short 9:16: 1080x1920 H.264 at 20 Mbps, portrait format, 01:00.000 long)"), short.readableText)
        let format = try await ExportRequest(output: "exports/portrait.mp4", format: "portrait", unreviewed: true).run(on: h.service, context: h.context)
        XCTAssertEqual(try rendered(format), "fake movie YouTube 1080p 1080x1920 h264 20000000 portrait", "the default follows the format's frame")

        assertServiceError(.notFound) { _ = try h.service.prepareExport(ExportRequest(format: "square")) }
        XCTAssertThrowsError(try h.service.prepareExport(ExportRequest(preset: "vhs"))) { error in
            XCTAssertEqual("\(error)", "No export preset \"vhs\". Presets: youtube4k, youtube1080, review, short.")
        }
    }

    func testShortCopyIsAPortraitProjectOfItsOwn() throws {
        // "YouTube shorts are always portrait": the app shows a project's
        // canvas, so the short gets a 1080x1920 project beside the long
        // one, which stays as it was.
        let h = try ServiceHarness()
        defer { h.close() }
        let before = h.service.coordinator.snapshot()
        let dry = try h.service.short(ShortRequest(copy: true), context: h.context)
        XCTAssertNil(dry.copy, "a dry run makes nothing")
        let result = try h.service.short(ShortRequest(apply: true, copy: true), context: h.context)
        let copy = URL(fileURLWithPath: try XCTUnwrap(result.copy))
        XCTAssertEqual(copy.lastPathComponent, h.url.deletingPathExtension().lastPathComponent + " Short.tandem")
        XCTAssertEqual(copy.deletingLastPathComponent().standardizedFileURL, h.url.deletingLastPathComponent().standardizedFileURL, "beside the long one")
        let (short, _) = try ProjectFile.load(from: copy)
        XCTAssertEqual(short.settings.width, 1080)
        XCTAssertEqual(short.settings.height, 1920)
        XCTAssertTrue(short.settings.alternateFormats.isEmpty)
        XCTAssertNotEqual(short.id, before.project.id)
        XCTAssertTrue(short.allTracks.flatMap(\.clips).allSatisfy { $0.video?.formatOverrides.isEmpty ?? true })
        XCTAssertTrue(result.readableText.contains("Short.tandem"), result.readableText)

        let (project, revision) = h.service.coordinator.snapshot()
        XCTAssertEqual(revision, before.revision, "the long video isn't edited")
        XCTAssertEqual(project.settings.width, 3840)
        XCTAssertTrue(project.settings.alternateFormats.isEmpty)

        XCTAssertThrowsError(try h.service.short(ShortRequest(apply: true, copy: true), context: h.context), "never replaces a file") { error in
            XCTAssertTrue("\(error)".contains("already"), "\(error)")
        }
        let named = try h.service.short(ShortRequest(apply: true, copy: true, copyPath: "Short v2.tandem"), context: h.context)
        XCTAssertEqual(named.copy.map { URL(fileURLWithPath: $0).lastPathComponent }, "Short v2.tandem")
    }

    func testShortRefusesACanvasThatsAlreadyNineBySixteen() throws {
        var project = APIFixture.project()
        project.settings.width = 1080
        project.settings.height = 1920
        let h = try ServiceHarness(project: project)
        defer { h.close() }
        XCTAssertThrowsError(try h.service.short(ShortRequest(apply: true), context: h.context)) { error in
            XCTAssertEqual((error as? ServiceError)?.code, ServiceError.Code.invalid.rawValue)
            XCTAssertTrue("\(error)".contains("`tandem export --preset short`"), "\(error)")
        }
        XCTAssertEqual(h.service.coordinator.project.settings.alternateFormats, [], "nothing changed")
    }

    func testClipUsesTheReviewPresetAndItsRange() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let outcome = try await ClipRequest(start: t(5), end: t(7.5)).run(on: h.service, context: h.context)
        XCTAssertEqual(outcome.duration, t(2.5))
        XCTAssertTrue(outcome.path.hasSuffix("exports/review 00.05.000-00.07.500.mp4"), outcome.path)
    }

    func testWatchWaitsForTheNextChange() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let quiet = await h.service.watch(after: nil, timeout: 0.05)
        XCTAssertFalse(quiet.changed)
        let service = h.service
        let waiter = Task { await service.watch(after: 1, timeout: 5) }
        try await Task.sleep(nanoseconds: 50_000_000)
        try h.apply(.blade(at: t(10)), label: "Cut")
        let result = await waiter.value
        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.revision, 2)
        XCTAssertEqual(result.events.map(\.label), ["Cut"])
        // Already past the revision: returns at once.
        let immediate = await h.service.watch(after: 1, timeout: 5)
        XCTAssertTrue(immediate.changed)
    }

    func testJobUpdatesReachWatchers() async throws {
        let h = try ServiceHarness()
        let events = h.service.events.subscribe()
        let job = JobStatus(id: "job_1", kind: .transcript, mediaID: "med_camera", state: .running, progress: 0.4)
        h.analysis.emit([job])
        var iterator = events.makeAsyncIterator()
        let event = await iterator.next()
        XCTAssertEqual(event?.kind, .jobs)
        XCTAssertEqual(event?.jobs, [job])
        XCTAssertEqual(h.service.status().jobs, [job])
        XCTAssertTrue(h.service.status().readableText.contains("transcript med_camera running 40%"))
        let media = try await h.service.media(refresh: false)
        XCTAssertEqual(media.items.first { $0.id == "med_camera" }?.analysis["transcript"]?.state, "ready", "a cached result wins over a job")
        h.close()
        h.analysis.emit([])
        let after = await iterator.next()
        XCTAssertNil(after, "shutting down ends the stream")
    }

    func testScreenshotNeedsTheApp() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        do {
            _ = try await h.service.screenshot(output: nil)
            XCTFail("expected an error")
        } catch let error as ServiceError {
            XCTAssertEqual(error.code, "unavailable")
        }
        h.service.screenshotProvider = { FakeRenderer.png }
        let shot = try await h.service.screenshot(output: nil)
        XCTAssertEqual(shot.bytes, FakeRenderer.png.count)
    }

    func testEffectsCatalogue() throws {
        let all = try EffectsResult.catalog()
        XCTAssertTrue(all.effects.contains { $0.type == "dropShadow" })
        XCTAssertEqual(all.layouts.map(\.preset), LayoutPreset.allCases)
        XCTAssertEqual(try EffectsResult.catalog(type: "BLUR").effects.map(\.type), ["blur"])
        assertServiceError(.notFound) { _ = try EffectsResult.catalog(type: "glitter") }
    }

    func testGenericHandlerDecodesAndEncodesJSON() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let body = Data(#"{"commands": [{"blade": {"at": "00:10.000"}}], "label": "Cut"}"#.utf8)
        let data = try await h.service.handle(.apply, body: body, context: h.context)
        let result = try ServiceJSON.decoder().decode(ApplyResult.self, from: data)
        XCTAssertEqual(result.label, "Cut")
        do {
            _ = try await h.service.handle(.apply, body: Data(#"{"commands": [{"blade": {"att": 10}}]}"#.utf8), context: h.context)
            XCTFail("expected an error")
        } catch let error as ServiceError {
            XCTAssertEqual(error.code, "badRequest")
            XCTAssertTrue(error.message.contains("commands[0].blade: unknown field \"att\" (did you mean \"at\"?)"), error.message)
        }
    }

    /// Frames, clips, checks and exports render the project as it's saved,
    /// never the app viewer's drag previews, even when the app hosts the
    /// API: the context they're all built from carries none (issue #60).
    func testRendersNeverUseTheViewersLivePreviews() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let context = try h.service.renderContext(h.service.coordinator.project, format: nil)
        XCTAssertNil(context.liveOverrides)
    }
}
