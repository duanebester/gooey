const std = @import("std");
const gooey = @import("gooey");
const text_area = @import("text_area_example");
const vopr = @import("vopr.zig");
const vopr_events = @import("vopr_events.zig");
const vopr_frame = @import("vopr_frame.zig");
const build_checks = @import("vopr_text_area_checks.zig");

const assert = std.debug.assert;

const internals = gooey.internals;
const records = internals.records;
const input = gooey.input;
const Window = internals.window.Window;
const ElementId = records.ElementId;
const AreaEngine = internals.text_engine.AreaEngine;
const Action = vopr.Action;
const Point = vopr_events.Point;
const hitIndex = vopr_frame.hitIndex;
const findA11y = vopr_frame.findA11y;
const findHit = vopr_frame.findHit;

const app_limits = text_area.limits;
const bytes_max: u32 = app_limits.text.area.bytes_max;
const clipboard_bytes_max: u32 = @max(app_limits.text.input.bytes_max, bytes_max);
const preedit_bytes_max: u32 = app_limits.text.preedit_bytes_max;
const line_codepoint_count_max: u32 = internals.limits.run_codepoint_count_max;
const pending_count_max: u32 = app_limits.events.queue_count_max;
const pending_text_bytes_max: u32 = app_limits.events.text_bytes_max;
const press_path_len_max: u32 = internals.window.box_depth_ceiling;
const history_text_count_max: u32 = 8192;

const long_word = "Pneumonoultramicroscopic";

pub const clipboard_seed = "Pasted line one\n\tpasted, indented\n" ++ long_word ++ "\nend";

comptime {
    assert(clipboard_seed.len <= clipboard_bytes_max);
    assert(bytes_max == text_area.notes_bytes_max);
}

pub const TextAreaModel = struct {
    field: Field,
    mac: bool,
    key_down: ?input.KeyCode,
    focus: ElementId,
    press_path: [press_path_len_max]ElementId,
    press_len: u32,
    capture_button: ?input.MouseButton,
    dragging: bool,
    click_pending: bool,
    assigned: ?[]const u8,
    /// A Copy the model could not predict may or may not have synced `assigned`.
    assignment_unsure: bool,
    platform: Clip,
    clipboard: Clip,
    clipboard_known: bool,
    history: HistoryTexts,
    moved: bool,
    undone: bool,
    pending: [pending_count_max]Action,
    pending_on_scrollbar: [pending_count_max]bool,
    pending_count: u32,
    pending_text: [pending_text_bytes_max]u8,
    pending_text_len: u32,
    revision_before: u64,
    counts: Stats,
    step_last: u64,

    pub const action_kinds: []const vopr.ActionKind = &.{
        .pointer, .key,       .text,    .compose, .scroll,
        .wait_ns, .tick_main, .present, .resize,  .cancel,
    };

    pub const key_choices: []const input.KeyCode = &.{
        .up,     .down,           .up,        .down,      .up,     .down,
        .home,   .end,            .page_up,   .page_down, .left,   .right,
        .delete, .forward_delete, .@"return", .tab,       .escape, .space,
        .a,      .c,              .x,         .v,         .z,
    };

    pub const text_alphabet: []const []const u8 = &.{
        "a",        "b", "Z", "1", " ", "\u{e9}", "\n", "\t", long_word,
        "漢",
        "🦎",
        "e\u{301}",
        "👩\u{200d}💻",
    };

    pub const Stats = struct {
        native_edits: u32 = 0,
        stale_edits: u32 = 0,
        native_commands: u32 = 0,
        composing_commands: u32 = 0,
        pending_queries: u32 = 0,
        unicode_inputs: u32 = 0,
        ime_updates: u32 = 0,
        ime_commits: u32 = 0,
        ime_cancels: u32 = 0,
        repeats: u32 = 0,
        held_losses: u32 = 0,
        mac_shortcuts: u32 = 0,
        capture_releases: u32 = 0,
        newlines: u32,
        vertical_moves: u32,
        columns_remembered: u32,
        line_cuts: u32,
        joins_refused: u32,
        multiline_pastes: u32,
        commits_on_blur: u32,
        undos: u32,
        undos_checked: u32,
        resizes_selecting: u32,
        resizes_composing: u32,
        lines_max: u32,
        checks: build_checks.Counts,

        const zero: Stats = .{
            .newlines = 0,
            .vertical_moves = 0,
            .columns_remembered = 0,
            .line_cuts = 0,
            .joins_refused = 0,
            .multiline_pastes = 0,
            .commits_on_blur = 0,
            .undos = 0,
            .undos_checked = 0,
            .resizes_selecting = 0,
            .resizes_composing = 0,
            .lines_max = 0,
            .checks = .zero,
        };

        pub fn format(self: Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("native: {d} edits, {d} stale, {d} commands ({d} composing), " ++
                "{d} queries awaiting flip; ", .{
                self.native_edits,       self.stale_edits,     self.native_commands,
                self.composing_commands, self.pending_queries,
            });
            try writer.print("{d} Unicode inputs, IME {d} updates, {d} commits, {d} cancels, " ++
                "{d} repeats, {d} held losses, {d} Mac shortcuts, {d} capture releases; ", .{
                self.unicode_inputs, self.ime_updates, self.ime_commits,   self.ime_cancels,
                self.repeats,        self.held_losses, self.mac_shortcuts, self.capture_releases,
            });
            try writer.print("{d} newlines, {d} vertical moves ({d} remembered a column), " ++
                "{d} line cuts, {d} joins refused, {d} multi-line pastes, {d} commits on " ++
                "blur, {d} undos ({d} checked), resizes {d} selecting and {d} composing, " ++
                "{d} lines at most; {f}", .{
                self.newlines,          self.vertical_moves,    self.columns_remembered,
                self.line_cuts,         self.joins_refused,     self.multiline_pastes,
                self.commits_on_blur,   self.undos,             self.undos_checked,
                self.resizes_selecting, self.resizes_composing, self.lines_max,
                self.checks,
            });
        }
    };

    const Field = struct {
        bytes: [bytes_max]u8,
        len: u32,
        cursor: u32,
        anchor: u32,
        preferred_column: ?u32,
        preedit: [preedit_bytes_max]u8,
        preedit_len: u32,
        preedit_known: bool,
        text_known: bool,
        caret_known: bool,

        fn text(self: *const Field) []const u8 {
            assert(self.len <= bytes_max);
            return self.bytes[0..self.len];
        }

        fn selectionStart(self: *const Field) u32 {
            return @min(self.cursor, self.anchor);
        }

        fn selectionEnd(self: *const Field) u32 {
            return @max(self.cursor, self.anchor);
        }

        fn known(self: *const Field) bool {
            return self.text_known and self.caret_known;
        }
    };

    const Clip = struct {
        bytes: [clipboard_bytes_max]u8,
        len: u32,

        fn text(self: *const Clip) []const u8 {
            assert(self.len <= clipboard_bytes_max);
            return self.bytes[0..self.len];
        }

        fn set(self: *Clip, value: []const u8) void {
            const kept = prefixFitting(value, clipboard_bytes_max);
            @memcpy(self.bytes[0..kept], value[0..kept]);
            self.len = kept;
        }
    };

    const HistoryTexts = struct {
        hashes: [history_text_count_max]u64,
        count: u32,
        complete: bool,

        fn reset(self: *HistoryTexts, value: []const u8) void {
            self.count = 0;
            self.complete = true;
            self.add(value);
        }

        fn add(self: *HistoryTexts, value: []const u8) void {
            if (self.count == history_text_count_max) {
                self.complete = false;
                return;
            }
            self.hashes[self.count] = std.hash.Wyhash.hash(0, value);
            self.count += 1;
        }

        fn contains(self: *const HistoryTexts, value: []const u8) bool {
            const hash = std.hash.Wyhash.hash(0, value);
            return std.mem.indexOfScalar(u64, self.hashes[0..self.count], hash) != null;
        }
    };

    pub fn init(self: *TextAreaModel) void {
        self.mac = false;
        self.key_down = null;
        self.field.len = 0;
        self.field.cursor = 0;
        self.field.anchor = 0;
        self.field.preferred_column = null;
        self.field.preedit_len = 0;
        self.field.preedit_known = true;
        self.field.text_known = true;
        self.field.caret_known = true;
        self.focus = .root;
        self.press_len = 0;
        self.capture_button = null;
        self.dragging = false;
        self.click_pending = false;
        self.assigned = null;
        self.assignment_unsure = false;
        self.platform.set(clipboard_seed);
        self.clipboard.set(clipboard_seed);
        self.clipboard_known = true;
        self.history.reset("");
        self.moved = true;
        self.undone = false;
        self.pending_count = 0;
        self.pending_text_len = 0;
        self.revision_before = 0;
        self.counts = .zero;
        self.step_last = 0;
        assert(self.field.known());
    }

    pub fn attach(self: *TextAreaModel, window: *Window) void {
        assert(window.clipboard.service == null);
        window.clipboard.service = .{
            .context = self,
            .read = platformRead,
            .write = platformWrite,
        };
    }

    fn platformRead(context: *anyopaque, out: []u8) u32 {
        const self: *TextAreaModel = @ptrCast(@alignCast(context));
        const value = self.platform.text();
        const kept = prefixFitting(value, @intCast(out.len));
        @memcpy(out[0..kept], value[0..kept]);
        return kept;
    }

    fn platformWrite(context: *anyopaque, value: []const u8) void {
        const self: *TextAreaModel = @ptrCast(@alignCast(context));
        assert(value.len > 0);
        self.platform.set(value);
    }

    pub fn stats(self: *const TextAreaModel) Stats {
        assert(self.pending_count <= pending_count_max);
        return self.counts;
    }

    pub fn pendingRoom(self: *const TextAreaModel) u32 {
        assert(self.pending_count <= pending_count_max);
        return pending_count_max - self.pending_count;
    }

    pub fn queue(self: *TextAreaModel, action: Action) void {
        assert(self.pending_count < pending_count_max);
        var copy = action;
        switch (copy) {
            .text, .compose => |*value| value.* = self.copy_text(value.*),
            .text_edit => |*edit| {
                assert(self.pending_count == 0);
                if (edit.replacement) |value| edit.replacement = self.copy_text(value);
            },
            .pointer, .key, .scroll, .resize, .cancel, .command => {},
            .a11y, .query => unreachable,
            .wait_ns, .tick_main, .present, .drag, .image, .dialog, .job => unreachable,
        }
        self.pending[self.pending_count] = copy;
        self.pending_count += 1;
        assert(self.pending_text_len <= pending_text_bytes_max);
    }

    fn copy_text(self: *TextAreaModel, value: []const u8) []const u8 {
        assert(self.pending_text_len <= pending_text_bytes_max);
        assert(value.len <= pending_text_bytes_max - self.pending_text_len);
        const target = self.pending_text[self.pending_text_len..][0..value.len];
        @memcpy(target, value);
        self.pending_text_len += @intCast(value.len);
        return target;
    }

    // Query the displayed frame synchronously. Pending input has not run, and a new
    // app assignment can affect menu eligibility before the IME document syncs.
    pub fn checkQuery(self: *TextAreaModel, query: *const internals.router.Query) void {
        const window = query.window;
        assert(window.phase == .idle);
        const id = areaId(window.rendered());
        const document = query.imeDocument();
        const copy = query.actionClaims(internals.actions.copy);
        const select = query.actionClaims(internals.actions.select_all);
        if (window.focus != id) {
            assert(document == null);
            assert(!copy);
            assert(!select);
            return;
        }
        // An app assignment awaiting its build retires the IME document until the engine
        // syncs, so the IME never pairs the new bytes with the old selection. Menus still
        // see the field: the assignment ends composition, and Copy follows the selection
        // clamped to the assigned text.
        if (self.assigned != null and document != null) {
            // Only an unpredictable Copy can have synced the assignment without the model.
            if (!self.assignment_unsure) @panic("vopr text_area: IME document during assignment");
            self.sync();
        }
        if (self.assigned) |value| {
            assert(document == null);
            assert(select);
            if (self.field.known()) {
                const field = &self.field;
                const start = boundaryAtOrBefore(value, @min(value.len, field.selectionStart()));
                const end = boundaryAtOrBefore(value, @min(value.len, field.selectionEnd()));
                assert(copy == (start < end));
            }
            if (window.awaiting_flip) self.counts.pending_queries += 1;
            return;
        }
        const doc = document orelse @panic("vopr text_area: missing focused IME document");
        assert(doc.owner == id);
        assert(doc.kind == .area);
        assert(doc.selection.start <= doc.selection.end);
        assert(doc.selection.end <= doc.bytes.len);
        const field = &self.field;
        if (field.text_known) assert(std.mem.eql(u8, doc.bytes, field.text()));
        if (field.preedit_known) {
            assert(std.mem.eql(u8, doc.preedit, field.preedit[0..field.preedit_len]));
        }
        if (field.known()) {
            assert(doc.selection.start == field.selectionStart());
            assert(doc.selection.end == field.selectionEnd());
        }
        const value = self.assigned orelse doc.bytes;
        const composing = doc.preedit.len > 0 and std.mem.eql(u8, value, doc.bytes);
        const start = boundaryAtOrBefore(value, @min(value.len, doc.selection.start));
        const end = boundaryAtOrBefore(value, @min(value.len, doc.selection.end));
        assert(copy == (!composing and start < end));
        if (select == composing) {
            std.debug.panic("vopr text_area: Select All claimed={}, composing={} at step {d}", .{
                select, composing, self.step_last,
            });
        }
        if (window.awaiting_flip) self.counts.pending_queries += 1;
    }

    pub fn beginDrain(self: *TextAreaModel, window: *Window) void {
        assert(window.phase == .idle);
        self.checkKeys(window);
        self.focus = window.focus;
        if (self.pending_count > 0 and self.pending[0] == .text_edit) {
            self.revision_before = findEngine(window).revision;
        }
        for (self.pending[0..self.pending_count], 0..) |*action, index| {
            self.pending_on_scrollbar[index] = switch (action.*) {
                .pointer => |press_or_click| vopr_frame.onScrollbar(
                    window,
                    press_or_click.x,
                    press_or_click.y,
                ),
                else => false,
            };
        }
        self.clipboard.set(self.platform.text());
        self.clipboard_known = true;
        if (!self.field.known() or !self.field.preedit_known) self.adopt(window);
        assert(self.field.known());
        assert(self.field.preedit_known);
    }

    // Follow the actual queued edges independently of the generator. One linear pass
    // over at most queue_count_max events needs only the previous physical key.
    fn checkKeys(self: *TextAreaModel, window: *const Window) void {
        const queued = window.queue.pending();
        assert(queued.len <= pending_count_max);
        for (queued) |*event| {
            if (event.* != .input) continue;
            switch (event.input) {
                .key_down => |key| {
                    if (key.is_repeat) {
                        assert(self.key_down == key.key);
                        self.counts.repeats += 1;
                    } else {
                        assert(self.key_down == null);
                        self.key_down = key.key;
                    }
                },
                .key_up => |key| {
                    assert(!key.is_repeat);
                    assert(self.key_down == key.key);
                    self.key_down = null;
                },
                .focus_lost => |lost| {
                    if (self.key_down) |key| {
                        assert(lost.keys_held.count() == 1);
                        assert(lost.keys_held.isSet(@backingInt(key)));
                        self.counts.held_losses += 1;
                        self.key_down = null;
                    } else {
                        assert(lost.keys_held.count() == 0);
                    }
                },
                else => {},
            }
        }
    }

    pub fn endDrain(self: *TextAreaModel, window: *Window, published: bool) void {
        assert(window.phase == .idle);
        const frame = window.rendered();
        const area_id = areaIdIn(frame) orelse {
            assert(self.pending_count == 0);
            if (published) self.moved = false;
            return;
        };
        const actions = self.pending[0..self.pending_count];
        const captured = self.capture_button != null;
        for (actions, 0..) |*action, index| {
            const folds = action.* == .scroll and index + 1 < actions.len and
                actions[index + 1] == .scroll;
            if (folds) continue;
            self.apply(frame, area_id, action, self.pending_on_scrollbar[index]);
        }
        self.pending_count = 0;
        self.pending_text_len = 0;
        if (self.capture_button) |button| {
            assert(window.capture.id == area_id);
            assert(window.capture.button == button);
        } else {
            if (window.capture.id != .root) {
                std.debug.panic("vopr text_area: leaked capture after step {d}", .{self.step_last});
            }
            if (captured) self.counts.capture_releases += 1;
        }
        if (self.focus != window.focus) {
            std.debug.panic("vopr text_area model: after step {d} focus is {x}, the model " ++
                "expects {x}", .{
                self.step_last,
                @backingInt(window.focus),
                @backingInt(self.focus),
            });
        }
        if (published) {
            self.build();
            build_checks.checkBuild(window, .{
                .area_id = area_id,
                .moved = self.moved,
                .counts = &self.counts.checks,
            });
            self.commitOnBlur(area_id);
            self.moved = false;
        }
        self.compare(window, area_id);
        if (self.field.text_known) {
            const lines: u32 = @intCast(std.mem.count(u8, self.field.text(), "\n") + 1);
            self.counts.lines_max = @max(self.counts.lines_max, lines);
        }
    }

    pub fn check(self: *TextAreaModel, state: *const text_area.State, step: u64) void {
        self.step_last = step;
        if (!self.field.text_known) return;
        const expected = self.assigned orelse self.field.text();
        const actual = state.notes.text();
        if (std.mem.eql(u8, actual, expected)) return;
        self.fail("the app's notes differ from the field's text", actual, expected);
    }

    pub fn biasTarget(window: *Window) ?vopr.Bias {
        const frame = window.rendered();
        const index = findHit(frame, areaId(frame)) orelse return null;
        return .{ .area = frame.hits[index].bounds, .alternate = null };
    }

    fn apply(
        self: *TextAreaModel,
        frame: *const records.Frame,
        area_id: ElementId,
        action: *const Action,
        on_scrollbar: bool,
    ) void {
        switch (action.*) {
            .pointer => |pointer_action| self.pointer(frame, area_id, pointer_action, on_scrollbar),
            .key => |chord| {
                if (chord.phase != .up) self.keyDown(frame, area_id, chord);
                if (chord.phase == .tap or chord.phase == .up) {
                    if (self.focus == area_id) self.sync();
                }
            },
            .text => |value| if (self.focus == area_id) {
                self.sync();
                if (self.field.preedit_len > 0) self.counts.ime_commits += 1;
                if (codepointCount(value) < value.len) self.counts.unicode_inputs += 1;
                self.insert(value);
                self.dragging = false;
                self.click_pending = false;
            },
            .compose => |value| if (self.focus == area_id) {
                self.sync();
                if (self.field.preedit_len > 0) {
                    if (value.len == 0) {
                        self.counts.ime_cancels += 1;
                    } else {
                        self.counts.ime_updates += 1;
                    }
                }
                self.setPreedit(value);
                self.dragging = false;
                self.click_pending = false;
            },
            .scroll => |scroll| if (wheelReaches(frame, area_id, scroll)) {
                self.sync();
                self.dragging = false;
                self.click_pending = false;
            },
            .resize => {
                if (self.field.preedit_len > 0) self.counts.resizes_composing += 1;
                if (self.field.cursor != self.field.anchor) self.counts.resizes_selecting += 1;
            },
            .cancel => |cancel| {
                if (cancel.kind != .focus_lost) {
                    self.press_len = 0;
                    if (self.capture_button != null) {
                        self.capture_button = null;
                        if (self.dragging) {
                            self.dragging = false;
                            self.click_pending = false;
                        }
                    }
                }
                const releases = cancel.kind != .pointer_cancelled and cancel.key_held != null;
                if (releases and self.focus == area_id) self.sync();
            },
            .command => |command| if (self.focus == area_id) self.menu(command.action),
            .text_edit => |edit| if (self.focus == area_id and edit.owner == area_id) {
                self.native_edit(&edit);
            },
            .a11y, .query => unreachable,
            .wait_ns, .tick_main, .present, .drag, .image, .dialog, .job => unreachable,
        }
    }

    fn menu(self: *TextAreaModel, action: u64) void {
        assert(action == internals.actions.copy or action == internals.actions.select_all);
        const command: Command = if (action == internals.actions.copy) .copy else .select_all;
        const field = &self.field;
        if (self.assigned) |value| {
            if (command == .copy) {
                // The engine claims Copy, and syncs first, only when its selection survives
                // the assignment. Without a known selection the outcome is unknown, so keep
                // the assignment pending and let the next query or build settle it.
                if (!field.known()) {
                    self.assignment_unsure = true;
                    self.clipboard_known = false;
                    return;
                }
                const start = boundaryAtOrBefore(value, @min(value.len, field.selectionStart()));
                const end = boundaryAtOrBefore(value, @min(value.len, field.selectionEnd()));
                if (start == end) return;
            }
        }
        self.sync();
        if (field.preedit_known and field.preedit_len > 0) {
            self.counts.composing_commands += 1;
            return;
        }
        if (!self.applyKey(command)) return;
        self.counts.native_commands += 1;
        if (command != .copy) {
            self.dragging = false;
            self.click_pending = false;
        }
    }

    fn native_edit(self: *TextAreaModel, edit: *const input.events.TextEditEvent) void {
        const field = &self.field;
        assert(field.known());
        assert(edit.range.start <= edit.range.end);
        const changed = if (self.assigned) |value| !std.mem.eql(u8, value, field.text()) else false;
        self.sync();
        const revision = self.revision_before +% @as(u64, @intFromBool(changed));
        if (edit.revision != revision) {
            self.counts.stale_edits += 1;
            return;
        }
        const range = edit.range;
        if (range.end > field.len) return;
        if (!isBoundary(field.text(), range.start)) return;
        if (!isBoundary(field.text(), range.end)) return;
        field.preedit_len = 0;
        if (edit.replacement) |value| {
            self.replace(range.start, range.end, value);
            self.counts.native_edits += 1;
        } else {
            field.anchor = range.start;
            self.moveTo(range.end, true);
        }
        self.dragging = false;
        self.click_pending = false;
    }

    fn pointer(
        self: *TextAreaModel,
        frame: *const records.Frame,
        area_id: ElementId,
        action: Action.Pointer,
        on_scrollbar: bool,
    ) void {
        const point: Point = .{ .x = action.x, .y = action.y };
        const left = action.button == .left;
        const scrollbar = on_scrollbar and left;
        if (action.releases_held) {
            if (self.dragging) self.click_pending = true;
            self.release(frame, area_id, point, action.button);
        }
        switch (action.kind) {
            .move => if (self.dragging) {
                self.click_pending = true;
            },
            .press => {
                if (self.dragging) self.click_pending = true;
                self.press(frame, area_id, point, action.button, scrollbar);
            },
            .release => {
                if (self.dragging) self.click_pending = true;
                self.release(frame, area_id, point, action.button);
            },
            .click => {
                if (self.dragging) self.click_pending = true;
                self.press(frame, area_id, point, action.button, scrollbar);
                self.release(frame, area_id, point, action.button);
            },
        }
    }

    fn press(
        self: *TextAreaModel,
        frame: *const records.Frame,
        area_id: ElementId,
        point: Point,
        button: input.MouseButton,
        scrollbar: bool,
    ) void {
        const left = button == .left;
        assert(left or !scrollbar);
        if (left) self.press_len = 0;
        if (scrollbar) return;
        var focus_id: ElementId = .root;
        var gesture_id: ?ElementId = null;
        var index = hitIndex(frame, point.x, point.y) orelse records.index_none;
        var depth: u32 = 0;
        while (index != records.index_none) : (depth += 1) {
            assert(depth < press_path_len_max);
            const record = &frame.hits[index];
            if (focus_id == .root and record.focusable) focus_id = record.id;
            if (gesture_id == null and record.on_pointer_drag != records.index_none) {
                gesture_id = record.id;
            }
            if (left) self.press_path[depth] = record.id;
            index = record.parent;
        }
        if (left) self.press_len = depth;
        self.focus = focus_id;
        if (self.capture_button == null and gesture_id != null) {
            self.capture_button = button;
            if (left and gesture_id.? == area_id) {
                self.dragging = true;
                self.click_pending = true;
            }
        }
    }

    fn release(
        self: *TextAreaModel,
        frame: *const records.Frame,
        area_id: ElementId,
        point: Point,
        button: input.MouseButton,
    ) void {
        if (self.capture_button == button) {
            self.capture_button = null;
            if (self.dragging) {
                self.dragging = false;
                self.click_pending = true;
            }
        }
        if (button != .left) return;
        const pressed = self.press_path[0..self.press_len];
        self.press_len = 0;
        if (pressed.len == 0) return;
        var index = hitIndex(frame, point.x, point.y) orelse return;
        var depth: u32 = 0;
        while (index != records.index_none) : (depth += 1) {
            assert(depth <= frame.hit_count);
            const record = &frame.hits[index];
            const in_press = std.mem.indexOfScalar(ElementId, pressed, record.id) != null;
            if (in_press and record.on_click != records.index_none) {
                if (record.id == area_id) {
                    self.click_pending = true;
                } else {
                    self.activate(frame, record.id);
                }
                return;
            }
            index = record.parent;
        }
    }

    fn keyDown(
        self: *TextAreaModel,
        frame: *const records.Frame,
        area_id: ElementId,
        chord: Action.Chord,
    ) void {
        if (chord.key == .escape and self.capture_button != null) {
            // Escape cancels the router's press path for any capture. Only a left
            // capture owns the text engine's pending selection.
            self.press_len = 0;
            if (self.capture_button == .left) {
                self.dragging = false;
                self.click_pending = false;
            }
            self.capture_button = null;
            return;
        }
        if (self.focus == area_id) {
            self.sync();
            if (commandOf(chord, self.mac)) |command| {
                if (self.applyKey(command)) {
                    if (chord.modifiers.cmd) self.counts.mac_shortcuts += 1;
                    if (command != .copy) {
                        self.dragging = false;
                        self.click_pending = false;
                    }
                    return;
                }
            }
        }
        if (chord.key == .tab) {
            self.focus = vopr_frame.nextTabStop(frame, self.focus, chord.modifiers.shift);
            return;
        }
        if (!vopr_events.activates(chord) or self.focus == area_id) return;
        const focused = findHit(frame, self.focus) orelse return;
        if (frame.hits[focused].on_click == records.index_none) return;
        self.activate(frame, self.focus);
    }

    fn activate(self: *TextAreaModel, frame: *const records.Frame, id: ElementId) void {
        const node = findA11y(frame, id) orelse
            std.debug.panic("vopr text_area: clicked element has no accessibility node", .{});
        const name = frame.text(node.name) orelse "";
        assert(node.role == .button);
        if (std.mem.eql(u8, name, "Sample")) {
            self.assigned = text_area.sample;
        } else {
            if (!std.mem.eql(u8, name, "Clear")) {
                std.debug.panic("vopr text_area: clicked an unknown button \"{s}\"", .{name});
            }
            self.assigned = "";
        }
    }

    fn applyKey(self: *TextAreaModel, command: Command) bool {
        const writes = command == .copy or command == .cut;
        if (!self.field.preedit_known and self.field.preedit_len > 0) {
            if (writes) self.clipboard_known = false;
            self.field.text_known = false;
            self.field.caret_known = false;
            self.history.complete = false;
            self.click_pending = false;
            self.moved = false;
            return false;
        }
        if (self.field.preedit_len > 0) return false;
        // An unclaimed cut leaves any pointer gesture waiting for layout intact.
        if (self.field.known() and writes) {
            if (self.field.cursor == self.field.anchor) return false;
        }
        if (!self.field.known()) {
            if (writes) self.clipboard_known = false;
            self.field.text_known = false;
            self.field.caret_known = false;
            self.history.complete = false;
            // With an unknown selection, the router may not have claimed the cut.
            return command != .cut;
        }
        switch (command) {
            .move => |move| self.moveBy(move.motion, move.extend),
            .delete => |motion| self.deleteBy(motion),
            .newline => {
                self.insert("\n");
                self.counts.newlines += 1;
            },
            .select_all => {
                self.field.anchor = 0;
                self.moveTo(self.field.len, true);
            },
            .copy, .cut, .paste => self.applyClipboard(command),
            .undo, .redo => {
                self.counts.undos += 1;
                self.field.text_known = false;
                self.field.caret_known = false;
                self.undone = true;
            },
        }
        return true;
    }

    fn applyClipboard(self: *TextAreaModel, command: Command) void {
        const field = &self.field;
        const start = field.selectionStart();
        const end = field.selectionEnd();
        switch (command) {
            .copy => if (end > start) self.clipboard.set(field.text()[start..end]),
            .cut => if (end > start) {
                if (lineFit(field.text(), start, end, "") == null) {
                    self.counts.joins_refused += 1;
                    return;
                }
                self.clipboard.set(field.text()[start..end]);
                self.replace(start, end, "");
            },
            .paste => if (self.clipboard.len > 0) {
                const pasted = self.clipboard.text();
                if (std.mem.indexOfScalar(u8, pasted, '\n') != null) {
                    self.counts.multiline_pastes += 1;
                }
                self.replace(start, end, pasted);
            },
            else => unreachable,
        }
    }

    fn insert(self: *TextAreaModel, value: []const u8) void {
        self.field.preedit_len = 0;
        self.field.preedit_known = true;
        if (!self.field.known()) {
            self.field.text_known = false;
            self.field.caret_known = false;
            self.history.complete = false;
            return;
        }
        self.replace(self.field.selectionStart(), self.field.selectionEnd(), value);
    }

    fn setPreedit(self: *TextAreaModel, value: []const u8) void {
        assert(value.len <= preedit_bytes_max);
        @memcpy(self.field.preedit[0..value.len], value);
        self.field.preedit_len = @intCast(value.len);
        self.field.preedit_known = true;
    }

    fn deleteBy(self: *TextAreaModel, motion: Motion) void {
        const field = &self.field;
        if (field.cursor != field.anchor) {
            return self.replace(field.selectionStart(), field.selectionEnd(), "");
        }
        var reach = self.motionTarget(motion);
        if (reach == field.cursor) {
            const forward = motion == .forward or motion == .word_forward or
                motion == .line_end or motion == .text_end;
            reach = self.motionTarget(if (forward) .forward else .backward);
        }
        if (reach == field.cursor) return;
        self.replace(@min(reach, field.cursor), @max(reach, field.cursor), "");
    }

    fn replace(self: *TextAreaModel, start: u32, end: u32, value: []const u8) void {
        const field = &self.field;
        assert(field.known());
        assert(start <= end);
        assert(end <= field.len);
        const room = bytes_max - (field.len - (end - start));
        const fits = prefixFitting(value, room);
        const kept = lineFit(field.text(), start, end, value[0..fits]) orelse {
            self.counts.joins_refused += 1;
            return;
        };
        assert(kept <= fits);
        if (kept < fits) self.counts.line_cuts += 1;
        if (start == end and kept == 0) return;
        const tail_len = field.len - end;
        const target = start + kept;
        const tail_target = field.bytes[target..][0..tail_len];
        const tail_source = field.bytes[end..][0..tail_len];
        if (target > end) {
            std.mem.copyBackwards(u8, tail_target, tail_source);
        } else {
            std.mem.copyForwards(u8, tail_target, tail_source);
        }
        @memcpy(field.bytes[start..target], value[0..kept]);
        field.len = target + tail_len;
        field.cursor = target;
        field.anchor = target;
        field.preferred_column = null;
        self.moved = true;
        self.history.add(field.text());
        assert(field.len <= bytes_max);
    }

    fn moveTo(self: *TextAreaModel, target: u32, extend: bool) void {
        const field = &self.field;
        assert(target <= field.len);
        field.cursor = target;
        if (!extend) field.anchor = target;
        field.preferred_column = null;
        self.moved = true;
    }

    fn moveBy(self: *TextAreaModel, motion: Motion, extend: bool) void {
        const field = &self.field;
        if (!extend and field.cursor != field.anchor) {
            if (motion == .backward) return self.moveTo(field.selectionStart(), false);
            if (motion == .forward) return self.moveTo(field.selectionEnd(), false);
        }
        switch (motion) {
            .up => self.moveLine(false, extend),
            .down => self.moveLine(true, extend),
            else => self.moveTo(self.motionTarget(motion), extend),
        }
    }

    fn motionTarget(self: *const TextAreaModel, motion: Motion) u32 {
        const field = &self.field;
        const text = field.text();
        const at = field.cursor;
        return switch (motion) {
            .backward => if (at > 0) previousBoundary(text, at) else 0,
            .forward => if (at < field.len) nextBoundary(text, at) else field.len,
            .word_backward => previousWordStart(text, at),
            .word_forward => nextWordEnd(text, at),
            .line_start => lineStart(text, at),
            .line_end => lineEnd(text, at),
            .text_start => 0,
            .text_end => field.len,
            .up, .down => unreachable,
        };
    }

    fn moveLine(self: *TextAreaModel, down: bool, extend: bool) void {
        const field = &self.field;
        const text = field.text();
        const start = lineStart(text, field.cursor);
        const column = field.preferred_column orelse field.cursor - start;
        var target_start: u32 = undefined;
        if (down) {
            const end = lineEnd(text, field.cursor);
            if (end == field.len) return;
            target_start = end + 1;
        } else {
            if (start == 0) return;
            target_start = lineStart(text, start - 1);
        }
        const target_len = lineEnd(text, target_start) - target_start;
        var target = target_start + @min(column, target_len);
        while (target > target_start and !isBoundary(text, target)) target -= 1;
        self.counts.vertical_moves += 1;
        if (field.preferred_column != null) self.counts.columns_remembered += 1;
        self.moveTo(target, extend);
        field.preferred_column = column;
    }

    fn sync(self: *TextAreaModel) void {
        const value = self.assigned orelse return;
        self.assigned = null;
        self.assignment_unsure = false;
        const field = &self.field;
        field.preedit_len = 0;
        field.preedit_known = true;
        field.preferred_column = null;
        const kept = prefixFitting(value, bytes_max);
        @memcpy(field.bytes[0..kept], value[0..kept]);
        field.len = kept;
        if (field.caret_known) {
            field.cursor = boundaryAtOrBefore(field.text(), @min(field.cursor, field.len));
            field.anchor = boundaryAtOrBefore(field.text(), @min(field.anchor, field.len));
        }
        if (field.text_known) {
            self.history.reset(field.text());
            self.moved = true;
        } else {
            self.history.complete = false;
        }
        field.text_known = true;
    }

    fn build(self: *TextAreaModel) void {
        self.sync();
        if (self.click_pending) {
            self.click_pending = false;
            self.field.caret_known = false;
            self.moved = true;
        } else if (self.dragging) {
            self.field.caret_known = false;
        }
    }

    fn commitOnBlur(self: *TextAreaModel, area_id: ElementId) void {
        if (self.focus == area_id) return;
        // The engine stops the drag on blur, but the router still owns capture.
        self.dragging = false;
        if (!self.field.preedit_known) {
            self.field.text_known = false;
            self.field.caret_known = false;
            self.history.complete = false;
            return;
        }
        if (self.field.preedit_len > 0) {
            self.counts.commits_on_blur += 1;
            var preedit: [preedit_bytes_max]u8 = undefined;
            const len = self.field.preedit_len;
            @memcpy(preedit[0..len], self.field.preedit[0..len]);
            self.insert(preedit[0..len]);
        }
    }

    fn adopt(self: *TextAreaModel, window: *Window) void {
        const engine = findEngine(window);
        const text = engine.text();
        const field = &self.field;
        if (self.assigned) |assigned| {
            // The document has changed, but the pending selection still uses old offsets.
            if (!std.mem.eql(u8, text, assigned)) self.fail("assignment", text, assigned);
            field.text_known = true;
        } else if (field.text_known) {
            if (!std.mem.eql(u8, text, field.text())) {
                self.fail("the field's text differs from the model's", text, field.text());
            }
        } else {
            if (!validText(text)) self.fail("the field holds text nobody typed", text, "");
            if (self.undone and self.history.complete) {
                if (!self.history.contains(text)) {
                    self.fail("an undo or redo made a text the field never held", text, "");
                }
                self.counts.undos_checked += 1;
            }
            @memcpy(field.bytes[0..text.len], text);
            field.len = @intCast(text.len);
            self.history.add(text);
        }
        if (self.assigned == null) {
            if (!isBoundary(text, engine.cursor) or !isBoundary(text, engine.anchor)) {
                self.fail("the caret splits a codepoint", text, "");
            }
        }
        field.cursor = engine.cursor;
        field.anchor = engine.anchor;
        field.preferred_column = engine.preferred_column;
        if (!field.preedit_known) {
            const preedit = engine.preeditText();
            @memcpy(field.preedit[0..preedit.len], preedit);
            field.preedit_len = @intCast(preedit.len);
            field.preedit_known = true;
        }
        field.text_known = true;
        field.caret_known = true;
        self.undone = false;
    }

    fn compare(self: *TextAreaModel, window: *Window, area_id: ElementId) void {
        _ = area_id;
        const engine = findEngine(window);
        const field = &self.field;
        const preedit = field.preedit[0..field.preedit_len];
        const preedit_differs = !std.mem.eql(u8, engine.preeditText(), preedit);
        if (field.preedit_known and preedit_differs) {
            self.fail("the composition differs", engine.preeditText(), preedit);
        }
        const expected = self.assigned orelse field.text();
        if (field.text_known and !std.mem.eql(u8, engine.text(), expected)) {
            self.fail("the field's text differs", engine.text(), expected);
        }
        if (field.known()) {
            const same = engine.cursor == field.cursor and engine.anchor == field.anchor and
                engine.preferred_column == field.preferred_column;
            if (!same) {
                std.debug.print("vopr text_area: caret {d}..{d} column {?d}, expected " ++
                    "{d}..{d} column {?d}\n", .{
                    engine.anchor, engine.cursor, engine.preferred_column,
                    field.anchor,  field.cursor,  field.preferred_column,
                });
                self.fail("the caret or selection differs", engine.text(), field.text());
            }
        }
        const platform = self.platform.text();
        if (self.clipboard_known and !std.mem.eql(u8, platform, self.clipboard.text())) {
            self.fail("the platform clipboard differs", platform, self.clipboard.text());
        }
    }

    fn fail(
        self: *const TextAreaModel,
        reason: []const u8,
        actual: []const u8,
        expected: []const u8,
    ) noreturn {
        std.debug.print("vopr text_area: actual   \"{s}\"\n", .{actual});
        std.debug.print("vopr text_area: expected \"{s}\"\n", .{expected});
        const field = &self.field;
        std.debug.print("vopr text_area: model caret {d}..{d} column {?d}, composing " ++
            "\"{s}\", text known {}, caret known {}, click pending {}, focus {x}\n", .{
            field.anchor,
            field.cursor,
            field.preferred_column,
            field.preedit[0..field.preedit_len],
            field.text_known,
            field.caret_known,
            self.click_pending,
            @backingInt(self.focus),
        });
        std.debug.panic("vopr text_area model: after step {d}: {s}", .{ self.step_last, reason });
    }
};

const Motion = enum {
    backward,
    forward,
    word_backward,
    word_forward,
    line_start,
    line_end,
    up,
    down,
    text_start,
    text_end,
};

const Command = union(enum) {
    move: struct { motion: Motion, extend: bool },
    delete: Motion,
    newline,
    select_all,
    copy,
    cut,
    paste,
    undo,
    redo,
};

fn commandOf(chord: Action.Chord, mac: bool) ?Command {
    const mods = chord.modifiers;
    if (mac) {
        if (mods.cmd) return switch (chord.key) {
            .left => plainCommand(.home, mods.shift),
            .right => plainCommand(.end, mods.shift),
            .up => ctrlCommand(.home, mods.shift),
            .down => ctrlCommand(.end, mods.shift),
            .delete, .forward_delete => if (mods.shift) null else ctrlCommand(chord.key, true),
            else => ctrlCommand(chord.key, mods.shift),
        };
        if (mods.alt) return switch (chord.key) {
            .left, .right => ctrlCommand(chord.key, mods.shift),
            .delete, .forward_delete => if (mods.shift) null else ctrlCommand(chord.key, false),
            else => null,
        };
        if (mods.ctrl) return if (chord.key == .a) plainCommand(.home, mods.shift) else null;
    }
    if (mods.alt or mods.cmd) return null;
    if (mods.ctrl) return ctrlCommand(chord.key, mods.shift);
    return plainCommand(chord.key, mods.shift);
}

fn plainCommand(key: input.KeyCode, shift: bool) ?Command {
    return switch (key) {
        .left => .{ .move = .{ .motion = .backward, .extend = shift } },
        .right => .{ .move = .{ .motion = .forward, .extend = shift } },
        .home => .{ .move = .{ .motion = .line_start, .extend = shift } },
        .end => .{ .move = .{ .motion = .line_end, .extend = shift } },
        .up => .{ .move = .{ .motion = .up, .extend = shift } },
        .down => .{ .move = .{ .motion = .down, .extend = shift } },
        .delete => .{ .delete = .backward },
        .forward_delete => if (shift) null else .{ .delete = .forward },
        .@"return", .keypad_enter => if (shift) null else .newline,
        else => null,
    };
}

fn ctrlCommand(key: input.KeyCode, shift: bool) ?Command {
    return switch (key) {
        .left => .{ .move = .{ .motion = .word_backward, .extend = shift } },
        .right => .{ .move = .{ .motion = .word_forward, .extend = shift } },
        .home => .{ .move = .{ .motion = .text_start, .extend = shift } },
        .end => .{ .move = .{ .motion = .text_end, .extend = shift } },
        .delete => .{ .delete = if (shift) .line_start else .word_backward },
        .forward_delete => .{ .delete = if (shift) .line_end else .word_forward },
        .z => if (shift) .redo else .undo,
        .a => if (shift) null else .select_all,
        .c => if (shift) null else .copy,
        .x => if (shift) null else .cut,
        .v => if (shift) null else .paste,
        else => null,
    };
}

fn wheelReaches(frame: *const records.Frame, area_id: ElementId, scroll: Action.Scroll) bool {
    var index = hitIndex(frame, scroll.x, scroll.y) orelse return false;
    var depth: u32 = 0;
    while (index != records.index_none) : (depth += 1) {
        assert(depth <= frame.hit_count);
        if (frame.hits[index].id == area_id) return true;
        index = frame.hits[index].parent;
    }
    return false;
}

fn areaId(frame: *const records.Frame) ElementId {
    return areaIdIn(frame) orelse
        std.debug.panic("vopr text_area: frame {d} has no text area", .{frame.frame_number});
}

fn areaIdIn(frame: *const records.Frame) ?ElementId {
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.role == .textarea) return node.id;
    }
    return null;
}

pub fn findEngine(window: *Window) *const AreaEngine {
    const frame = window.rendered();
    const type_id = internals.handler.typeId(AreaEngine);
    const slot = window.areas.slab.find(areaId(frame), type_id) orelse
        std.debug.panic("vopr text_area: the field has no engine", .{});
    return @ptrCast(@alignCast(window.areas.slab.slotBytes(slot).ptr));
}

fn prefixFitting(value: []const u8, room: u32) u32 {
    if (value.len <= room) return @intCast(value.len);
    var end = room;
    while (end > 0 and !isBoundary(value, end)) end -= 1;
    return end;
}

pub fn lineFit(text: []const u8, start: u32, end: u32, value: []const u8) ?u32 {
    const line_max = line_codepoint_count_max;
    const head = codepointCount(text[lineStart(text, start)..start]);
    const tail = codepointCount(text[end..lineEnd(text, end)]);
    var current = head;
    var added: u32 = 0;
    var kept: u32 = 0;
    while (kept < value.len) {
        if (value[kept] == '\n') {
            current = 0;
            added = 0;
        } else {
            if (current >= line_max) break;
            current += 1;
            added += 1;
        }
        kept = nextBoundary(value, kept);
    }
    while (added > 0 and current + tail > line_max) {
        kept = previousBoundary(value, kept);
        current -= 1;
        added -= 1;
    }
    if (current + tail <= line_max) return kept;
    assert(added == 0);
    const first = codepointCount(text[lineStart(text, start)..lineEnd(text, start)]);
    const last = codepointCount(text[lineStart(text, end)..lineEnd(text, end)]);
    if (current + tail > @max(first, last)) return null;
    return kept;
}

fn validText(text: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    var view = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (view.nextCodepointSlice()) |slice| {
        const typed = for (TextAreaModel.text_alphabet) |unit| {
            if (std.mem.indexOf(u8, unit, slice) != null) break true;
        } else false;
        if (typed) continue;
        if (std.mem.indexOf(u8, text_area.sample, slice) != null) continue;
        if (std.mem.indexOf(u8, clipboard_seed, slice) != null) continue;
        return false;
    }
    return true;
}

fn codepointCount(text: []const u8) u32 {
    var count: u32 = 0;
    for (text) |byte| {
        if (byte & 0xC0 != 0x80) count += 1;
    }
    return count;
}

pub fn lineStart(text: []const u8, index: u32) u32 {
    assert(index <= text.len);
    const newline = std.mem.lastIndexOfScalar(u8, text[0..index], '\n') orelse return 0;
    return @intCast(newline + 1);
}

pub fn lineEnd(text: []const u8, index: u32) u32 {
    assert(index <= text.len);
    const newline = std.mem.indexOfScalarPos(u8, text, index, '\n') orelse
        return @intCast(text.len);
    return @intCast(newline);
}

fn isBoundary(text: []const u8, index: u32) bool {
    if (index > text.len) return false;
    if (index == text.len) return true;
    return text[index] & 0xC0 != 0x80;
}

fn boundaryAtOrBefore(text: []const u8, index: u32) u32 {
    assert(index <= text.len);
    var position = index;
    while (!isBoundary(text, position)) position -= 1;
    return position;
}

fn previousBoundary(text: []const u8, index: u32) u32 {
    if (index == 0) return 0;
    return boundaryAtOrBefore(text, index - 1);
}

fn nextBoundary(text: []const u8, index: u32) u32 {
    assert(index <= text.len);
    if (index == text.len) return index;
    var position = index + 1;
    while (!isBoundary(text, position)) position += 1;
    return position;
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn previousWordStart(text: []const u8, index: u32) u32 {
    var position = index;
    while (position > 0 and isSpace(text[position - 1])) position -= 1;
    while (position > 0 and !isSpace(text[position - 1])) position -= 1;
    return position;
}

fn nextWordEnd(text: []const u8, index: u32) u32 {
    assert(index <= text.len);
    var position = index;
    while (position < text.len and isSpace(text[position])) position += 1;
    while (position < text.len and !isSpace(text[position])) position += 1;
    assert(position <= text.len);
    return position;
}

const AreaSimulation = vopr.Vopr(text_area.App, TextAreaModel);

fn startArea() !*AreaSimulation {
    const instance = try std.testing.allocator.create(AreaSimulation);
    errdefer std.testing.allocator.destroy(instance);

    const swarm_bytes: [64]u8 = @splat(0);
    var smith: std.testing.Smith = .{ .in = &swarm_bytes };
    try instance.initInPlace(std.testing.allocator, std.testing.io, &smith);
    instance.quiesce();
    return instance;
}

test "native edits reject old revisions even when the UTF-8 range still fits" {
    // Replace one scalar between ASCII sentinels, then replay the old revision
    // while the new frame is in flight. Only the first replacement may land.
    const instance = try startArea();
    defer std.testing.allocator.destroy(instance);
    defer instance.deinit();

    const window = &instance.driver.app.window;
    click(instance, areaCentre(window.rendered()));
    instance.quiesce();
    instance.perform(.{ .text = "a漢b" });
    instance.quiesce();
    var edit: Action = .{ .text_edit = .{
        .owner = areaId(window.rendered()),
        .revision = findEngine(window).revision,
        .range = .{ .start = 1, .end = 4 },
        .replacement = "中",
    } };
    instance.perform(edit);
    instance.perform(.tick_main);
    instance.perform(.query);
    edit.text_edit.replacement = "X";
    instance.perform(edit);
    instance.perform(.tick_main);
    instance.quiesce();
    try std.testing.expectEqualStrings("a中b", instance.driver.app.state.notes.text());
    instance.perform(.{ .command = .{ .action = internals.actions.select_all, .arg = 0 } });
    instance.perform(.{ .command = .{ .action = internals.actions.copy, .arg = 0 } });
    instance.quiesce();
    instance.perform(.query);
    try std.testing.expectEqualStrings("a中b", instance.model.platform.text());
    const counts = instance.model.stats();
    try std.testing.expectEqual(1, counts.native_edits);
    try std.testing.expectEqual(1, counts.stale_edits);
    try std.testing.expectEqual(1, counts.pending_queries);
    try std.testing.expectEqual(2, counts.native_commands);
}

// Hold Backspace across a drain after an IME commit. Each down removes one codepoint,
// and the release must not delete the remaining ASCII prefix.
test "a held key repeats across drains after a Unicode commit" {
    const instance = try startArea();
    defer std.testing.allocator.destroy(instance);
    defer instance.deinit();

    const window = &instance.driver.app.window;
    click(instance, areaCentre(window.rendered()));
    instance.quiesce();
    instance.perform(.{ .compose = "漢" });
    instance.perform(.{ .compose = "漢🦎" });
    instance.perform(.{ .text = "a漢🦎" });
    instance.quiesce();
    const engine = findEngine(window);
    try std.testing.expectEqualStrings("a漢🦎", engine.text());
    try std.testing.expectEqualStrings("", engine.preeditText());

    var chord: Action.Chord = .{ .key = .delete, .modifiers = .{}, .phase = .down };
    instance.perform(.{ .key = chord });
    try std.testing.expectEqual(1, window.queue.count);
    try std.testing.expect(!window.queue.pending()[0].input.key_down.is_repeat);
    instance.quiesce();
    try std.testing.expectEqualStrings("a漢", engine.text());

    chord.phase = .repeat;
    instance.perform(.{ .key = chord });
    chord.phase = .up;
    instance.perform(.{ .key = chord });
    try std.testing.expectEqual(2, window.queue.count);
    try std.testing.expect(window.queue.pending()[0].input.key_down.is_repeat);
    try std.testing.expect(!window.queue.pending()[1].input.key_up.is_repeat);
    instance.quiesce();
    try std.testing.expectEqualStrings("a", engine.text());
}

// Seed 1: select more rows than fit and compose before the next build. The committed
// cursor is on the last line, but the composition replaces the selection on line zero.
test "a composition over a selection keeps its caret on the selection's first line" {
    const instance = try startArea();
    defer std.testing.allocator.destroy(instance);
    defer instance.deinit();

    const window = &instance.driver.app.window;
    click(instance, buttonCentre(window.rendered(), "Sample"));
    click(instance, areaCentre(window.rendered()));
    instance.quiesce();
    const lines = std.mem.count(u8, text_area.sample, "\n") + 1;

    const carets_before = instance.model.stats().checks.carets_in_view;
    instance.perform(.{ .key = .{ .key = .a, .modifiers = .{ .ctrl = true } } });
    instance.perform(.{ .compose = "b1" });
    instance.quiesce();
    const engine = findEngine(window);
    try std.testing.expectEqual(@as(u32, text_area.sample.len), engine.cursor);
    try std.testing.expectEqual(@as(u32, 0), engine.anchor);
    try std.testing.expectEqualStrings("b1", engine.preeditText());
    try std.testing.expectEqual(@as(f32, 0), engine.scroll_y);
    try std.testing.expect(lines > text_area.rows);
    try std.testing.expect(instance.model.stats().checks.carets_in_view > carets_before);
}

// Seed 3: replace the binding, refocus and press Shift+Down before a build can sync
// the new text. The old composition must not swallow the first command on the sample.
test "an assignment ends a stale composition before the next key" {
    const instance = try startArea();
    defer std.testing.allocator.destroy(instance);
    defer instance.deinit();

    const window = &instance.driver.app.window;
    const area = areaCentre(window.rendered());
    const sample_button = buttonCentre(window.rendered(), "Sample");
    click(instance, area);
    instance.perform(.{ .compose = "ba1" });
    instance.quiesce();
    try std.testing.expectEqualStrings("ba1", findEngine(window).preeditText());

    click(instance, sample_button);
    click(instance, area);
    instance.perform(.{ .key = .{ .key = .down, .modifiers = .{ .shift = true } } });
    instance.quiesce();
    const engine = findEngine(window);
    const first_line_len: u32 = @intCast(std.mem.indexOfScalar(u8, text_area.sample, '\n').?);
    try std.testing.expectEqualStrings(text_area.sample, engine.text());
    try std.testing.expectEqual(@as(u32, 0), engine.preedit_len);
    try std.testing.expectEqual(@as(u32, 0), engine.anchor);
    try std.testing.expectEqual(first_line_len + 1, engine.cursor);
}

// Seeds 11 and 17: the selection changes before the next frame can publish its actions.
test "copy and cut use the selection created earlier in the same drain" {
    const instance = try startArea();
    defer std.testing.allocator.destroy(instance);
    defer instance.deinit();

    const window = &instance.driver.app.window;
    click(instance, areaCentre(window.rendered()));
    instance.perform(.{ .text = "aé" });
    instance.quiesce();
    const select = Action{ .key = .{ .key = .left, .modifiers = .{ .shift = true } } };
    instance.perform(select);
    instance.perform(.{ .key = .{ .key = .c, .modifiers = .{ .ctrl = true } } });
    instance.quiesce();
    try std.testing.expectEqualStrings("é", instance.model.platform.text());
    instance.perform(.{ .key = .{ .key = .left, .modifiers = .{} } });
    instance.quiesce();
    instance.perform(select);
    instance.perform(.{ .key = .{ .key = .x, .modifiers = .{ .ctrl = true } } });
    instance.quiesce();
    try std.testing.expectEqualStrings("a", instance.model.platform.text());
    try std.testing.expectEqualStrings("é", findEngine(window).text());
}

// Seed 10: an unclaimed cut must not cancel a click awaiting layout.
test "cut without a selection preserves the pending pointer placement" {
    const instance = try startArea();
    defer std.testing.allocator.destroy(instance);
    defer instance.deinit();

    const window = &instance.driver.app.window;
    const area = areaCentre(window.rendered());
    click(instance, area);
    instance.perform(.{ .text = "abc" });
    instance.quiesce();
    const frame = window.rendered();
    const bounds = frame.hits[findHit(frame, areaId(frame)).?].bounds;
    click(instance, .{ .x = bounds.x + 1, .y = bounds.y + 1 });
    instance.perform(.{ .key = .{ .key = .x, .modifiers = .{ .ctrl = true } } });
    instance.quiesce();
    try std.testing.expectEqual(0, findEngine(window).cursor);
    try std.testing.expectEqualStrings("abc", findEngine(window).text());
}

// Seed 8437781194888493346: cancel a middle press before layout resolves a left
// selection. A triple click selects the first line including its newline, independent
// of glyph widths. Losing that selection would append the composition on the last line.
test "cancelling middle capture preserves the pending left selection on IME blur" {
    const instance = try startArea();
    defer std.testing.allocator.destroy(instance);
    defer instance.deinit();

    const window = &instance.driver.app.window;
    click(instance, areaCentre(window.rendered()));
    instance.perform(.{ .text = "ab\nZ" });
    instance.perform(.{ .compose = "漢" });
    instance.quiesce();

    const frame = window.rendered();
    const bounds = frame.hits[findHit(frame, areaId(frame)).?].bounds;
    var pointer: Action.Pointer = .{
        .kind = .click,
        .button = .left,
        .x = bounds.x + 1,
        .y = bounds.y + 1,
        .click_count = 3,
        .releases_held = false,
    };
    instance.perform(.{ .pointer = pointer });
    pointer.kind = .press;
    pointer.button = .middle;
    pointer.click_count = 1;
    instance.perform(.{ .pointer = pointer });
    instance.perform(.{ .key = .{ .key = .escape, .modifiers = .{} } });
    instance.quiesce();

    const engine = findEngine(window);
    try std.testing.expectEqual(0, engine.cursor);
    try std.testing.expectEqual(3, engine.anchor);
    try std.testing.expectEqualStrings("漢", engine.preeditText());
    click(instance, .{ .x = 1, .y = 1 });
    instance.quiesce();
    try std.testing.expectEqualStrings("漢Z", engine.text());
    try std.testing.expectEqualStrings("漢Z", instance.driver.app.state.notes.text());
}

// Seed 26: start above the first visible line, then drag below the field during IME.
// The composition replaces the selection, so its caret belongs at the upper endpoint.
test "dragging past the edge keeps the composition caret visible" {
    const instance = try startArea();
    defer std.testing.allocator.destroy(instance);
    defer instance.deinit();

    const window = &instance.driver.app.window;
    click(instance, areaCentre(window.rendered()));
    instance.perform(.{ .text = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13" });
    instance.perform(.{ .key = .{ .key = .home, .modifiers = .{ .ctrl = true } } });
    for (0..text_area.rows) |_| {
        instance.perform(.{ .key = .{ .key = .down, .modifiers = .{} } });
    }
    instance.perform(.{ .compose = "é" });
    instance.quiesce();
    const engine = findEngine(window);
    try std.testing.expect(engine.scroll_y > 0);
    const frame = window.rendered();
    const bounds = frame.hits[findHit(frame, areaId(frame)).?].bounds;
    var pointer = Action.Pointer{
        .kind = .press,
        .button = .left,
        .x = bounds.x + 1,
        .y = bounds.y + 1,
        .click_count = 1,
        .releases_held = false,
    };
    instance.perform(.{ .wait_ns = std.time.ns_per_ms });
    instance.perform(.{ .pointer = pointer });
    pointer.kind = .move;
    pointer.y = bounds.y + bounds.height + 1;
    instance.perform(.{ .pointer = pointer });
    instance.quiesce();
    try std.testing.expect(engine.cursor > engine.anchor);
    try std.testing.expectEqualStrings("é", engine.preeditText());
    try std.testing.expectEqual(0, engine.scroll_y);
}

test "text_area seeds with composition and selection changes" {
    for ([_]u64{
        1,
        3,
        10,
        11,
        17,
        26,
        // An unclaimed cut after redo leaves a pending double-click intact.
        15256072347676429139,
        // Blur stops the drag even though left capture survives refocus.
        4341542619446725645,
    }) |seed| {
        const result = try vopr.runSeed(
            .text_area,
            std.testing.allocator,
            std.testing.io,
            seed,
            false,
        );
        try std.testing.expect(result.stats.checks.carets_in_view > 0);
        try std.testing.expect(result.stats.vertical_moves > 0);
        if (seed == 26) {
            try std.testing.expect(result.stats.unicode_inputs > 0);
            try std.testing.expect(result.stats.ime_updates > 0);
            try std.testing.expect(result.stats.ime_commits > 0);
            try std.testing.expect(result.stats.ime_cancels > 0);
            try std.testing.expect(result.stats.repeats > 0);
            try std.testing.expect(result.stats.held_losses > 0);
            try std.testing.expect(result.stats.mac_shortcuts > 0);
            try std.testing.expect(result.stats.capture_releases > 0);
        }
    }
}

fn click(instance: *AreaSimulation, at: Point) void {
    instance.perform(.{ .pointer = .{
        .kind = .click,
        .button = .left,
        .x = at.x,
        .y = at.y,
        .click_count = 1,
        .releases_held = false,
    } });
}

fn areaCentre(frame: *const records.Frame) Point {
    const index = findHit(frame, areaId(frame)).?;
    return centreOf(frame.hits[index].bounds);
}

fn buttonCentre(frame: *const records.Frame, name: []const u8) Point {
    assert(name.len > 0);
    for (frame.hits[0..frame.hit_count]) |*record| {
        if (record.on_click == records.index_none) continue;
        const node = findA11y(frame, record.id) orelse continue;
        const label = frame.text(node.name) orelse continue;
        if (std.mem.eql(u8, label, name)) return centreOf(record.bounds);
    }
    std.debug.panic("vopr text_area: no button \"{s}\" on screen", .{name});
}

fn centreOf(bounds: records.Rect) Point {
    assert(bounds.width > 0);
    assert(bounds.height > 0);
    return .{ .x = bounds.x + bounds.width / 2, .y = bounds.y + bounds.height / 2 };
}
