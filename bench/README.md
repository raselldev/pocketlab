# Benchmarks (Phase 6)

Run these from a computer on the same Wi-Fi as the iPhone. Keep Pocket Server in the
foreground with the screen on, and note the thermal state shown in the app before and after.

Requires [`hey`](https://github.com/rakyll/hey) (`brew install hey`) or k6.

```bash
export HOST=192.168.1.20   # iPhone IP
./bench/run.sh              # writes results/<timestamp>.txt
```

| Scenario | What it measures |
|---|---|
| static-small | 1 KB HTML, keep-alive |
| static-large | 5 MB file streaming |
| js-function | JavaScriptCore round trip |
| wasm-function | wasm3 CGI round trip (Go example) |
| slow-clients | 50 concurrent connections held open (admission control) |
| malformed | garbage requests must not crash the server |

Record for each run: requests/s, p95 latency, errors, `GET :9000/metrics` (memory,
connections) and thermal state. Repeat for 8 hours with `ENDURANCE=1` and compare with and
without an external cooler. Use the results to tune `maxConnections`, the WASM concurrency
slots and function limits.
