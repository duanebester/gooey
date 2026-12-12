const std = @import("std");
const gooey = @import("gooey");
const virtual_list = @import("virtual_list_example");
const vopr = @import("vopr.zig");
const vopr_events = @import("vopr_events.zig");
const vopr_frame = @import("vopr_frame.zig");

const assert = std.debug.assert;

const internals = gooey.internals;
const records = internals.records;
const Window = internals.window.Window;
const ElementId = records.ElementId;
const ScrollState = internals.window.ScrollState;
const Action = vopr.Action;

const row_count: u32 = virtual_list.message_count;
const RowSet = std.StaticBitSet(row_count);
const Rect = records.Rect;
const pending_count_max: u32 = virtual_list.App.limits.events.queue_count_max;
/// The row the example's "Jump to 500" button centers.
const jump_row: u32 = 500;
/// The example's `List` padding and row gap, copied by hand rather than read from the app,
/// so a change to either shows up here as a failed check.
const list_padding: f32 = 8;
const list_gap: f32 = 8;
/// Logical pixels a position may differ by: fractional scale factors snap edges.
const position_slop: f32 = 1;

comptime {
    assert(jump_row < row_count);
    assert(pending_count_max > 0);
}

/// The example's buttons, by the label each shows.
const Button = enum {
    top,
    bottom,
    jump,

    fn of(name: []const u8) Button {
        if (std.mem.eql(u8, name, "Top")) return .top;
        if (std.mem.eql(u8, name, "Bottom")) return .bottom;
        if (std.mem.eql(u8, name, "Jump to 500")) return .jump;
        std.debug.panic("vopr virtual_list model: a button named \"{s}\"", .{name});
    }
};

/// A button press whose scroll target the next built frame must show, unless input that
/// can move the list arrives first.
const Request = struct {
    button: Button,
    /// The frame built from the press, or null until a drain publishes one.
    frame_number: ?u64,
};

/// The rows under the list in one frame, in hit order: the first and last, and the jump
/// row if it is there. Bounds are clipped to the list, as hit testing sees them.
const RowSpan = struct {
    first: ?RowHit,
    last: ?RowHit,
    target: ?Rect,
};

const RowHit = struct { index: u32, bounds: Rect };

pub const VirtualListModel = struct {
    list_id: ElementId,
    rows: [row_count]Row,
    frame_number_seen: u64,
    visible: RowSet,
    seen: RowSet,
    clicks: vopr_events.Clicks,
    pending: [pending_count_max]Action,
    /// Whether each pending action's press lands on the list's scrollbar, decided when
    /// the drain begins, against the frame it hit tests.
    pending_on_scrollbar: [pending_count_max]bool,
    pending_count: u32,
    request: ?Request,
    /// The list's bounds in the previous frame. The `List` sizes its rows from the
    /// viewport the previous frame laid out, so coverage holds only once they match.
    list_bounds_seen: ?Rect,
    counts: Stats,

    pub const action_kinds: []const vopr.ActionKind = &.{
        .pointer, .key, .scroll, .wait_ns, .tick_main, .present, .drag, .resize,
    };

    pub const Stats = struct {
        frames: u32,
        rows_seen: u32,
        row_index_max: u32,
        offset_max: f32,
        rows_entered: u32,
        rows_frame_max: u32,
        /// Frames whose rows were checked to cover the list.
        frames_covered: u32,
        /// Button presses whose target frame was checked, by button.
        tops: u32,
        bottoms: u32,
        jumps: u32,
        /// Presses that input able to move the list overtook before a frame showed them,
        /// and presses whose frame left the list too small to judge.
        requests_overtaken: u32,
        requests_cramped: u32,

        const zero: Stats = .{
            .frames = 0,
            .rows_seen = 0,
            .row_index_max = 0,
            .offset_max = 0,
            .rows_entered = 0,
            .rows_frame_max = 0,
            .frames_covered = 0,
            .tops = 0,
            .bottoms = 0,
            .jumps = 0,
            .requests_overtaken = 0,
            .requests_cramped = 0,
        };

        pub fn format(self: Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("{d} frames, {d} covered; rows {d} seen, furthest index {d}, " ++
                "{d} entered, {d} per frame max; furthest offset {d:.1}; checked {d} top, " ++
                "{d} bottom, {d} jump; {d} presses overtaken, {d} cramped", .{
                self.frames,        self.frames_covered,     self.rows_seen,
                self.row_index_max, self.rows_entered,       self.rows_frame_max,
                self.offset_max,    self.tops,               self.bottoms,
                self.jumps,         self.requests_overtaken, self.requests_cramped,
            });
        }
    };

    const Row = struct { id: ElementId, index: u32 };

    pub fn init(self: *VirtualListModel) void {
        self.list_id = ElementId.root.child(.{ .name = "page" }).child(.{ .name = "chat-list" });
        for (&self.rows, 0..) |*row, index| {
            row.* = .{ .id = self.list_id.child(.{ .index = index }), .index = @intCast(index) };
        }
        std.sort.pdq(Row, &self.rows, {}, rowLess);
        self.frame_number_seen = 0;
        self.visible = .empty;
        self.seen = .empty;
        self.clicks = .idle;
        self.pending_count = 0;
        self.request = null;
        self.list_bounds_seen = null;
        self.counts = .zero;
        assert(self.rows[0].id != self.list_id);
    }

    fn rowLess(_: void, a: Row, b: Row) bool {
        return @backingInt(a.id) < @backingInt(b.id);
    }

    pub fn stats(self: *const VirtualListModel) Stats {
        assert(self.counts.rows_seen <= row_count);
        assert(self.counts.frames_covered <= self.counts.frames);
        return self.counts;
    }

    pub fn pendingRoom(self: *const VirtualListModel) u32 {
        assert(self.pending_count <= pending_count_max);
        return pending_count_max - self.pending_count;
    }

    pub fn queue(self: *VirtualListModel, action: Action) void {
        assert(action != .tick_main);
        assert(action != .present);
        assert(self.pending_count < pending_count_max);
        self.pending[self.pending_count] = action;
        self.pending_count += 1;
    }

    pub fn beginDrain(self: *VirtualListModel, window: *Window) void {
        assert(window.phase == .idle);
        self.clicks.begin(window.focus);
        const pending = self.pending[0..self.pending_count];
        for (pending, self.pending_on_scrollbar[0..pending.len]) |*action, *on_scrollbar| {
            on_scrollbar.* = switch (action.*) {
                .pointer => |pointer| vopr_frame.onScrollbar(window, pointer.x, pointer.y),
                .drag => |gesture| gesture.kind == .press and
                    vopr_frame.onScrollbar(window, gesture.x, gesture.y),
                else => false,
            };
        }
    }

    /// Checks the frame now on screen first, since a request it resolves came from an
    /// earlier drain, then routes this drain's input against it. A frame this drain
    /// published is the one that shows the latest press.
    pub fn endDrain(self: *VirtualListModel, window: *Window, published: bool) void {
        self.observe(window);
        const frame = window.rendered();
        const pending = self.pending[0..self.pending_count];
        for (pending, self.pending_on_scrollbar[0..pending.len]) |*action, on_scrollbar| {
            self.route(frame, action, on_scrollbar);
        }
        self.pending_count = 0;
        if (!published) return;
        const request = &(self.request orelse return);
        if (request.frame_number == null) request.frame_number = window.frame_number;
    }

    pub fn check(_: *VirtualListModel, state: *const virtual_list.State, step: u64) void {
        // The example's state has no fields; everything it does shows in the frame.
        comptime assert(@sizeOf(virtual_list.State) == 0);
        _ = state;
        _ = step;
    }

    pub fn biasTarget(window: *Window) ?vopr.Bias {
        const frame = window.rendered();
        const list_id = ElementId.root.child(.{ .name = "page" }).child(.{ .name = "chat-list" });
        const index = vopr_frame.findHit(frame, list_id) orelse return null;
        const scroll = window.retained.findConst(ScrollState, list_id);
        const bar = if (scroll) |state| state.track(.y) else null;
        return .{ .area = frame.hits[index].bounds, .alternate = bar };
    }

    /// A press on a button replaces any earlier request. Any other input except a resize
    /// may move the list, by wheel, scrollbar, or key, so it overtakes a request no frame
    /// has shown yet; a resize leaves the target for the next build to resolve.
    fn route(
        self: *VirtualListModel,
        frame: *const records.Frame,
        action: *const Action,
        on_scrollbar: bool,
    ) void {
        const events = vopr_events.lower(action);
        var pressed: ?Button = null;
        for (events.slice()) |*event| {
            const index = self.clicks.route(frame, event, on_scrollbar) orelse continue;
            const node = vopr_frame.findA11y(frame, frame.hits[index].id) orelse unreachable;
            assert(node.role == .button);
            pressed = Button.of(frame.text(node.name) orelse "");
        }
        if (pressed) |button| {
            self.request = .{ .button = button, .frame_number = null };
            return;
        }
        if (action.* == .resize) return;
        const request = self.request orelse return;
        if (request.frame_number != null) return;
        self.request = null;
        self.counts.requests_overtaken += 1;
    }

    fn observe(self: *VirtualListModel, window: *Window) void {
        const frame = window.rendered();
        if (frame.frame_number == self.frame_number_seen) return;
        assert(frame.frame_number > self.frame_number_seen);
        self.frame_number_seen = frame.frame_number;
        self.counts.frames += 1;
        self.checkOffset(window);
        const list_index = vopr_frame.findHit(frame, self.list_id) orelse {
            self.visible = .empty;
            self.list_bounds_seen = null;
            self.resolve(frame, null, undefined);
            return;
        };
        const list = frame.hits[list_index].bounds;
        const span = self.scanRows(frame, list_index, roomy(frame, list));
        const settled = if (self.list_bounds_seen) |seen| sameRect(seen, list) else false;
        self.list_bounds_seen = list;
        if (settled and roomy(frame, list)) {
            checkCoverage(frame, list, &span);
            self.counts.frames_covered += 1;
        }
        self.resolve(frame, list, &span);
    }

    /// The scroll offset stays within the range its content allows.
    fn checkOffset(self: *VirtualListModel, window: *Window) void {
        const state = window.retained.findConst(ScrollState, self.list_id) orelse return;
        assert(std.math.isFinite(state.offset_y));
        if (state.offset_y >= 0 and state.offset_y <= state.maxY()) {
            self.counts.offset_max = @max(self.counts.offset_max, state.offset_y);
            return;
        }
        std.debug.panic("vopr virtual_list: frame {d}: scroll offset {d} outside 0..{d}", .{
            window.rendered().frame_number, state.offset_y, state.maxY(),
        });
    }

    /// Reads the list's rows, which must be consecutive indices, each once, placed top
    /// to bottom; rows fully inside the list tile it with no space between them.
    fn scanRows(
        self: *VirtualListModel,
        frame: *const records.Frame,
        list_index: u32,
        tiles: bool,
    ) RowSpan {
        const list = frame.hits[list_index].bounds;
        var span: RowSpan = .{ .first = null, .last = null, .target = null };
        var visible: RowSet = .empty;
        var frame_rows: u32 = 0;
        for (frame.hits[0..frame.hit_count]) |*record| {
            if (record.parent != list_index) continue;
            const index = self.rowIndex(record.id) orelse continue;
            const hit: RowHit = .{ .index = index, .bounds = record.bounds };
            if (span.last) |last| checkNext(frame, list, &last, &hit, tiles);
            if (span.first == null) span.first = hit;
            span.last = hit;
            if (index == jump_row) span.target = record.bounds;
            visible.set(index);
            frame_rows += 1;
            if (!self.visible.isSet(index)) self.counts.rows_entered += 1;
            self.counts.row_index_max = @max(self.counts.row_index_max, index);
        }
        assert(frame_rows == visible.count());
        self.visible = visible;
        self.seen.setUnion(visible);
        self.counts.rows_seen = @intCast(self.seen.count());
        self.counts.rows_frame_max = @max(self.counts.rows_frame_max, frame_rows);
        return span;
    }

    /// Checks the frame a request's press built, if this is it.
    fn resolve(
        self: *VirtualListModel,
        frame: *const records.Frame,
        list: ?Rect,
        span: *const RowSpan,
    ) void {
        const request = self.request orelse return;
        const frame_number = request.frame_number orelse return;
        // Every built frame is displayed, and so observed, before the next one is built.
        assert(frame_number >= frame.frame_number);
        if (frame_number != frame.frame_number) return;
        self.request = null;
        const bounds = list orelse return std.debug.panic("vopr virtual_list: frame {d} " ++
            "built for {t} has no list", .{ frame.frame_number, request.button });
        if (!roomy(frame, bounds)) {
            self.counts.requests_cramped += 1;
            return;
        }
        switch (request.button) {
            .top => {
                checkTop(frame, bounds, span);
                self.counts.tops += 1;
            },
            .bottom => {
                checkBottom(frame, bounds, span);
                self.counts.bottoms += 1;
            },
            .jump => {
                checkJump(frame, bounds, span);
                self.counts.jumps += 1;
            },
        }
    }

    fn rowIndex(self: *const VirtualListModel, id: ElementId) ?u32 {
        var low: usize = 0;
        var high: usize = self.rows.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const candidate = @backingInt(self.rows[middle].id);
            if (candidate == @backingInt(id)) return self.rows[middle].index;
            if (candidate < @backingInt(id)) low = middle + 1 else high = middle;
        }
        return null;
    }
};

/// Whether the list has room to show a row, unclipped by the window: below that, every
/// row clips to nothing and no position is meaningful.
fn roomy(frame: *const records.Frame, list: Rect) bool {
    if (list.height <= list_padding * 2 + position_slop) return false;
    if (list.width <= ScrollState.scrollbar_room + list_padding * 2 + position_slop) return false;
    return list.y + list.height <= frame.viewport_height;
}

fn sameRect(a: Rect, b: Rect) bool {
    return a.x == b.x and a.y == b.y and a.width == b.width and a.height == b.height;
}

fn bottomOf(rect: Rect) f32 {
    assert(rect.height >= 0);
    return rect.y + rect.height;
}

/// Rows are consecutive and run top to bottom; with `tiles`, a list roomy enough that
/// rows are not clipped to nothing, rows inside it also meet edge to edge.
fn checkNext(
    frame: *const records.Frame,
    list: Rect,
    last: *const RowHit,
    next: *const RowHit,
    tiles: bool,
) void {
    if (next.index != last.index + 1) {
        std.debug.panic("vopr virtual_list: frame {d} shows row {d} after row {d}", .{
            frame.frame_number, next.index, last.index,
        });
    }
    if (next.bounds.y + position_slop < last.bounds.y) {
        std.debug.panic("vopr virtual_list: frame {d} places row {d} at y {d}, above row " ++
            "{d} at y {d}", .{
            frame.frame_number, next.index, next.bounds.y, last.index, last.bounds.y,
        });
    }
    if (!tiles) return;
    const inside = last.bounds.y > list.y + position_slop and
        bottomOf(next.bounds) < bottomOf(list) - position_slop;
    if (!inside) return;
    if (@abs(next.bounds.y - bottomOf(last.bounds)) <= position_slop) return;
    std.debug.panic("vopr virtual_list: frame {d}: row {d} ends at {d} but row {d} starts " ++
        "at {d}", .{
        frame.frame_number, last.index, bottomOf(last.bounds), next.index, next.bounds.y,
    });
}

/// The rows reach the list's top and bottom edges. A row's gap is empty space, so the
/// first row may start up to one gap (or, for row 0, the padding) below the top.
fn checkCoverage(frame: *const records.Frame, list: Rect, span: *const RowSpan) void {
    comptime assert(list_gap == list_padding);
    const first = span.first orelse return std.debug.panic("vopr virtual_list: frame {d} " ++
        "shows no rows in a {d} px list", .{ frame.frame_number, list.height });
    const last = span.last.?;
    if (first.bounds.y > list.y + list_gap + position_slop) {
        std.debug.panic("vopr virtual_list: frame {d}: the first row shown, {d}, starts at " ++
            "{d}, below the list top {d}", .{
            frame.frame_number, first.index, first.bounds.y, list.y,
        });
    }
    if (last.index + 1 == row_count) return;
    if (bottomOf(last.bounds) >= bottomOf(list) - position_slop) return;
    std.debug.panic("vopr virtual_list: frame {d}: the last row shown, {d}, ends at {d}, " ++
        "above the list bottom {d}", .{
        frame.frame_number, last.index, bottomOf(last.bounds), bottomOf(list),
    });
}

/// Top shows row 0 at the top of the list, inside its padding.
fn checkTop(frame: *const records.Frame, list: Rect, span: *const RowSpan) void {
    const first = span.first orelse return panicRows(frame, "Top");
    const expected = list.y + list_padding;
    if (first.index == 0 and @abs(first.bounds.y - expected) <= position_slop) return;
    std.debug.panic("vopr virtual_list: frame {d}: Top shows row {d} at y {d}; row 0 " ++
        "belongs at {d}", .{ frame.frame_number, first.index, first.bounds.y, expected });
}

/// Bottom shows the last row ending at the bottom of the list, inside its padding.
fn checkBottom(frame: *const records.Frame, list: Rect, span: *const RowSpan) void {
    const last = span.last orelse return panicRows(frame, "Bottom");
    const expected = bottomOf(list) - list_padding;
    const end = bottomOf(last.bounds);
    if (last.index + 1 == row_count and @abs(end - expected) <= position_slop) return;
    std.debug.panic("vopr virtual_list: frame {d}: Bottom shows row {d} ending at {d}; row " ++
        "{d} belongs ending at {d}", .{
        frame.frame_number, last.index, end, row_count - 1, expected,
    });
}

/// Jump centers row 500 in the list: the row spans the list's middle, and a row that
/// fits has its middle there.
fn checkJump(frame: *const records.Frame, list: Rect, span: *const RowSpan) void {
    const middle = list.y + list.height / 2;
    const target = span.target orelse {
        const first = if (span.first) |row| row.index else 0;
        const last = if (span.last) |row| row.index else 0;
        std.debug.panic("vopr virtual_list: frame {d}: Jump to {d} shows rows {d} to {d}", .{
            frame.frame_number, jump_row, first, last,
        });
    };
    const spans = target.y <= middle + position_slop and
        bottomOf(target) >= middle - position_slop;
    const fits = target.y > list.y + position_slop and
        bottomOf(target) < bottomOf(list) - position_slop;
    const centered = !fits or @abs(target.y + target.height / 2 - middle) <= position_slop;
    if (spans and centered) return;
    std.debug.panic("vopr virtual_list: frame {d}: Jump puts row {d} at {d}..{d}; the " ++
        "list's middle is {d}", .{
        frame.frame_number, jump_row, target.y, bottomOf(target), middle,
    });
}

fn panicRows(frame: *const records.Frame, button: []const u8) noreturn {
    std.debug.panic("vopr virtual_list: frame {d} built for {s} shows no rows", .{
        frame.frame_number, button,
    });
}
