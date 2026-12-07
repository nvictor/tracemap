import TracemapCore
import SwiftUI

struct InspectorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let entity = model.selectedEntityID, model.snapshot != nil {
                EntityDetail(entityID: entity).id(entity)
            } else if model.snapshot != nil {
                MapSummary(node: model.zoomNode)
            } else {
                ContentUnavailableView("Nothing loaded", systemImage: "square.dashed")
            }
        }
        .formStyle(.grouped)
    }
}

/// Shown when nothing is selected: the group in view, the legend, the tiles that stand out, and the scope.
private struct MapSummary: View {
    @Environment(AppModel.self) private var model
    let node: TreeNode

    var body: some View {
        let mode = model.settings.mode
        let legend = mode.legend
        let top = node.leaves()
            .filter { ($0.score ?? 0) >= 0.5 }
            .sorted { ($0.score ?? 0, $1.name) > ($1.score ?? 0, $0.name) }
            .prefix(6)

        Form {
            Section {
                LabeledContent(AppInfo.noun.capitalized + "s", value: Format.number(Double(node.count)))
                if !legend.middle.isEmpty { LabeledContent(legend.middle, value: "\(node.warningCount)") }
                LabeledContent(legend.high, value: "\(node.criticalCount)")
            } header: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(node.name).font(.headline).foregroundStyle(.primary).lineLimit(2)
                    Text(node.kind).font(.caption)
                }
                .textCase(nil)
            }

            Section(mode.title) {
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: 4).fill(model.palette.gradient).frame(height: 12)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.15)))
                    HStack {
                        Text(legend.low)
                        Spacer()
                        Text(legend.middle)
                        Spacer()
                        Text(legend.high)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    if !legend.unknown.isEmpty {
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 3).fill(model.palette.fill(nil)).frame(width: 18, height: 12)
                            Text(legend.unknown).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                Text(mode.explanation).font(.caption).foregroundStyle(.secondary)
                ForEach(model.notes, id: \.self) { note in
                    Label(note, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Stands Out") {
                if top.isEmpty {
                    Text("Nothing in the \(legend.middle.isEmpty ? legend.high.lowercased() : legend.middle.lowercased()) range or above.")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(top)) { leaf in
                    Button {
                        model.select(entity: leaf.entityID)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle().fill(model.palette.fill(leaf.score)).frame(width: 9, height: 9)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(leaf.name).lineLimit(1).truncationMode(.middle)
                                Text(leaf.detail).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if let scope = model.selectedScope {
                Section("Scope") {
                    LabeledContent("Context", value: scope.context)
                    LabeledContent("Data source", value: scope.datasourceName.isEmpty ? scope.datasourceUID : scope.datasourceName)
                    ForEach(scope.matchers) { matcher in
                        LabeledContent(matcher.label, value: "\(matcher.op.rawValue) \(matcher.value)")
                    }
                    Text("Every query is restricted to these matchers on the backend.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Header shared by every entity inspector: a title, a subtitle, and a close button.
struct EntityHeader: View {
    @Environment(AppModel.self) private var model
    let title: String
    let subtitle: String

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).foregroundStyle(.primary).textSelection(.enabled)
                Text(subtitle).font(.caption)
            }
            Spacer()
            Button {
                model.selectedEntityID = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help("Close (Escape)").accessibilityLabel("Close details")
        }
        .textCase(nil)
    }
}

/// Label and value pairs that can be long, such as labels and annotations.
struct KeyValueList: View {
    let pairs: [(key: String, value: String)]

    var body: some View {
        ForEach(pairs, id: \.key) { pair in
            VStack(alignment: .leading, spacing: 1) {
                Text(pair.key).font(.caption).foregroundStyle(.secondary)
                Text(pair.value).font(.callout).textSelection(.enabled).lineLimit(6)
            }
        }
    }
}
