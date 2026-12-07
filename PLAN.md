# Tracemap plan

## Goal

- Which services within my operational scope are unhealthy according to trace-derived request metrics?
- Native macOS app, based on Clustermap's treemap, reading Tempo through gcx.

## Decisions

- gcx is the only way out of the app. Calls use `Process` with an executable and an argument array, never a shell string.
- gcx is asked for JSON (`--agent`, `-o json`). Errors are classified from its JSON error and exit code.
- Scope is enforced in `TracemapCore`: query builders only accept a `ValidatedScope`, which cannot be created empty or unrestricted.
- A `GCXInvocation` can only be created inside the core, which is the read-only allowlist.
- Copy shared code between the three apps for now. Extract a framework only after the apps have settled.
- Not sandboxed, so the app can run gcx.

## Steps

- [x] Inspect gcx 1.7.1 commands, flags, and JSON output.
- [x] Core package: gcx runner, locator, errors, redaction.
- [x] Scopes: model, validation, escaping, store.
- [x] Tempo query builders, decoding, aggregation, color scores.
- [x] Vertical slice: scope, query, treemap, inspector.
- [x] States: loading, empty, stale, partial, error, reauthentication hint.
- [x] Settings: gcx path, scopes, mapping, appearance, updates.
- [x] Unit tests with mocked gcx and synthetic fixtures, including scope enforcement.
- [x] Demo mode (`--demo`) for checking the UI without Grafana.
- [x] Sparkle and release workflow, CI workflow.
- [x] README.
- [ ] Validate against a live Grafana stack with an authenticated gcx context.
- [ ] App icon.
- [ ] First release (needs release secrets in the repo).

## Open questions

- TraceQL metrics must already be enabled in Tempo. Tracemap never enables the metrics generator or changes backend configuration.
- The queries and gcx output shape have not been checked against a live Tempo. No authenticated gcx context was available during development.
