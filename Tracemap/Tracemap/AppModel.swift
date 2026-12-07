import TracemapCore
import Observation
import SwiftUI

@MainActor
@Observable
final class AppModel {
    struct Blocker: Equatable {
        enum Action { case retry, scopes, settings }
        var title: String
        var detail: String
        var symbol: String
        var action: Action
    }

    enum Phase: Equatable {
        case loading
        case loaded
        /// Nothing can be shown until the user does something: install gcx, log in, pick a scope.
        case blocked(Blocker)
    }

    // MARK: Settings (persisted)

    /// Where gcx is, when the user chose it. Empty means find it automatically.
    var gcxPath: String { didSet { defaults.set(gcxPath, forKey: "gcxPath"); if gcxPath != oldValue { reconnect() } } }
    /// Seconds between refreshes. Zero turns auto refresh off.
    var refreshInterval: Int { didSet { defaults.set(refreshInterval, forKey: "refreshInterval"); if refreshInterval != oldValue { reload() } } }
    var paletteID: String { didSet { defaults.set(paletteID, forKey: "palette") } }
    var showInspector: Bool { didSet { defaults.set(showInspector, forKey: "showInspector") } }
    var settings: MapSettings {
        didSet {
            guard settings != oldValue else { return }
            defaults.set(try? JSONEncoder().encode(settings), forKey: "mapSettings")
            if settings.grouping != oldValue.grouping { zoomID = nil }
            if !dataChanged() { rebuild() }
        }
    }
    var scopes: [Scope] {
        didSet {
            guard scopes != oldValue, !demo else { return }
            do { try store.save(scopes) } catch { refreshError = "Scopes could not be saved: \(error.localizedDescription)" }
            dataChanged()
        }
    }
    var selectedScopeID: UUID? {
        didSet {
            defaults.set(selectedScopeID?.uuidString, forKey: "selectedScope")
            dataChanged()
        }
    }

    // MARK: State

    private(set) var phase: Phase = .loading
    private(set) var snapshot: Snapshot?
    private(set) var tree = TreeNode.empty(AppInfo.name)
    private(set) var contexts: [GCXContext] = []
    private(set) var gcxLocation: String?
    private(set) var gcxVersion: String?
    private(set) var isRefreshing = false
    /// Set when a refresh fails while older data of the same scope is still on screen.
    private(set) var refreshError: String?
    var zoomID: String?
    var selectedEntityID: String?
    /// The Settings tab to show next time Settings opens.
    var settingsTab = "general"

    let gcx = GCX()
    let demo = ProcessInfo.processInfo.arguments.contains("--demo")
    private let store = ScopeStore(appName: AppInfo.name)
    private let defaults = UserDefaults.standard
    private var loop: Task<Void, Never>?
    private var generation = 0
    private var prepared = false
    /// Scope plus query settings of the data on screen. Data is dropped the moment this changes.
    private var dataKey: String?

    init() {
        gcxPath = defaults.string(forKey: "gcxPath") ?? ""
        refreshInterval = defaults.object(forKey: "refreshInterval") as? Int ?? AppInfo.defaultRefresh
        paletteID = defaults.string(forKey: "palette") ?? Palette.classic.id
        showInspector = defaults.object(forKey: "showInspector") as? Bool ?? true
        settings = defaults.data(forKey: "mapSettings").flatMap { try? JSONDecoder().decode(MapSettings.self, from: $0) } ?? MapSettings()
        if demo {
            scopes = [Demo.scope]
            selectedScopeID = Demo.scope.id
        } else {
            scopes = store.load()
            selectedScopeID = defaults.string(forKey: "selectedScope").flatMap(UUID.init)
        }
        dataKey = currentKey
    }

    // MARK: Derived

    var palette: Palette { Palette.named(paletteID) }
    var selectedScope: Scope? { scopes.first { $0.id == selectedScopeID } }
    /// Nil until the selected scope passes validation. No telemetry query runs without it.
    var validScope: ValidatedScope? { try? selectedScope?.validated(for: AppInfo.dialect) }
    var zoomNode: TreeNode { zoomID.flatMap(tree.find) ?? tree }
    var breadcrumb: [TreeNode] { tree.path(to: zoomNode.id) ?? [tree] }
    var notes: [String] { snapshot?.notes(settings) ?? [] }
    /// Grafana URL of the active context, when gcx reports one.
    var server: String? { contexts.first { $0.name == selectedScope?.context }?.server }

    private var currentKey: String? { selectedScope.map { $0.key + "\u{1D}" + settings.queryKey } }

    // MARK: Loading

    func start() {
        guard loop == nil else { return }
        reload()
    }

    /// Refreshes now and restarts the timer. The loop awaits each refresh, so refreshes never overlap.
    func reload() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                guard let interval = self?.refreshInterval, interval > 0 else { return }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    // MARK: Scope files

    func exportScopes() throws -> Data { try store.encode(scopes) }

    /// Checks a file before asking to replace anything.
    func checkScopes(_ data: Data) throws -> [Scope] { try store.decode(data, dialect: AppInfo.dialect) }

    func importScopes(_ data: Data) throws {
        scopes = try store.replace(with: data, dialect: AppInfo.dialect)
        if selectedScope == nil { selectedScopeID = nil }
    }

    /// Data sources a scope can point at, for the scope editor. Connection metadata only, no telemetry.
    func datasources(context: String) async throws -> [GCXDatasource] {
        if demo { return AppInfo.builtinDatasources }
        try await prepare()
        return AppInfo.builtinDatasources + (try await gcx.datasources(context: context, type: AppInfo.datasourceType))
    }

    /// Drops everything on screen when the scope or the query settings changed, then loads again.
    @discardableResult
    private func dataChanged() -> Bool {
        guard currentKey != dataKey else { return false }
        dataKey = currentKey
        // In-flight work belongs to the old scope. Cancel it and ignore whatever still arrives.
        loop?.cancel()
        generation += 1
        snapshot = nil
        zoomID = nil
        selectedEntityID = nil
        refreshError = nil
        phase = .loading
        rebuild()
        reload()
        return true
    }

    private func reconnect() {
        prepared = false
        dataKey = nil
        dataChanged()
    }

    private func prepare() async throws {
        guard !prepared else { return }
        gcxLocation = nil
        gcxLocation = try await gcx.locate(override: gcxPath).path
        gcxVersion = try? await gcx.version()
        contexts = try await gcx.contexts()
        prepared = true
    }

    private func refresh() async {
        generation += 1
        let current = generation
        isRefreshing = true
        defer { if current == generation { isRefreshing = false } }

        if demo {
            contexts = [GCXContext(name: "demo", current: true, server: "https://grafana.example")]
            gcxLocation = "Demo mode, gcx is not used"
            show(Demo.snapshot(settings: settings))
            return
        }
        do {
            try await prepare()
            guard current == generation else { return }
            guard let scope = selectedScope else {
                phase = .blocked(
                    Blocker(
                        title: scopes.isEmpty ? "Create a scope" : "Choose a scope",
                        detail: "\(AppInfo.name) only queries inside a named scope: a gcx context, a data source, and matchers that narrow the data. Nothing is fetched until one is selected.",
                        symbol: "scope", action: .scopes))
                return
            }
            let valid: ValidatedScope
            do {
                valid = try scope.validated(for: AppInfo.dialect)
            } catch {
                phase = .blocked(
                    Blocker(title: "\"\(scope.name)\" is not a usable scope", detail: error.localizedDescription, symbol: "scope", action: .scopes))
                return
            }
            let fresh = try await Loader.load(gcx: gcx, scope: valid, settings: settings)
            // A scope switch may have started a newer refresh while this one was in flight.
            guard current == generation, !Task.isCancelled else { return }
            show(fresh)
        } catch is CancellationError {
            return
        } catch {
            guard current == generation, !Task.isCancelled else { return }
            let failure = Self.describe(error)
            if snapshot != nil {
                // Keep the last good map of this scope on screen and say it is stale.
                refreshError = "\(failure.title). \(failure.detail)"
            } else {
                phase = .blocked(failure)
            }
        }
    }

    private func show(_ fresh: Snapshot) {
        // Late data from another scope is never shown as the current one.
        guard fresh.scopeKey == selectedScope?.key else { return }
        snapshot = fresh
        refreshError = nil
        phase = .loaded
        rebuild()
        if let selectedEntityID, tree.leaf(forEntity: selectedEntityID) == nil { self.selectedEntityID = nil }
        if let zoomID, tree.find(zoomID) == nil { self.zoomID = nil }
    }

    private func rebuild() {
        guard let snapshot else {
            tree = TreeNode.empty(selectedScope?.name ?? AppInfo.name)
            return
        }
        tree = TreeBuilder.build(snapshot, settings: settings, name: selectedScope?.name ?? AppInfo.name)
    }

    static func describe(_ error: Error) -> Blocker {
        let title = (error as? LocalizedError)?.errorDescription ?? "The data could not be loaded"
        let detail = (error as? LocalizedError)?.recoverySuggestion ?? error.localizedDescription
        switch error as? GCXError {
        case .notInstalled, .launchFailed:
            return Blocker(title: title, detail: detail, symbol: "terminal", action: .settings)
        case .authentication, .configuration:
            return Blocker(title: title, detail: detail, symbol: "lock.trianglebadge.exclamationmark", action: .retry)
        case .network, .timedOut:
            return Blocker(title: title, detail: detail, symbol: "wifi.exclamationmark", action: .retry)
        default:
            return Blocker(title: title, detail: detail, symbol: "exclamationmark.triangle", action: .retry)
        }
    }

    // MARK: Navigation

    func zoom(into id: String?) {
        zoomID = (id == tree.id) ? nil : id
    }

    /// One level up. Deselects first when an entity is selected.
    func zoomOut() {
        if selectedEntityID != nil {
            selectedEntityID = nil
        } else if breadcrumb.count > 1 {
            zoom(into: breadcrumb[breadcrumb.count - 2].id)
        }
    }

    func select(entity id: String?) {
        selectedEntityID = (id == selectedEntityID) ? nil : id
        if selectedEntityID != nil { showInspector = true }
    }

    /// Adds or removes a grouping label. New labels go to the innermost level.
    func toggleGrouping(_ label: String) {
        if let index = settings.grouping.firstIndex(of: label) {
            settings.grouping.remove(at: index)
        } else {
            settings.grouping.append(label)
        }
    }
}
