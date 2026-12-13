//! Local observatory log. See docs/chat-baseline.md for the replay and resource sketch.
const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");
const openui = @import("gooey-openui");

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Button = components.Button;
const rooms = [_][]const u8{ "Summit station", "North ridge", "Lake basin" };
const history_count = 1000;
const sends_max = 16;
const limits = blk: {
    var value = gooey.ResourceLimits.standard;
    value.openui = .chat;
    value.text.input.bytes_max = 256;
    break :blk value;
};

pub const App = gooey.App(State, render, .{
    .title = "Fieldnotes",
    .width = 800,
    .height = 720,
    .limits = limits,
    .keymap = gooey.keymaps.text_default,
    .jobs = &.{Replay},
    .on_init = init,
});
pub const main = App.main;

const response =
    \\```openui
    \\root = Stack([sky, air, wind], "row")
    \\sky = Metric("Clear sky (%)", 82)
    \\air = Metric("Temperature (C)", 6)
    \\wind = Metric("Wind (km/h)", 9)
    \\```
;

// Only offsets cross threads. Both ends read the same immutable recording.
const Replay = struct {
    pub const Input = struct { interval_ms: u32 };
    pub const Result = struct { end: u32 };
    const chunk_bytes = 8;
    pub const posts_max: u32 = @divFloor(response.len + chunk_bytes - 1, chunk_bytes);

    pub fn run(input: *const Input, job: *gooey.Job(Result)) !void {
        assert(input.interval_ms > 0);
        for (1..posts_max + 1) |number| {
            try job.io().sleep(.fromMilliseconds(input.interval_ms), .awake);
            const end: u32 = @intCast(@min(number * chunk_bytes, response.len));
            assert(end <= response.len);
            if (!job.post(&.{ .end = end })) return;
        }
    }
};

comptime {
    assert(Replay.posts_max <= limits.events.job_result_count_max);
    assert(response.len <= limits.openui.?.program.source_bytes_max);
    assert(history_count + 2 * sends_max <= components.list_count_max);
}

const Message = struct {
    bytes: [limits.text.input.bytes_max]u8 = @splat(0),
    len: u32 = 0,

    fn save(self: *Message, value: []const u8) void {
        assert(value.len <= self.bytes.len);
        assert(self.len <= self.bytes.len);
        @memmove(self.bytes[0..value.len], value);
        if (value.len < self.len) @memset(self.bytes[value.len..self.len], 0);
        self.len = @intCast(value.len);
    }

    fn text(self: *const Message) []const u8 {
        return self.bytes[0..self.len];
    }
};

const Conversation = struct {
    draft: Message = .{},
    sent: [sends_max]Message = @splat(.{}),
    count: u32 = 0,
};

pub const State = struct {
    conversations: [rooms.len]Conversation = @splat(.{}),
    selected: u32 = 0,
    draft: []const u8 = "",
    confirming: bool = false,
    busy: bool = false,
    owner: ?u32 = null,
    job: ?gooey.JobId = null,
    reply: openui.Reply(limits.openui.?) = undefined,

    pub fn select(self: *State, index: u32) void {
        assert(index < rooms.len);
        if (index == self.selected) return;
        // TextInput lends us its bytes only while mounted. Snapshot before changing keys.
        self.conversations[self.selected].draft.save(self.draft);
        self.selected = index;
        self.draft = self.conversations[index].draft.text();
        assert(self.draft.len <= limits.text.input.bytes_max);
    }

    pub fn confirm(self: *State) void {
        self.confirming = true;
    }

    pub fn dismiss(self: *State, input: gooey.ElementId, effects: *gooey.Effects) void {
        assert(input.isKeyed());
        self.confirming = false;
        effects.focus(input);
    }

    pub fn discard(self: *State, input: gooey.ElementId, effects: *gooey.Effects) void {
        if (!self.confirming) return;
        self.draft = "";
        self.dismiss(input, effects);
    }

    fn can_send(self: *const State) bool {
        if (self.job != null) return false;
        if (self.conversations[self.selected].count == sends_max) return false;
        return std.mem.trim(u8, self.draft, " \t\r\n").len > 0;
    }

    pub fn send(self: *State, list: gooey.ElementId, effects: *gooey.Effects) void {
        if (!self.can_send()) return;
        self.job = effects.spawn(Replay, &.{ .interval_ms = 160 }, .{
            .on_result = effects.handler(State.chunk),
            .on_done = effects.handler(State.done),
        }) catch |err| switch (err) {
            error.JobBusy => {
                self.busy = true;
                return;
            },
        };
        self.busy = false;
        const room = &self.conversations[self.selected];
        assert(room.count < sends_max);
        room.sent[room.count].save(self.draft);
        room.count += 1;
        self.draft = "";
        self.owner = self.selected;
        self.reply.reset();
        effects.scrollTo(list, .end);
        assert(self.reply.text().len == 0);
    }

    pub fn chunk(self: *State, effects: *gooey.Effects) void {
        const end = effects.jobResult(Replay).?.end;
        const start = self.reply.text().len;
        assert(end == @min(start + Replay.chunk_bytes, response.len));
        assert(end > start);
        // The complete fixture fits the source budget at comptime.
        self.reply.feed(response[start..end]) catch unreachable;
    }

    pub fn done(self: *State, effects: *gooey.Effects) void {
        const completion = effects.jobDone().?;
        assert(std.meta.eql(completion.id, self.job.?));
        self.job = null;
        switch (completion.outcome) {
            .finished => assert(self.reply.text().len == response.len),
            .cancelled, .failed => {
                // Complete from the same recording even if the worker sleep failed.
                std.log.warn("Replay interrupted; showing the remaining readings.", .{});
                // The remaining suffix ends at the same comptime-checked source bound.
                self.reply.feed(response[self.reply.text().len..]) catch unreachable;
            },
        }
        self.reply.finish();
    }
};

fn init(state: *State, _: gooey.Init, _: *gooey.Effects) void {
    state.reply.init_in_place();
    assert(state.job == null);
    assert(state.reply.text().len == 0);
}

pub fn render(cx: *Cx) void {
    const state = cx.state(State);
    const room = &state.conversations[state.selected];
    const log = cx.id(.{ .name = "log" });
    const list = log.child(.{ .name = rooms[state.selected] });
    const input = log.child(.{ .name = "composer" }).child(.{ .name = rooms[state.selected] });
    var handlers: [rooms.len]gooey.Handler = undefined;
    for (&handlers, 0..) |*handler, index| {
        handler.* = cx.on(State.select, .{ .arg = @as(u32, @intCast(index)) });
    }
    cx.render(ui.box(.{ .key = .{ .name = "log" }, .style = .{
        .width = .fill,
        .height = .fill,
        .padding = .all(24),
        .gap = 14,
        .background = .bg,
    } }, .{
        ui.row(.{ .width = .fill, .alignment = .center_cross, .gap = 12 }, .{
            ui.text("Fieldnotes", .{ .size = 26, .weight = .bold }),
            ui.box(.{ .style = .{ .width = .fill } }, .{}),
            components.Select{
                .key = "station",
                .accessible_name = "Conversation",
                .options = &rooms,
                .selected = state.selected,
                .on_select = &handlers,
            },
        }),
        components.List(Row){
            .key = rooms[state.selected],
            .count = history_count + room.count * 2,
            .anchor = .end,
            .style = .{ .background = .{ .rgba = .white }, .corner_radius = .all(12) },
        },
        ui.box(.{ .key = .{ .name = "composer" }, .style = .{
            .direction = .row,
            .width = .fill,
            .gap = 10,
            .alignment = .center_cross,
        } }, .{
            components.TextInput{
                .key = rooms[state.selected],
                .bind = &state.draft,
                .placeholder = "Ask about tonight's conditions...",
                .width = null,
            },
            Button{
                .label = "Clear",
                .variant = .secondary,
                .disabled = state.draft.len == 0,
                .on_click = cx.on(State.confirm, .{}),
            },
            Button{
                .label = "Send",
                .disabled = !state.can_send(),
                .on_click = cx.on(State.send, .{ .arg = list }),
            },
        }),
        ui.text(status(state), .{ .size = 13, .color = .subtext }),
        components.Modal(Confirm){
            .key = "clear",
            .accessible_name = "Clear draft?",
            .open = state.confirming,
            .on_close = cx.on(State.dismiss, .{ .arg = input }),
            .child = .{ .input = input },
        },
    }));
}

fn status(state: *const State) []const u8 {
    if (state.busy) return "Worker busy. Try sending again.";
    if (state.job != null) {
        if (state.owner == state.selected) return "Receiving station readings...";
        return "Receiving readings in another conversation...";
    }
    if (state.conversations[state.selected].count == sends_max) return "Station log full.";
    return "Offline replay   /   Each message requests the same recorded weather report.";
}

const Confirm = struct {
    input: gooey.ElementId,

    pub fn render(self: Confirm, cx: *Cx) void {
        assert(cx.state(State).confirming);
        cx.render(ui.box(.{ .style = .{ .gap = 18 } }, .{
            ui.text("Clear draft?", .{ .size = 21, .weight = .bold }),
            ui.text("This removes the unsent note for this station.", .{ .size = 15 }),
            ui.row(.{ .gap = 10 }, .{
                Button{
                    .label = "Keep editing",
                    .on_click = cx.on(State.dismiss, .{ .arg = self.input }),
                },
                Button{
                    .label = "Discard",
                    .variant = .danger,
                    .on_click = cx.on(State.discard, .{ .arg = self.input }),
                },
            }),
        }));
    }
};

const notes = [_][]const u8{
    "When should we start the exposure?",
    "Wait until the last light clears the western ridge.",
    "Is the guide camera ready?",
    "Yes. The tracking test finished without drift.",
    "How much sky can we see?",
    "The cloud bank is moving east. The southern field is clear.",
    "Can we leave the dome open?",
    "Check the latest wind reading before opening the shutters.",
};

const Row = struct {
    index: u32,
    pub const row_height: f32 = 76;

    pub fn render(self: Row, cx: *Cx) void {
        const state = cx.state(State);
        const room = &state.conversations[state.selected];
        const count = history_count + room.count * 2;
        assert(self.index < count);
        const mine = self.index % 2 == 0;
        if (self.index + 1 == count and state.owner == state.selected) {
            readings(cx, state);
            return;
        }
        var buffer: [32]u8 = undefined;
        const author = if (mine) "You" else rooms[state.selected];
        // The longest station name and a four-digit row number fit in 32 bytes.
        const label = std.fmt.bufPrint(&buffer, "{s}    /    {d}", .{
            author, self.index + 1,
        }) catch unreachable;
        const content = if (self.index < history_count)
            notes[(self.index + state.selected * 2) % notes.len]
        else if (mine)
            room.sent[@divExact(self.index - history_count, 2)].text()
        else
            "Clear sky 82%    /    Temperature 6 C    /    Wind 9 km/h";
        cx.render(ui.box(.{ .style = .{
            .width = .fill,
            .height = .fill,
            .padding = .symmetric(20, 16),
            .gap = 6,
            .background = if (mine) .{ .rgba = .hex(0xf6f8fe) } else .{ .rgba = .white },
        } }, .{
            ui.text(label, .{
                .size = 13,
                .weight = .bold,
                .color = if (mine) .primary else .{ .rgba = .hex(0x087568) },
            }),
            ui.text(content, .{ .size = 16, .overflow = .ellipsis }),
        }));
    }

    fn readings(cx: *Cx, state: *State) void {
        assert(state.owner == state.selected);
        cx.beginBox(&.{ .style = .{ .width = .fill, .padding = .symmetric(20, 10) } });
        const stats = state.reply.render(cx, .{});
        assert(stats.bound == null);
        if (stats.elements <= 1) {
            cx.render(ui.text("Reading local report...", .{ .color = .subtext }));
        }
        cx.endBox();
    }
};

test "drafts survive editor storage reuse and dismissal; discard stays local" {
    const testing = std.testing;

    const app = try testing.allocator.create(App);
    defer testing.allocator.destroy(app);

    try app.initHeadless(testing.allocator, testing.io, .{ .scale_factor = 1 });
    defer app.deinitHeadless();

    const state = &app.state;
    const input = gooey.ElementId.root.child(.{ .name = "draft" });
    var effects = gooey.Effects.init(null, input);
    var editor: [256]u8 = @splat('a');
    state.draft = &editor;
    state.confirm();
    state.dismiss(input, &effects);
    try testing.expect(!state.confirming);
    state.select(1);
    @memset(&editor, 'b');
    try testing.expectEqualStrings("", state.draft);
    state.draft = editor[0..3];
    state.select(0);
    const expected: [256]u8 = @splat('a');
    try testing.expectEqualStrings(&expected, state.draft);
    state.confirm();
    state.discard(input, &effects);
    try testing.expect(!state.can_send());
    state.select(1);
    try testing.expectEqualStrings("bbb", state.draft);
    state.select(0);
    try testing.expectEqualStrings("", state.draft);
    const empty: [256]u8 = @splat(0);
    try testing.expectEqualSlices(u8, &empty, &state.conversations[0].draft.bytes);
}

test "replay parses at each chunk boundary and finishes without a limit" {
    const testing = std.testing;

    const reply = try testing.allocator.create(openui.Reply(limits.openui.?));
    defer testing.allocator.destroy(reply);

    reply.init_in_place();
    for (0..2) |_| {
        reply.reset();
        for (0..Replay.posts_max) |number| {
            const offset = number * Replay.chunk_bytes;
            const end = @min(offset + Replay.chunk_bytes, response.len);
            try reply.feed(response[offset..end]);
            reply.update();
            try testing.expectEqualStrings(response[0..end], reply.text());
            try testing.expect(reply.status().limit == null);
        }
        reply.finish();
        reply.update();
        const result = reply.status();
        try testing.expect(result.finished);
        try testing.expect(result.build_error == null);
        try testing.expect(result.degraded == null);
        try testing.expectEqualStrings(response, reply.text());
    }
}
