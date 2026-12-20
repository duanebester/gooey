# Phase 5A: Fieldnotes chat baseline

Run `zig build run-chat` from the repository root. `zig build chat` installs just this example.
`zig build test-chat` checks room switches, dismissal, discard and two passes through the
OpenUI recording. These are state and parser tests, not a simulation of pointer routing.

The measurements below describe the original baseline against the public packages at `3ef41444`.
Keep the same fixture, limits, input order and focus checks for later API trials.

In the current [chat.zig](../src/examples/chat.zig), each room owns a `gooey.TextBuffer(256)`
draft and 16 equally sized prompt buffers. The three rooms reserve 13,056 text bytes plus
metadata independently of mounted editors. The composer binds to the selected room's draft.
Switching rooms changes only the index, with no snapshot or restore. Sending copies at most
256 bytes into history and clears that draft. Discard clears it without changing history.

## The combined replay preserved drafts, history position and reply ownership

On 2026-12-12 the app ran on an Apple M2 Max, macOS 26.6.2, Zig 0.17.1, Metal at 2x.
The ordinary native build launched. For the combined run, a temporary copy of the frame-trace
driver queued simulated clicks, committed text, Return and precise scroll events in the native
Debug app. The worker, clocks, renderer and window were real. The driver sampled accessibility
records and we compared window captures. It did not exercise OS event delivery or an IME.
The driver is not part of the example. Repeat manually at 800 × 720 logical points, coordinates
relative to the content, or use these inputs for a future public simulation.

1. Start in Summit station. Rows 994–1000 are visible. Click the input (100,645), enter
   `Wind tonight?`, click Clear (640,645), press Return, then click Keep editing (210,400).
   Return neither sent nor discarded the draft. The button closed the dialog, restored the
   input's focus and kept the text.
2. Open the picker (650,44), choose North ridge (650,123). The composer starts empty. Enter
   `Keep north` there. Reopen the picker and select Summit (650,90). The picker retains focus;
   the composer shows `Wind tonight?` again.
3. Click Send (730,645). Row 1001 holds the prompt. The draft clears and Send disables.
   The list stays at the end. At about two seconds the clear-sky reading was visible; by 3.5 s
   the last row showed 82% clear sky, 6 C and 9 km/h. No service or API key is involved.
4. Send `Clouds?` in Summit. Open the picker after 0.5 s and choose North at 1 s. Wait until
   the receiving status clears. North still ends at 1000 with `Keep north` intact. Its history
   pixels matched before and after completion. Switch back: Summit alone has the prompt at
   1003 and its three readings at 1004. The previous report now appears as a text summary.
5. Send `Wind again?`. After 0.5 s scroll up 760 points at (400,360), then wait 3 s. Rows
   990–996 stayed in place as the worker finished. The 752 × 532 history crop at (24,113)
   matched pixel for pixel. Scroll down 760 points to see the third report under row 1005.
6. Type `Discard this`, click Clear and click the backdrop (100,200). The draft survived but
   **no control retained focus**. Clear → Discard emptied the input and restored its focus.
   The router sets pointer focus after outside-click handlers, overriding `effects.focus` on
   backdrop dismissal. Preserve this distinction when comparing behavior.

Windows x86-64 cross-compiled only. Linux is wired except EVE and was not built. There is no
web or iOS step. Hardware input, IME, screen readers, cancellation, worker failure and platform
parity remain unverified. There is no cancel control or concurrent send in this scenario.

## Count the application separately from tests and build wiring

Count the file through the closing `};` before the first `test`, including fixture, comments and
blank lines. Use `wc -l` for the whole file. Count call sites, not invocations per frame.

| Measure | Baseline |
| --- | ---: |
| Application lines / nonblank non-comment lines | 350 / 315 |
| File including tests / added build lines | 412 / 43 |
| Framework imports / standard library imports | 3 / 1 |
| Handler setup loops / entries per build | 1 / 3 |
| `cx.on` sites / `effects.handler` sites | 6 / 2 |
| `@intCast` / `@as` in application code | 3 / 1 |
| Explicit `.bind` sites / `cx.state` sites | 1 / 3 |

`Select` needs an options slice and a parallel handler array. One cast and the `@as` convert
the loop index to a handler argument. The other casts size a message and a worker offset.
The baseline `TextInput` wrote a borrowed slice through a mutable pointer. To avoid reusing
editor storage after a key change, the baseline copied the draft before switching rooms.
Restoring focus requires reconstructing the input's keyed ancestry. The app also has to put
the optional OpenUI budget in core limits and extract it again to specialize `Reply`.

## Work and storage stay bounded by the same fixture and profiles

- `ResourceLimits.standard`, `openui = .chat`, 256 input bytes. One window, at most 3840 × 2400
  pixels, three frames in flight. The profile allows 4,096 elements, 28,672 paint records,
  8,192 glyphs, 4,096 handlers and 2,048 accessibility nodes. No app images or custom meshes.
- The baseline had three 4,424-byte conversations, each with one draft and 16 prompt slots.
  At 16 sends the station reports full and disables Send. History uses eight static lines and
  arithmetic for 1,000 rows, up to 1,032 with sends. A 76-point pitch needs at most nine rows in the
  original viewport, including overscan. Each ordinary row formats a label in 32 stack bytes.
- `@sizeOf(State)` was 1,805,408 bytes, including one 1,792,088-byte `Reply` (arm64). Only
  the latest report uses the evaluator. Older rows summarize the identical recording. A new
  send scrolls to the end once; chunks never request scrolling or change row height.
- One job posts 19 four-byte offsets, one per 160 ms (3.04 s nominal). The longest queued burst
  is 19 results plus completion, within 32 result slots and 256 events. Each drain feeds at
  most 152 contiguous bytes. Render rebuilds the dirty prefix once when visible. The final
  tree is one stack and three metrics. No network, file I/O or app allocator calls during play.
- Across 3,049 traced Debug frames the combined run peaked at 70 nodes and 564 paint records.
  Half-second samples peaked at 20 hit records, 21 handlers, 8 accessibility nodes and 788
  frame text bytes. Samples are lower bounds, not minimum safe capacities. Debug did not trip
  the allocation guard. No independent allocation audit, GPU timer or full pool census ran.

## Compare like builds and separate redraw cost from streaming

Run twice with the same initially empty cache directories. The first wall time includes Zig's
build runner. These are single observations, not a threshold. Other builds overlapped the run.

```sh
export ZIG_GLOBAL_CACHE_DIR="$(mktemp -d)"
local_cache=$(mktemp -d)
/usr/bin/time -p zig build chat -Doptimize=fast --cache-dir "$local_cache" --summary all
/usr/bin/time -p zig build chat -Doptimize=fast --cache-dir "$local_cache" --summary all
stat -f %z zig-out/bin/chat
```

Cold 102.71 s (compile step 28 s, MaxRSS 897M), cached 0.18 s. The untraced native fast
executable was 3,283,896 bytes. For the stock redraw trace, use a separate prefix:

```sh
zig build chat -Doptimize=fast -Dframe-trace=redraw -Dframe-trace-seconds=5 --prefix zig-out/trace
/usr/bin/time -l zig-out/trace/bin/chat
zig build frame-trace-report -- frame-trace.csv
```

The initial view at 1600 × 1440 pixels produced 540 samples after 60 warmup frames. Peak RSS
was 100,417,536 bytes including tracing. The last frame had 52 nodes and 509 paint records.

| Stock fast redraw, ms | p50 | p95 | p99 |
| --- | ---: | ---: | ---: |
| Main | 0.193 | 0.219 | 0.231 |
| Render | 0.290 | 0.329 | 0.362 |
| Serialized work | 0.523 | 0.584 | 0.614 |
| Present interval | 8.33 | 8.36 | 8.38 |

The separate instrumented Debug replay measured 0.723/2.080/2.850 ms serialized work at
p50/p95/p99. It included forced redraws, diagnostic sampling and capture. Neither trace
isolates the incremental cost of a chunk or measures physical input-to-display latency.
