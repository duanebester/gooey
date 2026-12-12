//! Replays a recorded OpenUI Lang response as if a model were streaming it, and renders
//! each partial program as native Gooey UI. The revealed length is a pure function of
//! time since the replay started, so every frame parses a prefix of the same response.
const std = @import("std");
const gooey = @import("gooey");
const openui = @import("gooey-openui");

const ui = gooey.ui;
const Cx = gooey.Cx;

const assert = std.debug.assert;

const app_limits = blk: {
    var value = gooey.ResourceLimits.standard;
    value.openui = .chat;
    break :blk value;
};
const genui_limits = app_limits.openui.?;
const Reply = openui.Reply(genui_limits);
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

comptime {
    assert(response.len <= genui_limits.program.source_bytes_max);
}

pub const State = struct {
    /// The reply being streamed. A real app feeds it chunks from its model client.
    reply: Reply = undefined,
    /// Bytes of `response` already fed; the replay reveals more each frame.
    fed_length: u32 = 0,
    start_ns: ?u64 = null,
    /// The ordinal of the last pressed button, in tree order.
    pressed: ?u32 = null,

    /// A generated Button was clicked; `render` bound this with the button's ordinal.
    pub fn press(self: *State, ordinal: u32) void {
        assert(ordinal < render_limits.visit_count_max);
        self.pressed = ordinal;
        _ = self.reply.press(ordinal);
    }

    pub fn replay(self: *State) void {
        self.start_ns = null;
        self.fed_length = 0;
        self.reply.reset();
        self.pressed = null;
    }
};

fn onInit(state: *State, _: gooey.Init, _: *gooey.Effects) void {
    state.reply.init_in_place();
    assert(state.reply.text().len == 0);
}

pub const App = gooey.App(State, render, .{
    .title = "OpenUI stream",
    .width = 760,
    .height = 700,
    .limits = app_limits,
    .on_init = onInit,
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
    // Route the newly revealed bytes as one chunk, as a model client would. Proof for
    // the `catch unreachable`: `response` fits the source limit at comptime.
    if (length > state.fed_length) {
        state.reply.feed(response[state.fed_length..length]) catch unreachable;
        state.fed_length = length;
        if (length == response.len) {
            state.reply.finish();
        }
    }
    cx.beginBox(&.{ .style = .{
        .width = .{ .grow = 1 },
        .height = .{ .grow = 1 },
        .padding = .all(24),
        .gap = 16,
        .background = .{ .rgba = .rgb(0.96, 0.96, 0.97) },
    } });
    const stats = state.reply.render(cx, .{
        .on_button = cx.on(State.press, .{ .arg = @as(u32, 0) }),
    });
    const status = state.reply.status();
    footer(cx, state, length, stats, status.limit orelse status.degraded);
    cx.endBox();
}

fn footer(
    cx: *Cx,
    state: *const State,
    length: u32,
    stats: openui.Stats,
    evaluate_limit: ?openui.Limit,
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
    const format = "{d}/{d} bytes, {d} components, limit hit: {s}, pressed: {s}";
    // Five-digit counts, the longest limit name, and a button ordinal always fit.
    const status = std.fmt.bufPrint(&buffer, format, .{
        length, response.len, stats.visits, bound, pressed,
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
    }));
}
