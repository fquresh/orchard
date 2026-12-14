# Dashboard benchmarks

Run `./scripts/benchmark.sh` from a clean checkout in a logged-in macOS desktop session. Keep the display awake, leave the benchmark window visible and let other builds finish first. Use the same display configuration and power mode for comparisons.

```sh
./scripts/benchmark.sh --counts "10 50 100" --trials 5 --out build/benchmarks
```

These are the defaults. The script builds the release version of OrchProto and starts a fresh process for each session count. Save `report.txt` with the results. It records the model, chip, RAM in bytes, macOS and Swift versions, Git SHA, run settings and output. Each `bench-<count>.txt` contains one run. Choose a new output directory to keep earlier runs.

## What the numbers mean

`OrchProto bench` opens the dashboard with a synthetic fleet and the inspector visible. It repeats idle, keyboard navigation, filtering, view switching, inspector toggling and stress inputs. Check the session count and window visibility in each run header.

- **CPU** measures main-thread CPU milliseconds during each action and the following 150 ms of run-loop processing. Stress trials subtract fixture and batch preparation. CPU time excludes time spent waiting and cannot tell you when a frame reached the display.
- **p50 and p90** use the sorted samples for each input and subgroup, at zero-based indices floor(0.5 × n) and floor(0.9 × n). With five samples p90 is the slowest sample. Increase `--trials` for a more stable comparison.
- **View-body fan-out** shows the average number of SwiftUI body evaluations per trial for each instrumented view. For split inputs, the body averages cover the whole action while CPU percentiles are separate for each subgroup.
- **Stress** applies 25 ticks in one batch, representing a quarter second at 100 ticks per second. The fixture targets ten updates per session per second plus two state moves per second. The stress label always says “200 agents”. Use the run header for the actual size. Compare `cards only` and `with root` separately. The configured input rate describes the workload. Measuring sustained throughput also requires counting completed updates over elapsed time.

## Results

Measured on **MacBookAir10,1** (Apple M1, 16 GiB RAM, macOS 26.3.1, Swift 6.3.3, release build, `./scripts/benchmark.sh --counts "10 50 100" --trials 5`, visible 1280×800 window with inspector open on Progress tab):

| Sessions | Idle p50 / p90 (ms) | Arrow in view p50 / p90 (ms) | Filter key p50 / p90 (ms) | Card bodies per filter trial | Stress cards only p50 / p90 (ms) | Stress with root p50 / p90 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 10 | 1.6 / 1.7 | 13.8 / 14.6 | 24.7 / 30.2 | 0.0 | 90.4 / 99.2 | — |
| 50 | 1.7 / 1.9 | 12.9 / 13.7 | 23.5 / 27.0 | 0.0 | 104.8 / 131.6 | — |
| 100 | 1.9 / 1.9 | 12.7 / 17.8 | 27.2 / 33.4 | 0.0 | 29.9 / 150.4 | — |

Run `./scripts/benchmark.sh` to reproduce on your own hardware. Missing subgroups (`—`) did not occur during the 5-trial run; increase `--trials` to sample rare root-move transitions.

## Memory and sustained load

For a separate end-to-end run, build the app with `./scripts/bundle.sh` and run the benchmark above to build OrchProto. Then run `Sources/OrchUIPrototype/Tool/measure.sh build/perf`. It connects a copy of the app to a synthetic server. After eight seconds of settling, it samples resident set size (RSS) with `ps` once per second for 30 seconds. Read peak RSS in KiB and process CPU usage from `build/perf/summary.txt`. The `rss-*.txt` files contain individual samples.

This harness uses fixed 20- and 200-session scenarios. Its full stress run drives 200 sessions at ten updates each per second, with separate idle and live-only comparisons. Keep these measurements separate from the 10/50/100 input trials. Neither harness reports completed updates per second or peak RSS for the three public session counts.
