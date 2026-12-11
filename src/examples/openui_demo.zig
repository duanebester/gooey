//! Replays a recorded OpenUI Lang response as if a model were streaming it, and renders
//! each partial program as native Gooey UI. The revealed length is a pure function of
//! time since the replay started, so every frame parses a prefix of the same response.
const std = @import("std");
const gooey = @import("gooey");
const openui = @import("gooey-openui");

const ui = gooey.ui;
const Cx = gooey.Cx;

const assert = std.debug.assert;

/// Every openui capacity comes from the app's budget, the one passed to `gooey.App`.
const app_limits = gooey.ResourceLimits.genui;
const genui_limits = app_limits.openui.?;
const Program = openui.program.Program(genui_limits.program);
const Evaluator = openui.evaluate.Evaluator(genui_limits.evaluate, Program);
const Transcript = openui.transcript.Transcript(genui_limits);
const Files = openui.transcript_file.Files(genui_limits, openui.transcript_file.OsDisk);
/// The conversation file, relative to the working directory; one file per conversation.
const transcript_path = "openui-demo.genui";
const evaluate_options: openui.evaluate.Options = .{
    .specs = openui.render.specs,
    .functions = &.{},
    .actions = &.{},
};
const render_limits = genui_limits.render;

const response =
    \\Here is the dashboard you asked for:
    \\```openui
    \\$team = "Payments"
    \\root = Stack([header, summary, kpis, details, analysis, actions])
    \\header = Text("Support tickets: " + $team, "heading")
    \\summary = Text(
    \\  "Ticket volume rose this week after Tuesday's checkout release. Most " +
    \\  "new reports come from Safari users who see a blank payment form after " +
    \\  "entering a card, and refund requests climbed as customers retried and " +
    \\  "were charged twice. The team has a fix in review; until it ships, " +
    \\  "agents should point affected customers to the mobile app, which uses a " +
    \\  "different payment flow."
    \\)
    \\counts = [42, 17, 8]
    \\kpis = Stack([open, closed, waiting, total], "row")
    \\open = Metric("Open", counts[0])
    \\closed = Metric("Closed today", counts[1])
    \\waiting = Metric("Waiting on customer", counts[2])
    \\total = Metric("Total", @Sum(counts))
    \\details = Card("Needs attention", [queue, note])
    \\queue = Stack(@Each(tickets, "t", Stack([Tag(t.tag, t.color), Text(t.title)], "row")))
    \\tickets = [
    \\  {tag: "Late", color: "red", title: "Checkout fails on Safari"},
    \\  {tag: "VIP", color: "green", title: "Refund request from Acme"},
    \\  {tag: "Late", color: "red", title: "Duplicate charge after retry"}
    \\]
    \\note = Text(@Count(counts) + " queues, " + (counts[0] > 40 ? "over" : "under") + " target")
    \\analysis = Card("What changed", [cause, impact, next])
    \\cause = Text(
    \\  "Root cause: the new payment form loads its card fields in an iframe " +
    \\  "that Safari blocks when third-party cookies are disabled. The form " +
    \\  "renders, but the submit handler never attaches, so a second click " +
    \\  "sends a duplicate charge request."
    \\)
    \\impact = Text(
    \\  "Impact: " + counts[0] + " open tickets, about " +
    \\  @Round(counts[0] / @Sum(counts) * 100) + "% of this week's volume. " +
    \\  "Waiting-on-customer " +
    \\  "tickets are low because most reporters reply within the hour."
    \\)
    \\next = Text(
    \\  "Next steps: ship the iframe fallback behind a flag, issue refunds for " +
    \\  "duplicate charges automatically, and send a short status note to Acme " +
    \\  "and the other enterprise accounts that escalated."
    \\)
    \\actions = Stack([assign, Button("Reset", undo, "secondary")], "row")
    \\assign = Button("Assign to me", Action([@Set($team, "Mine")]))
    \\undo = Action([@Reset($team)])
    \\```
;

/// Bytes revealed per second: roughly a fast model's output rate.
const bytes_per_second: u64 = 600;
const frame_ms: u32 = 16;
const name_bytes_max: u32 = 32;
const button_count_max: u32 = 16;

comptime {
    assert(response.len <= genui_limits.program.source_bytes_max);
}

pub const State = struct {
    program: Program = undefined,
    evaluator: Evaluator = undefined,
    /// The prefix the program and `result` were built from; null forces a rebuild.
    built_length: ?u32 = null,
    result: openui.evaluate.Result = undefined,
    start_ns: ?u64 = null,
    /// The ordinal of the last pressed button, in tree order.
    pressed: ?u32 = null,

    /// Finished replies, kept as text and appended to `transcript_path` on Save.
    transcript: Transcript = undefined,
    files: Files.Shared = undefined,
    /// The slot this replay's reply was sealed into; null until the stream ends.
    sealed: ?u32 = null,
    write: ?struct { slot: openui.transcript.Write, input: Files.Write.Input } = null,
    saved_count: u32 = 0,
    save_failed_count: u32 = 0,
    file_ready: bool = false,

    /// Each rendered button's action, by ordinal, from the latest frame.
    button_actions: [button_count_max]openui.evaluate.Value = undefined,

    /// Runs the button's action. The store still holds the frame's values: it is rebuilt
    /// only below, by forcing the next frame to rebuild and apply the new state.
    pub fn press(self: *State, ordinal: u32) void {
        assert(ordinal < render_limits.visit_count_max);
        self.pressed = ordinal;
        if (ordinal >= button_count_max) return;
        const outcome = self.evaluator.runAction(self.button_actions[ordinal]);
        if (outcome.applied > 0) self.built_length = null;
    }

    pub fn replay(self: *State) void {
        self.start_ns = null;
        self.sealed = null;
        self.built_length = null;
        self.evaluator.clearOverrides();
        self.pressed = null;
    }

    /// Starts the oldest due write; its `on_done` starts the next, so writes go one at a time.
    pub fn save(self: *State, effects: *gooey.Effects) void {
        if (!self.file_ready) return;
        if (self.write != null) return;
        const slot = self.transcript.nextWrite() orelse return;
        const text = self.transcript.text(slot.slot);
        // Proof for the `catch unreachable`: the reply fits the program's source limit,
        // which sizes the record, and no write is pending, so the input is never null.
        const prepared = Files.prepareWrite(&self.files, slot.reply_id, text, &.{});
        const input = (prepared catch unreachable).?;
        self.write = .{ .slot = slot, .input = input };
        _ = effects.spawn(Files.Write, &input, .{
            .on_done = effects.handler(State.onSaved),
            .context = &self.files,
        }) catch |err| switch (err) {
            // Only this demo spawns, one write at a time, in a pool of 16.
            error.JobBusy => unreachable,
        };
    }

    pub fn onSaved(self: *State, effects: *gooey.Effects) void {
        const done = effects.jobDone().?;
        const write = self.write.?;
        const ok = done.outcome == .finished;
        self.write = null;
        Files.finishWrite(&self.files, write.input, ok) catch {
            // A full index stops saving; the replies stay in memory.
            self.file_ready = false;
        };
        self.transcript.finishWrite(write.slot, ok);
        if (ok) self.saved_count += 1 else self.save_failed_count += 1;
        self.save(effects);
    }
};

fn onInit(state: *State, init: gooey.Init, _: *gooey.Effects) void {
    state.program.initInPlace();
    state.evaluator.initInPlace();
    state.transcript.initInPlace(.file);
    state.files.disk = .{};
    // A missing or unwritable file leaves the demo memory-only; it still renders.
    if (Files.open(init.io, &state.files, transcript_path)) |_| {
        state.file_ready = true;
    } else |err| {
        std.log.warn("openui demo: transcript file unavailable: {t}", .{err});
    }
    assert(state.program.statement_count == 0);
}

pub const App = gooey.App(State, render, .{
    .title = "OpenUI stream",
    .width = 760,
    .height = 940,
    .limits = app_limits,
    .on_init = onInit,
    .jobs = &.{Files.Write},
});

pub const main = App.main;

fn revealed(state: *State, now_ns: u64) u32 {
    const start = state.start_ns orelse blk: {
        state.start_ns = now_ns;
        break :blk now_ns;
    };
    assert(now_ns >= start);
    const bytes = (now_ns - start) * bytes_per_second / std.time.ns_per_s;
    return @intCast(@min(bytes, response.len));
}

pub fn render(cx: *Cx) void {
    const state = cx.state(State);
    const length = revealed(state, cx.now());
    if (length < response.len) cx.requestRenderAfter(frame_ms);
    // Parse and evaluate once per new chunk; frames in between only lay out the tree.
    if (state.built_length != length) {
        // Every limit is sized for `response`, so a build failure is a programmer error.
        // While text arrives, show only complete statements, so each component appears
        // once and whole; the stream's end builds everything, including the last one.
        const source = response[0..length];
        const root = openui.render.root_component;
        const built = if (length < response.len)
            state.program.buildCompleted(source, root)
        else
            state.program.build(source, root);
        built catch |err| {
            std.debug.panic("openui demo: build failed at {d} bytes: {t}", .{ length, err });
        };
        state.result = state.evaluator.run(&state.program, evaluate_options);
        state.built_length = length;
        if (length == response.len) sealReply(state);
    }
    const result = state.result;
    cx.beginBox(&.{ .style = .{
        .width = .{ .grow = 1 },
        .height = .{ .grow = 1 },
        .padding = .all(24),
        .gap = 16,
        .background = .{ .rgba = .rgb(0.96, 0.96, 0.97) },
    } });
    const store = &state.evaluator.store;
    const stats = openui.render.render(cx, render_limits, store, result.root, .{
        .on_button = cx.on(State.press, .{ .arg = @as(u32, 0) }),
        .button_actions = &state.button_actions,
    });
    footer(cx, state, length, stats, result.limit);
    cx.endBox();
}

/// Keeps the finished reply in the transcript, once per replay. A full transcript (every
/// slot waiting on a write) skips it; Save frees slots.
fn sealReply(state: *State) void {
    if (state.sealed != null) return;
    const slot = state.transcript.begin() catch return;
    // Proof: `response` fits the source limit at comptime.
    state.transcript.append(slot, response) catch unreachable;
    state.transcript.seal(slot);
    state.sealed = slot;
}

fn footer(
    cx: *Cx,
    state: *const State,
    length: u32,
    stats: openui.render.Stats,
    evaluate_limit: ?openui.evaluate.Limit,
) void {
    assert(length <= response.len);
    assert(stats.visits <= render_limits.visit_count_max);
    var buffer: [160]u8 = undefined;
    var pressed_text: [16]u8 = undefined;
    // Proof for the `catch unreachable`: "button " and a `u32` fit 16 bytes.
    const pressed = if (state.pressed) |ordinal|
        std.fmt.bufPrint(&pressed_text, "button {d}", .{ordinal}) catch unreachable
    else
        "none";
    const bound = if (stats.bound) |reached|
        @tagName(reached)
    else if (evaluate_limit) |reached|
        @tagName(reached)
    else
        "none";
    const format = "{d}/{d} bytes, {d} components, limit hit: {s}, pressed: {s}, " ++
        "saved: {d}";
    // Five-digit counts, the longest limit name, and a button ordinal always fit.
    const status = std.fmt.bufPrint(&buffer, format, .{
        length, response.len, stats.visits, bound, pressed, state.saved_count,
    }) catch unreachable;
    cx.render(ui.box(.{ .style = .{ .direction = .row, .gap = 12 } }, .{
        ui.text(status, .{ .size = 12, .color = .{ .rgba = .rgb(0.45, 0.45, 0.5) } }),
        ui.box(.{
            .key = .{ .name = "replay" },
            .style = .{ .padding = .symmetric(10, 4), .corner_radius = .all(6) },
            .on_click = cx.on(State.replay, .{}),
            .focusable = true,
            .a11y = .{ .role = .button, .label = "Replay" },
        }, .{ui.text("Replay", .{ .size = 12, .color = .{ .rgba = .rgb(0.2, 0.4, 0.9) } })}),
        ui.box(.{
            .key = .{ .name = "save" },
            .style = .{ .padding = .symmetric(10, 4), .corner_radius = .all(6) },
            .on_click = cx.on(State.save, .{}),
            .focusable = true,
            .a11y = .{ .role = .button, .label = "Save" },
        }, .{ui.text("Save", .{ .size = 12, .color = .{ .rgba = .rgb(0.2, 0.4, 0.9) } })}),
    }));
}
