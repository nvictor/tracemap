# Tracemap

Tempo service health at a glance.

Every service is a tile in a treemap. Size is its request rate, color is its error rate or latency. Pick a scope, and Tracemap shows which services in that scope are slow or failing.

- Answers one question: Which services within my operational scope are unhealthy according to trace-derived request metrics?
- Read-only. Tracemap never changes anything in Grafana, Tempo, or gcx.
- Uses the [gcx](https://github.com/grafana/gcx) CLI you already have. No separate login.

Requires macOS 15.5 or later, Apple Silicon, and gcx 1.7.x.

## Philosophy

- One screen, one question. Not a dashboard builder, not a query editor.
- Scope first. Nothing is queried until you pick a named scope, and every query carries it.
- Honest colors. Missing data is shown as unknown, never as healthy.
- The map shows where to look. Grafana is where you investigate.

## Reading the map

- **Tile**: one service (`resource.service.name` by default).
- **Size**: request rate in the time window.
- **Color**: depends on the mode.
  - **Rate**: requests per second.
  - **Errors**: share of spans with error status.
  - **Latency**: p95 span duration.
- **Gray**: unknown. See below.
- Group tiles by any label found in the data. Click a group to zoom in.
- Click a tile to inspect its operations with rate, errors, and p95, and a short list of representative traces (slow and failed), each with a link to Grafana Explore.
- The toolbar shows the scope, how fresh the data is, and whether it is stale, partial, or failed.

## What unknown means

- A service with requests but no latency result has unknown latency, not fast.
- Error rate is only computed from spans that match the configured span kinds and error rule.
- Partial results are marked partial. A failed metric leaves that mode unknown.

## Prerequisites

- Install [gcx](https://github.com/grafana/gcx), then log in:

```bash
gcx login
```

- Tracemap finds gcx on your `PATH`, in Homebrew, and in `~/.local/bin`. Set another path in Settings, General.
- Tracemap reuses your gcx contexts. It never reads or stores gcx credentials and never switches the current context.
- When a session expires, the app says so. Run `gcx login --context <name>` and refresh.

## Scopes

- A scope is a name, a gcx context, a Tempo datasource, and at least one matcher, for example `resource.k8s.namespace.name = "payments"`.
- Create scopes in Settings, Scopes. They are saved in `~/Library/Application Support/Tracemap/scopes.json`.
- Import or export them as JSON from the ⋯ button. [Write a JSON import file](docs/import-file.md) to create or edit scopes outside the app.
- Rules the app enforces below the UI:
  - No scope, no query.
  - Every call passes `--context` and the datasource explicitly.
  - Every query includes all scope matchers. They cannot be removed or overridden by settings.
  - Empty scopes and match-everything matchers (such as `=~ ".*"`) are rejected.
  - Matcher values are escaped.
  - Changing scope cancels running queries and discards late results. Cached data is kept per scope.

## How it queries

- TraceQL metrics (`rate()`, `quantile_over_time(duration, .95)`) grouped by service, through `gcx traces metrics --instant`. Representative traces come from `gcx traces query` with a limit.
- Only a fixed list of read-only gcx commands can run. The UI cannot run arbitrary gcx commands.
- Configurable in Settings, Mapping: service attribute, operation attribute, span kinds counted as requests, error rule, grouping attributes, time window.
- Settings, General has a diagnostics list of recent gcx calls with secrets redacted.

## Limitations

- TraceQL metrics must already be enabled in Tempo. Tracemap never enables the metrics generator or changes backend configuration.
- The queries and gcx output shape have not been checked against a live Tempo. No authenticated gcx context was available during development.
- Full traces are not downloaded. A trace can cross scopes, so the app only lists trace summaries from the scope and links to Grafana.
- The Grafana Explore link format has not been checked against a live Grafana.
- The app is not sandboxed, because it has to run gcx.

## Try it without Grafana

```bash
open -a Tracemap --args --demo
```

Demo mode shows synthetic data and does not run gcx.

## Development

```bash
cd TracemapCore && swift test
```

```bash
xcodebuild -project Tracemap/Tracemap.xcodeproj -scheme Tracemap -configuration Debug build
```

- Tests use a mocked gcx runner and synthetic fixtures. They need no Grafana access.
- Scope enforcement is tested on the exact gcx arguments and query expressions.

## Layout

- `TracemapCore/Sources/TracemapCore/GCX`: locating and running gcx, error classification, redaction.
- `TracemapCore/Sources/TracemapCore/Scope`: scopes, validation, escaping, storage.
- `TracemapCore/Sources/TracemapCore/Tree`: treemap layout and tree model.
- `TracemapCore/Sources/TracemapCore/Traces`: Tempo queries, decoding, aggregation, color scores.
- `Tracemap/Tracemap`: SwiftUI app, state, treemap canvas, inspector, settings, Sparkle updater.

## Shared between Alertmap, Logmap, and Tracemap

The three apps copy these parts instead of sharing a framework. They are the candidates for a later extraction:

- `GCX` (runner, locator, errors, redaction, contexts and datasources).
- `Scope` (model, validation, store).
- `Tree` (treemap layout, tree node, formatting).
- App shell: `AppModel`, `MainView`, `TreemapCanvas`, `Palette`, `InspectorView`, `SettingsView`, `AppUpdater`.

## Releases

- `git tag v0.1.0 && git push origin v0.1.0` runs `.github/workflows/release.yml`.
- It signs, notarizes, and publishes a DMG and Sparkle appcast to `nvictor/macos-releases`.
