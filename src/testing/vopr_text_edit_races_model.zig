//! One native snapshot can outlive a focus change, a frame or its engine slot. Keep
//! only scalar metadata and static replacements, never a slice into the queried engine.
//! Two fields of at most six bytes, one queued event, two slab lookups per check and
//! at most one bounded accessibility scan per action. No runtime allocation or I/O.
const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");
const vopr = @import("vopr.zig");
const assert = std.debug.assert;
const Window = gooey.internals.window.Window;
const Action = vopr.Action;
const Edit = gooey.input.events.TextEditEvent;
const Smith = std.testing.Smith;
const Id = gooey.ElementId;
const ids = [_]Id{ Id.root.child(.{ .name = "a" }), Id.root.child(.{ .name = "b" }) };
const values = [_][]const u8{ "aéz", "b💡y" };
const preedit = "候";
const draft_bytes_max: u32 = 16;

comptime {
    for (values) |value| assert(value.len <= draft_bytes_max);
}

pub const App = gooey.App(State, render, .{
    .title = "Native edits",
    .width = 320,
    .height = 200,
    .limits = .small,
});

// The empty frame lets B claim A's released slot. The app discards a closing draft, so
// each field starts empty when it mounts again.
const Phase = enum {
    both,
    a,
    empty,
    b,

    fn next(self: Phase) Phase {
        return switch (self) {
            .both => .a,
            .a => .empty,
            .empty => .b,
            .b => .both,
        };
    }

    fn shown(self: Phase, index: usize) bool {
        assert(index < ids.len);
        return self == .both or self == (if (index == 0) Phase.a else Phase.b);
    }
};

const State = struct {
    phase: Phase = .both,
    drafts: [2]gooey.TextBuffer(draft_bytes_max) = .{ .{}, .{} },

    pub fn advance(self: *State) void {
        self.phase = self.phase.next();
        for (&self.drafts, 0..) |*draft, i| {
            if (!self.phase.shown(i)) draft.clear();
        }
    }
};

fn render(cx: *gooey.Cx) void {
    const state = cx.state(State);
    cx.render(components.Button{ .label = "Next", .on_click = cx.on(State.advance, .{}) });
    inline for (.{ "a", "b" }, 0..) |key, i| {
        if (state.phase.shown(i)) {
            cx.render(components.TextInput{ .key = key, .bind = state.drafts[i].binding(cx) });
        }
    }
}

const Field = struct {
    text: []const u8 = "",
    // Each mount starts its own revision range. The first check after a mount learns it.
    revision: ?u64 = null,
    selection: Edit.Range = .{ .start = 0, .end = 0 },
    composing: bool = false,

    fn check(self: *const Field, engine: *const gooey.InputEngine) void {
        assert(std.mem.eql(u8, self.text, engine.text()));
        assert(self.revision.? == engine.revision);
        assert(self.selection.start == engine.selectionStart());
        assert(self.selection.end == engine.selectionEnd());
        assert(std.mem.eql(u8, if (self.composing) preedit else "", engine.preeditText()));
    }
};

const Mirror = struct { edit: Edit, slot: u32 };

fn slot(window: *const Window, id: Id) ?u32 {
    return window.inputs.slab.find(id, gooey.internals.handler.typeId(gooey.InputEngine));
}

fn index_of(id: Id) usize {
    assert(id == ids[0] or id == ids[1]);
    return @intFromBool(id == ids[1]);
}

pub const Model = struct {
    window: *const Window,
    phase: Phase,
    fields: [2]Field,
    mirror: ?Mirror,
    pending: ?Action,
    counts: Stats,

    pub const action_kinds: []const vopr.ActionKind = &.{
        .a11y, .query, .compose, .text_edit, .tick_main, .present,
    };

    pub const Stats = struct {
        accepted: u32 = 0,
        stale: u32 = 0,
        unfocused: u32 = 0,
        swept: u32 = 0,
        reused: u32 = 0,
        split_start: u32 = 0,
        split_end: u32 = 0,
        past_end: u32 = 0,
        selections: u32 = 0,
        deletions: u32 = 0,
        composing: u32 = 0,
        in_flight: u32 = 0,

        pub fn format(self: *const Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            inline for (comptime std.meta.fieldNames(Stats)) |name| {
                try writer.print("{s}={d} ", .{ name, @field(self, name) });
            }
        }
    };

    pub fn init(self: *Model) void {
        self.window = undefined;
        self.phase = .both;
        self.fields = @splat(.{});
        self.mirror = null;
        self.pending = null;
        self.counts = .{};
    }

    pub fn attach(self: *Model, window: *const Window) void {
        self.window = window;
    }

    pub fn stats(self: *const Model) Stats {
        assert(self.counts.reused <= self.counts.swept);
        return self.counts;
    }

    pub fn pendingRoom(self: *const Model) u32 {
        return @intFromBool(self.pending == null);
    }

    pub fn queue(self: *Model, action: Action) void {
        assert(self.pending == null);
        assert(action == .a11y or action == .compose or action == .text_edit);
        self.pending = action;
    }

    pub fn checkQuery(self: *Model, query: *const gooey.internals.router.Query) void {
        const doc = query.imeDocument().?;
        assert(doc.owner == self.window.focus);
        const field = &self.fields[index_of(doc.owner)];
        assert(std.mem.eql(u8, doc.bytes, field.text));
        assert(doc.revision == field.revision.?);
        assert(std.meta.eql(doc.selection, field.selection));
        // Autocorrect replaces this whole word, even if the caret later moves.
        self.mirror = .{ .slot = slot(self.window, doc.owner).?, .edit = .{
            .owner = doc.owner,
            .revision = doc.revision,
            .range = .{ .start = 0, .end = @intCast(doc.bytes.len) },
            .replacement = values[@intFromBool(std.mem.eql(u8, doc.bytes, values[0]))],
        } };
    }

    pub fn generate_in_flight(self: *const Model, smith: *Smith) Action {
        if (self.pending != null) return .tick_main;
        const saved = self.mirror orelse return .present;
        if (vopr.choose(smith, 4, "edit before flip") == 0) return .{ .text_edit = saved.edit };
        return .present;
    }

    pub fn generateSettled(self: *const Model, smith: *Smith, window: *Window, _: u64) Action {
        assert(self.pending == null);
        assert(!window.awaiting_flip);
        if (self.phase == .empty) return advance(window);
        if (window.focus != ids[0] and window.focus != ids[1]) {
            const i = switch (self.phase) {
                .both => vopr.choose(smith, 2, "field"),
                .a => 0,
                .b => 1,
                .empty => unreachable,
            };
            return focus(ids[i]);
        }
        const i = index_of(window.focus);
        const field = &self.fields[i];
        const saved = self.mirror orelse return .query;
        if (saved.edit.owner != window.focus) {
            if (vopr.choose(smith, 2, "new mirror") == 0) return .query;
            return .{ .text_edit = saved.edit };
        }
        const choice = vopr.choose(smith, 12, "native edit race");
        if (choice == 0) return .query;
        if (!field.composing) {
            if (choice == 1) return advance(window);
            if (choice == 2 and self.phase == .both) return focus(ids[1 - i]);
            if (choice == 3) return .{ .compose = preedit };
        }
        var edit = saved.edit;
        if (edit.revision == field.revision.?) {
            // Both words have one ASCII byte before a multibyte scalar.
            switch (choice) {
                4 => edit.range.end += 1,
                5 => if (field.text.len > 0) {
                    edit.range.start = 2;
                },
                6 => if (field.text.len > 0) {
                    edit.range.end = 2;
                },
                7 => if (field.text.len > 0) {
                    edit.replacement = null;
                },
                8 => if (field.text.len > 0) {
                    edit.replacement = "";
                },
                else => {},
            }
        } else if (choice < 8) return .query;
        return .{ .text_edit = edit };
    }

    fn focus(id: Id) Action {
        return .{ .a11y = .{ .id = @backingInt(id), .action = .focus } };
    }

    fn advance(window: *const Window) Action {
        const frame = window.rendered();
        for (frame.a11y[0..frame.a11y_count]) |node| {
            const label = frame.text(node.name) orelse continue;
            if (std.mem.eql(u8, label, "Next")) {
                return .{ .a11y = .{ .id = @backingInt(node.id), .action = .press } };
            }
        }
        unreachable;
    }

    pub fn beginDrain(self: *Model, window: *Window) void {
        assert(window.phase == .idle);
        const action = self.pending orelse return;
        switch (action) {
            .a11y => |request| if (request.action == .press) {
                self.phase = self.phase.next();
                for (&self.fields, 0..) |*field, i| {
                    if (!self.phase.shown(i)) field.* = .{};
                }
            },
            .compose => self.fields[index_of(window.focus)].composing = true,
            .text_edit => |*edit| self.apply(edit),
            else => unreachable,
        }
    }

    fn apply(self: *Model, edit: *const Edit) void {
        const i = index_of(edit.owner);
        const field = &self.fields[i];
        if (self.window.frame_in_flight.load(.acquire)) self.counts.in_flight += 1;
        if (!self.phase.shown(i)) {
            self.counts.swept += 1;
            // B now edits through A's released slot. Owner, focus and range could all
            // line up, so the revision range must be what keeps A's edit away from B.
            const other = &self.fields[1 - i];
            if (self.window.focus != ids[1 - i]) return;
            if (slot(self.window, ids[1 - i]) == self.mirror.?.slot) {
                assert(other.revision.? != edit.revision);
                self.counts.reused += 1;
            }
            return;
        }
        if (self.window.focus != edit.owner) {
            self.counts.unfocused += 1;
            return;
        }
        if (field.revision.? != edit.revision) {
            self.counts.stale += 1;
            return;
        }
        const range = edit.range;
        assert(range.start <= range.end);
        if (range.end > field.text.len) {
            self.counts.past_end += 1;
            return;
        }
        if (!std.unicode.utf8ValidateSlice(field.text[0..range.start])) {
            self.counts.split_start += 1;
            return;
        }
        if (!std.unicode.utf8ValidateSlice(field.text[range.end..])) {
            self.counts.split_end += 1;
            return;
        }
        assert(range.start == 0);
        assert(range.end == field.text.len);
        if (field.composing) self.counts.composing += 1;
        field.composing = false;
        if (edit.replacement) |value| {
            field.text = value;
            field.revision = field.revision.? + 1;
            const end: u32 = @intCast(value.len);
            field.selection = .{ .start = end, .end = end };
            if (end == 0) self.counts.deletions += 1;
            self.counts.accepted += 1;
        } else {
            field.selection = range;
            self.counts.selections += 1;
        }
    }

    pub fn endDrain(self: *Model, window: *Window, published: bool) void {
        assert(window.phase == .idle);
        if (published) assert(window.awaiting_flip);
        if (self.pending) |action| {
            if (action == .a11y and action.a11y.action == .focus) {
                assert(@backingInt(window.focus) == action.a11y.id);
            }
        }
        self.pending = null;
    }

    pub fn check(self: *Model, state: *const State, step: u64) void {
        assert(state.phase == self.phase);
        for (&self.fields, ids, 0..) |*field, id, i| {
            if (!std.mem.eql(u8, field.text, state.drafts[i].text())) {
                std.debug.panic("native edit step {d} field {d}: expected {s}, got {s}", .{
                    step, i, field.text, state.drafts[i].text(),
                });
            }
            const index = slot(self.window, id);
            assert((index != null) == self.phase.shown(i));
            const live = index orelse continue;
            const engine: *const gooey.InputEngine = @ptrCast(
                self.window.inputs.slab.slotBytes(live).ptr,
            );
            if (field.revision == null) field.revision = engine.revision;
            field.check(engine);
        }
    }
};
