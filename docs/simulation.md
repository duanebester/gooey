# Headless simulation pilot

Use `gooey.testing.simulate` in Zig tests for small, single-window input regressions. The
[Fieldnotes test](../src/examples/chat_simulation.zig) runs the real `chat.App` with the same
synthetic text backend as the goldens. It needs no state pointer, handler, frame or native window.

Run these commands on macOS or Linux. On Windows, `zig build test-chat` checks state and
parsing without replaying input.

```sh
zig build simulate-chat
zig build simulate-chat -Dsimulation-seed=43
```

The first command runs both dismissal paths. The second replays only the backdrop path.
The app chooses Keep editing for even seeds and the backdrop for odd seeds. The harness uses
SplitMix64 to vary input timing. Replay with the same script, build, toolchain and seed.

```zig
try gooey.testing.simulate(chat.App, seed, &.{
    .{ .click = .{ .x = 100, .y = 645 } },
    .{ .text = "Wind tonight?" },
    .{ .expect = .{ .role = .textbox, .value = "Wind tonight?", .focused = true } },
});
```

Pass 1–64 comptime `gooey.testing.SimulationStep` values ending in a check. Coordinates are
logical points at 2× scale. Clicks and unmodified keys each deliver down and up in one batch.
Text is committed UTF-8. `expect` requires exactly one accessible node of the given role.
Omitted fields are unchecked; an empty value matches missing or empty text. `absent` rejects
any node of that role. Checks observe the displayed frame without advancing the clock.

## Seed 43 checks that wrong expectations fail

After Clear and Return, the dialog must still exist. Both dismissals must keep `Wind tonight?`
and close the dialog. Seed 42 expects focus to return. Seed 43 expects the textbox to lose focus.
The default test repeats seed 43 with only the final focus expectation reversed. It requires
`FocusMismatch` at that check, so skipping all expectations fails the test. An explicit seed
runs only the matching positive replay.

Temporary probes accepted 64 steps and 16,384 text bytes. The compiler rejected 65 steps,
16,385 bytes, zero steps, a missing final check, an unknown key and a non-boolean focus check.
Invalid UTF-8, missing, duplicate or unexpected roles, wrong text and an immediate redraw loop
returned the intended errors. The last exhausted the 32-tick limit. No new pooled identity or
storage changes ownership. The existing VOPR gate covers stale handlers and slot reuse.

On macOS arm64 with Zig 0.17.1, `zig build test test-chat vopr-gate` passed with two skips,
including 187 goldens and 16 paired 12,000-step workloads. The allocation guard stayed active.
The safe simulation test binary took 19 s to compile and 215 ms to run both paths plus the two
imported chat tests (30 MB peak RSS). These single samples include competing builds.

Compared with `50b6eaa1`, the safe native chat executable stayed at 3,372,056 bytes with an
identical Mach-O `__text` section. The baseline build took 24.6 s wall time; trial builds took
18–24 s to compile. These noisy observations establish no speedup. The pilot adds no production
frame work or pool capacity. Native frame timing belongs to the separate baseline comparison.
No native input, IME, screen reader, GPU or worker behavior was measured. Keep VOPR's paired
models private: this script checks app expectations, not whole-frame equivalence.

## Resource sketch

One test owns one headless App, initialized in place under the normal lifecycle guard. Reuse
the [Fieldnotes budget](chat-baseline.md): 4,096 elements, 28,672 paint records, 8,192 glyphs
and 2,048 accessible nodes per build. No second app, renderer dump, history or new pool.
Synthetic text, stepped jobs and stepped image decoding mean no worker completions, network,
disk, GPU submissions or texture transfers in this workflow. Packing still runs.

Cap the static script at 64 steps, each at most 64 bytes plus borrowed constant strings.
One seed word drives a 1–16 ms virtual gap per input. A click or key queues two events,
text queues one copy up to `events.text_bytes_max` (16 KiB here). Drain before the next
step, with VOPR's 32-round limit at fixed time, including due deadlines and flips. At most
65 × 32 ticks including startup. Future timers and external work stay pending.

An expectation scans one contiguous accessibility array once, at most 2,048 node strides,
then compares one unique role's value up to `build.text_bytes_frame_max`. No frame escapes.
Transient work needs only input records, a node pointer, counters and the generator, independent
of history length. Wall time depends on app callbacks; the harness never waits for a clock.
