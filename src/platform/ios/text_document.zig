//! The main-thread UITextInput snapshot. Core owns committed text. While UIKit edits,
//! this mirror answers its synchronous reads before core drains the queued operations.
//! Composition is a splice in the public document, not a committed edit in Gooey.

const std = @import("std");
const offsets = @import("text_offsets.zig");
const engine = @import("../../core/text_engine.zig");
const Edit = @import("../../input/events.zig").TextEditEvent;

const assert = std.debug.assert;
pub const Range = offsets.Range;

pub const Document = struct {
    committed: []u8,
    composed: []u8,
    len: u32 = 0,
    selection: Range = .{ .start = 0, .end = 0 },
    mark: ?Mark = null,
    owner: engine.ElementId = .root,
    serial: u64 = 1,
    revision: u64 = 0,
    capacity: u32 = 0,
    kind: engine.Kind = .input,

    const Mark = struct {
        // The substring in the composed buffer that replaced `selection`.
        len: u32,
        selected: Range,
    };

    pub fn text(self: *const Document) []const u8 {
        assert(self.selection.end <= self.len);
        assert(self.len <= self.committed.len);
        const mark = self.mark orelse return self.committed[0..self.len];
        return self.composed[0 .. self.len - (self.selection.end - self.selection.start) +
            mark.len];
    }

    pub fn selected(self: *const Document) Range {
        const mark = self.mark orelse return self.selection;
        assert(mark.selected.start >= self.selection.start);
        assert(mark.selected.end <= self.selection.start + mark.len);
        return mark.selected;
    }

    pub fn marked(self: *const Document) ?Range {
        const mark = self.mark orelse return null;
        return .{ .start = self.selection.start, .end = self.selection.start + mark.len };
    }

    pub fn snapshotMatches(
        self: *const Document,
        incoming: ?*const engine.ImeDocument,
        check_bytes: bool,
    ) bool {
        const source = incoming orelse return self.owner == .root;
        if (self.owner != source.owner) return false;
        if (self.revision != source.revision) return false;
        if (check_bytes) {
            if (!std.mem.eql(u8, self.committed[0..self.len], source.bytes)) return false;
        }
        if (self.selection.start != source.selection.start) return false;
        if (self.selection.end != source.selection.end) return false;
        if (self.marked()) |range| {
            return std.mem.eql(u8, self.text()[range.start..range.end], source.preedit);
        }
        return source.preedit.len == 0;
    }

    pub fn sync(self: *Document, incoming: ?*const engine.ImeDocument) void {
        const owner = if (incoming) |source| source.owner else .root;
        if (self.owner != owner) self.serial += 1;
        self.owner = owner;
        self.clearMark();
        const source = incoming orelse {
            @memset(self.committed[0..self.len], 0);
            self.len = 0;
            self.selection = .{ .start = 0, .end = 0 };
            return;
        };
        assert(source.bytes.len <= self.committed.len);
        assert(source.selection.end <= source.bytes.len);
        @memcpy(self.committed[0..source.bytes.len], source.bytes);
        if (source.bytes.len < self.len) @memset(self.committed[source.bytes.len..self.len], 0);
        self.len = @intCast(source.bytes.len);
        self.revision = source.revision;
        self.capacity = source.capacity;
        self.kind = source.kind;
        self.selection = .{ .start = source.selection.start, .end = source.selection.end };
        const units = offsets.toUnits(source.preedit, @intCast(source.preedit.len));
        self.setMark(source.preedit, .{ .start = units, .end = units });
    }

    pub fn setMark(self: *Document, preedit: []const u8, selection_units: Range) void {
        assert(self.selection.start <= self.selection.end);
        assert(self.selection.end <= self.len);
        self.clearMark();
        if (preedit.len == 0) return;
        const before = self.selection.start;
        const after = self.committed[self.selection.end..self.len];
        assert(before + preedit.len + after.len <= self.composed.len);
        const mark_end: u32 = before + @as(u32, @intCast(preedit.len));
        @memcpy(self.composed[0..before], self.committed[0..before]);
        @memcpy(self.composed[before..mark_end], preedit);
        @memcpy(self.composed[mark_end..][0..after.len], after);
        const mark_selection = offsets.toBytes(preedit, selection_units) orelse Range{
            .start = @intCast(preedit.len),
            .end = @intCast(preedit.len),
        };
        self.mark = .{
            .len = @intCast(preedit.len),
            .selected = .{
                .start = before + mark_selection.start,
                .end = before + mark_selection.end,
            },
        };
        assert(self.selected().end <= mark_end);
    }

    pub fn clearMark(self: *Document) void {
        const mark = self.mark orelse return;
        assert(mark.len > 0);
        assert(self.selection.start + mark.len <= self.composed.len);
        @memset(self.composed[0..self.text().len], 0);
        self.mark = null;
    }

    pub fn replace(self: *Document, range: Range, value: []const u8) ?Edit {
        assert(self.owner.isKeyed());
        assert(range.end <= self.len);
        const edit_range: Edit.Range = .{ .start = range.start, .end = range.end };
        const kept = engine.replacementFit(self.committed[0..self.len], .{
            .range = edit_range,
            .capacity = self.capacity,
        }, value) orelse return null;
        self.clearMark();
        const revision = self.revision;
        const cursor = range.start + kept;
        const tail = self.committed[range.end..self.len];
        const target = self.committed[cursor..][0..tail.len];
        if (cursor > range.end) {
            std.mem.copyBackwards(u8, target, tail);
        } else {
            std.mem.copyForwards(u8, target, tail);
        }
        @memcpy(self.committed[range.start..cursor], value[0..kept]);
        const previous_len = self.len;
        self.len = cursor + @as(u32, @intCast(tail.len));
        if (self.len < previous_len) @memset(self.committed[self.len..previous_len], 0);
        if (range.start != range.end or kept > 0) self.revision +%= 1;
        self.selection = .{ .start = cursor, .end = cursor };
        assert(self.len <= self.capacity);
        return .{
            .owner = self.owner,
            .revision = revision,
            .range = edit_range,
            .replacement = value[0..kept],
        };
    }
};

test "marked UTF-16 selection is relative to the caret in the virtual document" {
    var committed: [32]u8 = undefined;
    var composed: [64]u8 = undefined;
    var document: Document = .{ .committed = &committed, .composed = &composed };
    document.sync(&.{
        .owner = engine.ElementId.root.child(.{ .name = "field" }),
        .revision = 8,
        .kind = .input,
        .bytes = "aéz",
        .preedit = "",
        .selection = .{ .start = 1, .end = 3 },
        .capacity = committed.len,
    });
    document.setMark("仮🍊", .{ .start = 1, .end = 3 });
    try std.testing.expectEqualStrings("a仮🍊z", document.text());
    try std.testing.expectEqual(Range{ .start = 1, .end = 8 }, document.marked().?);
    try std.testing.expectEqual(Range{ .start = 4, .end = 8 }, document.selected());
    try std.testing.expectEqual(@as(u32, 4), offsets.toUnits(document.text(), 8));
    const event = document.replace(document.selection, "かな").?;
    try std.testing.expectEqual(@as(u64, 8), event.revision);
    try std.testing.expectEqualStrings("aかなz", document.text());
    try std.testing.expectEqual(null, document.marked());
}
