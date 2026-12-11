# gooey-openui

A bounded, allocation-free [OpenUI Lang 1.0](https://github.com/thesysdev/openui) client
for Gooey. It parses a model's streamed reply into a program, evaluates it, and renders
the result as native Gooey UI. Every capacity is fixed at comptime from the app's
`ResourceLimits`, and nothing allocates after initialization.

`src/examples/openui_demo.zig` shows the whole loop: stream a reply, build only completed
statements, evaluate, render, and wire Button actions to clicks.

## Resource limits

Gooey ships no Gen UI profile. Set `openui` on the `ResourceLimits` you pass to
`gooey.App`; every field must be nonzero and at most `GenUILimits.ceiling`. The values
below are a sane start for chat replies of up to 64 KiB with long prose. Copy them, then
raise or lower each one for your app:

```zig copy Copy Limits
const app_limits = blk: {
    var value = gooey.ResourceLimits.large;
    value.openui = .{
        .program = .{
            // Bytes of OpenUI in one reply.
            .source_bytes_max = 64 * 1024,
            // Lexed tokens, parsed statements, and expression nodes in one reply.
            .token_count_max = 16 * 1024,
            .statement_count_max = 1024,
            .node_count_max = 16 * 1024,
            // Child-list entries: arguments, array elements, and object pairs.
            .extra_count_max = 16 * 1024,
            // References to names not defined yet, while a reply streams.
            .unresolved_count_max = 256,
        },
        .evaluate = .{
            // Values, string bytes, and steps one evaluation may produce.
            .value_count_max = 16 * 1024,
            .string_bytes_max = 256 * 1024,
            .step_count_max = 64 * 1024,
            // Pending work and operands; bound nesting depth times fan-out.
            .work_count_max = 4096,
            .stack_count_max = 4096,
            // `$` state names, and bytes of one string a Button's `@Set` stores.
            .state_count_max = 256,
            .override_text_bytes_max = 1024,
            // Elements one `@Sort` sorts, and `@Each` loops open at once.
            .sort_count_max = 1024,
            .loop_depth_max = 16,
        },
        .render = .{
            // Nesting depth of generated boxes; the app keeps 8 more around them.
            .box_depth_max = 48,
            // Components drawn per frame, and the walk that draws them.
            .visit_count_max = 2048,
            .stack_count_max = 2048,
            .push_count_max = 16 * 1024,
            // Bytes of one rendered string, such as a paragraph of prose.
            .text_bytes_max = 16 * 1024,
        },
        // Latest replies kept in memory (see "Recent replies").
        .transcript = .{ .recent_count_max = 16 },
    };
    break :blk value;
};
```

These values reserve about 2.9 MiB at initialization: 0.8 MiB for a program, 1.1 MiB for
an evaluator, and 1.0 MiB for 16 recent replies of 64 KiB. Long prose also needs Gooey's
own text budget raised; the demo raises `build.text_bytes_frame_max` and `text` to their
ceilings.

The relationships between fields are checked at comptime when you instantiate a stage,
for example that `node_count_max >= token_count_max`, and `ResourceLimits.check` makes
sure `render.box_depth_max + 8` fits your `build.box_depth_max`.

### Ceilings

`GenUILimits.ceiling` is the most the framework allows. Three ceilings come from real
constraints. `render.box_depth_max` stops at core's box depth ceiling less the app's 8
boxes. `render.stack_count_max` stops at 2,048, because the render walk's stack lives on
the native stack and must fit WASM's 1 MiB stack. `program.node_count_max` stays under
2^31, because the diagnostics walk packs a flag into each node index.

Every other ceiling is generous, such as 16 MiB of source and 64 MiB of strings. It is
there only to catch a misconfigured budget; below it, you choose what to pay for.

## Recent replies

`transcript.Transcript(limits)` keeps the latest `recent_count_max` replies as text in a
fixed FIFO. Gooey does not save replies anywhere. When a reply's stream ends, `seal` it,
save it however your app does, then `release` it; only released slots are reused, oldest
first, so no reply is dropped before you are done with it. When every slot is still held,
`begin` returns `error.TranscriptBusy`. An app that saves nothing releases right after
`seal`, which makes the transcript a ring of the latest replies.
