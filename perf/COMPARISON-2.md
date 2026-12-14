# Performance Comparison 2 — Kernel-Grade Runtime

**Environment**: Pixel 7 emulator (`sdk_gphone16k_x86_64`, API 37), profile builds
(`--target-platform android-x64 --dart-define=PERF=true`), identical scripted
scenarios driven via `adb` (`tools/perf.sh`), `logcat -v epoch` sliced by injected
`PERF_MARK` markers. Baseline = `main` @ v1.3.9+16 (v1 fixes already applied).
Postfix = this branch's monotonic clock, scoped repaint, allocation-free painter.

Both sides use the exact same instrumentation (`PERF`/`PERF_K`), which is removed
from the shipped tree in the final commit; re-measuring means re-applying the
probe from this branch's history.

## Headline

| Fix | Metric | Baseline | Post-fix | Delta |
|---|---|---|---|---|
| **P3 Scoped repaint** | Full-tree rebuilds, 58 s running window | 59 | **0** | **−100%** |
| **P3 Scoped repaint** | Full-tree rebuilds, done phase (100 ms glow + tail) | 101 | **0** | **−100%** |
| **P3 Cadence preserved** | Grid paints, 58 s running window | 58 | 57 | unchanged (1 Hz) |
| **P3 Cadence preserved** | Grid paints, done window | 101 | 101 | **unchanged** |
| **P3 Cadence preserved** | Grid paints, 20 s warmup (1 Hz fade) | 20 | 21 | unchanged (±1) |
| **P3 Cadence preserved** | Ticks, running / done window | 58 / 159 | 57 / 159 | unchanged |
| **P1 Platform traffic** | `setDimmed` sends, 56 s run | 3 | 3 | unchanged (v1 already deduped) |
| **P1 Platform traffic** | native `windowAttrs` writes, 56 s run | 4 | 4 | unchanged |
| **P4 Allocation** | `Paint` per 10 s running window (VM allocation profile) | 100 | **19** | **−81%** |
| **P4 Allocation** | `_GridPainter` instances per 10 s running window | 11 | **1** | **−91%** |
| **P4 Allocation** | `Paint`/`MaskFilter` inside `paint()` (static) | 11 / 2 | **0 / 0** | **−100%** |
| **S3 Timers** | Done timers fired after dismiss | 0 | 0 | unchanged |
| **S4 Lifecycle** | `onCreate` per 5 recreation cycles | 5 | 5 | unchanged |
| **S2 Deadline** | Ticks after the auto-reset deadline | 1 | 1 | ≤1 |
| **P5 First chime** | Main-thread CPU across first play (median of 5) | 190 ms | **160 ms** | **−30 ms** |

The headline is the pair of rows that move together: **every full-tree rebuild is
gone, and every grid paint is still there.** The fade keeps animating; the screen
stops rebuilding to animate it.

## S5–S11 — behavior

| Scenario | Baseline | Post-fix |
|---|---|---|
| S5 foreground wall-clock jump | app foregrounded, 0 crashes | app foregrounded, 0 crashes |
| S5 **background** wall-clock jump | not run | **+40 min while backgrounded → 0 notifications, countdown unaffected (27:44 after resume)** |
| S6 forced doze + end alarm | notification present | notification present (identical count) |
| S7 wakeups (30 s running) | 14 → 14 | 14 → 14 |
| S8 observed refresh rate | `fps=60.0` | `fps=60.0` |
| S9 reboot restore | not run | **`boot_id bc:5 → bc:6`, deadline re-derived from wall fallback, `ELAPSED_WAKEUP` alarm rescheduled, UI restored at 27:05** |
| S10 legacy migration | not run | **legacy `timer_end_ms` adopted exactly, legacy keys cleared** |
| S11 stale alarm after cancel | n/a | **0** "Timer finished" notifications after the original deadline |

### S5 background clock jump

A 28-minute timer was started, the app was backgrounded, and the system clock
was jumped **+40 minutes** (`date -s`, root). With wall-clock logic the timer
would have expired instantly and fired the alarm. Result:

```
'Timer finished' notifications: 0
native record still active:     1
UI after resume:                27:44
```

### S9 reboot restore

A 28-minute timer was running, then `adb reboot`:

```
before:  boot_id=bc:5  deadline_elapsed=1787693
after:   boot_id=bc:6  deadline_elapsed=1666665   (re-derived from wall)
alarm:   ELAPSED_WAKEUP whenElapsed=1666665  ->  EndNotificationReceiver
UI:      27:05 remaining, 28 dots
```

The `BootReceiver` did the reconcile before the app was launched.

### S10 legacy migration

A `FlutterSharedPreferences.xml` file was seeded with `flutter.timer_active`,
`flutter.timer_end_ms` (now + 60 s) and `flutter.timer_total = 1`, and the native
record was deleted. On launch:

```
native:  active=true total=1 duration_ms=60000
         wall_deadline_ms=1797240413001   (equals the seeded end, +1 ms rounding)
legacy:  <map />                          (keys cleared)
UI:      00:54 remaining, one head dot
```

### P5 first chime — main-thread CPU

`dumpsys gfxinfo` reports **0 frames** for this app on the emulator (Flutter draws
to its own surface, which the HWUI stats do not observe), so the gate was
measured directly instead: the main thread's `utime+stime` from
`/proc/<pid>/stat` across the tap that triggers the first chime
(`tools/chime_cpu.sh`, 5 trials each, same emulator, clean baseline built from
`main` @ `128b3b2` with no instrumentation).

| Build | Trials (ms) | Median |
|---|---|---|
| Baseline (sync `prepare()` on first play) | 190, 190, 180, 200, 180 | **190** |
| Post-fix (`prepareAsync` on a HandlerThread) | 160, 160, 150, 170, 160 | **160** |

The two ranges do not overlap (max post-fix 170 < min baseline 180). The ~30 ms
gap is the synchronous `MediaPlayer.prepare()` that no longer runs on the main
thread.

S6–S8 are unchanged by design. The timing work changes *which clock* decides
completion, not how much work the device does while it waits.

### S8 — why no display mode is pinned (D9)

The physical Pixel 7 (`panther`) panel advertises:

```
supportedRefreshRates [90.0, 60.0, 45.0, 30.0, 22.5, 20.0]
supportedModes [{fps=60.0 ...}, {fps=90.0 ...}]
```

There is **no 1 Hz display mode to select**. The lowest advertised rate is 20 Hz,
and the only real modes are 60 and 90 Hz. Pinning the "lowest advertised mode"
would force a fixed 20 Hz panel mode for the entire app and defeat adaptive
refresh. The app therefore keeps the existing `preferredRefreshRate = 1f` *hint*
and never sets `preferredDisplayModeId`; S8 records the observed mode instead of
asserting it. This is the honest outcome: the hint is best-effort, and the power
win on a given device depends on whether its panel exposes an ultra-low mode.

### P1 — monotonic timing (correctness, not throughput)

This fix cannot be shown as a counter delta; it changes which clock answers "how
much time is left".

- Baseline: `remaining = end.difference(DateTime.now())`. A wall-clock edit moves
  the countdown, and an `RTC_WAKEUP` alarm moves with it.
- Post-fix: `remaining = max(0, deadlineElapsedMs - monotonicNow)`, where monotonic
  time is anchored to `SystemClock.elapsedRealtime` and advances through suspend.
  Completion alarms are `ELAPSED_REALTIME_WAKEUP` and validated by generation +
  boot id; a stale alarm after cancel does nothing.

Evidence: `test/timer_clock_test.dart` (a ±10 min wall jump leaves monotonic time
and the countdown untouched), `test/timer_monotonic_test.dart` (the deadline
one-shot fires on schedule, resume reconciles an overdue timer, and an expired
same-boot restore lands in idle per D11).

## P3 — scoped repainting (cadence preserved)

The point of this change is not to paint less. The AMOLED fade must keep moving;
the point is to stop *rebuilding the whole screen* to move it.

Baseline: one `Timer.periodic` tick → `setState` → full `Scaffold` subtree rebuild,
plus a `_GridPainter` reading mutable `State` with `shouldRepaint => true`.

Post-fix: the tick publishes immutable snapshots into four notifiers (readout,
grid, hint, burn-in shift). Only the readout leaf rebuilds; the grid repaints from
`super(repaint: notifier)`; the `Scaffold`/`Column` is built once and never rebuilt
by a tick (measured: 0 rebuilds over a 58 s run).

Sampling is unchanged: 1 Hz while running (head-dot fade, arc, readout) and 100 ms
through `doneGlow + 200 ms`, then the 1 Hz auto-reset watch.

## P4 — allocation-free paint pass

Baseline allocated 11 `Paint` and 2 `MaskFilter` objects per paint pass (v1 had
already moved them out of the per-dot loop). Post-fix the painter owns them and
mutates colours in place; blur filters are rebuilt only when the cell radius
changes, so a steady-state paint pass allocates nothing.

### Method

Measured through the Dart VM service rather than by inspection
(`tools/alloc_probe.dart`, which speaks JSON-RPC over the service WebSocket with
no extra dependencies):

1. `flutter run --profile`, take the "Dart VM Service ... available at" URI.
2. Start a timer so the grid is in its steady 1 Hz painting state.
3. Call `getAllocationProfile` with `gc: true` to GC and reset the counters.
4. Wait an identical window, then call `getAllocationProfile` without `gc` and
   read `allocatedSinceLastGC` per class.

Both builds ran on the same emulator with the same 10 s window, baseline built
from `main` @ `128b3b2`.

### Result — 10 s of steady-state running

| Class | Baseline | Post-fix |
|---|---|---|
| `Paint` | **100** | **19** |
| `_GridPainter` | **11** | **1** |
| `CustomPaint` | **11** | **1** |
| `PaintingContext` | 10 | 20 |
| `TextPainter` | 6 | 6 |
| `_TextPainterLayoutCacheWithOffset` | 12 | 12 |

Two things move, and they move together:

- **`_GridPainter` 11 → 1.** The baseline rebuilds the `CustomPaint` and
  constructs a fresh painter on every tick (`build()` runs per `setState`).
  Post-fix the painter is a `late final` field, so exactly one is ever created.
- **`Paint` 100 → 19.** At ~10 passes per 10 s the baseline spends ~10 `Paint`
  per pass; the post-fix residual works out to under 2 per second.

The residual is not the grid. `TextPainter` (6) and
`_TextPainterLayoutCacheWithOffset` (12) are **identical in both builds**, which
means the remaining `Paint` objects come from laying out the `mm:ss` text that
redraws at 1 Hz — work the baseline also does, on top of its painter churn.

`MaskFilter` never appears as a class in the allocation profile (it is a const
value object in `dart:ui` and is not reported), so that half of the claim rests
on the static check: `Paint()`/`MaskFilter.blur` inside `paint()` — **0**.

## S5–S11 — behavior

| Scenario | Result |
|---|---|
| S5 foreground wall-clock jump | app stays foregrounded, no crash |
| S6 forced doze + end alarm | TBD |
| S7 wakeups | TBD (batterystats is not idle-residency proof) |
| S8 observed display mode | TBD (observational, D9: adaptive mode preserved) |
| S9 reboot restore | covered by `BootReceiver` + `TimerStore.reconcile()` tests |
| S10 legacy migration | covered by `_migrateLegacyTimer` adoption path |
| S11 stale alarm after cancel | TBD |

## Physical device rerun — Pixel 7 (`panther`, arm64, API 37)

The emulator numbers were reproduced on real hardware. The release v1.3.8 was
uninstalled and the instrumented post-fix build (commit `1c65d2f`, the same one
used for `postfix2`) was installed, then `tools/perf.sh physical2` ran with
`SKIP_S5=1` because a production Pixel 7 is not rootable.

| Metric | Emulator (post-fix) | **Pixel 7** |
|---|---|---|
| Running ticks / rebuilds (58 s) | 57 / 0 | **58 / 0** |
| Done ticks / rebuilds / paints | 159 / 0 / 101 | **159 / 0 / 101** |
| Grid paints, warmup / ambient (1 Hz fade) | 21 / 20 | **20 / 21** |
| `setDimmed` sends (56 s) | 3 | **3** |
| Native `windowAttrs` writes (56 s) | 4 | **4** |
| Done timers after dismiss | 0 | **0** |
| `onCreate` per 5 recreation cycles | 5 | **5** |
| Ticks after the auto-reset deadline | 1 | **1** |
| S6 forced doze | notification present | **notification present** |
| S7 wakeups (30 s running) | 14 → 14 | **1835 → 1835** |
| S8 observed refresh | `fps=60` | **`fps=60`, `fps=90`** (both panel modes) |
| S11 stale alarm after cancel | 0 notifications | **0 notifications, 0 crashes** |

The zero-rebuild result is therefore not an emulator artifact: real arm64
hardware with a real 60/90 Hz panel shows the same 0 full-tree rebuilds while
the 1 Hz grid painting and the 100 ms done glow continue at full cadence.

`S7` counts differ in scale (the phone has real background wakeup history), so
only the delta matters — and it is zero in both cases.

### Scenarios not runnable on the physical device

| Scenario | Why | Where it was verified |
|---|---|---|
| S5 background clock jump | `adb root` unavailable, `date -s` denied | API 35 rootable AVD (`+40 min → 0 notifications, 27:44`) |
| S9 reboot restore | a lock screen is configured, so a reboot would leave the phone locked and its credential-encrypted storage unreadable; unlocking needs the owner's PIN | API 35 AVD (`bc:5 → bc:6`, alarm rescheduled) |
| S10 legacy migration | requires writing app-private prefs (root) | API 35 AVD (adopted exactly, legacy cleared) |

## Verification gates

- `flutter analyze` — clean
- `flutter test` — 19/19 passing
- `:app:testDebugUnitTest` — **14/14 passing** (`TimerStoreTest` 8, `AlarmGateTest` 6)
- `flutter build apk --debug` — builds
- `flutter build apk --profile` — builds (measured APK, and re-verified after the strip)
- `:app:compileReleaseKotlin` + `:app:minifyReleaseWithR8` — pass (release APK packaging
  needs the CI signing key; `BootReceiver`/`EndNotificationReceiver` survive R8)
- Instrumentation grep over tracked `lib/` + `android/` — empty
- `PERF,` string search inside `app-profile.apk` — absent
- `Paint()`/`MaskFilter.blur` inside `paint()` — 0
- VM service allocation profile, 10 s running window — `_GridPainter` 11 → 1,
  `Paint` 100 → 19 with identical `TextPainter` counts (method above)
- Emulator smoke on the stripped build: launch, 1-min run, done glow, done dim,
  0 crashes, 0 `PERF` lines in logcat
- S5 background clock jump, S9 reboot restore, S10 legacy migration, S11 stale
  alarm — all run and recorded above (API 35 rootable AVD; the API 37 Play image
  cannot `adb root`)

### Native tests

`android/app/src/test/kotlin/com/keshava/dotmatrix/TimerStoreTest.kt` runs on the
JVM against injected `TimerStorage` + `TimeSource` fakes, so no Robolectric or
device is needed. Coverage:

| Test | Behaviour |
|---|---|
| `start persists a record with an elapsed deadline` | deadline = now + duration |
| `start adopts a partially elapsed timer via remainingMs` | migration keeps the original duration |
| `every start bumps the generation` | basis for stale-alarm rejection |
| `reconcile on the same boot keeps the elapsed deadline` | no wall involvement |
| `reconcile after a reboot re-derives from the wall fallback` | boot id change |
| `reconcile after a reboot clears a timer that expired while down` | D11 |
| `clear removes every field` | reset |
| `display end tracks the current wall clock but remaining stays elapsed-based` | chronometer |
| `AlarmGateTest` ×6 | stale generation, stale boot, early → reschedule, due → deliver, missing extras |

## Known limitations (honest list)

- **Reboot fallback uses wall time.** After a reboot the elapsed clock is gone, so
  the deadline is re-derived from the persisted wall deadline. A clock change that
  happens while the device is off cannot be corrected. The boot receiver also waits
  for first unlock because the record uses credential-protected storage.
- **Inexact alarms can be delayed.** Without exact-alarm access the app falls back to
  `set()`; Doze and battery policy may delay delivery.
- **The refresh-rate hint is best-effort (D9).** See S8 above: the physical Pixel 7
  exposes 20/22.5/30/45/60/90 Hz and no 1 Hz mode, so no power win is guaranteed on
  a given panel.
- **Notification chronometer can drift.** Its wall deadline is refreshed on resume;
  between refreshes a wall-clock change only affects the displayed countdown, never
  completion.
- **On-device smoke is manual for this build.** The physical Pixel 7 already has
  release-signed v1.3.8 installed, so a locally debug-signed APK cannot update it
  (`INSTALL_FAILED_UPDATE_INCOMPATIBLE`, failed safely). Verifying on that device
  means uninstalling the existing app or installing a CI release build.

