# gooey-openui

A bounded, allocation-free [OpenUI Lang 1.0](https://github.com/thesysdev/openui) client
for Gooey. It parses a model's streamed reply into a program, evaluates it, and renders
the result as native Gooey UI. One application budget fixes capacities at comptime.
Nothing allocates after initialization.

Run `zig build run-openui-demo` on macOS to stream a recorded reply and try the buttons.
The app supplies the network client and owns any history. `Reply` uses the same catalog
for evaluation and rendering: Stack, Card, Text, Tag, Metric and Button.

## Stream a reply

Import `gooey-openui` from the same dependency as `gooey`. Remove the `openui` field from
your core limits and replace `openui.Reply(limits.openui.?)` with one budget. If you already
customize the core profile, pass it in place of `.standard` as
[Fieldnotes](../src/examples/chat.zig) does for its draft size.

```zig
const openui = @import("gooey-openui");
const Budget = openui.Budget(.standard, .chat);
const Reply = Budget.Reply;
```

Pass `.limits = Budget.limits` to `gooey.App`. Use `Budget.openui` for fixture bounds.
Store a `reply: Reply = undefined` in app state and call `state.reply.init_in_place()`
in `on_init`. Keep its address stable. For each chunk, call `try state.reply.feed(chunk)`.
Call `state.reply.finish()` once at stream end. Request a frame after either operation.

```zig
const stats = state.reply.render(cx, .{
    .on_button = cx.on(State.press, .{ .arg = @as(u32, 0) }),
});
```

Pass `.{}` without a handler for read-only UI. In `State.press`, call
`const outcome = self.reply.press(ordinal);`. State changes show on the next frame without
reparsing. Process `outcome.external()` in order before the next update. The app decides
which actions to allow. Read arguments with `arg_text` or `write_arg_json`; use a fixed
writer and discard partial JSON on error. Call `reset()` before feeding the next reply.

## Budget the surrounding UI too

`.chat` accepts 64 KiB of source. A frame visits at most 2,048 components and emits at most
1,024 elements and 6,144 text bytes, including repeated references and accessibility labels.
The budget charges 1,032 elements and accessibility nodes (including eight surrounding
boxes), 56 levels, 512 keys, hit records and handlers, and 6,144 text bytes and glyphs. Core counts
text-field handlers. The walk stack lives in the reply, not on the call stack.

Charge every reply that can render in the same frame. Counts add and sibling depth takes
the maximum. Two full `.chat` replies need 12,288 glyphs and 2,064 accessibility nodes,
more than `.standard` provides. For two smaller panels, replace the single budget above:

```zig
const gooey = @import("gooey");
const openui = @import("gooey-openui");
const host = gooey.ResourceLimits.standard.with_demand(.{ .glyphs = 2048 });
const panel = blk: {
    var limits = openui.Limits.chat;
    limits.render.element_count_frame_max = 512;
    limits.render.text_bytes_frame_max = 3072;
    limits.render.text_bytes_max = 2048;
    break :blk limits;
};
const Left = openui.Budget(host, panel);
const Right = openui.Budget(Left.limits, panel);
```

Pass `.limits = Right.limits` to `gooey.App`. Initialize `Left.Reply` and `Right.Reply`
separately in place and render under distinct keyed parents so button ordinals stay local.
The host and both panels now declare exactly 8,192 glyphs. Raising the host to 2,049 fails
at compile time. The checks cover declared work only. They neither scan state nor grow pools.
Mutually exclusive views can share one frame allowance, but each retained reply still needs
its own storage. See
[Size and replay the frame](../docs/migration.md#size-the-busiest-frame-and-replay-it).

`feed` rejects a whole chunk with `error.TextTooLarge` if it won't fit. `status()` reports
build errors, evaluation stops (`limit`), and local failures (`degraded`). Check `stats.bound`
for the first render limit hit and `stats.truncated` for the number of skips or cuts.

## Language coverage

The fixture runner checks 53 programs, including four streams. It checks evaluated trees
and initial state, not interaction scripts. Edit patches and validation rules are outside
this client. The `openui_stream` VOPR workload exercises clicks, resets and streaming.
