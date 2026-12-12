//! A VOPR workload for streamed OpenUI: the app reveals a recorded response as simulated
//! time passes, rebuilds and evaluates the prefix every frame, and renders it with
//! `gooey-openui`. Each frame carries the prefix length it was built from in a11y. After
//! every published frame the model rebuilds that same prefix itself, counts the
//! components and buttons the evaluated tree holds, and checks the frame's clickable
//! records and reported visit count against them.
//!
//! A click on a generated button runs as the chat flow does: the app passes the button's
//! ordinal to `Reply.press`, and when the outcome has steps it `reset`s and streams the
//! reply again, as the next reply would. The model predicts each press on its own, by
//! routing the input against the displayed frame: a press is live when it activates a
//! button of the reply the app is streaming, and must send the plan for its label.
//! A press after a live one in the same event batch still
//! lands on the old buttons, which the reset removed, and must report nothing. Each frame
//! also carries its reply generation, so the model knows the component count restarts at
//! a reset and must never drop within one reply.
//!
//! The model also streams into a smaller reply in 47-byte chunks. At most one extra
//! prefix build per frame, plus a final tail build, and two 4 KiB JSON buffers at finish.
//! VOPR reserves both evaluators and the replay reply in place before the simulation.
const std = @import("std");
const gooey = @import("gooey");
const openui = @import("gooey-openui");
const reference = openui.internals;
const vopr = @import("vopr.zig");
const vopr_events = @import("vopr_events.zig");
const vopr_frame = @import("vopr_frame.zig");

const assert = std.debug.assert;

const internals = gooey.internals;
const records = internals.records;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Window = internals.window.Window;
const ElementId = records.ElementId;
const Action = vopr.Action;

/// `small` with a small generated-UI budget; every openui capacity comes from it.
const app_limits = blk: {
    var value = gooey.ResourceLimits.small;
    value.openui = .{
        .program = .{
            .source_bytes_max = 16 * 1024,
            .token_count_max = 4096,
            .statement_count_max = 256,
            .node_count_max = 4096,
            .extra_count_max = 4096,
            .unresolved_count_max = 64,
        },
        .evaluate = .{
            .value_count_max = 4096,
            .string_bytes_max = 16 * 1024,
            .work_count_max = 1024,
            .stack_count_max = 1024,
            .step_count_max = 16 * 1024,
            .state_count_max = 64,
            .sort_count_max = 256,
            .override_text_bytes_max = 256,
            .loop_depth_max = 8,
        },
        .render = .{
            .box_depth_max = 32,
            .visit_count_max = 512,
            .stack_count_max = 1024,
            .push_count_max = 4096,
            .text_bytes_max = 256,
            .text_bytes_frame_max = 3072,
            .element_count_frame_max = 384,
        },
    };
    break :blk value;
};
const genui_limits = app_limits.openui.?;
const Program = reference.program.Program(genui_limits.program);
const Reply = openui.Reply(genui_limits);
const Evaluator = reference.evaluate.Evaluator(genui_limits.evaluate, Program);
const evaluate_options: reference.evaluate.Options = .{
    .specs = reference.render.specs,
    .functions = &.{},
    .actions = &.{},
};
const render_limits = genui_limits.render;
const pending_count_max: u32 = App.limits.events.queue_count_max;

const response =
    \\Here you go:
    \\```openui
    \\$team = "Payments"
    \\root = Stack([header, kpis, card, actions, banner])
    \\banner = note.length < 30 ? Card("Short note", [Text("a"), Text("b")]) : null
    \\note = "Two queues breached their response target"
    \\header = Text("Tickets: " + $team, "heading")
    \\counts = [42, 17, 8]
    \\kpis = Stack([Metric("Open", counts[0]), Metric("Total", @Sum(counts))], "row")
    \\card = Card("Needs attention", [queue, Text(@Count(counts) + " queues")])
    \\queue = Stack(@Each(queues, "q", Tag(q, "red")))
    \\queues = ["Late", "VIP"]
    \\plan = Action([@Set($team, "Later"), @ToAssistant("Snooze"), @OpenUrl("/later")])
    \\cyc = Card("Loop", [cyc])
    \\actions = Stack([Button("Assign"), Button("Snooze", plan, "secondary"), cyc], "row")
    \\```
;

const replay_chunk_bytes = 47;
const Replay = openui.Reply(blk: {
    var limits = genui_limits;
    limits.program.source_bytes_max = response.len;
    limits.program.token_count_max = 1024;
    limits.program.node_count_max = 1024;
    limits.program.extra_count_max = 1024;
    limits.evaluate.value_count_max = 1024;
    limits.evaluate.string_bytes_max = 4096;
    limits.evaluate.state_count_max = 1;
    assert(limits.check() == null);
    break :blk limits;
});

/// Bytes revealed per rendered frame. Revealing by frame, not by time, keeps the stream
/// partial for dozens of frames however far the simulation's waits jump the clock.
const bytes_per_frame: u32 = 32;
const frame_ms: u32 = 16;
const status_text_len: u32 = 24;
/// Components or buttons one frame of `response` can hold; the walk asserts against it.
const value_walk_max: u32 = 256;
/// The complete response, counted by hand rather than by the parser the model shares with
/// the app: Stack root, header Text, kpis Stack, two Metrics, the Card with its `@Each`
/// Stack of two Tags (one per queue) and its Text, the actions Stack, two Buttons, and
/// `cyc`'s Card, whose self-reference is a cycle and renders nothing. `banner` is null:
/// `note` is 41 bytes, not under 30. `queues` arrives after `queue`, so while streaming
/// `queue` waits for it instead of showing an empty loop, and appears whole.
///
/// `banner` is why the tree grows only: it is complete before `note` arrives, and an
/// unresolved `note` would read as null, so `null < 30` would show the banner's three
/// components until `note` arrives and hides them (sections 2.3 and 3.1). Streaming
/// builds hold `banner` back until `note` resolves, and `observe` checks that the
/// component count never drops from one frame to the next.
const complete_component_count: u32 = 14;
const complete_button_count: u32 = 2;

comptime {
    assert(response.len <= genui_limits.program.source_bytes_max);
    // The final chunk must complete the actions line. Until then the streams can show
    // different trees, but neither offers a button that the other cannot replay.
    const last_chunk_start = @divFloor(response.len - 1, bytes_per_frame) * bytes_per_frame;
    assert(last_chunk_start <= response.len - "\n```".len);
    assert(replay_chunk_bytes > bytes_per_frame);
    assert(status_text_len <= App.limits.a11y.value_bytes_max);
}

pub const State = struct {
    /// The app side drives the public routing API; the model rebuilds independently.
    reply: Reply = undefined,
    /// Presses whose outcome carried steps, each of which reset the reply.
    presses: u32 = 0,
    /// Presses whose outcome carried no steps.
    presses_stale: u32 = 0,
    /// A stale ordinal must not even attempt a state change.
    stale_effects: u32 = 0,
    /// Replies started: one per reset, so frames of different replies are told apart.
    generation: u32 = 0,
    /// Bytes of `response` fed so far; null before the first frame.
    fed_length: ?u32 = null,
    last: Plan = .invalid,

    /// Runs the chat flow without judging it: a press whose outcome has steps sends a
    /// message, so the app resets and streams the next reply. The model decides from the
    /// displayed frame which presses should have had steps.
    pub fn press(self: *State, ordinal: u32) void {
        assert(ordinal < render_limits.visit_count_max);
        const outcome = self.reply.press(ordinal);
        const steps = outcome.external();
        if (steps.len == 0) {
            self.presses_stale += 1;
            self.stale_effects += outcome.applied + outcome.rejected;
            return;
        }
        self.last = classify(&self.reply, &outcome);
        self.presses += 1;
        // The press sends a message; the assistant's next reply replaces this one.
        self.reply.reset();
        self.fed_length = 0;
        self.generation += 1;
        assert(self.reply.status().text_bytes == 0);
    }
};

const Plan = enum { invalid, assign, snooze };

/// Recognize only the two exact transcripts before reset invalidates their arguments.
/// The hand-written contract also catches a duplicate or reorder shared by both budgets.
fn classify(reply: anytype, outcome: *const reference.evaluate.ActionOutcome) Plan {
    const steps = outcome.external();
    if (outcome.rejected != 0) return .invalid;
    if (steps.len == 1) {
        if (outcome.applied != 0) return .invalid;
        if (reply.evaluator.override_count != 0) return .invalid;
        if (matches(reply, &steps[0], "ToAssistant", "Assign")) return .assign;
        return .invalid;
    }
    if (steps.len != 2) return .invalid;
    if (!matches(reply, &steps[0], "ToAssistant", "Snooze")) return .invalid;
    if (!matches(reply, &steps[1], "OpenUrl", "/later")) return .invalid;
    if (outcome.applied != 1) return .invalid;
    if (reply.evaluator.override_count != 1) return .invalid;
    const change = &reply.evaluator.overrides[0];
    if (!std.mem.eql(u8, change.name[0..change.name_len], "$team")) return .invalid;
    if (change.value.tag != .string) return .invalid;
    if (!std.mem.eql(u8, change.text[0..change.value.b], "Later")) return .invalid;
    return .snooze;
}

fn matches(reply: anytype, action: *const openui.Action, name: []const u8, arg: []const u8) bool {
    assert(name.len > 0);
    assert(arg.len > 0);
    if (!std.mem.eql(u8, action.name, name)) return false;
    if (action.args.len != 1) return false;
    return std.mem.eql(u8, reply.arg_text(action.args[0]) orelse return false, arg);
}

fn onInit(state: *State, _: gooey.Init, _: *gooey.Effects) void {
    state.reply.init_in_place();
    assert(state.presses == 0);
}

pub const App = gooey.App(State, render, .{
    .title = "OpenUI stream",
    .width = 800,
    .height = 600,
    .limits = app_limits,
    .on_init = onInit,
});

fn revealed(fed_length: ?u32) u32 {
    const previous = fed_length orelse 0;
    assert(previous <= response.len);
    return @min(previous + bytes_per_frame, @as(u32, response.len));
}

pub fn render(cx: *Cx) void {
    const state = cx.state(State);
    const length = revealed(state.fed_length);
    if (length < response.len) cx.requestRenderAfter(frame_ms);
    const previous = state.fed_length orelse 0;
    if (state.fed_length != length) {
        // Proof for the `catch unreachable`: `response` fits the source limit at comptime.
        state.reply.feed(response[previous..length]) catch unreachable;
        if (length == response.len) state.reply.finish();
        state.fed_length = length;
    }
    const stats = state.reply.render(cx, .{
        .on_button = cx.on(State.press, .{ .arg = @as(u32, 0) }),
    });
    const reply_status = state.reply.status();
    assert(reply_status.build_error == null);
    assert(reply_status.limit == null);
    assert(stats.bound == null);
    // The frame carries its reply generation, prefix length, and visit count for the model.
    var status: [status_text_len]u8 = undefined;
    // Proof for the `catch unreachable`: three `u32` values fit 24 hex digits.
    _ = std.fmt.bufPrint(&status, "{x:0>8}{x:0>8}{x:0>8}", .{
        state.generation,
        length,
        stats.visits,
    }) catch unreachable;
    cx.render(ui.box(.{
        .key = .{ .name = "openui-status" },
        .a11y = .{ .role = .group, .label = "Stream status", .value = &status },
    }, .{}));
}

pub const OpenUIStreamModel = struct {
    frame_number_seen: u64,
    clicks: vopr_events.Clicks,
    pending: [pending_count_max]Action,
    pending_count: u32,
    /// Presses the model expects to have carried steps, and those it expects to have
    /// found their button gone. Each live press starts the next reply.
    presses: u32,
    presses_stale: u32,
    /// The reply the app should be streaming: one more than the live presses before it.
    generation: u32,
    replay: Replay,
    expected: Plan,
    /// The reply generation of the latest checked frame; a reset raises it.
    generation_seen: u32,
    /// Components in the latest checked frame of this generation; frames of one reply
    /// arrive in stream order.
    components_seen: u32,
    counts: Stats,
    program: Program,
    evaluator: Evaluator,

    pub const action_kinds: []const vopr.ActionKind = &.{
        .pointer, .key, .scroll, .wait_ns, .tick_main, .present,
    };

    pub const Stats = struct {
        frames: u32,
        presses: u32,
        presses_stale: u32,
        resets: u32,
        documents: u32,
        ordered_plans: u32,
        complete_frames: u32,
        partial_frames: u32,
        visits_frame_max: u32,

        const zero: Stats = .{
            .frames = 0,
            .presses = 0,
            .presses_stale = 0,
            .resets = 0,
            .documents = 0,
            .ordered_plans = 0,
            .complete_frames = 0,
            .partial_frames = 0,
            .visits_frame_max = 0,
        };

        pub fn format(self: Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("{d} frames checked, {d} complete, {d} partial; " ++
                "up to {d} components; {d} button presses, {d} after a reset; " ++
                "{d} replies reset, {d} documents compared, {d} ordered plans", .{
                self.frames,
                self.complete_frames,
                self.partial_frames,
                self.visits_frame_max,
                self.presses,
                self.presses_stale,
                self.resets,
                self.documents,
                self.ordered_plans,
            });
        }
    };

    pub fn init(self: *OpenUIStreamModel) void {
        self.frame_number_seen = 0;
        self.clicks = .idle;
        self.pending_count = 0;
        self.presses = 0;
        self.presses_stale = 0;
        self.generation = 0;
        self.replay.init_in_place();
        self.expected = .invalid;
        self.generation_seen = 0;
        self.components_seen = 0;
        self.counts = .zero;
        self.program.initInPlace();
        self.evaluator.initInPlace();
        assert(self.counts.frames == 0);
    }

    pub fn stats(self: *const OpenUIStreamModel) Stats {
        assert(self.counts.complete_frames <= self.counts.frames);
        assert(self.counts.visits_frame_max <= value_walk_max);
        return self.counts;
    }

    pub fn pendingRoom(self: *const OpenUIStreamModel) u32 {
        assert(self.pending_count <= pending_count_max);
        return pending_count_max - self.pending_count;
    }

    pub fn queue(self: *OpenUIStreamModel, action: Action) void {
        assert(action != .tick_main);
        assert(action != .present);
        assert(self.pending_count < pending_count_max);
        self.pending[self.pending_count] = action;
        self.pending_count += 1;
    }

    pub fn beginDrain(self: *OpenUIStreamModel, window: *Window) void {
        assert(window.phase == .idle);
        self.clicks.begin(window.focus);
    }

    /// Routes the drain's input against the frame it hit tests, the one on screen, then
    /// checks that frame. A press is live only on a button of the reply the app is
    /// streaming, and only until a live press in the same batch starts the next reply:
    /// every later press in the batch still lands on the old buttons, which are gone.
    pub fn endDrain(self: *OpenUIStreamModel, window: *Window, published: bool) void {
        _ = published;
        const frame = window.rendered();
        const displayed = frameStatus(frame);
        for (self.pending[0..self.pending_count]) |*action| {
            const events = vopr_events.lower(action);
            for (events.slice()) |*event| {
                // The generated reply fits the window, so nothing in it scrolls.
                const index = self.clicks.route(frame, event, false) orelse continue;
                self.pressButton(frame, index, displayed);
            }
        }
        self.pending_count = 0;
        self.observe(frame);
    }

    fn pressButton(
        self: *OpenUIStreamModel,
        frame: *const records.Frame,
        index: u32,
        displayed: ?Status,
    ) void {
        assert(index < frame.hit_count);
        assert(frame.hits[index].on_click != records.index_none);
        // `checkButtons` proves every clickable record is a generated button, so a
        // displayed frame has a status and the button has an accessibility name.
        const status = displayed orelse unreachable;
        const node = vopr_frame.findA11y(frame, frame.hits[index].id) orelse unreachable;
        assert(node.role == .button);
        assert(status.generation <= self.generation);
        const label = frame.text(node.name) orelse unreachable;
        const ordinal: u32 = if (std.mem.eql(u8, label, "Assign")) 0 else 1;
        if (ordinal == 1) assert(std.mem.eql(u8, label, "Snooze"));
        const outcome = self.replay.press(ordinal);
        if (status.generation < self.generation) {
            assert(outcome.external().len == 0);
            assert(outcome.applied == 0);
            assert(outcome.rejected == 0);
            self.presses_stale += 1;
            return;
        }
        assert(status.length == response.len);
        assert(self.replay.status().finished);
        self.expected = if (ordinal == 0) .assign else .snooze;
        if (classify(&self.replay, &outcome) != self.expected) {
            std.debug.panic("vopr openui: replay diverged from {s} plan in reply {d}", .{
                label, self.generation,
            });
        }
        self.replay.reset();
        self.presses += 1;
        self.generation += 1;
    }

    pub fn check(self: *OpenUIStreamModel, state: *const State, step: u64) void {
        if (state.presses != self.presses or state.presses_stale != self.presses_stale) {
            std.debug.panic("vopr openui: after step {d} the app counted {d} presses with " ++
                "steps and {d} without; the displayed buttons predict {d} live and {d} " ++
                "stale", .{
                step, state.presses, state.presses_stale, self.presses, self.presses_stale,
            });
        }
        // Every live press resets exactly once, and nothing else resets.
        if (state.generation != self.generation) {
            std.debug.panic("vopr openui: after step {d} the app streams reply {d}; {d} " ++
                "live presses predict reply {d}", .{
                step, state.generation, self.presses, self.generation,
            });
        }
        if (state.stale_effects != 0) {
            std.debug.panic("vopr openui: after step {d} presses without steps applied or " ++
                "rejected {d} state changes; these buttons have none", .{
                step, state.stale_effects,
            });
        }
        // The displayed generation permits at most one live press per drain. Compare it
        // before another drain can overwrite the transcript, including across resets.
        if (self.presses != self.counts.presses) {
            assert(self.presses == self.counts.presses + 1);
            if (state.last != self.expected) {
                std.debug.panic("vopr openui: step {d} press {d} expected {t}, got {t}", .{
                    step, self.presses, self.expected, state.last,
                });
            }
            if (self.expected == .snooze) self.counts.ordered_plans += 1;
        }
        assert(state.reply.evaluator.override_count == 0);
        assert(self.replay.evaluator.override_count == 0);
        self.advance(&state.reply, state.fed_length orelse 0);
        self.counts.presses = self.presses;
        self.counts.presses_stale = self.presses_stale;
        self.counts.resets = self.generation;
    }

    /// Buffer until a whole replay chunk is available. Only finish aligns the two trees.
    fn advance(self: *OpenUIStreamModel, app: *const Reply, length: u32) void {
        const replay = &self.replay;
        assert(app.text().len == length);
        assert(app.status().finished == (length == response.len));
        var offset = replay.status().text_bytes;
        assert(offset <= length);
        while (offset < length) {
            const end = @min(response.len, offset + replay_chunk_bytes);
            if (end > length) return;
            replay.feed(response[offset..end]) catch |err|
                std.debug.panic("vopr openui: replay feed at {d}: {t}", .{ offset, err });
            offset = end;
            if (end == response.len) replay.finish();
            replay.update();
            const status = replay.status();
            assert(status.build_error == null);
            assert(status.limit == null);
            assert(status.degraded == null);
            if (end != response.len) continue;
            assert(status.finished);
            assert(app.status().degraded == null);
            var first: [4096]u8 = undefined;
            var second: [4096]u8 = undefined;
            if (!std.mem.eql(u8, tree_json(app, &first), tree_json(replay, &second))) {
                std.debug.panic("vopr openui: final trees differ in reply {d}", .{self.generation});
            }
            const counts = countTree(&replay.evaluator.store, replay.result.root, .{
                .replay = replay,
            });
            assert(counts.buttons == complete_button_count);
            assert(counts.components == complete_component_count);
            replay.button_count = counts.buttons;
            self.counts.documents += 1;
        }
    }

    fn observe(self: *OpenUIStreamModel, frame: *const records.Frame) void {
        if (frame.frame_number == self.frame_number_seen) return;
        const status = frameStatus(frame) orelse return; // Before the first build.
        self.frame_number_seen = frame.frame_number;
        if (status.generation < self.generation_seen) {
            std.debug.panic("vopr openui: frame {d} shows reply {d} after reply {d}", .{
                frame.frame_number, status.generation, self.generation_seen,
            });
        }
        // A reset starts a new reply, whose stream grows from nothing again.
        if (status.generation > self.generation_seen) self.components_seen = 0;
        self.generation_seen = status.generation;
        buildPrefix(&self.program, status.length) catch |err|
            std.debug.panic("vopr openui: model build failed: {t}", .{err});
        const result = self.evaluator.run(&self.program, &evaluate_options);
        assert(result.limit == null);
        const expected = countTree(&self.evaluator.store, result.root, .{ .replay = null });
        if (expected.components != status.visits) {
            std.debug.panic("vopr openui: frame {d} at {d} bytes rendered {d} components; " ++
                "the evaluated tree has {d}", .{
                frame.frame_number, status.length, status.visits, expected.components,
            });
        }
        checkButtons(frame, expected.buttons);
        if (expected.components < self.components_seen) {
            std.debug.panic("vopr openui: frame {d} at {d} bytes dropped from {d} to {d} " ++
                "components; a statement showed before its names resolved", .{
                frame.frame_number, status.length, self.components_seen, expected.components,
            });
        }
        self.components_seen = expected.components;
        self.counts.frames += 1;
        self.counts.visits_frame_max = @max(self.counts.visits_frame_max, status.visits);
        if (status.length == response.len) {
            checkComplete(frame, expected);
            self.counts.complete_frames += 1;
        } else {
            self.counts.partial_frames += 1;
        }
    }
};

const Status = struct { generation: u32, length: u32, visits: u32 };

fn frameStatus(frame: *const records.Frame) ?Status {
    const id = ElementId.root.child(.{ .name = "openui-status" });
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.id != id) continue;
        const text = frame.text(node.value) orelse return null;
        assert(text.len == status_text_len);
        // The app wrote every field as hex, so parsing cannot fail.
        const generation = std.fmt.parseInt(u32, text[0..8], 16) catch unreachable;
        const length = std.fmt.parseInt(u32, text[8..16], 16) catch unreachable;
        const visits = std.fmt.parseInt(u32, text[16..24], 16) catch unreachable;
        assert(length <= response.len);
        return .{ .generation = generation, .length = length, .visits = visits };
    }
    return null;
}

const Counts = struct { components: u32, buttons: u32 };

fn tree_json(reply: anytype, buffer: []u8) []const u8 {
    assert(reply.status().finished);
    var writer = std.Io.Writer.fixed(buffer);
    reply.write_arg_json(reply.result.root, &writer) catch |err|
        std.debug.panic("vopr openui: final tree JSON ({d} bytes): {t}", .{ buffer.len, err });
    assert(writer.buffered().len > 0);
    return writer.buffered();
}

/// Components reachable from the root through children lists, the ones the renderer
/// visits, counted with an explicit stack.
fn countTree(
    store: *const reference.evaluate.Store,
    root: reference.evaluate.Value,
    options: struct { replay: ?*Replay },
) Counts {
    var counts: Counts = .{ .components = 0, .buttons = 0 };
    if (root.tag != .component) return counts;
    var stack: [value_walk_max]reference.evaluate.Value = undefined;
    stack[0] = root;
    var count: u32 = 1;
    var steps: u32 = 0;
    while (count > 0) : (steps += 1) {
        assert(steps < value_walk_max * 4);
        count -= 1;
        const value = stack[count];
        if (value.tag != .component) continue;
        counts.components += 1;
        const props = store.span(value);
        if (std.mem.eql(u8, reference.render.specs[value.component].name, "Button")) {
            // The headless replay has no renderer. Bind the evaluated buttons in tree
            // order so Reply.press sees the same ordinals without copying app handlers.
            if (options.replay) |reply| {
                assert(counts.buttons < reply.button_actions.len);
                reply.button_labels[counts.buttons] = props[0];
                reply.button_actions[counts.buttons] = props[1];
            }
            counts.buttons += 1;
        }
        for (reference.render.specs[value.component].props, props) |prop, child| {
            if (prop.type != .children) continue;
            if (child.tag != .array) continue;
            const children = store.span(child);
            for (0..children.len) |index| {
                assert(count < value_walk_max);
                stack[count] = children[children.len - 1 - index];
                count += 1;
            }
        }
    }
    assert(counts.buttons <= counts.components);
    return counts;
}

/// Exactly one clickable record per rendered button.
fn checkButtons(frame: *const records.Frame, buttons: u32) void {
    assert(frame.hit_count <= frame.hits.len);
    var clickable: u32 = 0;
    for (frame.hits[0..frame.hit_count]) |*record| {
        if (record.on_click != records.index_none) clickable += 1;
    }
    if (clickable == buttons) return;
    std.debug.panic("vopr openui: frame {d} has {d} clickable records; the tree has {d} " ++
        "buttons", .{ frame.frame_number, clickable, buttons });
}

/// The complete response against the hand count, so a bug shared by the app and the model
/// (both run the same parser and evaluator) still shows up.
fn checkComplete(frame: *const records.Frame, expected: Counts) void {
    assert(frame.frame_number > 0);
    if (expected.components == complete_component_count) {
        if (expected.buttons == complete_button_count) return;
    }
    std.debug.panic("vopr openui: frame {d} evaluates the full response to {d} components " ++
        "and {d} buttons; the hand count is {d} and {d}", .{
        frame.frame_number,       expected.components,   expected.buttons,
        complete_component_count, complete_button_count,
    });
}

/// Builds `response[0..length]` as the app shows it: only completed statements while text
/// arrives, and everything once the stream ends. The app and the model share it, so both
/// see the same program for a prefix.
fn buildPrefix(program: *Program, length: u32) reference.program.Error!void {
    assert(length <= response.len);
    assert(program.pool.nodes.len > 0);
    const root = reference.render.root_component;
    if (length < response.len) return program.buildCompleted(response[0..length], root);
    return program.build(response[0..length], root);
}

// Seed 2 reaches both plans, stale input and a fresh document after a stateful reset.
// Require the transitions rather than a particular number of intermediate frames.
test "openui replay compares completed documents and ordered actions across resets" {
    const testing = std.testing;
    const result = try vopr.runSeed(.openui_stream, testing.allocator, testing.io, 2, false);
    const stats = result.stats;
    try testing.expect(stats.documents > stats.resets);
    try testing.expect(stats.ordered_plans > 0);
    try testing.expect(stats.ordered_plans < stats.presses);
    try testing.expect(stats.presses_stale > 0);
    try testing.expectEqual(stats.presses, stats.resets);
}
