//! A VOPR workload for app-driven mounts. Buttons hide and show two bound `TextInput`s,
//! swap them in one build so the shown input reclaims the slot the hidden one just
//! released, trim a draft's spaces through its binding, and hide a panel whose counter is
//! retained with `.scope` lifetime. Random typing, clicks, and frames still in flight
//! interleave with every change, so input lands on frames that show swept widgets.
//!
//! After every step the model checks where each draft points: outside every text pool, or
//! into the live engine of its own input. A draft that points into a released slot, or into
//! a slot another input now owns, reads bytes it does not own.
//!
//! Two drafts reserve twice the input and preedit byte limits, plus one action payload.
//! Each drain scans at most two documents, with two slab lookups before dispatch and two
//! on publication. Track one previous owner per input slot. No runtime allocations.
const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");
const vopr = @import("vopr.zig");
const invariants = @import("vopr_invariants.zig");

const assert = std.debug.assert;

const internals = gooey.internals;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Window = internals.window.Window;
const InputEngine = internals.text_engine.InputEngine;
const Action = vopr.Action;
const Button = components.Button;
const TextInput = components.TextInput;

pub const App = gooey.App(State, render, .{
    .keymap = gooey.keymaps.text_default,
    .title = "Scoped mounts",
    .width = 520,
    .height = 240,
    .limits = .small,
});

const input_a_key = "draft-a";
const input_b_key = "draft-b";
const panel_key = "panel";
const root_id = gooey.ElementId.root.child(.{ .name = "mounts" });
const ids = [_]gooey.ElementId{
    root_id.child(.{ .name = input_a_key }),
    root_id.child(.{ .name = input_b_key }),
};
const initial_values = [_][]const u8{ " alpha ", " beta " };

comptime {
    // Both inputs can be shown at once, plus one slot of slack for a swap's reclaim.
    assert(App.limits.text.input.count_max >= 2);
}

pub const State = struct {
    a_shown: bool = true,
    b_shown: bool = false,
    panel_shown: bool = true,
    a_draft: []const u8 = "",
    b_draft: []const u8 = "",
    trims: u32 = 0,
    replacements: u32 = 0,

    pub fn toggleA(self: *State) void {
        self.a_shown = !self.a_shown;
    }

    pub fn toggleB(self: *State) void {
        self.b_shown = !self.b_shown;
    }

    /// Hides the shown input and shows the hidden one in the same build. The sweep that
    /// releases one slot runs after the build that claims the other, so the claim takes
    /// the slot released by the previous build, which is usually the other input's.
    pub fn swap(self: *State) void {
        self.a_shown = !self.a_shown;
        self.b_shown = !self.b_shown;
    }

    pub fn replace(self: *State) void {
        self.a_draft = initial_values[0];
        self.b_draft = initial_values[1];
        self.replacements += 1;
    }

    /// Writes a subslice of the bound text back through the binding, as an app trimming
    /// whitespace before it validates a field does.
    pub fn trim(self: *State) void {
        self.a_draft = std.mem.trim(u8, self.a_draft, " ");
        self.b_draft = std.mem.trim(u8, self.b_draft, " ");
        self.trims += 1;
    }

    pub fn togglePanel(self: *State) void {
        self.panel_shown = !self.panel_shown;
    }
};

/// Retained with `.scope` lifetime, so its slot is swept in the build that hides it, while
/// the frame on screen can still route a click to it.
pub const Counter = struct {
    presses: u32,

    fn init(self: *Counter) void {
        self.presses = 0;
    }

    pub fn press(self: *Counter) void {
        assert(self.presses < std.math.maxInt(u32));
        self.presses += 1;
    }
};

const Panel = struct {
    pub fn render(_: Panel, cx: *Cx) void {
        const id = cx.id(.{ .name = panel_key });
        const handle = cx.retain(Counter, id, .{ .scope = id }, Counter.init);
        const counter = cx.get(Counter, handle);
        cx.render(ui.box(.{ .key = .{ .name = panel_key }, .style = .{ .gap = 4 } }, .{
            ui.text(cx.fmt("{d} presses", .{counter.presses}), .{ .size = 11 }),
            Button{
                .label = "Press",
                .size = .small,
                .on_click = cx.on(Counter.press, .{ .entity = handle }),
            },
        }));
    }
};

pub fn render(cx: *Cx) void {
    const state = cx.state(State);
    cx.render(ui.box(.{
        .key = .{ .name = "mounts" },
        .style = .{ .padding = .all(12), .gap = 8 },
    }, .{
        ui.row(.{ .gap = 6 }, .{
            Button{ .label = "Toggle A", .size = .small, .on_click = cx.on(State.toggleA, .{}) },
            Button{ .label = "Toggle B", .size = .small, .on_click = cx.on(State.toggleB, .{}) },
            Button{ .label = "Swap", .size = .small, .on_click = cx.on(State.swap, .{}) },
            Button{ .label = "Trim", .size = .small, .on_click = cx.on(State.trim, .{}) },
            Button{ .label = "Replace", .size = .small, .on_click = cx.on(State.replace, .{}) },
            Button{
                .label = "Toggle panel",
                .size = .small,
                .on_click = cx.on(State.togglePanel, .{}),
            },
        }),
        if (state.a_shown) TextInput{ .key = input_a_key, .bind = &state.a_draft } else null,
        if (state.b_shown) TextInput{ .key = input_b_key, .bind = &state.b_draft } else null,
        if (state.panel_shown) Panel{} else null,
    }));
}

const Range = gooey.input.events.TextEditEvent.Range;
const capacity = App.limits.text.input.bytes_max;

fn find_slot(window: *const Window, id: gooey.ElementId) ?u32 {
    return window.inputs.slab.find(id, internals.handler.typeId(InputEngine));
}

// Sample selection before dispatch, but never copy expected text from the binding.
const Draft = struct {
    bytes: [capacity]u8 = undefined,
    len: u32 = 0,
    mounted: bool = false,
    seen: bool = false,
    selection: Range = .{ .start = 0, .end = 0 },
    preedit: [App.limits.text.preedit_bytes_max]u8 = undefined,
    preedit_len: u32 = 0,

    fn text(self: *const Draft) []const u8 {
        assert(self.len <= capacity);
        return self.bytes[0..self.len];
    }

    fn replace(self: *Draft, range: Range, value: []const u8) void {
        assert(range.start <= range.end);
        assert(range.end <= self.len);
        const prefix = self.text()[0..range.start];
        const suffix = self.text()[range.end..];
        // The fixture generates single-line UTF-8. Count scalars independently of Gooey.
        const used = scalar_count(prefix) + scalar_count(suffix);
        var room = internals.text_engine.line_codepoint_count_max - used;
        const view = std.unicode.Utf8View.init(value) catch @panic("invalid VOPR input");
        var iterator = view.iterator();
        var kept: u32 = 0;
        while (kept < value.len and room > 0) : (room -= 1) {
            const scalar = iterator.nextCodepointSlice().?;
            if (prefix.len + suffix.len + kept + scalar.len > capacity) break;
            kept += @intCast(scalar.len);
        }
        const tail = range.start + kept;
        @memmove(self.bytes[tail..][0..suffix.len], suffix);
        @memcpy(self.bytes[range.start..tail], value[0..kept]);
        self.len = @intCast(tail + suffix.len);
        self.preedit_len = 0;
        assert(std.unicode.utf8ValidateSlice(self.text()));
    }

    fn scalar_count(bytes: []const u8) u32 {
        assert(bytes.len <= capacity);
        const count = std.unicode.utf8CountCodepoints(bytes) catch @panic("invalid UTF-8 range");
        return @intCast(count);
    }

    fn snapshot(self: *Draft, engine: *const InputEngine) void {
        self.selection = .{ .start = engine.selectionStart(), .end = engine.selectionEnd() };
        self.preedit_len = 0;
        if (!std.mem.eql(u8, engine.text(), self.text())) {
            // An application replacement awaiting sync clamps both endpoints.
            self.selection.start = self.clamp(self.selection.start);
            self.selection.end = self.clamp(self.selection.end);
            return;
        }
        const preedit = engine.preeditText();
        assert(preedit.len <= self.preedit.len);
        @memcpy(self.preedit[0..preedit.len], preedit);
        self.preedit_len = @intCast(preedit.len);
    }

    fn clamp(self: *const Draft, offset: u32) u32 {
        var end = @min(offset, self.len);
        while (end > 0 and end < self.len and self.bytes[end] & 0xc0 == 0x80) end -= 1;
        return end;
    }
};

pub const ScopedMountsModel = struct {
    window: ?*const Window,
    counts: Stats,
    drafts: [ids.len]Draft,
    owners: [App.limits.text.input.count_max]gooey.ElementId,
    pending: ?Action,
    pending_text: [vopr.text_bytes_action_max]u8,
    published: bool,
    trims: u32,
    replacements: u32,
    focus_before: gooey.ElementId,

    // Navigation changes the next selection. The text-area model covers keymap history.
    pub const key_choices: []const gooey.input.KeyCode = &.{ .tab, .left, .right, .home, .end };

    pub const action_kinds: []const vopr.ActionKind = &.{
        .pointer, .key,       .text, .compose, .wait_ns, .tick_main, .present,
        .command, .text_edit, .a11y, .query,
    };

    pub const Stats = struct {
        nonempty_unmounts: u32 = 0,
        focused_unmounts: u32 = 0,
        remounts: u32 = 0,
        owner_changes: u32 = 0,
        front_trims: u32 = 0,
        replacements: u32 = 0,
        in_flight_drains: u32 = 0,
        in_flight_queries: u32 = 0,
        stale_edits: u32 = 0,
        native_edits: u32 = 0,
        composing_commands: u32 = 0,
        accessibility_drains: u32 = 0,

        pub fn format(self: Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            inline for (comptime std.meta.fieldNames(Stats)) |field| {
                try writer.print("{s}={d} ", .{ field, @field(self, field) });
            }
        }
    };

    pub fn init(self: *ScopedMountsModel) void {
        self.window = null;
        self.counts = .{};
        self.drafts = @splat(.{});
        self.owners = @splat(.root);
        self.pending = null;
        self.pending_text = undefined;
        self.published = false;
        self.trims = 0;
        self.replacements = 0;
        self.focus_before = .root;
    }

    pub fn attach(self: *ScopedMountsModel, window: *const Window) void {
        assert(self.window == null);
        self.window = window;
    }

    pub fn stats(self: *const ScopedMountsModel) Stats {
        assert(self.window != null);
        return self.counts;
    }

    // One logical input per drain gives each edit a known pre-dispatch selection.
    // Multiple drains can still run against a frame awaiting presentation.
    pub fn pendingRoom(self: *const ScopedMountsModel) u32 {
        return @intFromBool(self.pending == null);
    }

    pub fn queue(self: *ScopedMountsModel, action: Action) void {
        assert(action != .tick_main);
        assert(action != .present);
        assert(self.pending == null);
        // Keep our own copy before the platform queue lowers the input and copies bytes.
        self.pending = action;
        switch (self.pending.?) {
            .text, .compose => |*value| value.* = self.copy_text(value.*),
            .text_edit => |*edit| {
                if (edit.replacement) |value| edit.replacement = self.copy_text(value);
            },
            else => {},
        }
    }

    fn copy_text(self: *ScopedMountsModel, value: []const u8) []const u8 {
        assert(value.len <= self.pending_text.len);
        assert(std.unicode.utf8ValidateSlice(value));
        @memcpy(self.pending_text[0..value.len], value);
        return self.pending_text[0..value.len];
    }

    pub fn checkQuery(self: *ScopedMountsModel, query: *const internals.router.Query) void {
        const window = self.window.?;
        assert(window.phase == .idle);
        const document = query.imeDocument();
        const claims = query.actionClaims(internals.actions.copy);
        if (document) |doc| {
            assert(doc.owner == window.focus);
            assert(doc.selection.start <= doc.selection.end);
            assert(doc.selection.end <= doc.bytes.len);
            if (!window.render_requested) {
                const selected = doc.selection.start != doc.selection.end;
                assert(claims == (selected and doc.preedit.len == 0));
            }
            if (window.awaiting_flip) self.counts.in_flight_queries += 1;
        } else assert(!claims);
    }

    pub fn beginDrain(self: *ScopedMountsModel, window: *Window) void {
        assert(window.phase == .idle);
        assert(!self.published);
        self.focus_before = window.focus;
        if (self.pending) |action| {
            if (window.frame_in_flight.load(.acquire)) self.counts.in_flight_drains += 1;
            if (action == .a11y) self.counts.accessibility_drains += 1;
        }
        for (&self.drafts, ids) |*draft, id| {
            const slot = find_slot(window, id) orelse continue;
            const engine: *const InputEngine = @ptrCast(window.inputs.slab.slotBytes(slot).ptr);
            draft.snapshot(engine);
            if (id != window.focus) continue;
            const action = self.pending orelse continue;
            switch (action) {
                .command => {
                    if (draft.preedit_len > 0) self.counts.composing_commands += 1;
                },
                .text => |text| draft.replace(draft.selection, text),
                .text_edit => |edit| {
                    if (edit.owner != id) continue;
                    if (edit.revision != engine.revision) {
                        self.counts.stale_edits += 1;
                        continue;
                    }
                    if (!std.mem.eql(u8, draft.text(), engine.text())) continue;
                    draft.preedit_len = 0;
                    if (edit.replacement) |value| {
                        draft.replace(edit.range, value);
                        self.counts.native_edits += 1;
                    }
                },
                else => {},
            }
        }
    }

    pub fn endDrain(self: *ScopedMountsModel, window: *Window, published: bool) void {
        assert(window.phase == .idle);
        if (published) assert(window.frame_in_flight.load(.acquire));
        self.pending = null;
        self.published = published;
    }

    pub fn check(self: *ScopedMountsModel, state: *const State, step: u64) void {
        const window = self.window orelse unreachable;
        checkDraft(window, &state.a_draft, "A", step);
        checkDraft(window, &state.b_draft, "B", step);
        const values = [_][]const u8{ state.a_draft, state.b_draft };
        const shown = [_]bool{ state.a_shown, state.b_shown };
        for (&self.drafts, ids, 0..) |*draft, id, i| {
            if (state.replacements != self.replacements) {
                if (!std.mem.eql(u8, draft.text(), initial_values[i])) {
                    draft.replace(.{ .start = 0, .end = draft.len }, initial_values[i]);
                    self.counts.replacements += 1;
                }
            }
            if (state.trims != self.trims) {
                var start: u32 = 0;
                var end = draft.len;
                while (start < end and draft.bytes[start] == ' ') start += 1;
                while (end > start and draft.bytes[end - 1] == ' ') end -= 1;
                if (start > 0) self.counts.front_trims += 1;
                if (end - start != draft.len) {
                    @memmove(draft.bytes[0 .. end - start], draft.bytes[start..end]);
                    draft.len = end - start;
                    draft.preedit_len = 0;
                }
            }
            if (self.published) {
                const slot = find_slot(window, id);
                assert((slot != null) == shown[i]);
                const removed = draft.mounted and slot == null;
                self.observe_mount(draft, id, slot);
                // #360 is undecided. Only the departing field may clear on release.
                // checkDraft above still rejects a binding into retired storage.
                if (removed and values[i].len == 0) draft.len = 0;
                if (draft.mounted and window.focus != id and draft.preedit_len > 0) {
                    draft.replace(draft.selection, draft.preedit[0..draft.preedit_len]);
                }
                if (slot) |index| {
                    const bytes = window.inputs.slab.slotBytes(index);
                    const engine: *const InputEngine = @ptrCast(bytes.ptr);
                    assert(std.mem.eql(u8, draft.text(), engine.text()));
                }
            }
            if (!std.mem.eql(u8, draft.text(), values[i])) {
                std.debug.panic("vopr scoped_mounts step {d} draft {d}: expected {s}, got {s}", .{
                    step, i, draft.text(), values[i],
                });
            }
        }
        self.published = false;
        self.trims = state.trims;
        self.replacements = state.replacements;
    }

    fn observe_mount(
        self: *ScopedMountsModel,
        draft: *Draft,
        id: gooey.ElementId,
        slot: ?u32,
    ) void {
        if (slot) |index| {
            assert(index < self.owners.len);
            if (!draft.mounted and draft.seen) self.counts.remounts += 1;
            draft.seen = true;
            const previous = self.owners[index];
            if (previous != .root and previous != id) self.counts.owner_changes += 1;
            self.owners[index] = id;
        } else if (draft.mounted) {
            if (draft.len > 0) self.counts.nonempty_unmounts += 1;
            if (self.focus_before == id) self.counts.focused_unmounts += 1;
            draft.preedit_len = 0;
        }
        draft.mounted = slot != null;
    }
};

/// A draft is app-owned or static bytes, or the live text of the engine bound to it.
/// Anything else reads storage the draft does not own: a released slot, or the text of an
/// input bound to another field.
fn checkDraft(
    window: *const Window,
    binding: *const []const u8,
    comptime name: []const u8,
    step: u64,
) void {
    const draft = binding.*;
    switch (invariants.boundText(window, draft)) {
        .outside => {},
        .live => |live| {
            assert(live.kind == .input);
            const bytes = window.inputs.slab.slotBytes(live.slot);
            const engine: *const InputEngine = @ptrCast(bytes.ptr);
            if (engine.bind) |bound| {
                if (@intFromPtr(bound) == @intFromPtr(binding)) return;
            }
            std.debug.panic("vopr scoped_mounts: after step {d} draft " ++ name ++
                " (\"{s}\") points into input slot {d}, whose engine ({x}) is bound to " ++
                "another field", .{ step, draft, live.slot, @backingInt(live.id) });
        },
        .released => |released| std.debug.panic("vopr scoped_mounts: after step {d} " ++
            "draft " ++ name ++ " ({d} bytes) points into released {t} slot {d}", .{
            step, draft.len, released.kind, released.slot,
        }),
    }
}
