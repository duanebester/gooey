const std = @import("std");
const Workload = @import("vopr_workload.zig").Workload;
const process = @import("vopr_process.zig");

const assert = std.debug.assert;

const Io = std.Io;

const jobs_max: u32 = 64;
const minutes_max: u32 = 7 * 24 * 60;
const seed_timeout_seconds = process.seed_timeout_seconds;
const progress_interval_seconds: u32 = 60;
const stderr_bytes_max = process.stderr_bytes_max;
const stderr_tail_bytes_max: usize = 16 * 1024;
const failure_report_bytes_max: usize = 4 * 1024;
/// Failing seeds the final report repeats on stderr; `results.txt` keeps every one.
const failed_seed_report_max: u32 = 64;

const Options = struct {
    vopr_path: []const u8,
    minutes: u32,
    jobs: u32,
    out_dir: []const u8,
    app: ?Workload,
    /// Seeds to run in total before stopping early, or null to run until the deadline.
    seed_count_max: ?u64,
};

const Replay = struct { seed: u64, app: Workload };

// One fixed slot per workload, independent of soak duration. Scan at most the 16 KiB
// diagnostic tail per completion. Stats mix counts, maxima and prose, so keep a named
// sample rather than summing them. The full line stays in results.txt for every seed.
const Observation = struct {
    completed: u64 = 0,
    failed: u64 = 0,
    with_stats: u64 = 0,
    sample_seed: u64 = 0,
    sample: [1024]u8 = undefined,
    sample_len: u16 = 0,

    fn record(self: *Observation, replay: Replay, failed: bool, stats: []const u8) void {
        assert(self.failed <= self.completed);
        assert(self.with_stats <= self.completed);
        self.completed += 1;
        if (failed) self.failed += 1;
        if (stats.len == 0) return;
        if (stats.len > self.sample.len) {
            std.debug.panic("soak stats sample capacity {d}, requested {d} for {t} seed {d}", .{
                self.sample.len, stats.len, replay.app, replay.seed,
            });
        }
        self.with_stats += 1;
        self.sample_seed = replay.seed;
        self.sample_len = @intCast(stats.len);
        @memcpy(self.sample[0..stats.len], stats);
    }
};

const Observations = std.EnumArray(Workload, Observation);

fn final_stats(replay: Replay, tail: []const u8) []const u8 {
    assert(tail.len <= stderr_tail_bytes_max);
    var buffer: [128]u8 = undefined;
    const format = "vopr: {t} seed {d} stats: ";
    const args = .{ replay.app, replay.seed };
    assert(std.fmt.count(format, args) <= buffer.len);
    const marker = std.fmt.bufPrint(&buffer, format, args) catch unreachable;
    const index = std.mem.lastIndexOf(u8, tail, marker) orelse return "";
    const line = tail[index + marker.len ..];
    const end = std.mem.indexOfScalar(u8, line, '\n') orelse return "";
    return std.mem.trimEnd(u8, line[0..end], "\r");
}

/// Exits 1 when any seed failed, after `results.txt` and stderr name every failing seed,
/// so a CI job or script running the soak cannot mistake a failure for a pass.
pub fn main(init: std.process.Init) !void {
    const options = parseArgs(init.minimal.args.vector) orelse {
        std.debug.print("usage: vopr-soak VOPR [--app NAME|all] [--hours H | --minutes M] " ++
            "[--seeds N] [--jobs N] [--out DIR]\nworkloads:", .{});
        for (std.meta.fieldNames(Workload)) |name| std.debug.print(" {s}", .{name});
        std.debug.print("\n", .{});
        return error.InvalidArguments;
    };
    const failed = try soakAll(init, &options);
    if (failed > 0) std.process.exit(1);
}

fn soakAll(init: std.process.Init, options: *const Options) !u64 {
    const io = init.io;
    var revision_buffer: [64]u8 = undefined;

    try Io.Dir.cwd().createDirPath(io, options.out_dir);
    var soak: Soak = undefined;
    try soak.open(&init, options, &revision_buffer);
    defer soak.close();

    soak.log("soak: {d} min, {d} jobs, app {s}, vopr {s}\n", .{
        options.minutes,
        options.jobs,
        if (options.app) |app| @tagName(app) else "all",
        options.vopr_path,
    });
    var threads: [jobs_max]std.Thread = undefined;
    var started: u32 = 0;
    defer for (threads[0..started]) |thread| thread.join();
    // On partial startup, stop further claims before joining the workers that did start.
    errdefer {
        soak.mutex.lockUncancelable(io);
        const missing = options.jobs - started;
        assert(soak.running >= missing);
        soak.running -= missing;
        soak.deadline = soak.start;
        soak.mutex.unlock(io);
    }
    while (started < options.jobs) : (started += 1) {
        threads[started] = try std.Thread.spawn(.{}, Soak.work, .{ &soak, init.gpa });
    }
    try soak.reportUntilDeadline();
    assert(soak.finished());
    soak.reportFailedSeeds();
    try soak.write_summary();
    return soak.failed;
}

fn read_revision(init: *const std.process.Init, buffer: *[64]u8) ![]const u8 {
    const revision = process.run(init.gpa, init.io, &.{
        .argv = &.{ "git", "describe", "--match", "", "--always", "--abbrev=40", "--dirty" },
        .stdout_bytes_max = 256,
        .stderr_bytes_max = 4096,
        .timeout = .fromSeconds(10),
    }) catch |err| switch (err) {
        error.FileNotFound => return "unknown",
        else => return err,
    };
    defer init.gpa.free(revision.stdout);
    defer init.gpa.free(revision.stderr);

    const text = std.mem.trimEnd(u8, revision.stdout, "\r\n");
    if (text.len == 0) {
        std.log.warn("no git revision: {s}", .{revision.stderr});
        return "unknown";
    }
    return std.fmt.bufPrint(buffer, "{s}", .{text});
}

fn parseArgs(args: []const [*:0]const u8) ?Options {
    if (args.len < 2) return null;
    var options: Options = .{
        .vopr_path = std.mem.span(args[1]),
        .minutes = 8 * 60,
        .jobs = defaultJobs(),
        .out_dir = "zig-out/vopr-soak",
        .app = .todo,
        .seed_count_max = null,
    };
    var index: usize = 2;
    while (index < args.len) : (index += 1) {
        const arg = std.mem.span(args[index]);
        if (index + 1 == args.len) return null;
        const value = std.mem.span(args[index + 1]);
        index += 1;
        const number = std.fmt.parseInt(u32, value, 10) catch null;
        if (std.mem.eql(u8, arg, "--out")) {
            options.out_dir = value;
            continue;
        }
        if (std.mem.eql(u8, arg, "--app")) {
            // An unknown name would fail every seed in the child; refuse it up front.
            options.app = if (std.mem.eql(u8, value, "all"))
                null
            else
                std.meta.stringToEnum(Workload, value) orelse return null;
            continue;
        }
        const count = number orelse return null;
        if (std.mem.eql(u8, arg, "--hours")) {
            options.minutes = count *| 60;
        } else {
            if (std.mem.eql(u8, arg, "--minutes")) {
                options.minutes = count;
            } else if (std.mem.eql(u8, arg, "--seeds")) {
                if (count == 0) return null;
                options.seed_count_max = count;
            } else {
                if (!std.mem.eql(u8, arg, "--jobs")) return null;
                options.jobs = count;
            }
        }
    }
    if (options.minutes == 0 or options.minutes > minutes_max) return null;
    if (options.jobs == 0 or options.jobs > jobs_max) return null;
    return options;
}

fn defaultJobs() u32 {
    const cores = std.Thread.getCpuCount() catch 2;
    const jobs: u32 = @intCast(@min(@max(cores / 2, 1), jobs_max));
    assert(jobs >= 1);
    return jobs;
}

const Soak = struct {
    io: Io,
    options: *const Options,
    revision: []const u8,
    deadline: Io.Timestamp,
    start: Io.Timestamp,
    mutex: Io.Mutex,
    results: Io.File,
    results_len: u64,
    progress: Io.File,
    progress_len: u64,
    summary: Io.File,
    passed: u64,
    failed: u64,
    /// Seeds workers have started, checked against `seed_count_max`.
    claimed: u64,
    failed_seeds: [failed_seed_report_max]Replay,
    observations: Observations,
    running: u32,

    fn open(
        self: *Soak,
        init: *const std.process.Init,
        options: *const Options,
        revision_buffer: *[64]u8,
    ) !void {
        assert(options.minutes > 0);
        const io = init.io;
        // Invalidate the last summary even if Git stalls or another report cannot open.
        self.summary = try open_report(io, options.out_dir, "summary.txt", .replace);
        errdefer self.summary.close(io);

        self.revision = try read_revision(init, revision_buffer);
        assert(self.revision.len > 0);
        self.io = io;
        self.options = options;
        self.mutex = .init;
        self.passed = 0;
        self.failed = 0;
        self.claimed = 0;
        self.failed_seeds = undefined;
        self.observations = .initFill(.{});
        self.running = options.jobs;
        self.start = Io.Timestamp.now(io, .awake);
        const minutes: i64 = options.minutes;
        self.deadline = self.start.addDuration(.fromSeconds(minutes * 60));
        self.results = try open_report(io, options.out_dir, "results.txt", .append);
        errdefer self.results.close(io);
        self.results_len = try self.results.length(io);
        self.progress = try open_report(io, options.out_dir, "progress.log", .append);
        errdefer self.progress.close(io);
        self.progress_len = try self.progress.length(io);
    }

    fn close(self: *Soak) void {
        assert(self.running == 0);
        self.summary.close(self.io);
        self.progress.close(self.io);
        self.results.close(self.io);
    }

    fn work(self: *Soak, gpa: std.mem.Allocator) void {
        defer {
            self.mutex.lockUncancelable(self.io);
            self.running -= 1;
            self.mutex.unlock(self.io);
        }
        while (self.claimSeed()) |app| {
            var seed: u64 = 0;
            self.io.random(std.mem.asBytes(&seed));
            self.runSeed(gpa, .{ .seed = seed, .app = app });
        }
    }

    /// Rotate by global claim order so fast workers cannot skip slow workloads.
    fn claimSeed(self: *Soak) ?Workload {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.beforeDeadline()) return null;
        if (self.options.seed_count_max) |count_max| {
            assert(self.claimed <= count_max);
            if (self.claimed == count_max) return null;
        }
        const workloads = std.enums.values(Workload);
        const app = self.options.app orelse workloads[@intCast(self.claimed % workloads.len)];
        assert(self.claimed < std.math.maxInt(u64));
        self.claimed += 1;
        return app;
    }

    fn beforeDeadline(self: *const Soak) bool {
        const now = Io.Timestamp.now(self.io, .awake);
        return now.toNanoseconds() < self.deadline.toNanoseconds();
    }

    fn runSeed(self: *Soak, gpa: std.mem.Allocator, replay: Replay) void {
        var seed_buffer: [24]u8 = undefined;
        comptime assert(std.fmt.count("{d}", .{std.math.maxInt(u64)}) <= seed_buffer.len);
        const seed_text = std.fmt.bufPrint(&seed_buffer, "{d}", .{replay.seed}) catch unreachable;
        const vopr = self.options.vopr_path;
        const argv = [_][]const u8{ vopr, "--app", @tagName(replay.app), seed_text };
        const result = process.run(gpa, self.io, &.{
            .argv = &argv,
            .stdout_bytes_max = stderr_bytes_max,
            .stderr_bytes_max = stderr_bytes_max,
            .timeout = .fromSeconds(seed_timeout_seconds),
        }) catch |err| {
            self.record(replay, @errorName(err), "");
            return;
        };
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        const passed = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (passed) {
            self.record(replay, null, result.stderr);
            return;
        }
        var term_buffer: [64]u8 = undefined;
        const term = std.fmt.bufPrint(&term_buffer, "{f}", .{result.term}) catch "failed";
        self.record(replay, term, result.stderr);
    }

    // Scan at most 4 MiB on failure before locking. Keep the report even when a long
    // backtrace pushes its start outside the 16 KiB tail, without copying either slice.
    // The final stats line is the model's coverage; a crash may never produce one.
    fn record(self: *Soak, replay: Replay, failure: ?[]const u8, stderr: []const u8) void {
        const tail_start = stderr.len -| stderr_tail_bytes_max;
        const tail = stderr[tail_start..];
        const prefix = if (failure != null) report_before_tail(stderr, tail_start) else "";
        const stats = final_stats(replay, tail);
        var header_buffer: [512]u8 = undefined;
        const header_format = "\n== revision={s} mode=safe workload={t} seed={d} result={s}\n" ++
            "replay: zig build vopr -Doptimize=safe -- --app {t} {d} --verbose\n" ++
            "coverage: ";
        const header_args = .{
            self.revision,
            replay.app,
            replay.seed,
            failure orelse "passed",
            replay.app,
            replay.seed,
        };
        assert(std.fmt.count(header_format, header_args) <= header_buffer.len);
        const header = std.fmt.bufPrint(&header_buffer, header_format, header_args) catch
            unreachable;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        assert(self.passed + self.failed < self.claimed);
        if (failure != null) {
            if (self.failed < failed_seed_report_max) self.failed_seeds[self.failed] = replay;
            self.failed += 1;
        } else {
            self.passed += 1;
        }
        appendTo(self.io, self.results, &self.results_len, header);
        const coverage = if (stats.len == 0) "unavailable" else stats;
        appendTo(self.io, self.results, &self.results_len, coverage);
        appendTo(self.io, self.results, &self.results_len, "\n");
        if (failure != null) {
            if (prefix.len > 0) {
                appendTo(self.io, self.results, &self.results_len, prefix);
                if (prefix.ptr + prefix.len != tail.ptr) {
                    appendTo(self.io, self.results, &self.results_len, "\n[stderr omitted]\n");
                }
            }
            appendTo(self.io, self.results, &self.results_len, tail);
        }
        self.observations.getPtr(replay.app).record(replay, failure != null, stats);
    }

    // No worker can still mutate a slot. Write at most one row and one sample per
    // workload through a 4 KiB buffer, without rereading the append-only seed log.
    fn write_summary(self: *Soak) !void {
        assert(self.finished());
        assert(self.claimed == self.passed + self.failed);
        var buffer: [4096]u8 = undefined;
        var writer = self.summary.writerStreaming(self.io, &buffer);
        const out = &writer.interface;
        try out.print("Random soak revision={s} mode=safe completed={d} passed={d} failed={d}\n" ++
            "Latest observed stats per workload, not fixed-seed minima or totals.\n", .{
            self.revision, self.claimed, self.passed, self.failed,
        });
        var missed: u32 = 0;
        for (std.enums.values(Workload)) |app| {
            if (self.options.app) |selected| {
                if (selected != app) continue;
            }
            const row = self.observations.getPtr(app);
            if (row.completed == 0) missed += 1;
            try out.print("{t}: completed={d} failed={d} stats_missing={d}{s}\n", .{
                app,
                row.completed,
                row.failed,
                row.completed - row.with_stats,
                if (row.completed == 0) " MISSED" else "",
            });
            if (row.with_stats > 0) {
                try out.print("  seed={d}: {s}\n", .{
                    row.sample_seed, row.sample[0..row.sample_len],
                });
            }
        }
        try out.print("Workloads missed: {d}\n", .{missed});
        try out.flush();
    }

    fn reportUntilDeadline(self: *Soak) !void {
        const second_count_max = (self.options.minutes + 1) * 60 + seed_timeout_seconds;
        var second: u64 = 1;
        while (second <= second_count_max) : (second += 1) {
            try self.io.sleep(.fromSeconds(1), .awake);
            const done = self.finished();
            if (done or second % progress_interval_seconds == 0) {
                self.reportOnce();
                if (done) return;
            }
        }
        std.debug.panic("vopr-soak: workers still running {d} s after start", .{second});
    }

    /// Repeats each failing seed's replay on stderr, so a seed survives even when the
    /// results file is lost or could not be written.
    fn reportFailedSeeds(self: *Soak) void {
        assert(self.finished());
        const reported = @min(self.failed, failed_seed_report_max);
        for (self.failed_seeds[0..reported]) |replay| {
            std.debug.print("vopr-soak: failed seed {d}; replay: zig build vopr " ++
                "-Doptimize=safe -- --app {t} {d} --verbose\n", .{
                replay.seed, replay.app, replay.seed,
            });
        }
        if (self.failed > reported) {
            std.debug.print("vopr-soak: {d} more failed seeds are in {s}/results.txt\n", .{
                self.failed - reported,
                self.options.out_dir,
            });
        }
    }

    fn finished(self: *Soak) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running == 0;
    }

    fn reportOnce(self: *Soak) void {
        self.mutex.lockUncancelable(self.io);
        const passed = self.passed;
        const failed = self.failed;
        const running = self.running;
        self.mutex.unlock(self.io);
        const now = Io.Timestamp.now(self.io, .awake);
        const elapsed_s = @divFloor(self.start.durationTo(now).toNanoseconds(), std.time.ns_per_s);
        self.log("soak: {d} s, {d} seeds passed, {d} failed{s}\n", .{
            elapsed_s,
            passed,
            failed,
            if (running == 0) ", done" else "",
        });
    }

    fn log(self: *Soak, comptime format: []const u8, args: anytype) void {
        var buffer: [256]u8 = undefined;
        assert(std.fmt.count(format, args) <= buffer.len);
        const line = std.fmt.bufPrint(&buffer, format, args) catch unreachable;
        std.debug.print("{s}", .{line});
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        appendTo(self.io, self.progress, &self.progress_len, line);
    }
};

fn report_before_tail(stderr: []const u8, tail_start: usize) []const u8 {
    assert(stderr.len <= stderr_bytes_max);
    assert(tail_start <= stderr.len);
    if (tail_start == 0) return "";
    // Search across the boundary: the marker itself may straddle the tail.
    const start = std.mem.indexOf(u8, stderr, "vopr-failure-v1 id=") orelse return "";
    if (start >= tail_start) return "";
    return stderr[start..][0..@min(tail_start - start, failure_report_bytes_max)];
}

fn open_report(
    io: Io,
    dir_path: []const u8,
    name: []const u8,
    mode: enum { append, replace },
) !Io.File {
    var path_buffer: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ dir_path, name });
    return Io.Dir.cwd().createFile(io, path, .{ .truncate = mode == .replace });
}

fn appendTo(io: Io, file: Io.File, len: *u64, bytes: []const u8) void {
    file.writePositionalAll(io, bytes, len.*) catch |err| {
        std.debug.panic("vopr-soak: write failed: {s}", .{@errorName(err)});
    };
    len.* += bytes.len;
}

test {
    _ = process;
}

test "a crash counts as completed without replacing the last complete stats sample" {
    var row: Observation = .{};
    const first: Replay = .{ .app = .todo, .seed = 0 };
    const last: Replay = .{ .app = .todo, .seed = std.math.maxInt(u64) };
    row.record(first, false, final_stats(first, "vopr: todo seed 0 stats: 0 toggles\r\n"));
    const crash = "vopr: todo seed 0 stats: unrelated\n" ++
        "vopr: todo seed 18446744073709551615 stats: partial";
    row.record(last, true, final_stats(last, crash));
    try std.testing.expectEqual(2, row.completed);
    try std.testing.expectEqual(1, row.failed);
    try std.testing.expectEqual(1, row.with_stats);
    try std.testing.expectEqual(first.seed, row.sample_seed);
    try std.testing.expectEqualStrings("0 toggles", row.sample[0..row.sample_len]);
}

test "failure report and stderr tail overlap without duplicating the report" {
    const marker = "vopr-failure-v1 id=check.subject.field workload=todo seed=1 step=0 now_ns=0\n";
    const padding: [4096 - marker.len]u8 = @splat('x');
    const report = &(marker.* ++ padding);
    const stderr = &("log\n".* ++ report.* ++ "trace".*);
    try std.testing.expectEqualStrings("", report_before_tail(stderr, 4));
    try std.testing.expectEqualStrings("v", report_before_tail(stderr, 5));
    try std.testing.expectEqualStrings(report, report_before_tail(stderr, 4 + 4096));
    try std.testing.expectEqualStrings(report, report_before_tail(stderr, 4 + 4096 + 1));
    try std.testing.expectEqualStrings("", report_before_tail("panic", 2));
}
