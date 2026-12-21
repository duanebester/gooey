//! Storage, per-edit work and per-frame sweep bounds are in docs/text-buffers.md.
const std = @import("std");
const assert = std.debug.assert;
const clipboard = @import("clipboard.zig");
const handler = @import("handler.zig");
const entities = @import("entities.zig");
const cx_mod = @import("cx.zig");

/// Keep this inline in root, entity or retained state. A draft outlives its editor.
/// Once mounted, use set or clear rather than assigning or moving the entire buffer.
pub fn TextBuffer(comptime capacity: u32) type {
    comptime assert(capacity > 0);
    return extern struct {
        header: Header = .{},
        bytes: [capacity]u8 = undefined,

        const Self = @This();
        comptime {
            assert(@offsetOf(Self, "bytes") == @sizeOf(Header));
        }

        pub fn init(comptime value: []const u8) Self {
            comptime assert(value.len <= capacity);
            comptime assert(std.unicode.utf8ValidateSlice(value));
            // Large drafts must be initialized in place with set during on_init.
            comptime assert(@sizeOf(Self) <= 50 * 1024);
            var result: Self = .{};
            @memcpy(result.bytes[0..value.len], value);
            result.header.len = value.len;
            return result;
        }

        /// Take a new binding every build. It records which owner holds the buffer now,
        /// so a binding kept after that owner is released refuses every access.
        pub fn binding(self: *Self, cx: *cx_mod.Cx) TextBinding {
            const result = self.binding_in(cx_mod.windowOf(cx).store);
            assert(result.header == &self.header);
            assert(result.capacity == capacity);
            return result;
        }

        /// The same as `binding`, for code that holds the store rather than a build context.
        pub fn binding_in(self: *Self, store: *const handler.Store) TextBinding {
            assert(self.header.len <= capacity);
            assert(@intFromPtr(&self.bytes) == @intFromPtr(&self.header) + @sizeOf(Header));
            const result = TextBinding.locate(&self.header, capacity, store);
            assert(result.live());
            return result;
        }

        pub fn text(self: *const Self) []const u8 {
            assert(self.header.len <= capacity);
            return self.bytes[0..self.header.len];
        }

        /// Keep the longest whole UTF-8 prefix that fits. The source may be a subrange.
        pub fn set(self: *Self, value: []const u8) void {
            write(&self.header, capacity, value);
            assert(self.header.len <= capacity);
        }

        pub fn clear(self: *Self) void {
            self.set("");
            assert(self.header.len == 0);
        }
    };
}

pub const Header = extern struct {
    revision: u64 = 0,
    frame: u64 = 0,
    store: usize = 0,
    editor: usize = 0,
    len: u32 = 0,
};

/// A checked borrow of one owner's TextBuffer. Creation records the owner's slot
/// generation, so a binding kept past a release, removal or slot reuse cannot reach the
/// next owner's draft: `live` turns false and every access panics.
pub const TextBinding = struct {
    header: *Header,
    capacity: u32,
    expected: u32 = 0,
    // Root owners leave both null because the root lives as long as the store. Generation
    // and state arrays live for the window lifetime, even after slot reuse.
    generation: ?*const u32 = null,
    state: ?*const entities.SlotState = null,

    pub fn live(self: *const TextBinding) bool {
        assert(self.capacity > 0);
        if (self.state != null) assert(self.generation != null);
        if (self.generation) |current| {
            if (current.* != self.expected) return false;
        }
        if (self.state) |state| {
            if (state.* != .live) return false;
        }
        assert(self.header.len <= self.capacity);
        return true;
    }

    /// The buffer and owner lifetime a binding records, small enough for retained state.
    /// An address lies in exactly one owner region, so the header fixes the generation.
    pub const Identity = struct {
        header: *const Header,
        expected: u32,
    };

    pub fn identity(self: *const TextBinding) Identity {
        assert(self.capacity > 0);
        if (self.state != null) assert(self.generation != null);
        return .{ .header = self.header, .expected = self.expected };
    }

    /// True when both borrow the same buffer during the same owner lifetime.
    pub fn same_document(self: *const TextBinding, other: *const TextBinding) bool {
        assert(self.capacity > 0);
        assert(other.capacity > 0);
        if (self.header != other.header) return false;
        assert(self.generation == other.generation);
        assert(self.capacity == other.capacity);
        return self.expected == other.expected;
    }

    pub fn storage(self: *const TextBinding) []u8 {
        self.check_live();
        const bytes = storage_of(self.header, self.capacity);
        assert(bytes.len == self.capacity);
        return bytes;
    }

    pub fn text(self: *const TextBinding) []const u8 {
        self.check_live();
        const bytes = storage_of(self.header, self.capacity)[0..self.header.len];
        assert(bytes.len <= self.capacity);
        return bytes;
    }

    pub fn set(self: *const TextBinding, value: []const u8) void {
        self.check_live();
        write(self.header, self.capacity, value);
        assert(self.header.len <= value.len);
    }

    pub fn commit(self: *const TextBinding, len: u32) void {
        self.check_live();
        const revision = self.header.revision;
        commit_length(self.header, self.capacity, len);
        assert(self.header.len == len);
        assert(self.header.revision == revision + 1);
    }

    fn check_live(self: *const TextBinding) void {
        if (self.live()) return;
        std.debug.panic(
            "TextBinding({d}) outlived its owner: generation {d}, owner generation {d}. " ++
                "Take a new binding from the TextBuffer every build.",
            .{ self.capacity, self.expected, self.generation.?.* },
        );
    }

    // One range check per registered entity pool and retained size class, never per slot.
    pub fn locate(header: *Header, capacity: u32, store: *const handler.Store) TextBinding {
        assert(capacity > 0);
        assert(store.pool_count <= store.pools.len);
        const address = @intFromPtr(header);
        if (slot_in(address, capacity, .{
            .base = @intFromPtr(store.root_state),
            .stride = store.root_size,
            .count = 1,
        }) != null) {
            return .{ .header = header, .capacity = capacity };
        }
        for (store.pools[0..store.pool_count]) |*pool| {
            const app = pool.app_pool orelse continue;
            const slot = slot_in(address, capacity, .{
                .base = @intFromPtr(pool.base),
                .stride = pool.stride,
                .count = app.capacity(),
            }) orelse continue;
            if (app.states[slot] != .live) @panic("TextBuffer owner is not live");
            return .{
                .header = header,
                .capacity = capacity,
                .expected = app.generations[slot],
                .generation = &app.generations[slot],
                .state = &app.states[slot],
            };
        }
        if (store.retained) |retained| {
            for (&retained.slabs) |*slab| {
                const slot = slot_in(address, capacity, .{
                    .base = @intFromPtr(slab.bytes.ptr),
                    .stride = slab.stride,
                    .count = slab.slotCount(),
                }) orelse continue;
                if (!slab.meta[slot].in_use) @panic("TextBuffer owner was released");
                return .{
                    .header = header,
                    .capacity = capacity,
                    .expected = slab.generations[slot],
                    .generation = &slab.generations[slot],
                };
            }
        }
        @panic("TextBuffer must live inline in this window's root, entity or retained state");
    }
};

fn storage_of(header: *Header, capacity: u32) []u8 {
    assert(capacity > 0);
    assert(header.len <= capacity);
    const base: [*]u8 = @ptrCast(header);
    return base[@sizeOf(Header)..][0..capacity];
}

fn write(header: *Header, capacity: u32, value: []const u8) void {
    const kept = clipboard.prefixFitting(value, capacity);
    assert(kept <= capacity);
    assert(std.unicode.utf8ValidateSlice(value[0..kept]));
    @memmove(storage_of(header, capacity)[0..kept], value[0..kept]);
    commit_length(header, capacity, @intCast(kept));
    assert(header.len == kept);
}

fn commit_length(header: *Header, capacity: u32, len: u32) void {
    assert(len <= capacity);
    assert(header.len <= capacity);
    if (header.revision == std.math.maxInt(u64)) @panic("TextBuffer revision exhausted");
    if (len < header.len) @memset(storage_of(header, capacity)[len..header.len], 0);
    header.len = len;
    header.revision += 1;
}

fn slot_in(address: usize, capacity: u32, region: struct {
    base: usize,
    stride: usize,
    count: u32,
}) ?u32 {
    assert(capacity > 0);
    if (address < region.base) return null;
    if (region.stride == 0) return null;
    const offset = address - region.base;
    const slot = @divFloor(offset, region.stride);
    if (slot >= region.count) return null;
    const room = region.stride - offset % region.stride;
    if (room < @sizeOf(Header)) @panic("TextBuffer header crosses its owner's boundary");
    if (capacity > room - @sizeOf(Header)) {
        @panic("TextBuffer crosses its owner's boundary");
    }
    assert(slot < region.count);
    assert(capacity <= room - @sizeOf(Header));
    return @intCast(slot);
}

test "a draft accepts exact capacity, trims in place and never splits a scalar" {
    var draft: TextBuffer(5) = .{};
    draft.set("ab界");
    try std.testing.expectEqualStrings("ab界", draft.text());
    draft.set(draft.text()[2..]);
    try std.testing.expectEqualStrings("界", draft.text());
    try std.testing.expectEqualSlices(u8, &.{ 0, 0 }, draft.bytes[3..]);
    draft.set("abc界");
    try std.testing.expectEqualStrings("abc", draft.text());
    draft.clear();
    try std.testing.expect(std.mem.allEqual(u8, &draft.bytes, 0));
    try std.testing.expectEqualStrings("", draft.text());
    try std.testing.expectEqual(4, draft.header.revision);
}
