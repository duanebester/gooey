//! Interns the fallback fonts CoreText substitutes for text the loaded faces cannot draw
//! (CJK, emoji, symbols), so every glyph in one fallback font carries the same `CTFont`
//! pointer from frame to frame.
//!
//! CoreText hands each `CTLine` its own `CTFont` objects: laying out the same text twice
//! yields two fallback fonts at different addresses that are the same font. Keyed by those
//! addresses, glyph and shaped-run caches never hit, and once a font is freed its address can
//! come back as a different font, so a stale entry would draw the wrong glyph. Interning keeps
//! one retained `CTFont` per distinct font for as long as caches may name it; caches key on
//! the interned pointer, which no other font can reuse while it is held.
//!
//! Identity is `CFEqual`, with `CFHash` as a filter. `CFEqual` on two `CTFont`s compares
//! their descriptors, point size and matrix, which is exactly what rasterization depends on:
//! fonts from separate layouts compare equal, while a different size, a skew matrix, or
//! another weight of the same family compare unequal. Names are not an identity: system UI
//! fallbacks such as `.PingFangUITextTC-Regular` have private names that `CTFontCreateWithName`
//! does not resolve.
//!
//! Sketch: one lookup per fallback run on a shaped-run cache miss, a pointer scan over at most
//! `fallback_font_count_max` (64 at `standard`) slots, then a hash scan with `CFEqual` only on
//! matching hashes. Storage is 16 bytes a slot, reserved at initialization.
//!
//! Exhaustion panics and names `fallback_font_count_max`, as the glyph cache does. Glyphs in a
//! font the table cannot hold have no stable cache key, so drawing them would mean rasterizing
//! and uploading each again every frame, which spends the upload budget and evicts other text.
//!
//! The table has no lock: only the shaper interns, and shaping already runs on one thread at a
//! time (the shaper's own buffers are shared the same way). `releaseAll` runs between frames.

const std = @import("std");
const ct = @import("bindings.zig");
const reservation = @import("../../../core/reservation.zig");
const limits = @import("../../../core/limits.zig");

const assert = std.debug.assert;

pub const FallbackFontTable = struct {
    fonts: []ct.CTFontRef,
    hashes: []ct.CFHashCode,
    count: u32,

    const Self = @This();

    pub fn init(self: *Self, font_count_max: u32) error{OutOfMemory}!void {
        assert(font_count_max > 0);
        assert(font_count_max <= limits.TextLimits.ceiling.fallback_font_count_max);

        self.fonts = try reservation.reserve(ct.CTFontRef, font_count_max);
        errdefer reservation.release(ct.CTFontRef, self.fonts, 0);

        self.hashes = try reservation.reserve(ct.CFHashCode, font_count_max);
        self.count = 0;

        assert(self.fonts.len == font_count_max);
        assert(self.hashes.len == font_count_max);
    }

    pub fn deinit(self: *Self) void {
        assert(self.count <= self.fonts.len);
        const used = self.count;
        self.releaseAll();
        reservation.release(ct.CFHashCode, self.hashes, used);
        reservation.release(ct.CTFontRef, self.fonts, used);
        self.* = undefined;
    }

    /// The interned font equal to `font`, interning (and retaining) `font` itself when none
    /// is. Panics when the table is full and holds no equal font. The result stays valid
    /// until `releaseAll`.
    pub fn intern(self: *Self, font: ct.CTFontRef) ct.CTFontRef {
        assert(@intFromPtr(font) != 0);
        assert(self.count <= self.fonts.len);
        const interned = self.fonts[0..self.count];
        for (interned) |candidate| {
            if (candidate == font) return candidate;
        }

        const hash = ct.CFHash(font);
        for (interned, self.hashes[0..self.count]) |candidate, candidate_hash| {
            if (candidate_hash != hash) continue;
            if (ct.CFEqual(candidate, font)) return candidate;
        }

        if (self.count < self.fonts.len) {
            _ = ct.CFRetain(font);
            self.fonts[self.count] = font;
            self.hashes[self.count] = hash;
            self.count += 1;
            assert(self.count <= self.fonts.len);
            assert(self.fonts[self.count - 1] == font);
            return font;
        } else {
            std.debug.panic("text pool 'fallback fonts' exhausted: capacity {d}, {d} in use, " ++
                "1 requested while shaping. " ++
                "Raise ResourceLimits.text.fallback_font_count_max.", .{
                self.fonts.len,
                self.count,
            });
        }
    }

    /// Releases every interned font. Callers first drop every cache entry and shaped run
    /// that names one, because a released font's address may be reused by another font.
    pub fn releaseAll(self: *Self) void {
        assert(self.count <= self.fonts.len);
        for (self.fonts[0..self.count]) |font| ct.CFRelease(font);
        self.count = 0;
        assert(self.count == 0);
    }
};

/// The font CoreText picks for the first run of `text` laid out in `base`, retained.
fn testLayoutRunFont(base: ct.CTFontRef, comptime text: []const u8) !ct.CTFontRef {
    const string = ct.createCFString(text) orelse return error.TestUnexpectedResult;
    defer ct.release(string);

    const attributes = ct.CFDictionaryCreateMutable(
        null,
        1,
        &ct.kCFTypeDictionaryKeyCallBacks,
        &ct.kCFTypeDictionaryValueCallBacks,
    ) orelse return error.TestUnexpectedResult;
    defer ct.release(attributes);
    ct.CFDictionarySetValue(attributes, @ptrCast(ct.kCTFontAttributeName), @ptrCast(base));

    const attributed = ct.CFAttributedStringCreate(null, string, @ptrCast(attributes)) orelse
        return error.TestUnexpectedResult;
    defer ct.release(attributed);

    const line = ct.CTLineCreateWithAttributedString(attributed) orelse
        return error.TestUnexpectedResult;
    defer ct.release(line);

    const runs = ct.CTLineGetGlyphRuns(line);
    try std.testing.expect(ct.CFArrayGetCount(runs) > 0);
    const run: ct.CTRunRef = @constCast(ct.CFArrayGetValueAtIndex(runs, 0));
    const font = ct.CFDictionaryGetValue(
        ct.CTRunGetAttributes(run),
        @ptrCast(ct.kCTFontAttributeName),
    ) orelse return error.TestUnexpectedResult;
    return ct.CFRetain(@constCast(font));
}

fn testCreateFont(size: f64) !ct.CTFontRef {
    const name = ct.createCFString("Helvetica") orelse return error.TestUnexpectedResult;
    defer ct.release(name);
    return ct.CTFontCreateWithName(name, size, null) orelse error.TestUnexpectedResult;
}

test "FallbackFontTable maps every object of one font to one retained slot" {
    // Two layouts of the same CJK text hand out separate fallback CTFont objects; both,
    // and the interned object itself, must resolve to the first object interned.
    const testing = std.testing;
    const base = try testCreateFont(14);
    defer ct.release(base);
    const first = try testLayoutRunFont(base, "聖誕節");
    defer ct.release(first);
    const second = try testLayoutRunFont(base, "聖誕節");
    defer ct.release(second);
    try testing.expect(first != base);
    try testing.expect(ct.CFEqual(first, second));

    var table: FallbackFontTable = undefined;
    try table.init(4);
    defer table.deinit();

    const first_retains = ct.CFGetRetainCount(first);
    const second_retains = ct.CFGetRetainCount(second);
    try testing.expectEqual(first, table.intern(first));
    try testing.expectEqual(first_retains + 1, ct.CFGetRetainCount(first));
    try testing.expectEqual(first, table.intern(first));
    try testing.expectEqual(first, table.intern(second));
    try testing.expectEqual(@as(u32, 1), table.count);
    try testing.expectEqual(first_retains + 1, ct.CFGetRetainCount(first));
    try testing.expectEqual(second_retains, ct.CFGetRetainCount(second));

    table.releaseAll();
    try testing.expectEqual(@as(u32, 0), table.count);
    try testing.expectEqual(first_retains, ct.CFGetRetainCount(first));
}

test "FallbackFontTable keeps a font at another size or matrix in its own slot" {
    const testing = std.testing;
    const base = try testCreateFont(14);
    defer ct.release(base);
    const regular = try testLayoutRunFont(base, "聖誕節");
    defer ct.release(regular);
    const larger = ct.CTFontCreateCopyWithAttributes(regular, 15, null, null) orelse
        return error.TestUnexpectedResult;
    defer ct.release(larger);
    const skew: ct.CGAffineTransform = .{ .a = 1, .b = 0, .c = 0.2, .d = 1, .tx = 0, .ty = 0 };
    const slanted = ct.CTFontCreateCopyWithAttributes(regular, 14, &skew, null) orelse
        return error.TestUnexpectedResult;
    defer ct.release(slanted);
    const named_again = try testCreateFont(14);
    defer ct.release(named_again);

    var table: FallbackFontTable = undefined;
    try table.init(8);
    defer table.deinit();

    try testing.expectEqual(regular, table.intern(regular));
    try testing.expectEqual(larger, table.intern(larger));
    try testing.expectEqual(slanted, table.intern(slanted));
    try testing.expectEqual(base, table.intern(base));
    try testing.expectEqual(base, table.intern(named_again));
    try testing.expectEqual(@as(u32, 4), table.count);
}

test "FallbackFontTable fills exactly and keeps finding the fonts it holds" {
    // A table filled to capacity must still resolve every held font, and any font equal to
    // one, without growing or retaining again; only a distinct font past capacity panics,
    // which this test cannot exercise in process. `releaseAll` makes room again.
    const testing = std.testing;
    const capacity: u32 = 3;
    var fonts: [capacity + 1]ct.CTFontRef = undefined;
    var created: usize = 0;
    defer for (fonts[0..created]) |font| ct.release(font);
    while (created < fonts.len) : (created += 1) {
        fonts[created] = try testCreateFont(@floatFromInt(10 + created));
    }

    var table: FallbackFontTable = undefined;
    try table.init(capacity);
    defer table.deinit();

    for (fonts[0..capacity]) |font| try testing.expectEqual(font, table.intern(font));
    try testing.expectEqual(capacity, table.count);

    const last_retains = ct.CFGetRetainCount(fonts[capacity - 1]);
    for (fonts[0..capacity]) |font| try testing.expectEqual(font, table.intern(font));
    const equal_to_last = try testCreateFont(@floatFromInt(10 + capacity - 1));
    defer ct.release(equal_to_last);
    try testing.expectEqual(fonts[capacity - 1], table.intern(equal_to_last));
    try testing.expectEqual(capacity, table.count);
    try testing.expectEqual(last_retains, ct.CFGetRetainCount(fonts[capacity - 1]));

    table.releaseAll();
    try testing.expectEqual(fonts[capacity], table.intern(fonts[capacity]));
    try testing.expectEqual(@as(u32, 1), table.count);
}
