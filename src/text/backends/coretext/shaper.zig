const std = @import("std");
const ct = @import("bindings.zig");
const types = @import("../../types.zig");
const CoreTextFace = @import("face.zig").CoreTextFace;
const FallbackFontTable = @import("fallback_fonts.zig").FallbackFontTable;
const limits = @import("../../../core/limits.zig");

const ShapedGlyph = types.ShapedGlyph;
const ShapedRun = types.ShapedRun;

pub const CoreTextShaper = struct {
    allocator: std.mem.Allocator,
    utf16_buf: [MAX_CLUSTER_MAP]ct.UniChar,

    glyph_buf: [MAX_GLYPHS_PER_RUN]ct.CGGlyph,
    position_buf: [MAX_GLYPHS_PER_RUN]ct.CGPoint,
    advance_buf: [MAX_GLYPHS_PER_RUN]ct.CGSize,
    index_buf: [MAX_GLYPHS_PER_RUN]ct.CFIndex,

    cluster_buf: [MAX_CLUSTER_MAP]u32,

    const Self = @This();

    const MAX_GLYPHS_PER_RUN: usize = 1024;
    const MAX_CLUSTER_MAP: usize = 2048;

    comptime {
        std.debug.assert(MAX_CLUSTER_MAP >= 2 * limits.run_codepoint_count_max);
        std.debug.assert(MAX_GLYPHS_PER_RUN >= limits.run_codepoint_count_max);
    }

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .utf16_buf = undefined,
            .glyph_buf = undefined,
            .position_buf = undefined,
            .advance_buf = undefined,
            .index_buf = undefined,
            .cluster_buf = undefined,
        };
    }

    pub fn deinit(self: *Self) void {
        self.* = undefined;
    }

    /// Shapes `text` in `face`. Glyphs CoreText draws from a fallback font name that font
    /// as interned in `fallback_fonts`; when the table is full they hold their own reference
    /// instead (`ShapedGlyph.font_owned`), released by `ShapedRun.deinit`.
    pub fn shape(
        self: *Self,
        face: *const CoreTextFace,
        text: []const u8,
        allocator: std.mem.Allocator,
        fallback_fonts: *FallbackFontTable,
    ) !ShapedRun {
        if (text.len == 0) {
            return ShapedRun{ .glyphs = &[_]ShapedGlyph{}, .width = 0 };
        }

        const utf16_len = try self.encodeUtf16(text);
        std.debug.assert(utf16_len <= MAX_CLUSTER_MAP);
        if (utf16_len == 0) {
            return ShapedRun{ .glyphs = &[_]ShapedGlyph{}, .width = 0 };
        }

        const line = try self.createLine(face, utf16_len);
        defer ct.release(line);

        const runs = ct.CTLineGetGlyphRuns(line);
        const run_count = ct.CFArrayGetCount(runs);

        var glyph_buffer: std.ArrayList(ShapedGlyph) = .empty;
        defer glyph_buffer.deinit(allocator);
        errdefer releaseOwnedFonts(glyph_buffer.items);

        var total_width: f32 = 0;
        var run_idx: ct.CFIndex = 0;
        while (run_idx < run_count) : (run_idx += 1) {
            const run: ct.CTRunRef = @ptrCast(@constCast(ct.CFArrayGetValueAtIndex(runs, run_idx)));
            total_width += try self.appendRunGlyphs(.{
                .run = run,
                .face = face,
                .cluster_map = self.cluster_buf[0..utf16_len],
                .fallback_fonts = fallback_fonts,
                .glyphs = &glyph_buffer,
                .allocator = allocator,
            });
        }

        const result = try glyph_buffer.toOwnedSlice(allocator);
        std.debug.assert(total_width >= 0);
        return ShapedRun{
            .glyphs = result,
            .width = total_width,
        };
    }

    /// Fills `utf16_buf` with `text` as UTF-16 and `cluster_buf` with the byte offset each
    /// unit starts from, and returns the unit count.
    fn encodeUtf16(self: *Self, text: []const u8) error{TextTooLong}!usize {
        var cluster_count: usize = 0;
        var byte_idx: u32 = 0;
        var iter = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
        while (iter.nextCodepoint()) |cp| {
            const start_byte = byte_idx;
            byte_idx = @intCast(iter.i);

            if (cp <= 0xFFFF) {
                if (cluster_count >= MAX_CLUSTER_MAP) return error.TextTooLong;
                self.utf16_buf[cluster_count] = @intCast(cp);
                self.cluster_buf[cluster_count] = start_byte;
                cluster_count += 1;
            } else {
                const adjusted = cp - 0x10000;
                if (cluster_count + 1 >= MAX_CLUSTER_MAP) return error.TextTooLong;
                self.utf16_buf[cluster_count] = @intCast(0xD800 + (adjusted >> 10));
                self.utf16_buf[cluster_count + 1] = @intCast(0xDC00 + (adjusted & 0x3FF));
                self.cluster_buf[cluster_count] = start_byte;
                self.cluster_buf[cluster_count + 1] = start_byte;
                cluster_count += 2;
            }
        }
        std.debug.assert(cluster_count <= MAX_CLUSTER_MAP);
        std.debug.assert(byte_idx <= text.len);
        return cluster_count;
    }

    /// Lays out the first `utf16_len` units of `utf16_buf` in `face`. The caller releases
    /// the line.
    fn createLine(self: *Self, face: *const CoreTextFace, utf16_len: usize) !ct.CTLineRef {
        std.debug.assert(utf16_len > 0);
        std.debug.assert(utf16_len <= MAX_CLUSTER_MAP);
        const cf_string = blk: {
            const objc = @import("objc");
            const NSString = objc.getClass("NSString") orelse return error.ClassNotFound;
            const ns_string = NSString.msgSend(
                objc.Object,
                "alloc",
                .{},
            ).msgSend(
                objc.Object,
                "initWithCharacters:length:",
                .{ &self.utf16_buf, utf16_len },
            );
            break :blk @as(ct.CFStringRef, @ptrCast(ns_string.value));
        };
        defer ct.release(cf_string);

        const attrs = ct.CFDictionaryCreateMutable(
            null,
            1,
            &ct.kCFTypeDictionaryKeyCallBacks,
            &ct.kCFTypeDictionaryValueCallBacks,
        ) orelse return error.AllocationFailed;
        defer ct.release(attrs);

        ct.CFDictionarySetValue(attrs, @ptrCast(ct.kCTFontAttributeName), @ptrCast(face.ct_font));

        const attr_string = ct.CFAttributedStringCreate(null, cf_string, @ptrCast(attrs)) orelse
            return error.AllocationFailed;
        defer ct.release(attr_string);

        return ct.CTLineCreateWithAttributedString(attr_string) orelse error.ShapingFailed;
    }

    const RunGlyphs = struct {
        run: ct.CTRunRef,
        face: *const CoreTextFace,
        cluster_map: []const u32,
        fallback_fonts: *FallbackFontTable,
        glyphs: *std.ArrayList(ShapedGlyph),
        allocator: std.mem.Allocator,
    };

    /// Appends the glyphs of one CoreText run and returns their total advance.
    fn appendRunGlyphs(self: *Self, options: RunGlyphs) !f32 {
        const glyph_count = ct.CTRunGetGlyphCount(options.run);
        if (glyph_count == 0) return 0;
        if (glyph_count > MAX_GLYPHS_PER_RUN) return error.RunTooLong;

        const font = runFont(options.run, options.face, options.fallback_fonts);
        const count: usize = @intCast(glyph_count);
        const glyphs = self.glyph_buf[0..count];
        const positions = self.position_buf[0..count];
        const advances = self.advance_buf[0..count];
        const indices = self.index_buf[0..count];

        const range = ct.CFRange.init(0, glyph_count);
        ct.CTRunGetGlyphs(options.run, range, glyphs.ptr);
        ct.CTRunGetPositions(options.run, range, positions.ptr);
        ct.CTRunGetAdvances(options.run, range, advances.ptr);
        ct.CTRunGetStringIndices(options.run, range, indices.ptr);

        try options.glyphs.ensureUnusedCapacity(options.allocator, count);
        var width: f32 = 0;
        for (0..count) |i| {
            const index = indices[i];
            const cluster = if (index >= 0 and index < options.cluster_map.len)
                options.cluster_map[@intCast(index)]
            else
                0;

            const x_offset: f32 = if (i == 0)
                0
            else
                @floatCast(positions[i].x - positions[i - 1].x - advances[i - 1].width);

            // An owned font takes one reference per glyph, released one per glyph.
            if (font.owned) _ = ct.CFRetain(font.ref.?);
            options.glyphs.appendAssumeCapacity(.{
                .glyph_id = glyphs[i],
                .x_offset = x_offset,
                .y_offset = @floatCast(positions[i].y),
                .x_advance = @floatCast(advances[i].width),
                .y_advance = @floatCast(advances[i].height),
                .cluster = cluster,
                .font_ref = font.ref,
                .font_owned = font.owned,
                .is_color = font.is_color,
            });
            width += @floatCast(advances[i].width);
        }
        return width;
    }
};

const RunFont = struct {
    /// Null for the shaped face itself.
    ref: ?ct.CTFontRef,
    /// Whether each glyph must take its own reference to `ref` (the table was full).
    owned: bool,
    is_color: bool,
};

/// The font a CoreText run draws in. A fallback font resolves to its interned copy, which
/// glyph caches can key on; past the table's capacity it stays the run's own font.
fn runFont(
    run: ct.CTRunRef,
    face: *const CoreTextFace,
    fallback_fonts: *FallbackFontTable,
) RunFont {
    const attributes = ct.CTRunGetAttributes(run);
    const value = ct.CFDictionaryGetValue(attributes, @ptrCast(ct.kCTFontAttributeName)) orelse
        return .{ .ref = null, .owned = false, .is_color = false };
    const font: ct.CTFontRef = @constCast(value);
    const traits = ct.CTFontGetSymbolicTraits(font);
    const is_color = (traits & ct.kCTFontTraitColorGlyphs) != 0;

    if (font == face.ct_font) {
        return .{ .ref = null, .owned = false, .is_color = is_color };
    } else {
        if (fallback_fonts.intern(font)) |interned| {
            if (std.debug.runtime_safety) std.debug.assert(ct.CFEqual(interned, font));
            return .{ .ref = interned, .owned = false, .is_color = is_color };
        } else {
            return .{ .ref = font, .owned = true, .is_color = is_color };
        }
    }
}

/// Drops the references owned glyphs took when shaping fails before the run exists.
fn releaseOwnedFonts(glyphs: []const ShapedGlyph) void {
    for (glyphs) |glyph| {
        if (glyph.font_owned) ct.CFRelease(glyph.font_ref.?);
    }
}
