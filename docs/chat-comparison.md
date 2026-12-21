# Phase 5H: Fieldnotes after selection and budget changes

**All six steps matched on native Metal.** Merged 5B + 5E (`50b6eaa1`, both `main` and
`origin/main` at measurement) removed five application lines and 64 bytes from `App` versus
Wave 1 (`f11260ad`). The shared Mac showed no consistent timing regression. The measurements
cannot establish a speedup or rule out small regressions.

These are new paired observations from 2026-12-13 on Apple M2 Max, macOS 26.6.2 arm64,
Zig 0.17.1. Use `git archive` of each revision in separate roots and follow the
[frozen scenario and build commands](chat-baseline.md). Each passed the two `zig build test-chat`
tests for stored drafts and parsing. The interaction evidence comes from the
separate replay below. See [platform coverage](platform-compatibility.md) for other targets.

## All 16 window capture pairs matched pixel for pixel

The display was unlocked. Temporary Debug copies drove a real window, worker and clocks
at 800 × 720 points, 2×. The trace driver queued clicks, committed text, Return and precise
wheel events at half-second boundaries. It forced redraws for 26 seconds and logged focus,
drafts, counts, owner, reply progress, scroll and built rows. Use the baseline's coordinates
and waits to repeat manually. The temporary driver bypassed OS event delivery.

| Step | Result on both revisions |
| --- | --- |
| 1 | Summit: 994–1000. Return left the modal open. Keep editing refocused `Wind tonight?`. |
| 2 | North started empty. After `Keep north`, Summit restored its draft with picker focus. |
| 3 | Draft cleared, Send disabled, list at end. Prompt 1001 preceded 82% sky, 6 C and 9 km/h. |
| 4 | North kept its draft and row 1000. Summit alone showed `Clouds?` at 1003 and report 1004. |
| 5 | Rows 990–996 held through completion. Scrolling back showed `Wind again?` and report 1006. |
| 6 | Backdrop kept `Discard this` with no focus. Discard cleared it and refocused the input. |

The first sky value appeared in the capture around 2 s and all three by the next check
around 3.5 s. After send two, the picker opened at 0.5 s and switched at 1 s. The prior
report became a summary. After send three, scrolling up 760 points at 0.5 s moved the
offset from 75,920.61 to 75,160.61. It held until scrolling down. The 752 × 532 point crop
at (24,113) in the window capture matched before and after completion in both steps 4 and 5.
The virtual list also built offscreen rows 989 and 997 in step 5.

Only one pre-action sample differed: just before scrolling, the third reply had 24 versus
16 bytes. Both finished all three 152-byte reports in Summit and sent nothing in North.
Backdrop focus loss predates this change. The outside click overrides the requested focus.

## Five fewer lines remove a parallel handler array

Count through the closing declaration before the first test, including blanks and the fixture.
Count sites once, even in loops. The chat build wiring did not change. The 26 extra lines in
`build.zig` register a separate compile-failure check for over-budget programs.

| Measure | Wave 1 | Merged |
| --- | ---: | ---: |
| Application lines / excluding blanks and comments | 350 / 315 | 345 / 310 |
| Whole file / original chat build lines | 412 / 43 | 407 / 43 |
| Framework / standard imports | 3 / 1 | 3 / 1 |
| App handler setup loops / entries per build | 1 / 3 | 0 / 0 |
| `cx.on` / `effects.handler` | 6 / 2 | 5 / 2 |
| `@intCast` / `@as` | 3 / 1 | 2 / 0 |
| `.bind` / `cx.state` | 1 / 3 | 1 / 3 |

`components.choices` binds handlers for visible options inside Select. The budget change
replaces two application `limits.openui.?` accesses with checked package declarations.
Both measured versions copied drafts before switching. Today each room owns a `TextBuffer`.

## State and guarded storage stayed flat

The [resource sketch](package-budgets.md) still applies: standard limits, 256 input bytes,
three conversations, 16 sends each and one worker posting 19 offsets at 160 ms intervals.
Both Debug Metal replays peaked at 70 nodes and 564 paint records after warmup. Neither
tripped the lifecycle guard. The following counts use separate untraced `App.initHeadless`
probes at 2×. The guard excludes separate page reservations, the outer app and driver memory.
It does not audit all allocations or measure residency.

| Debug arm64, bytes unless noted | Wave 1 | Merged |
| --- | ---: | ---: |
| `ResourceLimits` / `App` | 472 / 1,812,496 | 408 / 1,812,432 |
| `State` / embedded `Reply` | 1,805,408 / 1,792,088 | 1,805,408 / 1,792,088 |
| One conversation | 4,424 | 4,424 |
| Guard startup calls / bytes held | 101 / 15,763,854 | 101 / 15,763,854 |

## Build and redraw timings varied under load

Run the unmodified fast chat build twice per revision, Wave 1 first, with independent empty
global and local Zig caches reused for the second build. Cold includes the build runner.
Each time is one wall-clock observation. Other compiles and desktop workloads overlapped.

| Native fast, untraced | Wave 1 | Merged |
| --- | ---: | ---: |
| Installed bytes | 3,283,928 | 3,283,416 |
| Cold / cached seconds | 79.28 / 0.16 | 80.06 / 0.12 |
| Cold compile step / MaxRSS | 21 s / 892M | 22 s / 902M |

For stock Metal redraws, repeat the baseline's five-second fast trace in ABBA order twice
(A = Wave 1). Each run discarded 60 frames and ended with 52 nodes and 509 paint records
at 1600 × 1440 pixels. `frame-trace-report` counted 2,161 versus 2,157 frames in total.
Peak traced process RSS reached 100,892,672 versus 100,499,456 bytes. The table takes
medians of four run percentiles per revision. Present uses the report's present cadence,
which differs from confirmation that a frame reached the display.

| Metal redraw, ms | Wave 1 p50 / p95 / p99 | Merged p50 / p95 / p99 |
| --- | ---: | ---: |
| Main | 0.0375 / 0.050 / 0.054 | 0.032 / 0.0435 / 0.0495 |
| Render | 0.0625 / 0.0975 / 0.108 | 0.0525 / 0.0845 / 0.108 |
| Serialized | 0.111 / 0.160 / 0.241 | 0.094 / 0.139 / 0.179 |
| Present interval | 8.33 / 8.34 / 8.35 | 8.33 / 8.34 / 8.35 |

One-minute load averages ranged from 5.90 to 16.37 at launch. Serialized p50 ranged from
0.064 to 0.148 ms versus 0.063 to 0.154 ms. Peak serialized work rose from 1.157 to
3.010 ms. The display report marked 11 versus 3 frames never shown, each in a single run.

The separate instrumented Debug replay measured serialized p50/p95/p99 of 0.390/0.456/0.499
versus 0.405/0.487/0.546 ms over 3,056 versus 3,061 frames. Merged was slower in this single
pair, which includes logging and capture. Neither trace isolates chunk cost, measures GPU
time or establishes physical input latency.

**Headless fast ticks exclude Metal and presentation.** Temporary entry points forced
the initial view at 2×, advancing time by 8,333,333 ns per tick. Time `App.tick` with the
awake clock, discard 60 warmups, then sort 2,000 durations and take ranks 1,000/1,900/1,980.
Five ABBA blocks gave median run p50/p95/p99 of 21.06/24.17/31.10 versus 20.98/24.44/32.38 µs.
Each ended at 52 nodes and 509 paint records. Individual p95s reached 55.96 µs. These runs
exercise neither open picker options nor streamed replies.
