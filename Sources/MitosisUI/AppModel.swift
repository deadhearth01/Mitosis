import AppKit
import MitosisCore
import Observation
import SwiftUI
import os

/// What a dialog in the main window is asking about.
enum AppPrompt: Identifiable {
    enum Action: Equatable {
        case refresh
        case restyle(Badge)
        case delete(deleteData: Bool)
        case clean

        var verb: String {
            switch self {
            case .refresh: return "Refresh"
            case .restyle: return "Update Badge"
            case .delete: return "Delete"
            case .clean: return "Clean Caches"
            }
        }
    }

    case quitFirst(RegistryEntry, Action)
    case confirmDelete(RegistryEntry)
    case confirmClean(RegistryEntry)
    case message(title: String, text: String)

    var id: String {
        switch self {
        case .quitFirst(let e, let a): return "quit-\(e.id)-\(a.verb)"
        case .confirmDelete(let e): return "delete-\(e.id)"
        case .confirmClean(let e): return "clean-\(e.id)"
        case .message(let title, _): return "message-\(title)"
        }
    }
}

/// A failed action, shown in a sheet with "Copy Details" and "Report on GitHub".
struct Failure: Identifiable {
    let id = UUID()
    var title: String
    var report: ErrorReport
}

@MainActor
@Observable
final class AppModel {
    private(set) var entries: [RegistryEntry] = []
    private(set) var statuses: [UUID: CloneStatus] = [:]
    private(set) var running: Set<UUID> = []
    /// Clone ID → what Mitosis is doing to it right now ("Refreshing…").
    private(set) var busy: [UUID: String] = [:]
    private(set) var loadError: String?

    var search = ""
    var selection: UUID?
    /// Fixed stats for previews and snapshots.
    var previewStats: [UUID: CloneStats] = [:]
    /// Original apps (bundle IDs) whose sign-in links Mitosis routes.
    private(set) var linkRoutedApps: Set<String> = []
    @ObservationIgnored private var schemesCache: [String: [String]] = [:]
    var prompt: AppPrompt?
    var failure: Failure?
    var restyling: RegistryEntry?

    let services: AppServices?
    @ObservationIgnored private var tracker: RunningTracker?
    /// Background sync/status failures land here (Console.app) instead of vanishing into `try?`:
    /// they repeat on every reload, so a modal/banner per failure would nag, but silence hid real breakage.
    @ObservationIgnored private let log = Logger(subsystem: "com.mitosis-mac.Mitosis", category: "AppModel")

    init(services: AppServices) {
        self.services = services
        let tracker = RunningTracker()
        self.tracker = tracker
        tracker.onChange = { [weak self] in self?.updateRunning() }
        reload()
    }

    /// Fixed data for previews and snapshots; never touches the disk.
    init(preview entries: [RegistryEntry], statuses: [UUID: CloneStatus] = [:], running: Set<UUID> = [], busy: [UUID: String] = [:]) {
        self.services = nil
        self.entries = entries
        self.statuses = statuses
        self.running = running
        self.busy = busy
        self.selection = CloneLibrary.filter(entries, sidebar: .all, running: running, search: "").first?.id
    }

    func loadFailed(_ message: String) { loadError = message }

    // MARK: Derived

    var visibleEntries: [RegistryEntry] { CloneLibrary.filter(entries, sidebar: .all, running: running, search: search) }
    var groups: [AppGroup] { CloneLibrary.groups(entries) }
    var selectedEntry: RegistryEntry? { selection.flatMap(entry) }
    var existingNames: Set<String> { Set(entries.map(\.manifest.name)) }

    func entry(_ id: UUID) -> RegistryEntry? { entries.first { $0.id == id } }
    func status(of e: RegistryEntry) -> CloneStatus { statuses[e.id] ?? .upToDate }
    func isRunning(_ e: RegistryEntry) -> Bool { running.contains(e.id) }

    // MARK: Loading

    /// Re-reads the registry. `autoUpdate: false` is used after Mitosis's own refreshes so they can't loop.
    func reload(autoUpdate: Bool = true) {
        guard let services else { return }
        do {
            entries = try CloneRegistry(fileURL: services.environment.registryFile).loadOrRebuild(clonesDir: services.environment.clonesDir)
            loadError = nil
        } catch {
            loadError = ErrorReport.sanitize("\(error)")
        }
        if let selection, entry(selection) == nil { self.selection = nil }
        if selection == nil { selection = visibleEntries.first?.id }
        updateRunning(autoUpdate: false)
        refreshStatuses(autoUpdate: autoUpdate)
        syncAutoRefreshAgent()
        syncLinkRouter()
    }

    /// Recomputes which clones are running. A clone that just quit gets its pending automatic update.
    func updateRunning(autoUpdate: Bool = true) {
        guard let tracker else { return }
        let now = tracker.running(entries)
        let quit = !running.subtracting(now).isEmpty
        running = now
        if quit && autoUpdate { refreshStatuses(autoUpdate: true) }
    }

    /// Checks every clone against its original (codesign reads), off the main actor.
    func refreshStatuses(autoUpdate: Bool = true) {
        guard let services else { return }
        let snapshot = entries
        Task {
            do {
                let result = try await offMain {
                    let maintenance = CloneMaintenance(builder: services.builder)
                    return Dictionary(uniqueKeysWithValues: snapshot.map { ($0.id, maintenance.status(of: $0)) })
                }
                statuses = result
            } catch {
                log.error("status refresh failed: \(error.localizedDescription, privacy: .public)")
            }
            if autoUpdate { autoRefresh() }
        }
    }

    // MARK: Sign-in links

    /// Custom link schemes the clone's original app uses for browser sign-in (empty: nothing to route).
    func linkSchemes(for e: RegistryEntry) -> [String] {
        let path = e.manifest.source.path
        if let hit = schemesCache[path] { return hit }
        let schemes = URLSchemes.declared(byAppAt: URL(fileURLWithPath: path))
        schemesCache[path] = schemes
        return schemes
    }

    func isLinkRouting(_ e: RegistryEntry) -> Bool { linkRoutedApps.contains(e.manifest.source.bundleID) }

    func setLinkRouting(_ on: Bool, for e: RegistryEntry) {
        guard let router = services?.linkRouter else { return }
        let source = URL(fileURLWithPath: e.manifest.source.path)
        let id = e.manifest.source.bundleID
        if on { linkRoutedApps.insert(id) } else { linkRoutedApps.remove(id) }
        Task {
            do {
                try await offMain { on ? try router.enable(sourceApp: source) : try router.disable(sourceBundleID: id) }
            } catch {
                failure = Failure(title: on ? "Couldn't turn on sign-in links" : "Couldn't turn off sign-in links",
                                  report: ErrorReport.make(error: error, appName: CloneLibrary.appName(for: e), appVersion: nil, mode: e.manifest.mode))
            }
            linkRoutedApps = Set(router.state.apps.keys)
        }
    }

    /// Drops routing for apps without full clones and repairs the router if it went missing.
    func syncLinkRouter() {
        guard let router = services?.linkRouter else { return }
        let snapshot = entries
        Task {
            do {
                _ = try await offMain { try router.sync(entries: snapshot) }
            } catch {
                log.error("link-router sync failed: \(error.localizedDescription, privacy: .public)")
            }
            linkRoutedApps = Set(router.state.apps.keys)
        }
    }

    // MARK: Automatic updates

    var autoUpdateEnabled: Bool { UserDefaults.standard.bool(forKey: Prefs.autoUpdateKey) }

    /// Rebuilds clones whose original app changed, without opening them. Open clones wait until they quit.
    func autoRefresh() {
        guard let services, autoUpdateEnabled else { return }
        let outdated = entries.filter { e in
            if case .updateAvailable = status(of: e), !isRunning(e), busy[e.id] == nil { return true }
            return false
        }
        guard !outdated.isEmpty else { return }
        for e in outdated { busy[e.id] = "Updating…" }
        Task {
            var report: AutoRefreshReport?
            do {
                report = try await offMain { CloneMaintenance(builder: services.builder).refreshOutdated(outdated) }
            } catch {
                log.error("automatic clone refresh failed: \(error.localizedDescription, privacy: .public)")
            }
            for e in outdated { busy[e.id] = nil }
            if let (name, message) = report?.failed.first {
                let e = outdated.first { $0.manifest.name == name }
                failure = Failure(title: "Couldn't update \(name) automatically",
                                  report: ErrorReport.make(error: CloneError.failed(step: "refresh", message: message),
                                                           appName: e.map(CloneLibrary.appName(for:)), appVersion: nil, mode: e?.manifest.mode))
            }
            reload(autoUpdate: false)
        }
    }

    /// Keeps the background LaunchAgent in step with the clones and the setting. Only when running from an installed
    /// Mitosis.app on the startup disk (launchd can't use a copy on an external drive or inside the build folder).
    func syncAutoRefreshAgent() {
        guard services != nil else { return }
        let cli = CommandLineTool.bundledTool
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard FileManager.default.isExecutableFile(atPath: cli.path), FileCloner.isSameVolume(cli, home) else { return }
        let snapshot = entries
        let enabled = autoUpdateEnabled
        Task {
            do {
                _ = try await offMain { try AutoRefreshAgent.sync(cli: cli, entries: snapshot, enabled: enabled) }
            } catch {
                log.error("autorefresh agent sync failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Simple actions

    func open(_ e: RegistryEntry) {
        if status(of: e) == .originalMissing {
            prompt = .message(title: "\(CloneLibrary.appName(for: e)) is missing",
                              text: "The original app isn't where it was. Use Find App… to show Mitosis where it is now.")
            return
        }
        NSWorkspace.shared.openApplication(at: e.bundleURL, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let error else { return }
            Task { @MainActor in
                self.failure = Failure(title: "Couldn't open \(e.manifest.name)",
                                       report: ErrorReport.make(error: error, appName: e.manifest.name, appVersion: nil, mode: e.manifest.mode))
            }
        }
    }

    func reveal(_ e: RegistryEntry) {
        NSWorkspace.shared.activateFileViewerSelecting([e.bundleURL])
    }

    func revealOriginal(_ e: RegistryEntry) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: e.manifest.source.path)])
    }

    func revealData(_ e: RegistryEntry) {
        let url = URL(fileURLWithPath: e.manifest.dataPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            prompt = .message(title: "No data yet", text: "\(e.manifest.name) hasn't saved anything yet. Open it once to create its data folder.")
            return
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: Actions that need the clone closed

    func request(_ action: AppPrompt.Action, for e: RegistryEntry) {
        if isRunning(e) {
            prompt = .quitFirst(e, action)
        } else {
            perform(action, on: e)
        }
    }

    func requestDelete(_ e: RegistryEntry) { prompt = .confirmDelete(e) }
    func requestClean(_ e: RegistryEntry) { prompt = .confirmClean(e) }

    /// Quits the clone, waits up to 10 s for it to close, then runs the action.
    func quitThenPerform(_ action: AppPrompt.Action, on e: RegistryEntry) {
        busy[e.id] = "Quitting…"
        RunningTracker.quit(e)
        Task {
            for _ in 0..<40 {
                updateRunning(autoUpdate: false)
                if !isRunning(e) { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            busy[e.id] = nil
            if isRunning(e) {
                prompt = .message(title: "\(e.manifest.name) is still open",
                                  text: "It may be asking to save something. Quit it yourself, then try again.")
            } else {
                perform(action, on: e)
            }
        }
    }

    func perform(_ action: AppPrompt.Action, on e: RegistryEntry) {
        guard let services else { return }
        switch action {
        case .refresh:
            run(e, label: "Refreshing…", failureTitle: "Couldn't refresh \(e.manifest.name)") {
                _ = try await CloneWorkflow(builder: services.builder).refreshVerified(e)
            }
        case .restyle(let badge):
            run(e, label: "Updating badge…", failureTitle: "Couldn't update the badge") {
                _ = try await offMain { try CloneMaintenance(builder: services.builder).restyle(e, badge: badge) }
            }
        case .delete(let deleteData):
            run(e, label: "Moving to Trash…", failureTitle: "Couldn't delete \(e.manifest.name)") {
                try await offMain { try CloneMaintenance(builder: services.builder).delete(e, deleteData: deleteData) }
            }
        case .clean:
            run(e, label: "Cleaning…", failureTitle: "Couldn't clean caches") {
                let freed = try await offMain { try StatsCollector.cleanCaches(dataPath: URL(fileURLWithPath: e.manifest.dataPath)) }
                self.prompt = .message(title: "Caches cleaned",
                                       text: freed > 0
                                           ? "Freed \(Format.bytes(freed)) from \(e.manifest.name). Logins and settings stay."
                                           : "\(e.manifest.name) had no caches to clean.")
            }
        }
    }

    /// Lets the user point Mitosis at the original app's new location.
    func findApp(for e: RegistryEntry) {
        let panel = NSOpenPanel()
        panel.title = "Find \(CloneLibrary.appName(for: e))"
        panel.message = "Choose \(CloneLibrary.appName(for: e)) so \(e.manifest.name) can use it again."
        panel.prompt = "Use This App"
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        relink(e, to: url)
    }

    // MARK: New clones

    var newClone: NewCloneModel?

    func startNewClone(source: URL? = nil) {
        guard newClone == nil else {
            if let source { Task { await newClone?.choose(url: source) } }
            return
        }
        var colors: [String: Set<String>] = [:]
        for e in entries { colors[e.manifest.source.bundleID, default: []].insert(e.manifest.badge.color) }
        let session = NewCloneModel(services: services, existingNames: existingNames, usedColors: colors)
        session.onCreated = { [weak self] entry in
            self?.search = ""
            self?.reload()
            self?.selection = entry.id
        }
        newClone = session
        if let source { Task { await session.choose(url: source) } }
    }

    /// Apps dropped on the window or the Dock icon start a new clone; anything else gets a short explanation.
    func handleDrop(_ urls: [URL]) {
        guard let url = urls.first else { return }
        if url.pathExtension.lowercased() == "app" {
            startNewClone(source: url)
        } else {
            prompt = .message(title: "That's not an app", text: "Drop an app from your Applications folder to clone it.")
        }
    }

    func relink(_ e: RegistryEntry, to url: URL) {
        guard let services else { return }
        run(e, label: "Linking…", failureTitle: "Couldn't use that app") {
            _ = try await offMain { try CloneMaintenance(builder: services.builder).relink(e, to: url) }
        }
    }

    /// Marks the clone busy, runs the work, reloads, and turns errors into a Failure sheet.
    private func run(_ e: RegistryEntry, label: String, failureTitle: String, _ work: @escaping @MainActor () async throws -> Void) {
        busy[e.id] = label
        Task {
            do {
                try await work()
            } catch {
                failure = Failure(title: failureTitle,
                                  report: ErrorReport.make(error: error, appName: CloneLibrary.appName(for: e),
                                                           appVersion: e.manifest.source.version, mode: e.manifest.mode))
            }
            busy[e.id] = nil
            reload()
        }
    }
}

enum Format {
    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: n)
    }
}
