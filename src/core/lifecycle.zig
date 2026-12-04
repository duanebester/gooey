const std = @import("std");

const assert = std.debug.assert;

pub const Lifecycle = enum { initializing, running, deinitializing };

pub const LifecycleGuard = struct {
    backing: std.mem.Allocator,
    lifecycle: Lifecycle,
    init_bytes: u64,
    init_allocations: u32,
    /// Bytes still owned at the end of startup, not cumulative allocator activity.
    reserved_bytes: u64,

    pub fn init(backing: std.mem.Allocator) LifecycleGuard {
        return .{
            .backing = backing,
            .lifecycle = .initializing,
            .init_bytes = 0,
            .init_allocations = 0,
            .reserved_bytes = 0,
        };
    }

    pub fn allocator(self: *LifecycleGuard) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn enterRunning(self: *LifecycleGuard) void {
        assert(self.lifecycle == .initializing);
        self.lifecycle = .running;
    }

    pub fn enterDeinitializing(self: *LifecycleGuard) void {
        assert(self.lifecycle != .deinitializing);
        self.lifecycle = .deinitializing;
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn fromContext(context: *anyopaque) *LifecycleGuard {
        return @ptrCast(@alignCast(context));
    }

    fn rejectRunning(self: *const LifecycleGuard, operation: []const u8, len: usize) void {
        if (self.lifecycle != .running) return;
        std.debug.panic("allocation after initialization: {s} of {d} bytes while the " ++
            "lifecycle is running (CLAUDE.md §2). Reserve the storage at init.", .{
            operation,
            len,
        });
    }

    fn alloc(
        context: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 {
        const self = fromContext(context);
        self.rejectRunning("alloc", len);
        if (self.lifecycle == .initializing) {
            self.init_bytes += len;
            self.init_allocations += 1;
        }
        const memory = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        if (self.lifecycle == .initializing) self.reserved_bytes += len;
        return memory;
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self = fromContext(context);
        self.rejectRunning("resize", new_len);
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.accountResize(memory, new_len);
        return true;
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self = fromContext(context);
        self.rejectRunning("remap", new_len);
        const result = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse
            return null;
        self.accountResize(memory, new_len);
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self = fromContext(context);
        self.rejectRunning("free", memory.len);
        self.accountResize(memory, 0);
        self.backing.rawFree(memory, alignment, ret_addr);
    }

    fn accountResize(self: *LifecycleGuard, memory: []const u8, new_len: usize) void {
        if (self.lifecycle != .initializing) return;
        assert(memory.len <= self.reserved_bytes);
        self.reserved_bytes = (self.reserved_bytes - memory.len) + new_len;
    }
};

test "the guard passes allocations through only outside running" {
    var guard = LifecycleGuard.init(std.testing.allocator);
    const gpa = guard.allocator();
    const bytes = try gpa.alloc(u8, 32);
    try std.testing.expectEqual(@as(u64, 32), guard.init_bytes);
    try std.testing.expectEqual(@as(u64, 32), guard.reserved_bytes);
    guard.enterRunning();
    try std.testing.expectEqual(Lifecycle.running, guard.lifecycle);
    guard.enterDeinitializing();
    gpa.free(bytes);
    try std.testing.expectEqual(@as(u32, 1), guard.init_allocations);
}

test "reservation excludes failed allocations and tracks resizing and startup frees" {
    var buffer: [80]u8 = undefined;
    var backing = std.heap.FixedBufferAllocator.init(&buffer);
    var guard = LifecycleGuard.init(backing.allocator());
    const gpa = guard.allocator();
    const kept = try gpa.alloc(u8, 24);
    var temporary = try gpa.alloc(u8, 16);
    try std.testing.expectError(error.OutOfMemory, gpa.alloc(u8, 41));
    try std.testing.expectEqual(@as(u64, 40), guard.reserved_bytes);
    try std.testing.expect(gpa.resize(temporary, 32));
    temporary = temporary.ptr[0..32];
    try std.testing.expectEqual(@as(u64, 56), guard.reserved_bytes);
    try std.testing.expect(!gpa.resize(temporary, 57));
    try std.testing.expectEqual(null, gpa.remap(temporary, 57));
    try std.testing.expectEqual(@as(u64, 56), guard.reserved_bytes);
    const smaller = gpa.remap(temporary, 10).?;
    try std.testing.expectEqual(@as(u64, 34), guard.reserved_bytes);
    gpa.free(smaller);
    try std.testing.expectEqual(@as(u64, 24), guard.reserved_bytes);
    gpa.free(kept);
    try std.testing.expectEqual(@as(u64, 0), guard.reserved_bytes);
}
