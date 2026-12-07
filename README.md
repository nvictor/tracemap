# Tracemap

Tempo service health at a glance.

Every service is a tile in a treemap. Tile size shows its observed span rate. Color shows span rate, error rate, or latency.

![Tracemap showing services by p95 latency](docs/demo.png)

- Inspect operation metrics and open slow or failed traces in Grafana Explore.
- Read-only. Tracemap uses your existing [gcx](https://github.com/grafana/gcx) context.

Requires macOS 15.5 or later, Apple Silicon, gcx 1.7.x, and TraceQL metrics in Tempo.
