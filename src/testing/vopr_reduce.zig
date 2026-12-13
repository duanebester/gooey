//! Offline only: one safe child at a time, at most 14 bisections plus baseline and
//! confirmation. Each runs at most 12,000 paired steps with the normal seed budget,
//! a 300 s timeout, 16 KiB stdout and 4 MiB stderr. Only two report buffers survive
//! between probes. No action storage, file I/O or extra work in the simulation loop.
const std = @import("std");
const assert = std.debug.assert;
const vopr = @import("vopr.zig");
const process = @import("vopr_process.zig");
const diagnostics = @import("vopr_failure.zig");
const Buffer = [diagnostics.report_bytes_max]u8;
const Replay = struct { workload: vopr.Workload, seed: u64 };
const probe_count_max = std.math.log2_int_ceil(u32, vopr.step_count_cli + 1);

/// A failure during final quiescence need not be monotone in prefix length. Keep a
/// witnessed upper bound and confirm it independently; never infer a reproduction.
pub fn reduce(init: *const std.process.Init, replay: Replay, steps: u32) !void {
    assert(steps <= vopr.step_count_cli);
    var baseline: Buffer = undefined;
    var candidate: Buffer = undefined;
    const target = try probe(init, replay, steps, &baseline) orelse
        return error.NoStructuredFailure;
    var lower: u32 = 0;
    var best = steps;
    var probes: u32 = 0;
    while (lower < best) : (probes += 1) {
        assert(probes < probe_count_max);
        const middle = lower + @divFloor(best - lower, 2);
        const found = try probe(init, replay, middle, &candidate);
        if (matches(target, found)) {
            best = middle;
        } else {
            lower = middle + 1;
        }
    }
    assert(lower == best);
    if (!matches(target, try probe(init, replay, best, &candidate))) {
        return error.UnstableReproduction;
    }
    std.debug.print("vopr-reduce: {t} seed {d} id={s}, {d} -> {d} steps, {d} runs\n" ++
        "replay: zig build vopr -Doptimize=safe -- --app {t} {d} --steps {d}\n", .{
        replay.workload, replay.seed, target, steps, best, probes + 2,
        replay.workload, replay.seed, best,
    });
}

fn matches(target: []const u8, found: ?[]const u8) bool {
    assert(target.len > 0);
    assert(target.len <= diagnostics.report_bytes_max);
    return std.mem.eql(u8, target, found orelse return false);
}

fn probe(
    init: *const std.process.Init,
    replay: Replay,
    steps: u32,
    buffer: *Buffer,
) !?[]const u8 {
    assert(steps <= vopr.step_count_cli);
    assert(init.minimal.args.vector.len > 0);
    var seed_text: [20]u8 = undefined;
    var steps_text: [10]u8 = undefined;
    const argv = [_][]const u8{
        std.mem.span(init.minimal.args.vector[0]),
        "--app",
        @tagName(replay.workload),
        try std.fmt.bufPrint(&seed_text, "{d}", .{replay.seed}),
        "--steps",
        try std.fmt.bufPrint(&steps_text, "{d}", .{steps}),
    };

    const result = try process.run(init.gpa, init.io, &.{
        .argv = &argv,
        .stdout_bytes_max = 16 * 1024,
        .stderr_bytes_max = process.stderr_bytes_max,
        .timeout = .fromSeconds(process.seed_timeout_seconds),
    });
    defer init.gpa.free(result.stdout);
    defer init.gpa.free(result.stderr);

    const id = failure_id(result.term, result.stderr, replay, steps) orelse return null;
    assert(id.len <= buffer.len);
    @memcpy(buffer[0..id.len], id);
    return buffer[0..id.len];
}

/// Compare the entire wire ID. Paired subjects can themselves contain dots, so
/// splitting them into subject and field would lose information.
fn failure_id(
    term: std.process.Child.Term,
    stderr: []const u8,
    replay: Replay,
    steps: u32,
) ?[]const u8 {
    if (term != .exited or term.exited != 1) return null;
    const marker = "vopr-failure-v1 id=";
    const start = std.mem.indexOf(u8, stderr, marker) orelse return null;
    if (start > 0 and stderr[start - 1] != '\n') return null;
    const report = stderr[start..];
    if (report.len > diagnostics.report_bytes_max) return null;
    if (std.mem.indexOf(u8, report, "\n" ++ marker) != null) return null;
    const end = std.mem.indexOfScalar(u8, report, '\n') orelse return null;
    var fields = std.mem.splitScalar(u8, report[marker.len..end], ' ');
    const id = fields.first();
    var path = std.mem.splitScalar(u8, id, '.');
    const Check = @FieldType(diagnostics.Identity, "check");
    const check = std.meta.stringToEnum(Check, path.first()) orelse return null;
    const named = check == .paired or check == .rebuild;
    if (named != (path.peek() != null)) return null;
    while (path.next()) |part| {
        assert(part.len <= diagnostics.report_bytes_max);
        if (part.len == 0) return null;
        for (part) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') return null;
        }
    }
    var coordinates: [96]u8 = undefined;
    const expected = std.fmt.bufPrint(&coordinates, "workload={t} seed={d} step=", .{
        replay.workload, replay.seed,
    }) catch return null;
    const rest = fields.rest();
    if (!std.mem.startsWith(u8, rest, expected)) return null;
    var numbers = std.mem.splitSequence(u8, rest[expected.len..], " now_ns=");
    const step = std.fmt.parseInt(u32, numbers.first(), 10) catch return null;
    if (step > steps) return null;
    _ = std.fmt.parseInt(u64, numbers.rest(), 10) catch return null;
    return id;
}

// Feed identical headers through different process outcomes, then vary one coordinate
// at a time. No subprocesses or long simulations are needed in the test suite.
test "reduction requires a normal failure exit and the full invariant path" {
    const expect = std.testing.expect;
    const replay: Replay = .{ .workload = .todo, .seed = 42 };
    const failed: std.process.Child.Term = .{ .exited = 1 };
    const target = "paired.action.pointer.x";
    const prefix = "vopr-failure-v1 id=";
    const suffix = " workload=todo seed=42 step=3 now_ns=45\n";
    const header = prefix ++ target ++ suffix;
    try expect(matches(target, failure_id(failed, header, replay, 3)));
    const moved = prefix ++ target ++ " workload=todo seed=42 step=0 now_ns=0\n";
    try expect(matches(target, failure_id(failed, moved, replay, 0)));
    const other = prefix ++ "paired.action.pointer.y" ++ suffix;
    try expect(!matches(target, failure_id(failed, other, replay, 3)));
    try expect(failure_id(.{ .signal = .ABRT }, header, replay, 3) == null);
    try expect(failure_id(.{ .exited = 0 }, header, replay, 3) == null);
    try expect(failure_id(.{ .exited = 2 }, header, replay, 3) == null);
    try expect(failure_id(failed, header, .{ .workload = .chat, .seed = 42 }, 3) == null);
    try expect(failure_id(failed, header, .{ .workload = .todo, .seed = 4 }, 3) == null);
    try expect(failure_id(failed, header, replay, 2) == null);
    try expect(failure_id(failed, header ++ header, replay, 3) == null);
    try expect(failure_id(failed, prefix ++ "paired." ++ suffix, replay, 3) == null);
    try expect(failure_id(failed, prefix ++ "panic" ++ suffix, replay, 3) == null);
    try expect(failure_id(failed, header[0 .. header.len - 1], replay, 3) == null);
    // Noisy workloads can log more than 16 KiB before the bounded failure report.
    const noise: [17 * 1024]u8 = @splat('\n');
    const warnings = noise ++ header.*;
    try expect(warnings.len > 16 * 1024);
    try expect(matches(target, failure_id(failed, &warnings, replay, 3)));
    const padding: [diagnostics.report_bytes_max]u8 = @splat('x');
    const oversized_report = header.* ++ padding;
    try expect(failure_id(failed, &oversized_report, replay, 3) == null);
}
