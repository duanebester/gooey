//! A VOPR workload for streamed OpenUI: the app reveals a recorded response as simulated
//! time passes, rebuilds and evaluates the prefix every frame, and renders it with
//! `gooey-openui`. Each frame carries the prefix length it was built from in a11y. After
//! every published frame the model rebuilds that same prefix itself, counts the
//! components and buttons the evaluated tree holds, and checks the frame's clickable
//! records and reported visit count against them.
//!
//! A click on a generated button runs as the chat flow does: `Reply.press` must hand back
//! `@ToAssistant` with that button's label, and the app then `reset`s and streams the reply
//! again, as the next reply would. A second click queued in the same event batch reaches
//! `press` after that `reset`, while the last frame's buttons are still on screen, and
//! must report nothing. Each frame also carries its reply generation, so the model knows
//! the component count restarts at a reset and must never drop within one reply.
//!
//! The model owns its own program and evaluator (about 450 KiB). VOPR heap-allocates each
//! simulation, model included, before it runs, and the model initializes them in place.
const std = @import("std");
const gooey = @import("gooey");
const openui = @import("gooey-openui");
const vopr = @import("vopr.zig");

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
        },
        .transcript = .{ .recent_count_max = 4 },
    };
    break :blk value;
};
const genui_limits = app_limits.openui.?;
const Program = openui.program.Program(genui_limits.program);
const Reply = openui.Reply(genui_limits);
const Evaluator = openui.evaluate.Evaluator(genui_limits.evaluate, Program);
const evaluate_options: openui.evaluate.Options = .{
    .specs = openui.render.specs,
    .functions = &.{},
    .actions = &.{},
};
const render_limits = genui_limits.render;

const response =
    \\Here you go:
    \\```openui
    \\$team = "Payments"
    \\root = Stack([header, kpis, card, actions, banner])
    \\banner = note.length < 30 ? Card("Short note", [Text("a"), Text("b")]) : null
    \\note = "Two queues breached their response target"
    \\header = Stack([Image(logo, "Logo"), Text("Tickets: " + $team, "heading")])
    \\counts = [42, 17, 8]
    \\kpis = Stack([Metric("Open", counts[0]), Metric("Total", @Sum(counts))], "row")
    \\card = Card("Needs attention", [queue, Text(@Count(counts) + " queues")])
    \\queue = Stack(@Each(queues, "q", Tag(q, "red")))
    \\queues = ["Late", "VIP"]
    \\actions = Stack([Button("Assign"), Button("Snooze", "secondary"), cyc], "row")
    \\cyc = Card("Loop", [cyc])
    \\logo = "team-" + $team + ".png"
    \\```
;

/// Bytes revealed per rendered frame. Revealing by frame, not by time, keeps the stream
/// partial for dozens of frames however far the simulation's waits jump the clock.
const bytes_per_frame: u32 = 32;
const frame_ms: u32 = 16;
const status_text_len: u32 = 24;
/// Components or buttons one frame of `response` can hold; the walk asserts against it.
const value_walk_max: u32 = 256;
/// The complete response, counted by hand rather than by the parser the model shares with
/// the app: Stack root, the header Stack with its Image and Text, kpis Stack, two Metrics,
/// the Card with its `@Each` Stack of two Tags (one per queue) and its Text, the actions
/// Stack, two Buttons, and
/// `cyc`'s Card, whose self-reference is a cycle and renders nothing. `banner` is null:
/// `note` is 41 bytes, not under 30. `queues` arrives after `queue`, so while streaming
/// `queue` waits for it instead of showing an empty loop, and appears whole. `logo` is the
/// last statement, so the header waits for it too, and the app reports exactly one image
/// source, `team-Payments.png`, once the stream ends.
///
/// `banner` is why the tree grows only: it is complete before `note` arrives, and an
/// unresolved `note` would read as null, so `null < 30` would show the banner's three
/// components until `note` arrives and hides them (sections 2.3 and 3.1). Streaming
/// builds hold `banner` back until `note` resolves, and `observe` checks that the
/// component count never drops from one frame to the next.
const complete_component_count: u32 = 16;
const complete_image_source = "team-Payments.png";
const complete_button_count: u32 = 2;
/// Each button's label, by its tree-order ordinal, as `press` must report it.
const button_labels = [complete_button_count][]const u8{ "Assign", "Snooze" };

comptime {
    assert(response.len <= genui_limits.program.source_bytes_max);
    assert(status_text_len <= App.limits.a11y.value_bytes_max);
}

pub const State = struct {
    /// The app side drives the public routing API; the model rebuilds independently.
    reply: Reply = undefined,
    /// Clicks on a live button, each of which reset the reply.
    presses: u32 = 0,
    /// Clicks on a button a `reset` already removed, which must report nothing.
    presses_stale: u32 = 0,
    /// Replies started: one per reset, so frames of different replies are told apart.
    generation: u32 = 0,
    /// Bytes of `response` fed so far; null before the first frame.
    fed_length: ?u32 = null,

    pub fn press(self: *State, ordinal: u32) void {
        assert(ordinal < render_limits.visit_count_max);
        const outcome = self.reply.press(ordinal);
        const steps = outcome.external();
        if (steps.len == 0) {
            // Only a click the reset outran may report nothing: these buttons have no
            // `@Set` or `@Reset`, so a live one always sends its label.
            if (outcome.applied + outcome.rejected != 0) std.debug.panic("vopr openui: " ++
                "stale press {d} applied {d}, rejected {d}", .{
                ordinal, outcome.applied, outcome.rejected,
            });
            self.presses_stale += 1;
            return;
        }
        self.checkPress(ordinal, steps);
        self.presses += 1;
        // The press sends a message; the assistant's next reply replaces this one.
        self.reply.reset();
        self.fed_length = 0;
        self.generation += 1;
        assert(self.reply.status().text_bytes == 0);
    }

    /// A live press reports exactly `@ToAssistant(label)` for the button it names.
    fn checkPress(
        self: *const State,
        ordinal: u32,
        steps: []const openui.evaluate.ExternalStep,
    ) void {
        assert(steps.len > 0);
        if (ordinal < complete_button_count and steps.len == 1) {
            const step = steps[0];
            if (std.mem.eql(u8, step.name, "ToAssistant") and step.args.len == 1) {
                const label = self.reply.argText(step.args[0]) orelse "";
                if (std.mem.eql(u8, label, button_labels[ordinal])) return;
            }
        }
        std.debug.panic("vopr openui: press {d} reported {d} steps, first {s}; button {d} " ++
            "sends only @ToAssistant with its label", .{
            ordinal, steps.len, steps[0].name, ordinal,
        });
    }
};

fn onInit(state: *State, _: gooey.Init, _: *gooey.Effects) void {
    state.reply.initInPlace(evaluate_options);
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
    const stats = state.reply.render(cx, cx.on(State.press, .{ .arg = @as(u32, 0) }));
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
    presses_seen: u32,
    presses_stale_seen: u32,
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
        complete_frames: u32,
        partial_frames: u32,
        visits_frame_max: u32,

        const zero: Stats = .{
            .frames = 0,
            .presses = 0,
            .presses_stale = 0,
            .resets = 0,
            .complete_frames = 0,
            .partial_frames = 0,
            .visits_frame_max = 0,
        };

        pub fn format(self: Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("{d} frames checked, {d} complete, {d} partial; " ++
                "up to {d} components; {d} button presses, {d} after a reset; " ++
                "{d} replies reset", .{
                self.frames,
                self.complete_frames,
                self.partial_frames,
                self.visits_frame_max,
                self.presses,
                self.presses_stale,
                self.resets,
            });
        }
    };

    pub fn init(self: *OpenUIStreamModel) void {
        self.frame_number_seen = 0;
        self.presses_seen = 0;
        self.presses_stale_seen = 0;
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

    pub fn pendingRoom(_: *const OpenUIStreamModel) u32 {
        return App.limits.events.queue_count_max;
    }

    pub fn queue(_: *OpenUIStreamModel, action: Action) void {
        assert(action != .tick_main);
        assert(action != .present);
    }

    pub fn beginDrain(_: *OpenUIStreamModel, window: *Window) void {
        assert(window.phase == .idle);
    }

    pub fn endDrain(self: *OpenUIStreamModel, window: *Window, published: bool) void {
        _ = published;
        self.observe(window.rendered());
    }

    pub fn check(self: *OpenUIStreamModel, state: *const State, step: u64) void {
        if (state.presses < self.presses_seen) {
            std.debug.panic("vopr openui: after step {d} presses fell from {d} to {d}", .{
                step, self.presses_seen, state.presses,
            });
        }
        if (state.presses_stale < self.presses_stale_seen) {
            std.debug.panic("vopr openui: after step {d} stale presses fell from {d} to {d}", .{
                step, self.presses_stale_seen, state.presses_stale,
            });
        }
        // Every live press resets exactly once, and nothing else resets.
        if (state.generation != state.presses) {
            std.debug.panic("vopr openui: after step {d} {d} presses made {d} resets", .{
                step, state.presses, state.generation,
            });
        }
        self.presses_seen = state.presses;
        self.presses_stale_seen = state.presses_stale;
        checkImages(state, step);
        self.counts.presses = state.presses;
        self.counts.presses_stale = state.presses_stale;
        self.counts.resets = state.generation;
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
        const result = self.evaluator.run(&self.program, evaluate_options);
        assert(result.limit == null);
        const expected = countTree(&self.evaluator.store, result.root);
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

/// Components reachable from the root through children lists, the ones the renderer
/// visits, counted with an explicit stack.
fn countTree(store: *const openui.evaluate.Store, root: openui.evaluate.Value) Counts {
    var counts: Counts = .{ .components = 0, .buttons = 0 };
    if (root.tag != .component) return counts;
    var stack: [value_walk_max]openui.evaluate.Value = undefined;
    stack[0] = root;
    var count: u32 = 1;
    var steps: u32 = 0;
    while (count > 0) : (steps += 1) {
        assert(steps < value_walk_max * 4);
        count -= 1;
        const value = stack[count];
        if (value.tag != .component) continue;
        counts.components += 1;
        if (std.mem.eql(u8, openui.render.specs[value.component].name, "Button")) {
            counts.buttons += 1;
        }
        const props = store.span(value);
        for (openui.render.specs[value.component].props, props) |prop, child| {
            if (prop.type != .children) continue;
            if (child.tag != .array) continue;
            for (store.span(child)) |element| {
                assert(count < value_walk_max);
                stack[count] = element;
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
/// Once the full response has rendered, the app's Reply lists the one Image source.
fn checkImages(state: *const State, step: u64) void {
    const fed = state.fed_length orelse return;
    if (fed < response.len) return;
    const reply = &state.reply;
    if (reply.imageCount() == 1) {
        if (std.mem.eql(u8, reply.imageSource(0), complete_image_source)) return;
    }
    const source = if (reply.imageCount() > 0) reply.imageSource(0) else "none";
    std.debug.panic("vopr openui: after step {d} the reply lists {d} images, first {s}; " ++
        "the full response has one, {s}", .{
        step, reply.imageCount(), source, complete_image_source,
    });
}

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
fn buildPrefix(program: *Program, length: u32) openui.program.Error!void {
    assert(length <= response.len);
    assert(program.pool.nodes.len > 0);
    const root = openui.render.root_component;
    if (length < response.len) return program.buildCompleted(response[0..length], root);
    return program.build(response[0..length], root);
}
