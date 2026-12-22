//! One click, insertion or key press per settled frame. The app sets no keymap, so Left and
//! Backspace reach its fields only through the default text bindings. The model holds two
//! independent eight-byte documents, one caret and one previous owner per nano input slot.
//! Each build checks two textboxes, two engine slots and one retained counter; all scans stay
//! within nano's frame and slab limits. No allocation, external I/O or GPU work during the
//! replay.
const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");
const vopr = @import("vopr.zig");
const frame = @import("vopr_frame.zig");
const coverage = @import("vopr_coverage.zig");
const assert = std.debug.assert;
const Window = gooey.internals.window.Window;
const Action = vopr.Action;
const bytes_max = 8;
const Buffer = gooey.TextBuffer(bytes_max);
const keys = [_][]const u8{ "alpha", "beta" };
const replacement = "replace";
const Command = enum { toggle_a, toggle_b, swap, trim, replace };

pub const App = gooey.App(State, render, .{
    .title = "Scoped mounts",
    .width = 480,
    .height = 400,
    .limits = gooey.ResourceLimits.nano,
});

const State = struct {
    drafts: [2]Buffer = .{ .init("alpha"), .{} },
    visible: [2]bool = .{ true, false },

    pub fn apply(self: *State, command: Command) void {
        switch (command) {
            .toggle_a => self.visible[0] = !self.visible[0],
            .toggle_b => self.visible[1] = !self.visible[1],
            .swap => std.mem.swap(bool, &self.visible[0], &self.visible[1]),
            .trim => {
                // A receives only ASCII. Exercise an overlapping front trim, even offscreen.
                const text = self.drafts[0].text();
                if (text.len > 0) self.drafts[0].set(text[1..]);
            },
            .replace => self.drafts[1].set(replacement),
        }
    }
};

const Counter = struct {
    taps: u32,

    fn init(self: *Counter) void {
        self.taps = 0;
    }

    pub fn tap(self: *Counter) void {
        self.taps += 1;
    }
};

fn render(cx: *gooey.Cx) void {
    const state = cx.state(State);
    inline for (std.enums.values(Command)) |command| {
        cx.render(components.Button{
            .label = @tagName(command),
            .on_click = cx.on(State.apply, .{ .arg = command }),
        });
    }
    for (keys, 0..) |key, index| {
        if (!state.visible[index]) continue;
        cx.render(components.TextInput{
            .key = key,
            .bind = state.drafts[index].binding(cx),
        });
    }
    if (state.visible[0]) {
        const counter = cx.retain(Counter, cx.id(.{ .name = "counter" }), .{
            .scope = cx.id(.{ .name = keys[0] }),
        }, Counter.init);
        cx.render(components.Button{
            .label = "tap",
            .on_click = cx.on(Counter.tap, .{ .entity = counter }),
        });
    }
}

const Draft = struct {
    bytes: [bytes_max]u8 = undefined,
    len: u32 = 0,
    visible: bool = false,
    mounted: bool = false,
    last_slot: ?u32 = null,

    fn text(self: *const Draft) []const u8 {
        assert(self.len <= bytes_max);
        return self.bytes[0..self.len];
    }
};

const Intent = union(enum) {
    command: Command,
    tap,
    focus: u32,
    insert: u32,
    move_left: u32,
    erase: u32,
};

pub const Model = struct {
    drafts: [2]Draft = .{ .{ .visible = true }, .{} },
    owners: [App.limits.text.input.count_max]?u32 = @splat(null),
    taps: u32 = 0,
    reset_pending: bool = false,
    focused: ?u32 = null,
    /// The focused draft's caret in bytes. A focus click puts it at the end.
    caret: u32 = 0,
    intent: Intent = .tap,
    pending: ?Action = null,
    counts: Stats = .{},

    pub const action_kinds: []const vopr.ActionKind = &.{
        .pointer, .key, .text, .tick_main, .present,
    };

    pub const Stats = struct {
        remounts: u32 = 0,
        foreign_reuses: u32 = 0,
        swaps: u32 = 0,
        trims: u32 = 0,
        replacements: u32 = 0,
        edits_a: u32 = 0,
        edits_b: u32 = 0,
        fills: u32 = 0,
        full_refusals: u32 = 0,
        inserts_inside: u32 = 0,
        moves_left: u32 = 0,
        erases: u32 = 0,
        erases_inside: u32 = 0,
        counter_resets: u32 = 0,

        pub fn format(self: *const Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            inline for (comptime std.meta.fieldNames(Stats), 0..) |name, index| {
                if (index != 0) try writer.writeAll(", ");
                try writer.print("{s}={d}", .{ name, @field(self, name) });
            }
        }
    };

    pub fn init(self: *Model) void {
        self.* = .{};
        @memcpy(self.drafts[0].bytes[0..5], "alpha");
        self.drafts[0].len = 5;
        assert(bytes_max <= App.limits.text.input.bytes_max);
        assert(self.pendingRoom() == 1);
    }

    pub fn stats(self: *const Model) Stats {
        return self.counts;
    }

    pub fn generateSettled(self: *Model, smith: *std.testing.Smith, win: *Window, _: u64) Action {
        assert(self.pending == null);
        assert(!win.awaiting_flip);
        const roll = vopr.choose(smith, 10, "mount transition");
        // Follow a focus click with an edit. After that keep rolls 0..4 available for
        // commands even when both inputs are visible, or focus can trap us at capacity.
        if (self.focused) |index| {
            if (self.intent == .focus or roll >= 6) return self.generateEdit(smith, index);
        }
        if (roll == 5 and self.drafts[0].visible) {
            self.intent = .tap;
            return click(win, "tap");
        }
        if (roll >= 6) {
            const index = vopr.choose(smith, 2, "draft");
            if (self.drafts[index].visible) {
                self.intent = .{ .focus = index };
                return click(win, keys[index]);
            }
        }
        const commands = std.enums.values(Command);
        const command = commands[roll % commands.len];
        self.intent = .{ .command = command };
        return click(win, @tagName(command));
    }

    fn generateEdit(self: *Model, smith: *std.testing.Smith, index: u32) Action {
        assert(self.focused == index);
        assert(self.drafts[index].visible);
        switch (vopr.choose(smith, 4, "edit")) {
            0 => {
                self.intent = .{ .move_left = index };
                return .{ .key = .{ .key = .left, .modifiers = .{} } };
            },
            1 => {
                self.intent = .{ .erase = index };
                return .{ .key = .{ .key = .delete, .modifiers = .{} } };
            },
            else => {
                self.intent = .{ .insert = index };
                const words = [_][]const u8{ "x", "12345678", "y", "é" };
                const choices: u32 = if (index == 0) 3 else 4;
                return .{ .text = words[vopr.choose(smith, choices, "insert")] };
            },
        }
    }

    pub fn pendingRoom(self: *const Model) u32 {
        return @intFromBool(self.pending == null);
    }

    pub fn queue(self: *Model, action: Action) void {
        assert(self.pending == null);
        switch (self.intent) {
            .insert => assert(action == .text),
            .move_left, .erase => assert(action == .key),
            .focus, .tap, .command => assert(action == .pointer),
        }
        self.pending = action;
    }

    pub fn beginDrain(self: *Model, win: *Window) void {
        assert(win.phase == .idle);
        if (self.pending) |action| {
            if (action == .text) assert(self.focused != null);
            if (action == .key) assert(self.focused != null);
        }
    }

    pub fn endDrain(self: *Model, win: *Window, published: bool) void {
        if (self.pending) |action| {
            self.pending = null;
            switch (self.intent) {
                .insert => |index| self.insert(index, action.text),
                .move_left => |index| self.moveLeft(index),
                .erase => |index| self.erase(index),
                .focus => |index| {
                    self.focused = index;
                    self.caret = self.drafts[index].len;
                },
                .tap => {
                    self.focused = null;
                    self.taps += 1;
                },
                .command => |command| self.apply(command),
            }
        }
        if (self.focused) |index| {
            if (win.focus != root_id(keys[index])) @panic("scoped_mounts: wrong editor focus");
        }
        if (published) self.check_build(win);
    }

    fn insert(self: *Model, index: u32, value: []const u8) void {
        assert(self.focused == index);
        assert(value.len > 0);
        const draft = &self.drafts[index];
        assert(self.caret <= draft.len);
        if (draft.len == bytes_max) {
            self.counts.full_refusals += 1;
            return;
        }
        // The only multi-byte input is a single scalar, never a mixed string.
        if (value[0] >= 128 and value.len > bytes_max - draft.len) return;
        const count: u32 = @intCast(@min(value.len, bytes_max - draft.len));
        const tail = draft.bytes[self.caret..draft.len];
        if (tail.len > 0) self.counts.inserts_inside += 1;
        std.mem.copyBackwards(u8, draft.bytes[self.caret + count ..][0..tail.len], tail);
        @memcpy(draft.bytes[self.caret..][0..count], value[0..count]);
        draft.len += count;
        self.caret += count;
        if (draft.len == bytes_max) self.counts.fills += 1;
        if (index == 0) self.counts.edits_a += 1 else self.counts.edits_b += 1;
    }

    fn moveLeft(self: *Model, index: u32) void {
        const start = self.previousStart(index);
        if (start < self.caret) self.counts.moves_left += 1;
        self.caret = start;
    }

    fn erase(self: *Model, index: u32) void {
        const start = self.previousStart(index);
        if (start == self.caret) return;
        const draft = &self.drafts[index];
        const tail = draft.bytes[self.caret..draft.len];
        if (tail.len > 0) self.counts.erases_inside += 1;
        std.mem.copyForwards(u8, draft.bytes[start..][0..tail.len], tail);
        draft.len -= self.caret - start;
        self.caret = start;
        self.counts.erases += 1;
    }

    /// The start of the character before the caret, or the caret at the start of the draft.
    fn previousStart(self: *const Model, index: u32) u32 {
        assert(self.focused == index);
        const text = self.drafts[index].text();
        assert(self.caret <= text.len);
        var start = self.caret;
        while (start > 0) {
            start -= 1;
            if (text[start] & 0xC0 != 0x80) break;
        }
        return start;
    }

    fn apply(self: *Model, command: Command) void {
        self.focused = null;
        const first = &self.drafts[0];
        const second = &self.drafts[1];
        switch (command) {
            .toggle_a => first.visible = !first.visible,
            .toggle_b => second.visible = !second.visible,
            .swap => if (first.visible != second.visible) {
                first.visible = !first.visible;
                second.visible = !second.visible;
                self.counts.swaps += 1;
            },
            .trim => if (first.len > 0) {
                std.mem.copyForwards(u8, &first.bytes, first.text()[1..]);
                first.len -= 1;
                self.counts.trims += 1;
            },
            .replace => {
                if (!std.mem.eql(u8, second.text(), replacement)) self.counts.replacements += 1;
                @memcpy(second.bytes[0..replacement.len], replacement);
                second.len = replacement.len;
            },
        }
    }

    fn check_build(self: *Model, win: *Window) void {
        const view = win.built();
        const slab = &win.inputs.slab;
        for (&self.drafts, keys, 0..) |*draft, key, index| {
            const id = root_id(key);
            const node = frame.findA11y(view, id);
            const slot = slab.find(id, gooey.internals.handler.typeId(gooey.InputEngine));
            if ((slot != null) != draft.visible) {
                std.debug.panic("scoped_mounts: {s} engine lifetime", .{key});
            }
            if ((node != null) != draft.visible) {
                std.debug.panic("scoped_mounts: {s} visibility", .{key});
            }
            if (!draft.visible) {
                draft.mounted = false;
                continue;
            }
            const shown = view.text(node.?.value) orelse "";
            if (!std.mem.eql(u8, shown, draft.text())) @panic("scoped_mounts: editor text");
            const previous = &self.owners[slot.?];
            if (previous.*) |owner| {
                if (owner != index) self.counts.foreign_reuses += 1;
            }
            previous.* = @intCast(index);
            if (!draft.mounted and draft.last_slot == slot and draft.len > 0) {
                self.counts.remounts += 1;
            }
            draft.last_slot = slot;
            draft.mounted = true;
        }
        const counter = win.retained.findConst(Counter, root_id("counter"));
        if (self.drafts[0].visible) {
            const live = counter orelse @panic("scoped_mounts: missing counter");
            if (live.taps != self.taps) @panic("scoped_mounts: counter value");
            if (self.reset_pending) self.counts.counter_resets += 1;
            self.reset_pending = false;
        } else {
            if (counter != null) @panic("scoped_mounts: counter survived unmount");
            if (self.taps > 0) self.reset_pending = true;
            self.taps = 0;
        }
    }

    pub fn check(self: *const Model, state: *const State, step: u64) void {
        for (&self.drafts, &state.drafts, state.visible, keys) |*expected, *buffer, shown, key| {
            const actual = buffer.text();
            const start = @intFromPtr(buffer);
            const address = @intFromPtr(actual.ptr);
            // TextBuffer.text asserts its length, so only the address can escape the owner.
            assert(actual.len <= bytes_max);
            if (address < start) {
                std.debug.panic("scoped_mounts: {s} before owner at step {d}", .{ key, step });
            }
            if (address - start > @sizeOf(Buffer) - actual.len) {
                std.debug.panic("scoped_mounts: {s} past owner at step {d}", .{ key, step });
            }
            if (expected.visible != shown) {
                std.debug.panic("scoped_mounts: {s} visibility at step {d}", .{ key, step });
            }
            if (!std.mem.eql(u8, expected.text(), actual)) {
                std.debug.panic("scoped_mounts: {s} at step {d}, expected '{s}', got '{s}'", .{
                    key, step, expected.text(), actual,
                });
            }
        }
    }
};

fn root_id(name: []const u8) gooey.ElementId {
    return gooey.ElementId.root.child(.{ .name = name });
}

fn click(win: *Window, name: []const u8) Action {
    const view = win.rendered();
    const index = frame.findHit(view, root_id(name)) orelse
        std.debug.panic("scoped_mounts: no control {s}", .{name});
    const bounds = view.hits[index].bounds;
    assert(bounds.width > 0);
    assert(bounds.height > 0);
    // Aim past all eight characters so the caret starts at the end, including on remount.
    return .{ .pointer = .{
        .kind = .click,
        .button = .left,
        .x = bounds.x + bounds.width * 0.8,
        .y = bounds.y + bounds.height / 2,
        .click_count = 1,
        .releases_held = false,
    } };
}

test "scoped_mounts fixed replay preserves drafts and resets scoped state" {
    const seed = coverage.seed(.scoped_mounts);
    const testing = std.testing;
    const result = try vopr.runSeed(.scoped_mounts, testing.allocator, testing.io, seed, false);
    try coverage.check(.scoped_mounts, seed, &result.stats);
}
