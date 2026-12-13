//! Offline macOS/Linux runners only. One child and two limited pipes per worker.
//! std.process.run waits indefinitely after EOF, even with a pipe deadline.
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const posix = std.posix;

pub const seed_timeout_seconds: i64 = 300;
pub const stderr_bytes_max: usize = 4 * 1024 * 1024;

pub fn run(gpa: std.mem.Allocator, io: Io, options: *const struct {
    argv: []const []const u8,
    stdout_bytes_max: usize,
    stderr_bytes_max: usize,
    timeout: Io.Duration,
}) !std.process.RunResult {
    assert(options.argv.len > 0);
    assert(options.timeout.toNanoseconds() > 0);
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = options.timeout, .clock = .awake });

    var child = try std.process.spawn(io, .{
        .argv = options.argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer {
        if (child.id) |pid| {
            // The child is still ours until reaped. It may ignore normal termination.
            posix.kill(pid, .KILL) catch |err| switch (err) {
                error.ProcessNotFound => {},
                else => std.debug.panic("cannot stop child {d}: {t}", .{ pid, err }),
            };
            child.kill(io);
        } else {
            child.stdout.?.close(io);
            child.stderr.?.close(io);
        }
    }

    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var pipes: Io.File.MultiReader = undefined;
    pipes.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer pipes.deinit();

    while (Io.Clock.Timestamp.now(io, .awake).compare(.lt, deadline)) {
        pipes.fill(64, .{ .deadline = deadline }) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (pipes.reader(0).bufferedLen() > options.stdout_bytes_max) return error.StreamTooLong;
        if (pipes.reader(1).bufferedLen() > options.stderr_bytes_max) return error.StreamTooLong;
    } else return error.Timeout;
    try pipes.checkAnyError();
    const term = try wait_for_exit(io, &child, deadline);

    const stdout = try pipes.toOwnedSlice(0);
    errdefer gpa.free(stdout);

    return .{ .term = term, .stdout = stdout, .stderr = try pipes.toOwnedSlice(1) };
}

// Most children are already waitable at EOF. Poll only the gap between EOF and exit.
fn wait_for_exit(
    io: Io,
    child: *std.process.Child,
    deadline: Io.Clock.Timestamp,
) !std.process.Child.Term {
    const pid = child.id.?;
    assert(pid > 0);
    assert(deadline.clock == .awake);
    while (Io.Clock.Timestamp.now(io, .awake).compare(.lt, deadline)) {
        var status: i32 = undefined;
        const result = posix.system.waitpid(pid, &status, posix.W.NOHANG);
        switch (posix.errno(result)) {
            .SUCCESS => if (result != 0) {
                assert(result == pid);
                child.id = null;
                return Io.Threaded.statusToTerm(@bitCast(status));
            },
            .INTR => continue,
            else => |err| return posix.unexpectedErrno(err),
        }
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.Timeout;
}

test "neither periodic output nor closing both pipes extends the deadline" {
    for ([_][]const u8{
        "exec 1>&- 2>&-; exec sleep 2",
        "for i in 1 2 3 4 5 6 7 8; do echo x >&2; sleep 0.05; done",
    }) |script| {
        try std.testing.expectError(error.Timeout, run(std.testing.allocator, std.testing.io, &.{
            .argv = &.{ "/bin/sh", "-c", script },
            .stdout_bytes_max = 64,
            .stderr_bytes_max = 64,
            .timeout = .fromMilliseconds(150),
        }));
    }
}

test "capture preserves exit status and enforces each stream's exact byte limit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const argv = &.{ "/bin/sh", "-c", "printf ab; printf xyz >&2; exit 1" };

    const result = try run(gpa, io, &.{
        .argv = argv,
        .stdout_bytes_max = 2,
        .stderr_bytes_max = 3,
        .timeout = .fromSeconds(5),
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try std.testing.expectEqual(1, result.term.exited);
    try std.testing.expectEqualStrings("ab", result.stdout);
    try std.testing.expectEqualStrings("xyz", result.stderr);
    for ([_]bool{ false, true }) |over_stdout| {
        try std.testing.expectError(error.StreamTooLong, run(gpa, io, &.{
            .argv = argv,
            .stdout_bytes_max = if (over_stdout) 1 else 2,
            .stderr_bytes_max = if (over_stdout) 3 else 2,
            .timeout = .fromSeconds(5),
        }));
    }
}
