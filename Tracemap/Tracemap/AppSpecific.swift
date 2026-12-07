import AppKit
import SwiftUI
import TracemapCore

/// Everything that is about traces rather than about the map. The other files are the same in Alertmap and Logmap.
enum AppText {
    static let emptyTitle = "No spans in this scope"
    static let emptyDetail =
        "Tempo returned no matching spans for this scope and time window. Missing instrumentation or sampling looks the same as no traffic, so this is not a sign of health."
}

/// The bounded time window every query uses.
struct ToolbarExtras: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker("Time Window", selection: $model.settings.window) {
            ForEach(TimeWindow.allCases) { Text($0.title).tag($0) }
        }
        .help("Time window: \(model.settings.window.title.lowercased())")
    }
}

struct MappingSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                TextField("Service attribute", text: $model.settings.serviceAttribute)
                ForEach(SpanKind.allCases) { kind in
                    Toggle(
                        "\(kind.title) spans",
                        isOn: Binding(
                            get: { model.settings.spanKinds.contains(kind) },
                            set: { on in
                                model.settings.spanKinds = SpanKind.allCases.filter { $0 == kind ? on : model.settings.spanKinds.contains($0) }
                            }))
                }
            } header: {
                Text("Tiles")
            } footer: {
                Text("One tile per service, sized by the rate of spans of the selected kinds. With no kind selected, every span counts. OpenTelemetry names are the defaults.")
            }
            Section {
                Picker("A span failed when", selection: $model.settings.errorRule) {
                    ForEach(ErrorRule.allCases) { Text($0.title).tag($0) }
                }
                share("Elevated at", $model.settings.errorElevated, 0.005...model.settings.errorHigh)
                share("High at", $model.settings.errorHigh, model.settings.errorElevated...1)
            } header: {
                Text("Errors")
            }
            Section {
                Picker("Percentile", selection: $model.settings.quantile) {
                    Text("p50").tag(0.5)
                    Text("p90").tag(0.9)
                    Text("p95").tag(0.95)
                    Text("p99").tag(0.99)
                }
                Stepper(value: $model.settings.slowSeconds, in: 0.05...model.settings.verySlowSeconds, step: 0.05) {
                    LabeledContent("Slow from", value: Format.duration(model.settings.slowSeconds))
                }
                Stepper(value: $model.settings.verySlowSeconds, in: model.settings.slowSeconds...60, step: 0.25) {
                    LabeledContent("Very slow from", value: Format.duration(model.settings.verySlowSeconds))
                }
            } header: {
                Text("Latency")
            } footer: {
                Text("These thresholds describe, they do not judge. Operations differ in what is normal for them.")
            }
            Section("Inspection") {
                Stepper(value: $model.settings.traceLimit, in: 5...100, step: 5) {
                    LabeledContent("Traces per search", value: "\(model.settings.traceLimit)")
                }
            }
        }
    }

    private func share(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        Stepper(value: value, in: range, step: 0.005) {
            LabeledContent(title, value: String(format: "%.1f%%", value.wrappedValue * 100))
        }
    }
}

/// One service: its RED numbers, its operations, and a bounded list of representative traces.
struct EntityDetail: View {
    @Environment(AppModel.self) private var model
    let entityID: String
    @State private var operations: [OperationStats] = []
    @State private var operation: String?
    @State private var search = TraceSearch.failed
    @State private var traces: [TraceSummary] = []
    @State private var loadingOperations = false
    @State private var loadingTraces = false
    @State private var failure: String?

    var body: some View {
        if let snapshot = model.snapshot, let service = snapshot.service(entityID) {
            let settings = model.settings
            let stamp = snapshot.fetchedAt.timeIntervalSince1970
            Form {
                Section {
                    stats(service.red, settings)
                    Label("Observed spans only. Sampling hides the rest.", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                } header: {
                    EntityHeader(title: service.name.isEmpty ? "(no service name)" : service.name, subtitle: "Service · \(snapshot.window.title.lowercased())")
                }

                Section("Attributes") {
                    LabeledContent(TreeBuilder.short(settings.serviceAttribute), value: service.name.isEmpty ? "(none)" : service.name)
                    ForEach(Array(zip(settings.grouping, service.group)), id: \.0) { attribute, value in
                        LabeledContent(TreeBuilder.short(attribute), value: value.isEmpty ? "(none)" : value)
                    }
                }

                Section {
                    if loadingOperations { ProgressView().controlSize(.small) }
                    ForEach(operations) { item in
                        Button {
                            operation = (operation == item.name) ? nil : item.name
                        } label: {
                            HStack(spacing: 8) {
                                Circle().fill(model.palette.fill(TreeBuilder.score(item.red, settings, largest: operations.first?.red.rate ?? 0).value))
                                    .frame(width: 9, height: 9)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name).lineLimit(1).truncationMode(.middle)
                                    Text(summary(item.red, settings)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                if operation == item.name { Image(systemName: "line.3.horizontal.decrease.circle.fill").foregroundStyle(.tint) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Show traces of this operation only")
                    }
                } header: {
                    Text("Operations")
                }

                Section {
                    Picker("Show", selection: $search) {
                        ForEach(TraceSearch.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    if loadingTraces {
                        ProgressView().controlSize(.small)
                    } else if let failure {
                        Label(failure, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    } else if traces.isEmpty {
                        Text("No matching traces in this window.").foregroundStyle(.secondary)
                    }
                    ForEach(traces) { trace in
                        TraceRow(trace: trace)
                    }
                } header: {
                    Text(operation.map { "Traces · \($0)" } ?? "Traces")
                } footer: {
                    // A search limit is not a count.
                    Text(
                        traces.count >= settings.traceLimit
                            ? "Limited to \(settings.traceLimit) traces. The numbers above come from all observed spans."
                            : "Found by a search inside the scope. A trace can still contain spans from outside it, so whole traces only open in Grafana.")
                }
            }
            .task(id: "\(entityID)|\(stamp)") { await loadOperations(service, snapshot) }
            .task(id: "\(entityID)|\(stamp)|\(search.rawValue)|\(operation ?? "")") { await loadTraces(service, snapshot) }
        } else {
            ContentUnavailableView("No longer reported", systemImage: "point.3.connected.trianglepath.dotted")
        }
    }

    @ViewBuilder
    private func stats(_ red: RED, _ settings: MapSettings) -> some View {
        LabeledContent("Rate", value: TreeBuilder.rate(red.rate))
        LabeledContent("Failed", value: "\(TreeBuilder.rate(red.errorRate)) · \(Format.percent(red.errorShare))")
        LabeledContent(settings.quantileTitle + " duration", value: red.latency.map(Format.duration) ?? "Unknown")
    }

    private func summary(_ red: RED, _ settings: MapSettings) -> String {
        "\(TreeBuilder.rate(red.rate)) · \(Format.percent(red.errorShare)) failed · \(settings.quantileTitle) \(red.latency.map(Format.duration) ?? "?")"
    }

    private func loadOperations(_ service: ServiceStats, _ snapshot: Snapshot) async {
        if model.demo {
            operations = Demo.operations(service)
            return
        }
        guard let scope = model.validScope else { return }
        loadingOperations = operations.isEmpty
        defer { loadingOperations = false }
        if let fetched = try? await Loader.operations(gcx: model.gcx, scope: scope, settings: model.settings, range: snapshot.range, service: service),
            !Task.isCancelled, scope.key == model.validScope?.key
        {
            operations = fetched
            if let operation, !fetched.contains(where: { $0.name == operation }) { self.operation = nil }
        }
    }

    private func loadTraces(_ service: ServiceStats, _ snapshot: Snapshot) async {
        failure = nil
        if model.demo {
            traces = Demo.traces(service)
            return
        }
        // No valid scope, no query.
        guard let scope = model.validScope else { return }
        loadingTraces = traces.isEmpty
        defer { loadingTraces = false }
        do {
            let fetched = try await model.gcx.traces(
                search, scope, model.settings, range: snapshot.range, service: service, operation: operation,
                slowerThan: service.red.latency)
            guard !Task.isCancelled, scope.key == model.validScope?.key else { return }
            traces = fetched
        } catch is CancellationError {
        } catch {
            traces = []
            failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}

private struct TraceRow: View {
    @Environment(AppModel.self) private var model
    let trace: TraceSummary

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(trace.rootTraceName ?? trace.rootServiceName ?? "Trace").lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                Text(trace.traceID).font(.caption2.monospaced()).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(trace.traceID, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless).help("Copy trace ID")
            if let scope = model.selectedScope, let url = trace.exploreURL(server: model.server, datasourceUID: scope.datasourceUID) {
                Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                    .help("Open the whole trace in Grafana. It may include spans outside this scope.")
            }
        }
    }

    private var detail: String {
        var parts: [String] = []
        if let duration = trace.durationMs { parts.append(Format.duration(duration / 1000)) }
        if let start = trace.start { parts.append(start.formatted(date: .omitted, time: .standard)) }
        if let root = trace.rootServiceName, trace.rootTraceName != nil { parts.append("root \(root)") }
        return parts.joined(separator: " · ")
    }
}
