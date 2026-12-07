import TracemapCore
import SwiftUI

struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            PathBar()
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 680, minHeight: 420)
        .inspector(isPresented: $model.showInspector) {
            InspectorView().inspectorColumnWidth(min: 280, ideal: 320, max: 420)
        }
        .toolbar { toolbar }
        .navigationTitle(AppInfo.name)
        .navigationSubtitle(subtitle)
        .onExitCommand { model.zoomOut() }
        .task { model.start() }
    }

    /// The active scope is always on screen: connection, data source, and matchers.
    private var subtitle: String {
        guard let scope = model.selectedScope else { return "No scope" }
        return "\(scope.context) · \(scope.datasourceName.isEmpty ? scope.datasourceUID : scope.datasourceName) · \(scope.summary)"
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView("Loading \(AppInfo.noun)s…")
        case .blocked(let blocker):
            ContentUnavailableView {
                Label(blocker.title, systemImage: blocker.symbol)
            } description: {
                Text(blocker.detail).textSelection(.enabled)
            } actions: {
                switch blocker.action {
                case .scopes: Button("Scopes…") { open("scopes") }
                case .settings: Button("Settings…") { open("general") }
                case .retry: EmptyView()
                }
                Button("Try Again") { model.reload() }
            }
        case .loaded:
            if model.tree.children.isEmpty {
                ContentUnavailableView(AppText.emptyTitle, systemImage: "square.dashed", description: Text(AppText.emptyDetail))
            } else {
                TreemapCanvas()
                    .id(model.zoomNode.id)
                    .transition(.opacity)
                    .animation(.easeInOut(duration: 0.18), value: model.zoomNode.id)
            }
        }
    }

    private func open(_ tab: String) {
        model.settingsTab = tab
        openSettings()
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        @Bindable var model = model

        ToolbarItem(placement: .navigation) {
            Menu {
                Picker("Scope", selection: $model.selectedScopeID) {
                    ForEach(model.scopes) { scope in
                        Text(scope.name.isEmpty ? "Untitled" : scope.name).tag(Optional(scope.id))
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Button("Manage Scopes…") { open("scopes") }
            } label: {
                Label(model.selectedScope?.name ?? "No Scope", systemImage: "scope").labelStyle(.titleAndIcon)
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: 240)
            .help(model.selectedScope.map { "Scope: \($0.summary)" } ?? "Choose what to query")
        }

        ToolbarItem(placement: .principal) {
            Picker("Mode", selection: $model.settings.mode) {
                ForEach(MapMode.allCases) { mode in
                    Text(mode.title).tag(mode).help(mode.help)
                }
            }
            .pickerStyle(.segmented)
            .help(model.settings.mode.help)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            ToolbarExtras()

            Menu {
                Section("Group by, outermost first") {
                    ForEach(model.settings.grouping, id: \.self) { label in
                        Button {
                            model.toggleGrouping(label)
                        } label: {
                            Label(label, systemImage: "checkmark")
                        }
                    }
                }
                let others = (model.snapshot?.groupingCandidates ?? []).filter { !model.settings.grouping.contains($0) }
                if !others.isEmpty {
                    Section("Available in this scope") {
                        ForEach(others, id: \.self) { label in
                            Button(label) { model.toggleGrouping(label) }
                        }
                    }
                }
            } label: {
                Label("Group By", systemImage: "square.grid.2x2")
            }
            .help(model.settings.grouping.isEmpty ? "Not grouped" : "Grouped by \(model.settings.grouping.joined(separator: ", "))")

            Button {
                model.reload()
            } label: {
                if model.isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .help("Refresh")

            Button {
                model.showInspector.toggle()
            } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .help("Show or hide the inspector")
        }
    }
}

/// Where the map is zoomed to, how fresh it is, and how the tiles in view are doing.
private struct PathBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let path = model.breadcrumb
        let node = model.zoomNode
        let legend = model.settings.mode.legend
        HStack(spacing: 4) {
            Button {
                model.zoomOut()
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(path.count < 2 && model.selectedEntityID == nil)
            .help("Zoom out (Escape)")
            .accessibilityLabel("Zoom out")

            ForEach(Array(path.enumerated()), id: \.element.id) { index, node in
                if index > 0 {
                    Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
                }
                Button(node.name) { model.zoom(into: node.id) }
                    .fontWeight(index == path.count - 1 ? .semibold : .regular)
                    .foregroundStyle(index == path.count - 1 ? .primary : .secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            if let error = model.refreshError {
                Label("Stale", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help("The last refresh failed, so this map is out of date. \(error)")
            }
            if !model.notes.isEmpty {
                Image(systemName: "info.circle").foregroundStyle(.secondary).help(model.notes.joined(separator: "\n"))
            }
            if model.phase == .loaded, let snapshot = model.snapshot {
                Text("Updated \(snapshot.fetchedAt.formatted(date: .omitted, time: .standard))")
                    .foregroundStyle(model.refreshError == nil ? .tertiary : .secondary)
                    .padding(.trailing, 6)
                Text(Format.count(node.count, AppInfo.noun)).foregroundStyle(.secondary)
                if !legend.middle.isEmpty {
                    Count(value: node.warningCount, label: legend.middle.lowercased(), color: model.palette.fill(0.5))
                }
                Count(value: node.criticalCount, label: legend.high.lowercased(), color: model.palette.fill(1))
            }
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 30)
    }

    private struct Count: View {
        let value: Int
        let label: String
        let color: Color

        var body: some View {
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 8, height: 8)
                    .overlay(Circle().strokeBorder(.primary.opacity(0.2)))
                Text("\(value) \(label)").monospacedDigit()
            }
            .foregroundStyle(value > 0 ? .primary : .tertiary)
            .padding(.leading, 8)
            .help("Tiles in view colored \(label)")
        }
    }
}
