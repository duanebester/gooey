# Phase 5E: Fieldnotes resource sketch

Compose at comptime. OpenUI owns the 22 positive fields and their ceilings. Core keeps only
seven u32 frame minima (28 bytes instead of an optional 88-byte payload plus tag). Sum sibling
work, take maximum simultaneous depth, and charge text-field handlers separately. Check each
sum before narrowing. No registry, callbacks or runtime traversal. Inspector trials compare
at most seven more counters per validation, twice per suggestion, from the local limits copy.
No new frame scratch, queue, initialization step, failure cleanup or pool. No added network,
disk, GPU or upload work. Debug checks seven minima per reply draw. Fast builds omit them.

Keep [the frozen replay](chat-baseline.md) and its standard profile. One stable in-place
1,792,088-byte Reply in 1,805,408 bytes of state on arm64. One job, 19 four-byte results
at 160 ms intervals plus completion (32 slots, 256 events), at most 152 contiguous bytes
fed per drain. One dirty rebuild per visible frame: up to 64 KiB source, 16,384 tokens,
65,536 evaluator steps, 16,384 pushes, 2,048 visits. The walk uses 2,048 resident slots.
At most 48 generated levels plus eight host levels, 1,024 generated elements plus eight
host boxes, 512 keys and handlers, 6,144 text bytes and as many glyphs. These are floors
inside existing pools, not extra storage. The whole frame still has 4,096 elements, 2,048
accessibility nodes, 4,096 handlers, 8,192 glyphs and 28,672 paint records. No new meshes.

## One budget supplies the reply type and the app limits

Use [OpenUI's migration example](../openui/README.md#stream-a-reply). The package checks
its own limits before specializing `Budget.Reply`. `Budget.limits` carries only the shared
requirements into `gooey.App`. The inspector can still reject unsafe cuts without calling
package code. A second sibling contributes its own counts, including its eight host boxes.
An app must declare simultaneous consumers. No static check infers how often it draws a type.

The measurements below isolate the budget change (`233225a7`) against `f11260ad`. That trial
removed the optional budget unwrap without changing selection, binding or storage ownership.
Both versions had 350 application lines, one handler loop and four conversions. The integrated
example also uses `components.choices`, leaving 345 lines, no handler loop and two conversions.

| macOS arm64, Zig 0.17.1 | Before | Trial |
| --- | ---: | ---: |
| ResourceLimits bytes | 472 | 408 |
| Fieldnotes App bytes | 1,812,496 | 1,812,432 |
| Headless Debug guard startup allocations | 101 | 101 |
| Bytes held through guard | 15,763,854 | 15,763,854 |
| Fast executable bytes | 3,283,896 | 3,282,888 |
| Cold / cached build seconds | 101.27 / 0.16 | 108.49 / 0.16 |
| Headless fast tick p50 / p95, µs | 30.54 / 32.00 | 30.50 / 31.04 |

Use the baseline's fresh-cache build commands. The Mac was shared with other builds. Both
compile steps took 28 s. The locked display produced no post-warmup stock trace samples.
Instead, a temporary headless driver forced the initial view at 2×, 60 warmups then 2,000
ticks per run, ten runs per version in ABBA order. Medians of run percentiles exclude GPU
presentation. Both ended at 52 nodes and 509 paint records. Individual p95s reached 56.21 µs.
Do not infer a speedup. Guard counts exclude separate page reservations and driver memory.

## The combined limit fails at the first extra unit

`zig build test test-chat vopr-gate todo wasm-counter` passed, including the compile-fail
fixture, inspector, guard, goldens and 16 paired workloads at 12,000 steps each. Two core
tests skipped. Replacing glyph addition with maximum in a scratch build failed the exact-fit
test with `MissingDemand`. Removing the fault restored it. No new slots or generations exist.

Separate compile probes rejected zero and ceiling plus one for all 22 fields, the wrong
package type and oversized per-string text. Two sibling budgets fit at 2,048 accessibility
nodes and 8,192 glyphs. Raising either by one failed against that pool. A host demanding
2,048 glyphs plus `.chat` fit; 2,049 plus `.chat` failed before constructing `Reply`.

Temporary Debug drivers queued the six replay steps on both native builds. Drafts, focus,
row ranges and final ownership agreed, including no focus after backdrop dismissal. Summit
alone completed all three replies. North kept its draft. Two in-flight samples differed by
one eight-byte chunk with the real worker. Neither run tripped the guard. The locked screen
prevented pixel comparisons. Physical input, IME, screen readers, cancellation, GPU timing
and other native platforms remain unverified.
