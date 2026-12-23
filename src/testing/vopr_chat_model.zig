//! Fieldnotes, at the fixed 800 by 720 viewport from docs/chat-baseline.md.
//! Per instance, reserve under 16 KiB for three contiguous sets of 17 x 256 draft/prompt
//! bytes and bookkeeping. Compare at most 13,056 message bytes and 152 reply bytes per step.
//! Admit one gesture (at most three input events) between settled frames, or advance one
//! virtual clock. One stepped worker posts at most 19 four-byte offsets plus completion
//! before the next drain (32 results, 256 events). No sleeps, disk, network or GPU work.
//! Frame storage and layout stay within the example's standard + chat limits (4,096 elements,
//! 28,672 paint records, 8,192 glyphs and 2,048 accessibility nodes); use the existing
//! bounded VOPR settle loop and frame buffers. At most 32 drains per gesture and a fixed
//! number of hit and accessibility scans. One layout scan checks at most six reply
//! strings per settled view. No per-step heap or history of frames.
const std = @import("std");
const gooey = @import("gooey");
const chat = @import("chat_example");
const vopr = @import("vopr.zig");
const frame = @import("vopr_frame.zig");
const assert = std.debug.assert;
const Window = gooey.internals.window.Window;
const ScrollState = gooey.internals.window.ScrollState;
const Frame = gooey.internals.records.Frame;
const Rect = gooey.internals.records.Rect;
const Action = vopr.Action;
const stations = [_][]const u8{ "Summit station", "North ridge", "Lake basin" };
const log = gooey.ElementId.root.child(.{ .name = "log" });
const composer_row = log.child(.{ .name = "composer" });
const send_button = composer_row.child(.{ .name = "Send" });
// ConfirmDialog.focus_target: opening the dialog focuses its Cancel ("Keep editing") press.
const keep_button = log.child(.{ .name = "clear" }).child(.{ .name = "panel" })
    .child(.{ .name = "body" }).child(.{ .name = "actions" }).child(.{ .name = "cancel" })
    .child(.{ .name = "press" });
const interval_ns = 160 * std.time.ns_per_ms;
const recording =
    \\```openui
    \\root = Stack([sky, air, wind], "row")
    \\sky = Metric("Clear sky (%)", 82)
    \\air = Metric("Temperature (C)", 6)
    \\wind = Metric("Wind (km/h)", 9)
    \\```
;

comptime {
    assert(@sizeOf(ChatModel) < 16 * 1024);
    assert(chat.App.limits.events.job_result_count_max >= 19);
    assert(chat.App.limits.events.queue_count_max >= 20);
    assert(@divFloor(recording.len + 7, 8) == 19);
}

// A send freezes the current entry and moves the draft cursor to the next empty entry.
const Room = struct {
    entries: [17][256]u8 = @splat(@splat(0)),
    lengths: [17]u16 = @splat(0),
    sent: u32 = 0,
    above_end: bool = false,
    last_frame: u64 = 0,

    fn draft(self: *const Room) []const u8 {
        assert(self.sent <= 16);
        return self.entries[self.sent][0..self.lengths[self.sent]];
    }
};

const Intent = enum {
    compose,
    type_text,
    clear,
    enter,
    keep,
    discard,
    backdrop,
    open,
    select,
    send,
    send_key,
    scroll,
    wait,
};

pub const ChatModel = struct {
    rooms: [3]Room = @splat(.{}),
    selected: u32 = 0,
    target: ?u32 = null,
    modal: bool = false,
    focus: ?gooey.ElementId = null,
    owner: ?u32 = null,
    started_ns: u64 = 0,
    delivered: u32 = 0,
    posted: u32 = 0,
    completion_pending: bool = false,
    drains: u32 = 0,
    intent: Intent = .wait,
    pending: ?Action = null,
    counts: Stats = .{},

    pub const action_kinds: []const vopr.ActionKind = &.{
        .pointer, .text, .key, .scroll, .wait_ns, .tick_main, .present,
    };

    pub const Stats = struct {
        restored: u32 = 0,
        blocked_returns: u32 = 0,
        kept: u32 = 0,
        discarded: u32 = 0,
        backdrops: u32 = 0,
        sent: u32 = 0,
        key_sends: u32 = 0,
        busy_refusals: u32 = 0,
        full_refusals: u32 = 0,
        partial_updates: u32 = 0,
        switched_streams: u32 = 0,
        away_completions: u32 = 0,
        anchored_updates: u32 = 0,
        anchored_completions: u32 = 0,
        idle: u32 = 0,
        loading_views: u32 = 0,
        partial_views: u32 = 0,
        completed_views: u32 = 0,
        other_station_views: u32 = 0,

        pub fn format(self: *const Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            inline for (comptime std.meta.fieldNames(Stats), 0..) |name, index| {
                if (index != 0) try writer.writeAll(", ");
                try writer.print("{s}={d}", .{ name, @field(self, name) });
            }
        }
    };

    pub fn init(self: *ChatModel) void {
        self.* = .{};
        assert(!self.streaming());
        assert(self.pendingRoom() == 1);
    }

    pub fn stats(self: *const ChatModel) Stats {
        return self.counts;
    }

    fn streaming(self: *const ChatModel) bool {
        return self.owner != null and self.delivered < recording.len;
    }

    fn composer(self: *const ChatModel) gooey.ElementId {
        return composer_row.child(.{ .name = stations[self.selected] });
    }

    // Target real controls after a flip. No app state or handler result determines intent.
    pub fn generateSettled(
        self: *ChatModel,
        smith: *std.testing.Smith,
        win: *Window,
        _: u64,
    ) Action {
        self.checkSettled(win);
        assert(self.pending == null);
        const view = win.rendered();
        const roll = vopr.choose(smith, 100, "chat transition");
        self.intent = self.nextIntent(roll);
        return switch (self.intent) {
            .compose => blk: {
                const bounds = hit_bounds(view, self.composer());
                // Click past the short draft so subsequent typing appends to it.
                break :blk click(bounds.x + bounds.width * 0.75, bounds.y + bounds.height / 2);
            },
            .type_text => blk: {
                const words = [_][]const u8{ "Wind?", "cold", " sky", "9", "  ", "Lake" };
                break :blk .{ .text = words[vopr.choose(smith, words.len, "chat draft")] };
            },
            .clear => click_center(hit_bounds(view, composer_row.child(.{ .name = "Clear" }))),
            .enter => .{ .key = .{ .key = .@"return", .modifiers = .{} } },
            .keep, .discard => blk: {
                assert(view.modal_hit_start > 0);
                const name = if (self.intent == .keep) "Keep editing" else "Discard";
                break :blk click_control(view, .button, name);
            },
            // Exercise both empty backdrop and backdrop over the underlying Send button.
            .backdrop => if (roll % 2 == 0)
                click(100, 200)
            else
                click_center(hit_bounds(view, send_button)),
            .open => blk: {
                self.target = (self.selected + 1 + vopr.choose(smith, 2, "chat station")) % 3;
                break :blk click_control(view, .combobox, "Conversation");
            },
            .select => click_control(view, .option, stations[self.target.?]),
            .send => click_center(hit_bounds(view, send_button)),
            .send_key => .{ .key = .{ .key = .@"return", .modifiers = .{} } },
            .scroll => .{ .scroll = .{
                .x = 400,
                .y = 360,
                .delta_y = if (self.rooms[self.selected].above_end) 760 else -760,
            } },
            .wait => blk: {
                const gaps_ms = [_]u64{ 159, 160, 161, 500, 1000, 3040, 3500 };
                const gap = gaps_ms[vopr.choose(smith, gaps_ms.len, "chat worker clock")];
                break :blk .{ .wait_ns = gap * std.time.ns_per_ms };
            },
        };
    }

    fn nextIntent(self: *const ChatModel, roll: u32) Intent {
        assert(roll < 100);
        if (self.target != null) return .select;
        if (self.modal) return switch (roll) {
            0...29 => .enter,
            30...49 => .keep,
            50...74 => .discard,
            75...89 => .backdrop,
            else => if (self.streaming()) .wait else .enter,
        };
        if (self.streaming()) {
            if (roll < 42) return .wait;
            if (roll < 57) return .scroll;
            if (roll < 72) return .open;
        } else {
            if (roll < 18) return .open;
            if (roll < 23) return .scroll;
        }
        const draft = self.rooms[self.selected].draft();
        if (draft.len != 0) {
            if (roll >= 88 and self.focus == self.composer()) return .send_key;
            if (roll >= 76) return .send;
            if (roll >= 46 or draft.len >= 24) return .clear;
        }
        // Keep restores focus, but a remounted editor need not restore the insertion point.
        if (self.focus != self.composer()) return .compose;
        if (draft.len > 0 and self.intent != .compose and self.intent != .type_text) {
            return .compose;
        }
        return .type_text;
    }

    pub fn pendingRoom(self: *const ChatModel) u32 {
        return @intFromBool(self.pending == null);
    }

    pub fn queue(self: *ChatModel, action: Action) void {
        assert(self.pending == null);
        assert(self.posted == self.delivered);
        self.pending = action;
    }

    // Replay sleeps in the native app. Post the same offsets through the stepped pool,
    // keeping posted and delivered prefixes separate until the real handlers have run.
    pub fn advanceWorker(self: *ChatModel, win: *Window, now_ns: u64) void {
        assert(self.streaming());
        assert(win.jobs.mode == .stepped);
        const due: u32 = @min(19, @divFloor(now_ns - self.started_ns, interval_ns));
        while (self.posted < due * 8 and self.posted < recording.len) {
            self.posted = @min(recording.len, self.posted + 8);
            const posted = win.jobs.post(0, std.mem.asBytes(&self.posted));
            assert(posted);
        }
        if (self.posted == recording.len) {
            const ended = win.jobs.endRun(0, {});
            assert(ended);
        }
    }

    pub fn beginDrain(self: *ChatModel, win: *Window) void {
        assert(win.phase == .idle);
        self.drains += 1;
        if (self.drains > 32) @panic("chat: still busy after 32 drains");
        assert(self.delivered <= self.posted);
        if (self.delivered == self.posted) return;
        assert(self.pending == null);
        self.delivered = self.posted;
        if (self.owner == self.selected and self.rooms[self.selected].above_end) {
            self.counts.anchored_updates += 1;
            if (!self.streaming()) self.counts.anchored_completions += 1;
        }
        if (self.streaming()) {
            self.counts.partial_updates += 1;
        } else {
            self.completion_pending = true;
            if (self.owner != self.selected) self.counts.away_completions += 1;
        }
    }

    pub fn endDrain(self: *ChatModel, win: *Window, _: bool) void {
        const action = self.pending orelse return;
        self.pending = null;
        const room = &self.rooms[self.selected];
        switch (self.intent) {
            .compose => self.focus = self.composer(),
            .type_text => {
                assert(self.focus == self.composer());
                const length = &room.lengths[room.sent];
                assert(action.text.len <= 256 - length.*);
                @memcpy(room.entries[room.sent][length.*..][0..action.text.len], action.text);
                length.* += @intCast(action.text.len);
            },
            .clear => {
                self.modal = true;
                self.focus = keep_button;
            },
            // Return presses the focused Cancel: the draft stays and nothing is sent.
            .enter, .keep, .discard, .backdrop => {
                assert(self.modal);
                self.modal = false;
                // Choices return focus to the composer; a backdrop press then blurs it.
                self.focus = if (self.intent == .backdrop) .root else self.composer();
                switch (self.intent) {
                    .enter => self.counts.blocked_returns += 1,
                    .keep => self.counts.kept += 1,
                    .discard => {
                        room.lengths[room.sent] = 0;
                        self.counts.discarded += 1;
                    },
                    .backdrop => self.counts.backdrops += 1,
                    else => unreachable,
                }
            },
            .open => {
                for (win.rendered().a11y[0..win.rendered().a11y_count]) |*node| {
                    if (node.role == .combobox) {
                        self.focus = node.id;
                        break;
                    }
                } else @panic("chat: missing picker");
            },
            .select => {
                assert(self.target.? != self.selected);
                room.last_frame = win.rendered().frame_number;
                self.selected = self.target.?;
                self.target = null;
                // A keyed List retains its position until the last absent frame sweeps it.
                const next = &self.rooms[self.selected];
                const absent = room.last_frame - next.last_frame;
                if (absent > chat.App.limits.retained.sweep_delay_frames) next.above_end = false;
                if (next.draft().len > 0) self.counts.restored += 1;
                if (self.streaming()) self.counts.switched_streams += 1;
            },
            .send => self.submit(win, room),
            // The same rules as the Send button, but the composer keeps the focus.
            .send_key => {
                assert(self.focus == self.composer());
                const sent = self.counts.sent;
                self.submit(win, room);
                self.focus = self.composer();
                self.counts.key_sends += self.counts.sent - sent;
            },
            .scroll => {
                room.above_end = !room.above_end;
                self.focus = null;
            },
            .wait => unreachable,
        }
    }

    fn submit(self: *ChatModel, win: *Window, room: *Room) void {
        assert(!self.modal);
        assert(room.sent <= 16);
        self.focus = null;
        if (std.mem.trim(u8, room.draft(), " ").len == 0) return;
        if (self.streaming()) {
            self.counts.busy_refusals += 1;
            return;
        }
        if (room.sent == 16) {
            self.counts.full_refusals += 1;
            return;
        }
        room.sent += 1;
        self.counts.sent += 1;
        self.owner = self.selected;
        room.above_end = false;
        self.started_ns = win.now_ns;
        self.delivered = 0;
        self.posted = 0;
        // Only one job may be live, so first-fit always reuses slot zero.
        if (win.jobs.phaseOf(0) != .pending) @panic("chat: missing replay on send");
        // Replay.Input is one native u32. Check the actual request against the virtual clock.
        assert(win.jobs.input_stride >= @sizeOf(u32));
        const input = std.mem.sliceAsBytes(win.jobs.input_blocks);
        const interval_ms = std.mem.bytesToValue(u32, input[0..4]);
        if (interval_ms != 160) @panic("chat: unexpected replay interval");
        const began = win.jobs.beginRun(0);
        assert(began);
    }

    pub fn check(self: *const ChatModel, state: *const chat.State, step: u64) void {
        if (state.selected != self.selected or state.confirming != self.modal) {
            std.debug.panic("chat: station or modal mismatch at step {d}", .{step});
        }
        for (&self.rooms, &state.conversations, 0..) |*room, *actual, index| {
            if (!std.mem.eql(u8, room.draft(), actual.draft.text())) {
                std.debug.panic("chat: station {d} draft mismatch at step {d}", .{ index, step });
            }
            if (actual.count != room.sent) {
                std.debug.panic("chat: station {d} send count at step {d}", .{ index, step });
            }
            for (actual.sent[0..room.sent], 0..) |*message, i| {
                const expected = room.entries[i][0..room.lengths[i]];
                if (!std.mem.eql(u8, expected, message.text())) {
                    std.debug.panic("chat: prompt {d} changed in station {d}", .{ i, index });
                }
            }
        }
        if (state.owner != self.owner) {
            std.debug.panic("chat: reply ownership mismatch at step {d}", .{step});
        }
        if (state.busy or (state.job != null) != self.streaming()) @panic("chat: job lifetime");
        if (state.reply.finished != (self.delivered == recording.len)) @panic("chat: finish");
        if (!std.mem.eql(u8, state.reply.text(), recording[0..self.delivered])) {
            std.debug.panic("chat: wrong reply prefix at step {d}", .{step});
        }
    }

    pub fn checkQuiescent(self: *ChatModel, win: *Window, now_ns: u64) void {
        self.checkSettled(win);
        if (self.streaming()) {
            const next = @divExact(self.delivered, 8) + 1;
            assert(now_ns < self.started_ns + @as(u64, next) * interval_ns);
        }
    }

    fn checkSettled(self: *ChatModel, win: *Window) void {
        self.drains = 0;
        assert(self.delivered == self.posted);
        assert(win.jobs.busyCount() == @intFromBool(self.streaming()));
        if (self.completion_pending) {
            assert(!self.streaming());
            assert(win.jobs.result_free_count == win.jobs.result_free_list.len);
            self.completion_pending = false;
            self.counts.idle += 1;
        }
        const view = win.rendered();
        if (self.focus) |expected| {
            if (win.focus != expected) std.debug.panic("chat: focus after {t}", .{self.intent});
        }
        if (self.modal != (view.modal_hit_start != 0)) @panic("chat: modal layer");
        if (self.modal and win.focus != .root) {
            const index = frame.findHit(view, win.focus) orelse @panic("chat: stale focus");
            if (index < view.modal_hit_start) @panic("chat: focus escaped dialog");
        }
        if (!self.modal) {
            const input = frame.findA11y(view, self.composer()) orelse @panic("chat: no editor");
            const value = view.text(input.value) orelse "";
            if (!std.mem.eql(u8, self.rooms[self.selected].draft(), value)) {
                @panic("chat: displayed draft mismatch");
            }
            self.check_send(view);
        }
        self.checkHistory(win);
    }

    fn check_send(self: *const ChatModel, view: *const Frame) void {
        const room = &self.rooms[self.selected];
        const enabled = !self.streaming() and room.sent < 16 and
            std.mem.trim(u8, room.draft(), " ").len != 0;
        const node = frame.findA11y(view, send_button) orelse @panic("chat: missing Send button");
        if (node.role != .button or node.state.disabled == enabled) {
            @panic("chat: Send accessibility state mismatch");
        }
        const index = frame.findHit(view, send_button) orelse @panic("chat: missing Send hit");
        const hit = &view.hits[index];
        if (hit.focusable != enabled) @panic("chat: Send focusability mismatch");
        const clickable = view.handlerAt(hit.on_click) != null;
        if (clickable != enabled) @panic("chat: Send handler mismatch");
    }

    fn checkHistory(self: *ChatModel, win: *Window) void {
        const view = win.rendered();
        const list = log.child(.{ .name = stations[self.selected] });
        const scroll = win.retained.findConst(ScrollState, list) orelse @panic("chat: no log");
        const room = &self.rooms[self.selected];
        const distance: f32 = if (room.above_end) 760 else 0;
        if (scroll.maxY() - scroll.offset_y != distance) {
            std.debug.panic("chat: after {t}, expected {d} above end, got {d}", .{
                self.intent, distance, scroll.maxY() - scroll.offset_y,
            });
        }
        // Check the actual keyed row too. A correct offset cannot detect a stale row range.
        const rows = 1000 + 2 * room.sent;
        const hidden: u32 = if (room.above_end) 10 else 0;
        const anchor = list.child(.{ .index = rows - hidden - 2 });
        const index = frame.findHit(view, anchor) orelse @panic("chat: history anchor missing");
        const bounds = view.hits[index].bounds;
        const expected_y = scroll.viewport.y + scroll.viewport.height - 2 * 76;
        if (@abs(bounds.y - expected_y) > 1 or @abs(bounds.height - 76) > 1) {
            @panic("chat: history row shifted");
        }
        if (room.sent > 0 and !room.above_end) {
            const row = list.child(.{ .index = rows - 1 });
            const reply = frame.findHit(view, row) orelse @panic("chat: missing reply row");
            if (!view.hits[reply].bounds.overlaps(scroll.viewport)) @panic("chat: reply hidden");
            self.check_reply(win, row);
        }
    }

    fn check_reply(self: *ChatModel, win: *Window, row: gooey.ElementId) void {
        assert(self.owner != null);
        assert(self.delivered <= recording.len);
        if (self.owner != self.selected) {
            // Only the current owner renders OpenUI. Previous replies use a static summary.
            var label: [32]u8 = undefined;
            const author = std.fmt.bufPrint(&label, "{s}    /    {d}", .{
                stations[self.selected], 1000 + 2 * self.rooms[self.selected].sent,
            }) catch @panic("chat: station label exceeds 32 bytes");
            check_row_text(win, row, &.{
                author, "Clear sky 82%    /    Temperature 6 C    /    Wind 9 km/h",
            });
            self.counts.other_station_views += 1;
            return;
        }
        // The fence and Stack declaration precede three newline-terminated metrics.
        // Predict the visible prefix from the recording without using OpenUI's parser.
        const lines = std.mem.count(u8, recording[0..self.delivered], "\n");
        const metrics = lines -| 2;
        if (metrics == 0) {
            check_row_text(win, row, &.{"Reading local report..."});
            self.counts.loading_views += 1;
            return;
        }
        const readings = [_][]const u8{
            "Clear sky (%)",   "82",
            "Temperature (C)", "6",
            "Wind (km/h)",     "9",
        };
        assert(metrics <= 3);
        check_row_text(win, row, readings[0 .. metrics * 2]);
        if (self.streaming()) {
            self.counts.partial_views += 1;
        } else {
            self.counts.completed_views += 1;
        }
    }
};

// Plain text has no accessibility node. Check the settled layout under the exact
// keyed reply, so a matching label in another row cannot satisfy the expectation.
fn check_row_text(win: *Window, row: gooey.ElementId, expected: []const []const u8) void {
    assert(expected.len > 0);
    assert(expected.len <= 6);
    const nodes = win.nodes[0..win.node_count];
    const elements = win.layout.elements.items();
    assert(nodes.len == elements.len);
    var depth: ?u8 = null;
    var count: u32 = 0;
    for (nodes, elements) |*node, *element| {
        if (depth) |parent| {
            if (node.depth <= parent) break;
            const data = element.text_data orelse continue;
            if (count == expected.len or !std.mem.eql(u8, expected[count], data.text)) {
                std.debug.panic("chat: unexpected reply text {d}: {s}", .{ count, data.text });
            }
            count += 1;
        } else if (node.id == row) {
            depth = node.depth;
        }
    }
    if (count != expected.len) @panic("chat: missing visible reply text");
}

fn click(x: f32, y: f32) Action {
    assert(x > 0);
    assert(x < 800);
    assert(y > 0);
    assert(y < 720);
    return .{ .pointer = .{
        .kind = .click,
        .button = .left,
        .x = x,
        .y = y,
        .click_count = 1,
        .releases_held = false,
    } };
}

fn hit_bounds(view: *const Frame, id: gooey.ElementId) Rect {
    const index = frame.findHit(view, id) orelse @panic("chat: missing control hit");
    const bounds = view.hits[index].bounds;
    assert(bounds.width > 0);
    assert(bounds.height > 0);
    return bounds;
}

fn click_center(bounds: Rect) Action {
    assert(bounds.width > 0);
    assert(bounds.height > 0);
    return click(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2);
}

fn click_control(view: *const Frame, role: gooey.accessibility.Role, name: []const u8) Action {
    assert(view.a11y_count <= view.a11y.len);
    assert(name.len > 0);
    for (view.a11y[0..view.a11y_count]) |*node| {
        if (node.role != role) continue;
        if (!std.mem.eql(u8, view.text(node.name) orelse "", name)) continue;
        return click_center(node.bounds);
    }
    std.debug.panic("chat: missing {t} {s}", .{ role, name });
}
