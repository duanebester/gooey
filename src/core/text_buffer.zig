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

        pub fn binding(self: *Self) TextBinding {
            assert(self.header.len <= capacity);
            assert(@intFromPtr(&self.bytes) == @intFromPtr(&self.header) + @sizeOf(Header));
            return .{ .header = &self.header, .capacity = capacity };
        }

        pub fn text(self: *const Self) []const u8 {
            assert(self.header.len <= capacity);
            return self.bytes[0..self.header.len];
        }

        /// Keep the longest whole UTF-8 prefix that fits. The source may be a subrange.
        pub fn set(self: *Self, value: []const u8) void {
            self.binding().set(value);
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

/// A build-time borrow. Only a checked `TextBinding.Owner` may cross a drain or sweep.
pub const TextBinding = struct {
    header: *Header,
    capacity: u32,

    /// Generation and state arrays live for the window lifetime, even after slot reuse.
    pub const Owner = struct {
        binding: TextBinding,
        generation: ?*const u32 = null,
        state: ?*const entities.SlotState = null,
        expected: u32 = 0,

        pub fn resolve(self: *const Owner) ?TextBinding {
            if (self.state != null) assert(self.generation != null);
            if (self.generation) |current| if (current.* != self.expected) return null;
            if (self.state) |state| if (state.* != .live) return null;
            assert(self.binding.header.len <= self.binding.capacity);
            return self.binding;
        }
    };

    pub fn storage(self: TextBinding) []u8 {
        assert(self.capacity > 0);
        assert(self.header.len <= self.capacity);
        const base: [*]u8 = @ptrCast(self.header);
        return base[@sizeOf(Header)..][0..self.capacity];
    }

    pub fn text(self: TextBinding) []const u8 {
        assert(self.header.len <= self.capacity);
        return self.storage()[0..self.header.len];
    }

    pub fn set(self: TextBinding, value: []const u8) void {
        const kept = clipboard.prefixFitting(value, self.capacity);
        assert(kept <= self.capacity);
        assert(std.unicode.utf8ValidateSlice(value[0..kept]));
        @memmove(self.storage()[0..kept], value[0..kept]);
        self.commit(@intCast(kept));
        assert(self.header.len == kept);
    }

    pub fn commit(self: TextBinding, len: u32) void {
        assert(len <= self.capacity);
        assert(self.header.len <= self.capacity);
        if (self.header.revision == std.math.maxInt(u64)) @panic("TextBuffer revision exhausted");
        if (len < self.header.len) @memset(self.storage()[len..self.header.len], 0);
        self.header.len = len;
        self.header.revision += 1;
    }

    pub fn owner(self: TextBinding, cx: *cx_mod.Cx) Owner {
        assert(self.capacity > 0);
        const result = self.locate(cx_mod.windowOf(cx).store);
        assert(result.binding.header == self.header);
        return result;
    }

    // One range check per registered entity pool and retained size class, never per slot.
    pub fn locate(self: TextBinding, store: *const handler.Store) Owner {
        assert(self.capacity > 0);
        assert(store.pool_count <= store.pools.len);
        if (self.slot_in(.{
            .base = @intFromPtr(store.root_state),
            .stride = store.root_size,
            .count = 1,
        }) != null) {
            return .{ .binding = self };
        }
        for (store.pools[0..store.pool_count]) |*pool| {
            const app = pool.app_pool orelse continue;
            const slot = self.slot_in(.{
                .base = @intFromPtr(pool.base),
                .stride = pool.stride,
                .count = app.capacity(),
            }) orelse continue;
            if (app.states[slot] != .live) @panic("TextBuffer owner is not live");
            return .{
                .binding = self,
                .generation = &app.generations[slot],
                .expected = app.generations[slot],
                .state = &app.states[slot],
            };
        }
        if (store.retained) |retained| {
            for (&retained.slabs) |*slab| {
                const slot = self.slot_in(.{
                    .base = @intFromPtr(slab.bytes.ptr),
                    .stride = slab.stride,
                    .count = slab.slotCount(),
                }) orelse continue;
                if (!slab.meta[slot].in_use) @panic("TextBuffer owner was released");
                return .{
                    .binding = self,
                    .generation = &slab.generations[slot],
                    .expected = slab.generations[slot],
                };
            }
        }
        @panic("TextBuffer must live inline in root, entity or retained state");
    }

    fn slot_in(self: TextBinding, region: struct {
        base: usize,
        stride: usize,
        count: u32,
    }) ?u32 {
        const address = @intFromPtr(self.header);
        if (address < region.base) return null;
        if (region.stride == 0) return null;
        const offset = address - region.base;
        const slot = @divFloor(offset, region.stride);
        if (slot >= region.count) return null;
        const room = region.stride - offset % region.stride;
        if (room < @sizeOf(Header)) @panic("TextBuffer header crosses its owner's boundary");
        if (self.capacity > room - @sizeOf(Header)) {
            @panic("TextBuffer crosses its owner's boundary");
        }
        assert(slot < region.count);
        assert(self.capacity <= room - @sizeOf(Header));
        return @intCast(slot);
    }
};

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
