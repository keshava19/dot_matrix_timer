# Performance Comparison — Audit Fixes #1–#8 + Dead Code + Repaint

**Environment**: Pixel_7 Android emulator (1080×2400, density 420, API 36), profile builds (`--target-platform android-x64`), identical scripted scenarios driven via `adb` (real timers, real `DateTime.now()`, real platform channels), logcat windows sliced by epoch timestamps (`-v epoch`). Baseline = pre-fix code; Postfix = all fixes applied. Temporary `PERF`/`PERF_K` instrumentation was identical in both builds and was removed after measurement.

## Headline

| Fix | Metric | Baseline | Post-fix | Delta |
|---|---|---|---|---|
| **#1 Battery** | `setDimmed` sends, warmup window (20 s) | 20 | **0** | −100% |
| **#1 Battery** | `setDimmed` sends, ambient window (15 s) | 15 | **0** | −100% |
| **#1 Battery** | Native `windowAttrs` writes, ambient window (15 s) | 15 | **0** | −100% |
| **#1 Battery** | `setDimmed` sends, whole 56 s run | 57 | **4** | −93% |
| **#2 Done tick** | UI ticks, 68 s done phase | 672 | **150** | −78% |
| **#2 Done tick** | Rebuilds (`setState`), 68 s done phase | 671 | **91** | −86% |
| **#2 Done tick** | Auto-reset still fires (ticks after deadline) | 0 | 0 | intact |
| **#8 Dangling timers** | Done-timer fires after tap-dismiss | 1 | **0** | eliminated |
| **#5 MediaPlayer leak** | Players created / released over 5 recreation cycles | 5 / **0** | 5 / **5** | release now executes |
| **#7 SoundPool leak** | SoundPools created over 6 activity instances | **6** | **0** | subsystem removed |
| **#3 Allocations** (structural) | `Paint` instances per paint pass | ~120 | **11** | −91% |
| **#3 Allocations** (structural) | `MaskFilter` instances per paint pass | up to ~60 | **2** | −97% |
| **RP** | Grid paints, warmup window (20 s) | 20 | 20 | unchanged (see note) |
| **RP** | Grid paints, 68 s done phase | 18 | 92 | +74 paints, **glow window only** (see note) |

## #1 — Battery: redundant brightness updates

Baseline sent a `setDimmed` platform message every tick (1/s) and every one caused a native `window.attributes` assignment (a `WindowManager` relayout). Whole-run mapping was exactly 1:1 (1053 sends → 1053 window writes). Post-fix the whole 56 s run sends only 4 messages (initial `null`, `0.30` at ambient entry, ≤2 fade samples, `0.10`) and performs no window writes at all in steady state. **Steady-state platform traffic and native relayouts are eliminated.**

## #2 — Done-phase tick throttle

Baseline ticked at 10 Hz for the full 68 s done phase (672 ticks, 671 full-tree rebuilds). Post-fix: 10 Hz only through the 10.2 s glow/fade window (plus 200 ms grace), then 1 Hz for the deadline watch — 150 ticks, 91 rebuilds. Auto-reset still lands at the deadline (no ticks after it). The saved work is 522 timer callbacks and 580 widget-tree rebuilds per finished timer.

## #3 — Painter allocations (structural)

The per-dot loop no longer allocates `Paint`/`MaskFilter` objects: 11 `Paint` locals and 2 blur filters are created once per paint pass, with colors set on the reused instances before each draw. Release-mode allocation volume is deterministic from the code path; the emulator measurement run confirmed rendering is unchanged. (DevTools per-class allocation profiling needs a debug-mode session; the structural count is exact and machine-checkable: no `Paint()`/`MaskFilter.blur` inside the `for` loop.)

## #4, #6, dead code — verification

Not runtime-observable in this single-screen app: the State never disposes in practice (#4), the MediaPlayer error path cannot be triggered on demand (#6), and removed dead code by definition does nothing (DC). Verified by inspection, `flutter analyze`, the full test suite, and a straggler grep for every removed symbol.

## #5/#6/#7 — Native leak behavior (the honest picture)

**Behavioral probe** (5 recreation cycles with one timer start each, identical scenario both builds):

| | Baseline | Post-fix |
|---|---|---|
| `onCreate` (activity instances) | 6 | 6 |
| MediaPlayers created | 5 | 5 |
| MediaPlayers **released** on destroy | **0** | **5** |
| SoundPools created | **6** | **0** |

The release now executes on every activity destroy, and the unused SoundPool subsystem no longer exists.

**Native heap caveat**: `dumpsys meminfo` native-heap growth across 10 recreation cycles was effectively identical before and after (baseline +4.17 MB/cycle, postfix +4.27 MB/cycle). A control run of **10 idle recreations with no audio and no app allocations** grew +3.9 MB/cycle — i.e., **Flutter engine recreation dominates the metric** (~4 MB per engine), while the app-level leak (freed players/pool) is below emulator measurement resolution. The behavioral counts above are the authoritative before/after for these fixes; the total-heap trend cannot resolve them on an emulator.

## Repaint behavior (RP) — corrected finding

The audit flagged `_GridPainter.shouldRepaint`'s comparisons as always-false (both painters share the same mutable State), predicting stale arc/pulse rendering. **The measurement refutes the visible symptom**: warmup paints were 20/20 in both builds, because the countdown `Text` lives in the same repaint boundary and forces a full-subtree repaint every tick. The implementation was nonetheless ill-formed; the fix makes the contract truthful (`=> true`) and removes reliance on incidental repaints.

The measured cost shows up in the done phase: with a truthful `shouldRepaint`, the 10 Hz glow window repaints the grid per rebuild (92 paints vs 18 baseline, front-loaded in the ~10 s glow). The 58 s static tail has **zero** repaints in both builds, and #2's rebuild skipping keeps total done-phase work far below baseline (91 rebuilds vs 671). Net: negligible absolute cost (60 circles at ≤10 Hz for ~10 s), correct contract.

## Verification gates (clean tree)

- `flutter analyze` — clean
- `flutter test` — 9/9 passing
- `flutter build apk --debug` — builds
- Straggler grep for removed symbols — empty
- Emulator smoke — no crashes; timer start/reset/dismiss paths behave
