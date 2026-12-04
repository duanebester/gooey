//! iOS compares live CPU reservation, not just pages touched on the first frame, with
//! the process's available dirty-memory budget. This is a startup check, not a promise
//! against future memory pressure. UIKit/driver allocations and allocator overhead are
//! outside Gooey's accounting; Metal checks its working set separately.

const std = @import("std");
const builtin = @import("builtin");
const ResourceLimits = @import("../../core/limits.zig").ResourceLimits;
const assert = std.debug.assert;

pub extern "c" fn os_proc_available_memory() usize;

pub const Budget = struct {
    reserved_bytes: u64,
    available_bytes: u64,

    pub fn validate(self: Budget, comptime limits: *const ResourceLimits) void {
        const profile = comptime profileName(limits);
        const measurable = self.check(builtin.abi == .simulator) catch std.debug.panic(
            "iOS CPU memory budget ({s}): reserved {d} bytes, available {d} bytes; " ++
                "select a smaller ResourceLimits profile",
            .{ profile, self.reserved_bytes, self.available_bytes },
        );
        if (measurable) {
            std.log.info("iOS CPU memory budget ({s}): reserved {d} bytes, available {d} bytes", .{
                profile, self.reserved_bytes, self.available_bytes,
            });
        } else {
            std.log.warn("iOS CPU memory budget ({s}): reserved {d} bytes; " ++
                "Simulator reports no process limit ({d}), skipping startup check", .{
                profile, self.reserved_bytes, self.available_bytes,
            });
        }
    }

    fn check(self: Budget, simulator: bool) error{MemoryBudgetExceeded}!bool {
        assert(self.reserved_bytes > 0);
        if (simulator) {
            if (self.available_bytes == 0) return false;
            if (self.available_bytes == std.math.maxInt(usize)) return false;
        }
        if (self.reserved_bytes > self.available_bytes) return error.MemoryBudgetExceeded;
        return true;
    }
};

fn profileName(comptime limits: *const ResourceLimits) []const u8 {
    for (ResourceLimits.profile_names) |name| {
        if (std.meta.eql(limits.*, @field(ResourceLimits, name))) return name;
    }
    return "custom";
}

test "the CPU budget accepts exact fit and rejects one byte over" {
    const exact: Budget = .{ .reserved_bytes = 120_000, .available_bytes = 120_000 };
    const over: Budget = .{ .reserved_bytes = 120_001, .available_bytes = 120_000 };
    try std.testing.expect(try exact.check(false));
    try std.testing.expectError(error.MemoryBudgetExceeded, over.check(false));
    try std.testing.expectError(error.MemoryBudgetExceeded, over.check(true));
}

test "only the Simulator can skip a missing limit" {
    const zero: Budget = .{ .reserved_bytes = 120_000, .available_bytes = 0 };
    const unlimited: Budget = .{
        .reserved_bytes = 120_000,
        .available_bytes = std.math.maxInt(usize),
    };
    try std.testing.expect(!(try zero.check(true)));
    try std.testing.expect(!(try unlimited.check(true)));
    try std.testing.expectError(error.MemoryBudgetExceeded, zero.check(false));
}
