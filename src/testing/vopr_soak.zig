const std = @import("std");
const Workload = @import("vopr_workload.zig").Workload;

const assert = std.debug.assert;

const Io = std.Io;

const jobs_max: u32 = 64;
const minutes_max: u32 = 7 * 24 * 60;
const seed_timeout_seconds: i64 = 300;
const progress_interval_seconds: u32 = 60;
const stderr_bytes_max: usize = 4 * 1024 * 1024;
const stderr_tail_bytes_max: usize = 16 * 1024;
/// Failing seeds the final report repeats on stderr; `results.txt` keeps every one.
const failed_seed_report_max: u32 = 64;

const Options = struct {
    vopr_path: []const u8,
    minutes: u32,
    jobs: u32,
    out_dir: []const u8,
    app: Workload,
    /// Seeds to run in total before stopping early, or null to run until the deadline.
    seed_count_max: ?u64,
};

/// Exits 1 when any seed failed, after `results.txt` and stderr name every failing seed,
/// so a CI job or script running the soak cannot mistake a failure for a pass.
pub fn main(init: std.process.Init) !void {
    const options = parseArgs(init.minimal.args.vector) orelse {
        std.debug.print("usage: vopr-soak VOPR [--app NAME] [--hours H | --minutes M] " ++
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
    try Io.Dir.cwd().createDirPath(io, options.out_dir);
    var soak: Soak = undefined;
    try soak.open(io, options);
    defer soak.close();

    soak.log("soak: {d} min, {d} jobs, app {t}, vopr {s}\n", .{
        options.minutes,
        options.jobs,
        options.app,
        options.vopr_path,
    });
    var threads: [jobs_max]std.Thread = undefined;
    var started: u32 = 0;
    defer for (threads[0..started]) |thread| thread.join();
    while (started < options.jobs) : (started += 1) {
        threads[started] = try std.Thread.spawn(.{}, Soak.work, .{ &soak, init.gpa });
    }
    try soak.reportUntilDeadline();
    assert(soak.finished());
    soak.reportFailedSeeds();
    return soak.failed;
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
            options.app = std.meta.stringToEnum(Workload, value) orelse return null;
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
    deadline: Io.Timestamp,
    start: Io.Timestamp,
    mutex: Io.Mutex,
    results: Io.File,
    results_len: u64,
    progress: Io.File,
    progress_len: u64,
    passed: u64,
    failed: u64,
    /// Seeds workers have started, checked against `seed_count_max`.
    claimed: u64,
    failed_seeds: [failed_seed_report_max]u64,
    running: u32,

    fn open(self: *Soak, io: Io, options: *const Options) !void {
        assert(options.minutes > 0);
        self.io = io;
        self.options = options;
        self.mutex = .init;
        self.passed = 0;
        self.failed = 0;
        self.claimed = 0;
        self.failed_seeds = @splat(0);
        self.running = options.jobs;
        self.start = Io.Timestamp.now(io, .awake);
        const minutes: i64 = options.minutes;
        self.deadline = self.start.addDuration(.fromSeconds(minutes * 60));
        self.results = try openAppend(io, options.out_dir, "results.txt");
        errdefer self.results.close(io);
        self.results_len = try self.results.length(io);
        self.progress = try openAppend(io, options.out_dir, "progress.log");
        self.progress_len = try self.progress.length(io);
    }

    fn close(self: *Soak) void {
        assert(self.running == 0);
        self.progress.close(self.io);
        self.results.close(self.io);
    }

    fn work(self: *Soak, gpa: std.mem.Allocator) void {
        defer {
            self.mutex.lockUncancelable(self.io);
            self.running -= 1;
            self.mutex.unlock(self.io);
        }
        var seed_index: u64 = 0;
        while (self.claimSeed()) : (seed_index += 1) {
            assert(seed_index < std.math.maxInt(u64));
            var seed: u64 = 0;
            self.io.random(std.mem.asBytes(&seed));
            self.runSeed(gpa, seed);
        }
    }

    /// Whether this worker may start another seed: before the deadline and, with
    /// `--seeds`, while fewer than that many have started.
    fn claimSeed(self: *Soak) bool {
        if (!self.beforeDeadline()) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.options.seed_count_max) |count_max| {
            assert(self.claimed <= count_max);
            if (self.claimed == count_max) return false;
        }
        self.claimed += 1;
        return true;
    }

    fn beforeDeadline(self: *const Soak) bool {
        const now = Io.Timestamp.now(self.io, .awake);
        return now.toNanoseconds() < self.deadline.toNanoseconds();
    }

    fn runSeed(self: *Soak, gpa: std.mem.Allocator, seed: u64) void {
        var seed_buffer: [24]u8 = undefined;
        comptime assert(std.fmt.count("{d}", .{std.math.maxInt(u64)}) <= seed_buffer.len);
        const seed_text = std.fmt.bufPrint(&seed_buffer, "{d}", .{seed}) catch unreachable;
        const vopr = self.options.vopr_path;
        const argv = [_][]const u8{ vopr, "--app", @tagName(self.options.app), seed_text };
        const timeout: Io.Clock.Duration = .{
            .raw = .fromSeconds(seed_timeout_seconds),
            .clock = .awake,
        };
        const result = std.process.run(gpa, self.io, .{
            .argv = &argv,
            .stdout_limit = .limited(stderr_bytes_max),
            .stderr_limit = .limited(stderr_bytes_max),
            .timeout = .{ .duration = timeout },
        }) catch |err| {
            self.recordFailure(seed, @errorName(err), "");
            return;
        };
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        const passed = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (passed) {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.passed += 1;
            return;
        }
        var term_buffer: [64]u8 = undefined;
        const term = std.fmt.bufPrint(&term_buffer, "{f}", .{result.term}) catch "failed";
        self.recordFailure(seed, term, result.stderr);
    }

    fn recordFailure(self: *Soak, seed: u64, how: []const u8, stderr: []const u8) void {
        const tail = stderr[stderr.len - @min(stderr.len, stderr_tail_bytes_max) ..];
        var header_buffer: [512]u8 = undefined;
        const header_format = "\n== seed {d}: {s}\n" ++
            "replay: zig build vopr -- --app {t} {d} --verbose\n";
        const header_args = .{ seed, how, self.options.app, seed };
        assert(std.fmt.count(header_format, header_args) <= header_buffer.len);
        const header = std.fmt.bufPrint(&header_buffer, header_format, header_args) catch
            unreachable;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.failed < failed_seed_report_max) self.failed_seeds[self.failed] = seed;
        self.failed += 1;
        appendTo(self.io, self.results, &self.results_len, header);
        appendTo(self.io, self.results, &self.results_len, tail);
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
        for (self.failed_seeds[0..reported]) |seed| {
            std.debug.print("vopr-soak: failed seed {d}; replay: zig build vopr -- --app {t} " ++
                "{d} --verbose\n", .{ seed, self.options.app, seed });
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

fn openAppend(io: Io, dir_path: []const u8, name: []const u8) !Io.File {
    var path_buffer: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ dir_path, name });
    return Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
}

fn appendTo(io: Io, file: Io.File, len: *u64, bytes: []const u8) void {
    file.writePositionalAll(io, bytes, len.*) catch |err| {
        std.log.err("vopr-soak: write failed: {s}", .{@errorName(err)});
        return;
    };
    len.* += bytes.len;
}
