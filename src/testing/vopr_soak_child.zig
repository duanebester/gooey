//! A stand-in for the VOPR that the soak runner's tests spawn: it accepts the soak's
//! `--app NAME SEED` arguments and then passes, or panics as a failing seed does, as the
//! build option `fails` chooses. It exercises the soak's exit status and seed reporting
//! without simulating anything.
const std = @import("std");
const options = @import("vopr_soak_child_options");

const assert = std.debug.assert;

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    if (args.len != 4) return error.InvalidArguments;
    if (!std.mem.eql(u8, std.mem.span(args[1]), "--app")) return error.InvalidArguments;
    const seed = try std.fmt.parseInt(u64, std.mem.span(args[3]), 10);
    assert(std.mem.span(args[2]).len > 0);
    if (options.fails) std.debug.panic("vopr: stand-in failure for seed {d}", .{seed});
    std.debug.print("vopr: stand-in seed {d} passed\n", .{seed});
}
