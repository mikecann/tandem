import AppKit
import SwiftUI
import TandemAPI
import TandemCore
import TandemRender
import UniformTypeIdentifiers

/// Opens, creates and versions projects, and keeps the recent list.
@MainActor
final class ProjectDocuments: NSObject, NSMenuDelegate {
    static let shared = ProjectDocuments()

    private(set) var windows: [ProjectWindowController] = []
    private(set) var recent = RecentProjects.load()
    var keymap: Keymap = .empty {
        didSet { for controller in windows { controller.keymap = keymap } }
    }
    /// Set while quitting, so closing the last window doesn't bring up the
    /// welcome window.
    var isTerminating = false
    private var welcome: WelcomeWindowController?

    static let tandemType = UTType(filenameExtension: ProjectFile.fileExtension) ?? .json

    override init() {
        super.init()
        // `tandem rename` moves the project's entry in the defaults itself,
        // then says so; read the list again, or the next save here would put
        // the old path back.
        DistributedNotificationCenter.default().addObserver(forName: ProjectPlaces.renamedNotification, object: nil, queue: .main) { [weak self] note in
            guard (note.object as? String) == (AppDefaults.suiteName ?? ProjectPlaces.appDomain) else { return }
            MainActor.assumeIsolated { self?.reloadRecent() }
        }
    }

    func reloadRecent() {
        recent = RecentProjects.load()
        welcome?.refresh()
    }

    // MARK: - Opening

    /// Projects waiting for a CLI command or `tandem serve` to let go.
    private(set) var opening: Set<URL> = []
    /// True while a project is still on its way, so launch doesn't show the
    /// welcome window in the meantime.
    var isOpening: Bool { !opening.isEmpty }

    /// Opens a project, or brings its window forward if it's already open.
    /// Returns nil if it failed, or if it's waiting for another process to
    /// let go, in which case the window comes up when it does.
    @discardableResult
    func open(_ url: URL, frame: NSRect? = nil) -> ProjectWindowController? {
        let url = url.standardizedFileURL
        // Quitting to reopen on a new build: it goes in the new one's list,
        // or it would open here only to close again straight away.
        if AppUpdate.shared.isReopening {
            AppUpdate.shared.openAfterReopening(url)
            return nil
        }
        if let existing = windows.first(where: { $0.model.fileURL.standardizedFileURL == url }) {
            existing.showWindow(nil)
            return existing
        }
        do {
            return opened(try ProjectSession.open(url, owner: .app), url: url, frame: frame)
        } catch {
            if Self.isLocked(error) {
                openWhenFree(url, frame: frame)
            } else {
                failedToOpen(url, error)
            }
            return nil
        }
    }

    /// A CLI command has the project for a moment, or `tandem serve` has
    /// it open: wait, asking the server to hand it over. Agents keep
    /// working while Tandem restarts, so a slow command (a media refresh,
    /// captions) may have it when Tandem opens again; the wait is long
    /// enough for that, and ends the moment the project is free.
    private func openWhenFree(_ url: URL, frame: NSRect?) {
        guard opening.insert(url).inserted else { return }
        Task { @MainActor in
            do {
                let session = try await ProjectSession.open(url, owner: .app, waitingUpTo: 30)
                self.opening.remove(url)
                // Tandem is quitting to reopen on a new build, which has it
                // on its list already (AppUpdate.openProjects).
                if AppUpdate.shared.isReopening {
                    _ = session.close()
                    AppUpdate.shared.openAfterReopening(url)
                    return
                }
                self.opened(session, url: url, frame: frame)
            } catch {
                self.opening.remove(url)
                self.failedToOpen(url, error)
            }
        }
    }

    @discardableResult
    private func opened(_ session: ProjectSession, url: URL, frame: NSRect?) -> ProjectWindowController {
        let controller = present(EditorModel(session: session), frame: frame)
        noteRecent(url)
        // Pick up files added to the folder while Tandem was closed.
        controller.model.rescanMedia(ifOlderThan: 0)
        // A project from another Mac, or a tidied folder, may have lost some.
        RelinkPrompt.checkAfterOpening(controller)
        return controller
    }

    private func failedToOpen(_ url: URL, _ error: Error) {
        if (error as NSError).domain == NSCocoaErrorDomain, (error as NSError).code == NSFileReadNoSuchFileError {
            recent.remove(url.path)
            recent.save()
        }
        // Saved by a build installed since this one started: reopen on it
        // rather than leave Mike at "saved by a newer Tandem".
        if AppUpdate.shared.handleFailedOpen(url) {
            if windows.isEmpty && opening.isEmpty && !isTerminating && !AppUpdate.shared.isReopening { showWelcome() }
            return
        }
        alert("Couldn't open \(url.lastPathComponent)", EditorModel.describe(error))
        if windows.isEmpty && opening.isEmpty && !isTerminating { showWelcome() }
    }

    private static func isLocked(_ error: Error) -> Bool {
        guard let edit = error as? EditError, case .locked = edit else { return false }
        return true
    }

    private func present(_ model: EditorModel, frame: NSRect?) -> ProjectWindowController {
        let controller = ProjectWindowController(model: model, keymap: keymap, frame: frame)
        controller.onClose = { [weak self] closed in
            self?.windows.removeAll { $0 === closed }
            guard let self, self.windows.isEmpty else { return }
            FrameRenderer.releaseCachedFrames()
            guard !self.isTerminating else { return }
            self.showWelcome()
        }
        windows.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        welcome?.close()
        welcome = nil
        model.startAPI(screenshot: controller.screenshotProvider())
        return controller
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [Self.tandemType]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose a Tandem project"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { open(url) }
    }

    /// New project: pick the video's folder and a project named after it is
    /// made inside, with Mike's standard tracks, and the folder is scanned.
    func newProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Create project"
        panel.message = "Choose the video's folder. The project is saved inside it."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        createProject(inFolder: folder)
    }

    /// Makes `<folder>/<folder name>.tandem` and opens it, or opens the
    /// project that's already there.
    @discardableResult
    func createProject(inFolder folder: URL) -> ProjectWindowController? {
        let name = folder.lastPathComponent
        let url = folder.appendingPathComponent("\(name).\(ProjectFile.fileExtension)")
        if FileManager.default.fileExists(atPath: url.path) {
            return open(url)
        }
        do {
            let session = try ProjectSession.create(at: url, name: Self.projectName(forFolder: name), owner: .app)
            return opened(session, url: url, frame: nil)
        } catch {
            alert("Couldn't create the project", EditorModel.describe(error))
            return nil
        }
    }

    /// `decision-models` becomes "Decision models".
    nonisolated static func projectName(forFolder folder: String) -> String {
        let words = folder.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        guard let first = words.first else { return folder }
        return first.uppercased() + words.dropFirst()
    }

    /// Save As for versions: writes the project to `Name v2.tandem` (or a
    /// name you pick) and continues editing the new file.
    func saveVersion(of model: EditorModel) {
        let folder = model.fileURL.deletingLastPathComponent()
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        let panel = NSSavePanel()
        panel.allowedContentTypes = [Self.tandemType]
        panel.directoryURL = folder
        panel.nameFieldStringValue = VersionNaming.nextName(after: model.fileName, existing: existing)
        panel.message = "Save a new version. You keep editing the new file; the old one stays as it is now."
        guard panel.runModal() == .OK, let target = panel.url else { return }
        saveVersion(of: model, to: target)
    }

    /// Writes the project to `target` and swaps the window over to it. The
    /// old file is saved as it stands and closed.
    @discardableResult
    func saveVersion(of model: EditorModel, to target: URL) -> ProjectWindowController? {
        let target = target.standardizedFileURL
        guard target != model.fileURL.standardizedFileURL else { return nil }
        if windows.contains(where: { $0.model.fileURL.standardizedFileURL == target }) {
            alert("Couldn't save the version", "\(target.lastPathComponent) is open in another window.")
            return nil
        }
        do {
            try model.session.save()
            let (project, revision) = model.session.coordinator.snapshot()
            var moved = VersionNaming.relocated(project, from: model.fileURL.deletingLastPathComponent(), to: target.deletingLastPathComponent())
            // Named after its file ("Video v2"), so its window, the project
            // list and its exports tell it from the one it came from.
            moved.name = target.deletingPathExtension().lastPathComponent
            // A file being replaced may have left a journal or undo history
            // behind; replaying or undoing them over the new version would
            // bring back its old edits.
            ProjectFile.forgetHistory(of: target)
            try ProjectFile.save(moved, revision: revision, to: target)
            // Agent edits waiting for review go with Mike to the version he
            // carries on in; its clips keep their IDs.
            try? model.session.review.log.save(to: ProjectFile.reviewURL(for: target))
        } catch {
            alert("Couldn't save the version", EditorModel.describe(error))
            return nil
        }
        // Open the new file before closing the old one, so the welcome
        // window doesn't flash up in between, and a failed open leaves the
        // old window where it was.
        let old = windows.first { $0.model === model }
        guard let controller = open(target, frame: old?.window?.frame) else { return nil }
        old?.close()
        controller.model.show(.info, "Now editing \(target.lastPathComponent).")
        return controller
    }

    // MARK: - The project list's menu

    /// Duplicate on the project list: pick a folder, copy the project there
    /// (`ProjectDuplicator`: it plays the same media from where it is) and
    /// open the copy.
    func duplicateProject(_ url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Duplicate here"
        panel.message = "Choose a folder for the copy of \(name). It plays the same media files, from where they are now."
        // The folder the video's folder is in, so its neighbours show.
        panel.directoryURL = url.deletingLastPathComponent().deletingLastPathComponent()
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Task { @MainActor in
            do {
                let copy = try await ProjectArchiver.onBackgroundThread { try ProjectDuplicator.duplicate(url, into: folder) }
                self.noteRecent(copy)
                self.open(copy)
            } catch {
                self.alert("Couldn't duplicate \(name)", EditorModel.describe(error))
            }
        }
    }

    /// Rename on the project list: the file and the name Tandem shows
    /// (`ProjectRenamer`), keeping its place in the list and where its
    /// timeline and window were.
    func renameProject(_ url: URL) {
        let current = url.deletingPathExtension().lastPathComponent
        let prompt = NSAlert()
        prompt.messageText = "Rename \(current)"
        prompt.informativeText = "The project file and the name Tandem shows both change. Its media and exports stay as they are."
        let field = NSTextField(string: current)
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        prompt.accessoryView = field
        prompt.addButton(withTitle: "Rename")
        prompt.addButton(withTitle: "Cancel")
        prompt.window.initialFirstResponder = field
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != current else { return }
        do {
            let renamed = try ProjectRenamer.rename(url, to: name)
            noteRenamed(url, to: renamed)
        } catch {
            alert("Couldn't rename \(current)", EditorModel.describe(error))
        }
    }

    /// Everything the app keeps by a project's path follows it.
    func noteRenamed(_ old: URL, to new: URL) {
        recent.replace(old.path, with: new.path)
        recent.save()
        TimelinePlacement.move(from: old, to: new)
        WindowPlacement.move(from: old, to: new)
        welcome?.refresh()
    }

    func showInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Takes a project off the list. The project itself stays where it is.
    func removeFromRecent(_ url: URL) {
        recent.remove(url.path)
        recent.save()
        welcome?.refresh()
    }

    // MARK: - Recent projects

    private func noteRecent(_ url: URL) {
        recent.add(url.path)
        recent.save()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let urls = recent.existing()
        for url in urls {
            let item = NSMenuItem(title: url.deletingPathExtension().lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.toolTip = url.path
            item.image = ProjectIcons.shared.menuImage(for: url)
            menu.addItem(item)
        }
        if urls.isEmpty {
            menu.addItem(withTitle: "No recent projects", action: nil, keyEquivalent: "").isEnabled = false
        } else {
            menu.addItem(.separator())
            let clear = NSMenuItem(title: "Clear menu", action: #selector(clearRecent(_:)), keyEquivalent: "")
            clear.target = self
            menu.addItem(clear)
        }
    }

    @objc private func openRecent(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { open(url) }
    }

    @objc private func clearRecent(_ sender: Any?) {
        recent = RecentProjects()
        recent.save()
        welcome?.refresh()
    }

    // MARK: - Welcome

    func showWelcome() {
        if welcome == nil {
            welcome = WelcomeWindowController(documents: self)
        }
        welcome?.refresh()
        welcome?.showWindow(nil)
        welcome?.window?.makeKeyAndOrderFront(nil)
    }

    /// True when the welcome window is on screen.
    var isWelcomeVisible: Bool { welcome?.window?.isVisible == true }

    /// True when a window other than the welcome one is up (Settings, the
    /// asset library), which an idle reopen would close under Mike.
    var hasOtherWindows: Bool {
        NSApp.windows.contains { $0.isVisible && $0 !== welcome?.window && $0.className != "NSStatusBarWindow" }
    }

    func closeAll() {
        for controller in windows { controller.close() }
    }

    /// Saves each window's edits, and when any won't save, asks whether to
    /// go ahead anyway (closing or quitting loses them). True to go ahead.
    static func confirmUnsaved(_ controllers: [ProjectWindowController], quitting: Bool) -> Bool {
        var failed: [(file: String, reason: String)] = []
        for controller in controllers where controller.model.session.isDirty {
            do {
                try controller.model.session.save()
            } catch {
                let reason = controller.model.session.saveProblem ?? EditorModel.describe(error)
                controller.model.noteSaveProblem(reason)
                failed.append((controller.model.fileName, reason))
            }
        }
        guard let first = failed.first else { return true }
        let text = SaveProblem.closeAlert(files: failed.map(\.file), reason: first.reason, quitting: quitting)
        let alert = NSAlert()
        alert.messageText = text.title
        alert.informativeText = text.detail
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Keep it open")
        alert.addButton(withTitle: quitting ? "Quit anyway" : "Close anyway")
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// The open project a link names: by its name, its file's name (with
    /// or without the extension) or its path, ignoring case.
    func window(named name: String) -> ProjectWindowController? {
        windows.first { Self.names(name, fileURL: $0.model.fileURL, projectName: $0.model.project.name) }
    }

    nonisolated static func names(_ name: String, fileURL: URL, projectName: String) -> Bool {
        let file = fileURL.standardizedFileURL
        let candidates = [projectName, file.lastPathComponent, file.deletingPathExtension().lastPathComponent, file.path]
        return candidates.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    var frontmost: ProjectWindowController? {
        windows.first { $0.window?.isKeyWindow == true } ?? windows.first { $0.window?.isMainWindow == true } ?? windows.last
    }

    private func alert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
}
