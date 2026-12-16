const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Key = gooey.Key;

pub fn List(comptime Row: type) type {
    comptime {
        assert(@FieldType(Row, "index") == u32);
        assert(@hasDecl(Row, "row_height") != @hasDecl(Row, "height"));
        if (@hasDecl(Row, "row_height")) assert(Row.row_height >= 1);
        if (@hasDecl(Row, "height")) assert(Row.count_max <= list_count_max);
    }
    return struct {
        key: []const u8,
        count: u32,
        gap: f32 = 0,
        style: ui.Style = .{},
        anchor: ui.ScrollAnchor = .start,

        const Self = @This();

        pub fn scrollTo(
            effects: *gooey.Effects,
            list: gooey.ElementId,
            index: u32,
            alignment: ui.ScrollAlignment,
        ) void {
            assert(list.isKeyed());
            effects.scrollTo(list, .{ .child = .{
                .key = .{ .index = index },
                .alignment = alignment,
            } });
        }
        const uniform = @hasDecl(Row, "row_height");
        const sum_count_max: u32 = if (uniform) list_count_max else Row.count_max;

        pub fn render(self: Self, cx: *Cx) void {
            assert(self.key.len > 0);
            assert(self.gap >= 0);
            self.checkStyle();
            if (!(uniform and self.multiplies())) self.checkCount();
            const key = Key{ .name = self.key };
            const position = cx.scroll(cx.id(key)) orelse Cx.ScrollPosition{
                .offset_x = 0,
                .offset_y = 0,
                .viewport = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
                .target = null,
                .at_end = true,
            };
            const width = self.rowWidth(&position);
            const range = self.visibleRows(cx, &position, width);
            assert(range.start <= range.end);
            assert(range.end <= self.count);
            self.checkRowsVisible(cx, range.end - range.start);
            var style = self.style;
            style.width = .{ .grow = 1 };
            style.height = .{ .grow = 1 };
            style.scroll = .{ .anchor = self.anchor };
            cx.render(ui.box(.{ .key = key, .style = style }, .{
                spacer(range.above),
                ListRows(Row){
                    .start = range.start,
                    .end = range.end,
                    .count = self.count,
                    .gap = self.gap,
                    .width = width,
                },
                spacer(range.below),
            }));
        }

        fn checkStyle(self: Self) void {
            assert(self.style.width == .fit);
            assert(self.style.height == .fit);
            assert(self.style.scroll == null);
            assert(self.style.gap == 0);
            assert(self.style.direction == .column);
        }

        fn checkRowsVisible(self: Self, cx: *Cx, rows_visible: u32) void {
            const element_count_max = cx.limits().build.element_count_frame_max;
            if (rows_visible <= element_count_max) return;
            std.debug.panic("List \"{s}\": {d} rows in view, more than " ++
                "build.element_count_frame_max {d}. Raise it or show fewer rows.", .{
                self.key, rows_visible, element_count_max,
            });
        }

        fn checkCount(self: Self) void {
            if (self.count <= sum_count_max) return;
            if (uniform) {
                std.debug.panic("List \"{s}\" of {d} rows: rows {d} px with gap {d} do " ++
                    "not sum exactly in f32, which caps the list at {d} rows. Use a row " ++
                    "height and gap on a coarser grid, such as whole pixels.", .{
                    self.key, self.count, Row.row_height, self.gap, sum_count_max,
                });
            }
            std.debug.panic("List \"{s}\" of {d} rows: capacity {d}. Raise {s}.count_max.", .{
                self.key, self.count, sum_count_max, @typeName(Row),
            });
        }

        fn visibleRows(
            self: Self,
            cx: *Cx,
            state: *const Cx.ScrollPosition,
            width: f32,
        ) ListRange {
            const padding = self.style.padding;
            const rows_height = self.contentHeight(cx, width);
            const offset_max = @max(0, rows_height - viewHeight(self.style, state));
            const offset = self.offsetFor(cx, state, .{ .offset_max = offset_max, .width = width });
            const view_top = std.math.clamp(offset, 0, offset_max) - padding.top;
            const range = if (uniform and self.multiplies())
                uniformRows(view_top, state.viewport.height, self.count, self.gap)
            else
                self.variableRows(cx, .{
                    .top = view_top,
                    .height = state.viewport.height,
                    .width = width,
                });
            const end_top = if (uniform and self.multiplies())
                pitch(self.gap) * @as(f32, @floatFromInt(range.end))
            else
                range.below;
            const below = if (range.end == self.count) 0 else belowSpacer(end_top, rows_height);
            assert(range.above >= 0);
            assert(below >= 0);
            var result = range;
            result.below = below;
            return result;
        }

        fn offsetFor(
            self: Self,
            cx: *Cx,
            state: *const Cx.ScrollPosition,
            options: struct { offset_max: f32, width: f32 },
        ) f32 {
            const offset_max = options.offset_max;
            assert(offset_max >= 0);
            if (state.target) |target| switch (target) {
                .start => return 0,
                .end => return offset_max,
                .offset => |offset| return offset.y,
                .child => |child| {
                    const index = child.index orelse return state.offset_y;
                    if (index >= self.count) return state.offset_y;
                    const view = viewHeight(self.style, state);
                    const top = self.rowTop(cx, @intCast(index), options.width);
                    const height = self.rowBox(cx, @intCast(index), options.width);
                    return alignRow(child.alignment, top, height, view, state.offset_y);
                },
            };
            if (self.anchor == .end and state.at_end) return offset_max;
            return state.offset_y;
        }

        fn rowTop(self: Self, cx: *Cx, index: u32, width: f32) f32 {
            assert(index < self.count);
            if (uniform and self.multiplies()) {
                return pitch(self.gap) * @as(f32, @floatFromInt(index));
            }
            var top: f32 = 0;
            var row: u32 = 0;
            while (row < index) : (row += 1) top += self.rowBox(cx, row, width);
            return top;
        }

        fn contentHeight(self: Self, cx: *Cx, width: f32) f32 {
            if (self.count == 0) return 0;
            const last = self.count - 1;
            if (uniform and self.multiplies()) {
                return pitch(self.gap) * @as(f32, @floatFromInt(last)) + Row.row_height;
            }
            return self.rowTop(cx, last, width) + self.rowBox(cx, last, width);
        }

        fn rowBox(self: Self, cx: *Cx, index: u32, width: f32) f32 {
            assert(index < self.count);
            const gap: f32 = if (index + 1 < self.count) self.gap else 0;
            return listRowHeight(Row, cx, index, width) + gap;
        }

        fn multiplies(self: Self) bool {
            if (comptime !uniform) return false;
            if (self.count == 0) return true;
            const row_pitch = pitch(self.gap);
            const row_height: f32 = Row.row_height;
            if (row_pitch >= 1 << 24) return false;
            const grid = @min(gridExponent(row_pitch), gridExponent(row_height));
            const pitch_steps = std.math.ldexp(@as(f64, row_pitch), -grid);
            const height_steps = std.math.ldexp(@as(f64, row_height), -grid);
            const last: f64 = @floatFromInt(self.count - 1);
            return pitch_steps * last + height_steps < 1 << 24;
        }

        fn rowWidth(self: Self, state: *const Cx.ScrollPosition) f32 {
            const padding = self.style.padding;
            assert(state.viewport.width >= 0);
            const width = @max(0, state.viewport.width - padding.left - padding.right);
            assert(width <= state.viewport.width);
            return width;
        }

        fn pitch(gap: f32) f32 {
            return Row.row_height + gap;
        }

        fn uniformRows(view_top: f32, view_height: f32, count: u32, gap: f32) ListRange {
            const row_pitch = pitch(gap);
            const first: u32 = @intFromFloat(@floor(@max(0, view_top) / row_pitch));
            assert(view_height >= 0);
            const shown: u32 = @intFromFloat(@ceil(view_height / row_pitch));
            const start = @min(first, count);
            const end = @min(count, start + shown + 1);
            const above = row_pitch * @as(f32, @floatFromInt(start));
            return .{ .start = start, .end = end, .above = above, .below = 0 };
        }

        fn variableRows(self: Self, cx: *Cx, view: ListView) ListRange {
            const count = self.count;
            assert(count <= sum_count_max);
            assert(view.height >= 0);
            var top: f32 = 0;
            var index: u32 = 0;
            while (index < count) : (index += 1) {
                const height = listRowHeight(Row, cx, index, view.width);
                if (top + height > view.top) break;
                top += self.rowBox(cx, index, view.width);
            }
            const start = index;
            const above = top;
            const view_bottom = view.top + view.height;
            while (index < count) : (index += 1) {
                if (index > start and top >= view_bottom) break;
                top += self.rowBox(cx, index, view.width);
            }
            return .{ .start = start, .end = index, .above = above, .below = top };
        }

        fn spacer(height: f32) ui.Box.Element(@TypeOf(.{})) {
            assert(height >= 0);
            return ui.box(.{ .style = .{ .height = .{ .fixed = height } } }, .{});
        }
    };
}

const ListRange = struct { start: u32, end: u32, above: f32, below: f32 };

fn viewHeight(style: ui.Style, state: *const Cx.ScrollPosition) f32 {
    assert(state.viewport.height >= 0);
    const padding = style.padding;
    return @max(0, state.viewport.height - (padding.top + padding.bottom));
}

fn belowSpacer(end_top: f32, rows_height: f32) f32 {
    assert(end_top >= 0);
    assert(end_top <= rows_height);
    const exact = @as(f64, rows_height) - @as(f64, end_top);
    var below: f32 = @floatCast(exact);
    if (below < exact) below = std.math.nextAfter(f32, below, std.math.inf(f32));
    assert(below >= exact);
    assert(end_top + below >= rows_height);
    return below;
}

fn gridExponent(value: f32) i32 {
    assert(std.math.isNormal(value));
    assert(value > 0);
    const bits: u32 = @bitCast(value);
    const mantissa: u32 = (bits & 0x7f_ffff) | 0x80_0000;
    const exponent: i32 = @as(i32, @intCast(bits >> 23)) - 127 - 23;
    return exponent + @as(i32, @ctz(mantissa));
}

const ListView = struct { top: f32, height: f32, width: f32 };

fn alignRow(alignment: ui.ScrollAlignment, top: f32, height: f32, view: f32, current: f32) f32 {
    assert(height >= 0);
    assert(view >= 0);
    return switch (alignment) {
        .start => top,
        .center => top + height / 2 - view / 2,
        .end => top + height - view,
        .nearest => blk: {
            if (top < current or height > view) break :blk top;
            const overshoot = top + height - (current + view);
            break :blk if (overshoot > 0) current + overshoot else current;
        },
    };
}

pub const list_count_max: u32 = 65_536;

fn listRowHeight(comptime Row: type, cx: *Cx, index: u32, width: f32) f32 {
    assert(width >= 0);
    const height: f32 = if (@hasDecl(Row, "row_height"))
        Row.row_height
    else
        Row.height(cx, index, width);
    assert(height >= 0);
    return height;
}

fn ListRows(comptime Row: type) type {
    return struct {
        start: u32,
        end: u32,
        count: u32,
        gap: f32,
        width: f32,

        pub fn render(self: @This(), cx: *Cx) void {
            assert(self.start <= self.end);
            assert(self.end <= self.count);
            assert(self.end - self.start <= cx.limits().build.element_count_frame_max);
            var index = self.start;
            while (index < self.end) : (index += 1) {
                const gap: f32 = if (index + 1 < self.count) self.gap else 0;
                const height = listRowHeight(Row, cx, index, self.width);
                cx.render(ui.box(.{ .key = .{ .index = index }, .style = .{
                    .width = .{ .grow = 1 },
                    .height = .{ .fixed = height + gap },
                    .padding = .{ .bottom = gap },
                } }, .{Row{ .index = index }}));
            }
        }
    };
}
