# gooey-openui

A bounded, allocation-free [OpenUI Lang 1.0](https://github.com/thesysdev/openui) client
for Gooey. It parses a model's streamed reply into a program, evaluates it, and renders
the result as native Gooey UI. Every capacity is fixed at comptime from the app's
`ResourceLimits`, and nothing allocates after initialization.

Run `zig build run-openui-demo` on macOS to stream a recorded reply and try the buttons.
The app supplies the network client and owns any history. `Reply` uses the same catalog
for evaluation and rendering: Stack, Card, Text, Tag, Metric and Button.

## Stream a reply

Pass the same budget to `gooey.App` and `Reply`. The chat profile is opt-in.

```zig
const openui = @import("gooey-openui");
const app_limits = blk: {
    var limits = gooey.ResourceLimits.standard;
    limits.openui = .chat;
    break :blk limits;
};
const Reply = openui.Reply(app_limits.openui.?);
```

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
Leave room for the rest of your app, including any additional replies. The host reserves
at least eight levels for boxes around the tree. Customize `openui.Limits.chat` at comptime
if the defaults don't fit. The walk stack lives in the reply, not on the call stack.

`feed` rejects a whole chunk with `error.TextTooLarge` if it won't fit. `status()` reports
build errors, evaluation stops (`limit`), and local failures (`degraded`). Check `stats.bound`
for the first render limit hit and `stats.truncated` for the number of skips or cuts.

## Language coverage

The fixture runner checks 53 programs, including four streams. It checks evaluated trees
and initial state, not interaction scripts. Edit patches and validation rules are outside
this client. The `openui_stream` VOPR workload exercises clicks, resets and streaming.
