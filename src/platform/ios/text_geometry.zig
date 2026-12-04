//! Maps UIKit points to the same text origin, lines, and shaping that Gooey paints.
const std = @import("std");
const records = @import("../../core/records.zig");
const engine = @import("../../core/text_engine.zig");
const TextSystem = @import("../../text/mod.zig").TextSystem;
const offsets = @import("text_offsets.zig");
const uikit = @import("uikit.zig");

const assert = std.debug.assert;

pub const empty_rect = rect(0, 0, 0, 0);
// Per query: at most one document scan and two width measurements per visible row.
// UIKit needs only visible rows. This covers 128 rows at the smallest supported size.
pub const selection_row_count_max: u32 = 128;
pub const Selection = struct { bounds: uikit.CGRect, start: bool, end: bool };

pub const Geometry = struct {
    layout: records.ImeLayout,
    line_height: f64,
    single_line: bool,
    text: []const u8,
    system: *TextSystem,
    scratch: *std.heap.FixedBufferAllocator,

    pub fn caret(self: *const Geometry, byte: u32) uikit.CGRect {
        const line = self.lineAt(byte);
        return rect(self.x(line, byte), self.y(line), 1.5, self.line_height);
    }

    fn lineAt(self: *const Geometry, byte: u32) Line {
        assert(offsets.isBoundary(self.text, byte));
        var line: Line = .{};
        if (self.single_line) return line;
        for (self.text[0..byte], 0..) |value, index| {
            if (value == '\n') line.advance(@intCast(index + 1));
        }
        return line;
    }

    pub fn hit(self: *const Geometry, point: uikit.CGPoint) u32 {
        assert(std.math.isFinite(point.x));
        assert(std.math.isFinite(point.y));
        const row = @max(0, @floor((point.y - self.layout.first_line_y) / self.line_height));
        var line: Line = .{};
        for (self.text, 0..) |value, index| {
            if (self.single_line or value != '\n') continue;
            if (row <= @as(f64, @floatFromInt(line.row))) {
                return self.hitColumn(line, @intCast(index), point.x);
            }
            line.advance(@intCast(index + 1));
        }
        return self.hitColumn(line, @intCast(self.text.len), point.x);
    }

    pub fn firstRect(self: *const Geometry, range: offsets.Range) uikit.CGRect {
        assert(range.start <= range.end);
        assert(offsets.isBoundary(self.text, range.end));
        const line = self.lineAt(range.start);
        const left = self.x(line, range.start);
        var end = range.end;
        if (!self.single_line) {
            if (std.mem.indexOfScalar(u8, self.text[range.start..range.end], '\n')) |index| {
                end = range.start + @as(u32, @intCast(index));
            }
        }
        const right = self.x(line, end);
        return rect(left, self.y(line), @max(1.5, right - left), self.line_height);
    }

    pub fn selectionRects(
        self: *const Geometry,
        range: offsets.Range,
        out: *[selection_row_count_max]Selection,
    ) []const Selection {
        assert(range.start < range.end);
        assert(range.end <= self.text.len);
        var line: Line = .{};
        var count: u32 = 0;
        for (self.text[0..range.end], 0..) |value, index| {
            if (self.single_line or value != '\n') continue;
            if (index >= range.start) {
                self.appendRect(line, range, @intCast(index), out, &count);
            }
            line.advance(@intCast(index + 1));
        }
        self.appendRect(line, range, range.end, out, &count);
        return out[0..count];
    }

    fn appendRect(
        self: *const Geometry,
        line: Line,
        range: offsets.Range,
        end: u32,
        out: *[selection_row_count_max]Selection,
        count: *u32,
    ) void {
        const viewport = self.layout.viewport;
        const top = self.y(line);
        if (top + self.line_height <= viewport.y) return;
        if (top >= viewport.y + viewport.height) return;
        const start = @max(range.start, line.start);
        assert(start <= end);
        const left = self.x(line, start);
        const right = @max(left + 1.5, self.x(line, end));
        const clipped_left = @max(viewport.x, left);
        const clipped_right = @min(viewport.x + viewport.width, right);
        if (clipped_right <= clipped_left) return;
        if (count.* == out.len) std.debug.panic(
            "iOS text selection rows: capacity {d}, requested {d}",
            .{ out.len, count.* + 1 },
        );
        out[count.*] = .{
            .bounds = rect(clipped_left, top, clipped_right - clipped_left, self.line_height),
            .start = start == range.start and left >= viewport.x,
            .end = end == range.end and right <= viewport.x + viewport.width,
        };
        count.* += 1;
    }

    fn hitColumn(self: *const Geometry, line: Line, end: u32, point_x: f64) u32 {
        assert(line.start <= end);
        assert(end <= self.text.len);
        const previous = self.useScratch();
        defer self.system.useRunAllocator(previous);
        const relative_x: f32 = @floatCast(point_x - self.layout.origin_x);
        return line.start + engine.hitColumn(self.system, self.text[line.start..end], relative_x)
            .caret;
    }

    fn x(self: *const Geometry, line: Line, end: u32) f64 {
        assert(line.start <= end);
        assert(end <= self.text.len);
        const previous = self.useScratch();
        defer self.system.useRunAllocator(previous);
        return self.layout.origin_x + engine.measureWidth(self.system, self.text[line.start..end]);
    }

    fn y(self: *const Geometry, line: Line) f64 {
        assert(self.line_height > 0);
        return self.layout.first_line_y + self.line_height * @as(f64, @floatFromInt(line.row));
    }

    fn useScratch(self: *const Geometry) std.mem.Allocator {
        assert(self.scratch.buffer.len > 0);
        assert(self.system.shaper != null);
        const previous = self.system.run_allocator;
        self.scratch.reset();
        self.system.useRunAllocator(self.scratch.allocator());
        return previous;
    }
};

const Line = struct {
    start: u32 = 0,
    row: u32 = 0,

    fn advance(self: *Line, next: u32) void {
        assert(next > self.start);
        self.start = next;
        self.row += 1;
    }
};

fn rect(left: f64, top: f64, width: f64, height: f64) uikit.CGRect {
    return .{ .origin = .{ .x = left, .y = top }, .size = .{ .width = width, .height = height } };
}
