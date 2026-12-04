const std = @import("std");
const posix = std.posix;
const Dir = std.Io.Dir;
const Io = std.Io;

fn milliTimestamp() i64 {
    var tv: std.c.timeval = undefined;
    const rc = std.c.gettimeofday(&tv, null);
    std.debug.assert(rc == 0);
    const sec_ms: i64 = tv.sec * std.time.ms_per_s;
    const usec_ms: i64 = @divTrunc(tv.usec, std.time.us_per_ms);
    return sec_ms + usec_ms;
}

fn sleep(ns: u64) void {
    const sec: std.c.time_t = @intCast(ns / std.time.ns_per_s);
    const nsec: c_long = @intCast(ns % std.time.ns_per_s);
    var ts = std.c.timespec{ .sec = sec, .nsec = nsec };
    while (true) {
        const rc = std.c.nanosleep(&ts, &ts);
        if (rc == 0) break;
    }
}

const poll_interval_ms = 300;
const debounce_ms = 100;
const argument_count_max: usize = 128;
const watch_root_count_max: usize = 8;

const MAX_WATCHED_FILES: usize = 10_000;

var should_quit: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    std.debug.assert(args.len > 0);
    const arguments = parseArguments(args) orelse {
        std.debug.print("Usage: {s} <watch_dirs...> -- <build_command...>\n", .{args[0]});
        std.debug.print("Example: {s} src components/src -- zig build run\n", .{args[0]});
        return;
    };

    std.debug.print("\n", .{});
    std.debug.print("🔥 Gooey Hot Reload\n", .{});
    for (arguments.watch_paths) |watch_path| {
        std.debug.print("   Watching: {s}\n", .{watch_path});
    }
    std.debug.print("   Max files: {d}\n", .{MAX_WATCHED_FILES});
    std.debug.print("   Press Ctrl+C to stop\n", .{});
    std.debug.print("\n", .{});

    var watcher = Watcher.init(
        allocator,
        init.io,
        arguments.watch_paths,
        arguments.build_command,
    );
    defer watcher.deinit();

    const handler = posix.Sigaction{
        .handler = .{ .handler = handleSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    _ = posix.sigaction(posix.SIG.INT, &handler, null);
    _ = posix.sigaction(posix.SIG.TERM, &handler, null);

    try watcher.run();

    std.debug.print("\n👋 Goodbye!\n", .{});
}

const Arguments = struct {
    watch_paths: []const []const u8,
    build_command: []const []const u8,
};

fn parseArguments(args: []const []const u8) ?Arguments {
    if (args.len < 4) return null;
    if (args.len > argument_count_max) return null;

    var separator_index: ?usize = null;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--")) {
            separator_index = index;
            break;
        }
    }
    const separator = separator_index orelse return null;
    if (separator <= 1) return null;
    if (separator + 1 >= args.len) return null;
    if (separator - 1 > watch_root_count_max) return null;

    const watch_paths = args[1..separator];
    const build_command_given = args[separator + 1 ..];
    const build_command = if (isBareZigBuild(build_command_given))
        build_command_default[0..]
    else
        build_command_given;
    std.debug.assert(watch_paths.len > 0);
    std.debug.assert(build_command.len > 0);
    return .{ .watch_paths = watch_paths, .build_command = build_command };
}

const build_command_default = [_][]const u8{ "zig", "build", "run" };

fn isBareZigBuild(command: []const []const u8) bool {
    std.debug.assert(command.len > 0);
    if (command.len != 2) return false;
    return std.mem.eql(u8, command[0], "zig") and std.mem.eql(u8, command[1], "build");
}

fn handleSignal(sig: posix.SIG) callconv(.c) void {
    _ = sig;
    // Signal handlers cannot safely log or inspect the watcher's mutable child state.
    should_quit.store(true, .release);
}

const Watcher = struct {
    allocator: std.mem.Allocator,
    io: Io,
    watch_paths: []const []const u8,
    build_cmd: []const []const u8,
    file_times: std.StringHashMap(i96),
    child: ?std.process.Child,
    last_change: i64,
    max_files_warning_shown: bool,

    fn init(
        allocator: std.mem.Allocator,
        io: Io,
        watch_paths: []const []const u8,
        build_cmd: []const []const u8,
    ) Watcher {
        std.debug.assert(watch_paths.len > 0);
        std.debug.assert(watch_paths.len <= watch_root_count_max);
        std.debug.assert(build_cmd.len > 0);
        return .{
            .allocator = allocator,
            .io = io,
            .watch_paths = watch_paths,
            .build_cmd = build_cmd,
            .file_times = std.StringHashMap(i96).init(allocator),
            .child = null,
            .last_change = 0,
            .max_files_warning_shown = false,
        };
    }

    fn deinit(self: *Watcher) void {
        self.killChild() catch |err| {
            std.log.err("watcher: stopping child failed: {s}", .{@errorName(err)});
        };

        var it = self.file_times.keyIterator();
        while (it.next()) |key| {
            self.allocator.free(key.*);
        }
        self.file_times.deinit();
    }

    fn run(self: *Watcher) !void {
        _ = try self.scanForChanges();

        std.debug.print("🔨 Building...\n", .{});
        self.spawnChild();

        while (!should_quit.load(.acquire)) {
            sleep(poll_interval_ms * std.time.ns_per_ms);

            if (should_quit.load(.acquire)) break;

            if (try self.scanForChanges()) {
                const now = milliTimestamp();

                if (now - self.last_change < debounce_ms) {
                    continue;
                }
                self.last_change = now;

                std.debug.print("\n🔄 Change detected, rebuilding...\n", .{});

                try self.killChild();

                sleep(50 * std.time.ns_per_ms);

                self.spawnChild();
            }
        }
    }

    fn scanForChanges(self: *Watcher) !bool {
        std.debug.assert(self.watch_paths.len > 0);
        std.debug.assert(self.watch_paths.len <= watch_root_count_max);
        var changed = false;
        for (self.watch_paths) |watch_path| {
            if (try self.scanRoot(watch_path)) changed = true;
        }
        return changed;
    }

    fn scanRoot(self: *Watcher, watch_path: []const u8) !bool {
        std.debug.assert(watch_path.len > 0);
        std.debug.assert(self.watch_paths.len <= watch_root_count_max);
        var changed = false;
        var dir = Dir.cwd().openDir(self.io, watch_path, .{ .iterate = true }) catch |err| {
            std.debug.print("⚠️  Failed to open {s}: {}\n", .{ watch_path, err });
            return false;
        };
        defer dir.close(self.io);

        var walker = try dir.walk(self.allocator);
        defer walker.deinit();

        while (true) {
            const entry = (walker.next(self.io) catch |err| {
                // Propagate allocation failure; transient walk errors retry on the next poll.
                if (err == error.OutOfMemory) return err;
                std.debug.print("⚠️  Failed to scan {s}: {s}\n", .{ watch_path, @errorName(err) });
                break;
            }) orelse break;
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;

            if (self.file_times.count() >= MAX_WATCHED_FILES) {
                if (!self.max_files_warning_shown) {
                    std.debug.print("⚠️  Maximum watched files limit reached ({d}). Some files may not be monitored.\n", .{MAX_WATCHED_FILES});
                    self.max_files_warning_shown = true;
                }
                break;
            }

            const full_path = try std.fmt.allocPrint(
                self.allocator,
                "{s}/{s}",
                .{ watch_path, entry.path },
            );

            const stat = Dir.cwd().statFile(self.io, full_path, .{}) catch |err| {
                std.debug.print("⚠️  Failed to stat {s}: {}\n", .{ full_path, err });
                self.allocator.free(full_path);
                continue;
            };

            const mtime = stat.mtime.nanoseconds;

            if (self.file_times.getPtr(full_path)) |old_time| {
                if (mtime != old_time.*) {
                    old_time.* = mtime;
                    changed = true;
                    std.debug.print("   📝 {s}\n", .{entry.path});
                }
                self.allocator.free(full_path);
            } else {
                errdefer self.allocator.free(full_path);
                try self.file_times.put(full_path, mtime);
            }
        }

        return changed;
    }

    fn spawnChild(self: *Watcher) void {
        const child = std.process.spawn(self.io, .{
            .argv = self.build_cmd,
            .pgid = 0,
        }) catch |err| {
            std.debug.print("⚠️  Failed to spawn build: {}\n", .{err});
            return;
        };
        self.child = child;
        std.debug.print("🚀 Running...\n\n", .{});
    }

    fn killChild(self: *Watcher) !void {
        // Clear self.child before signaling so a failure cannot trigger a second wait in deinit.
        var child = self.child orelse return;
        self.child = null;
        const pid = child.id orelse return;

        posix.kill(-pid, posix.SIG.TERM) catch |err| {
            // The process group can exit before we signal it; still reap the child.
            if (err != error.ProcessNotFound) return err;
        };

        sleep(100 * std.time.ns_per_ms);

        posix.kill(-pid, posix.SIG.KILL) catch |err| {
            if (err != error.ProcessNotFound) return err;
        };

        _ = try child.wait(self.io);
    }
};

test "argument parser separates bounded watch roots from the command" {
    const args = [_][]const u8{
        "watcher",
        "src",
        "components/src",
        "--",
        "zig",
        "build",
        "run",
    };
    const parsed = parseArguments(&args).?;
    try std.testing.expectEqual(@as(usize, 2), parsed.watch_paths.len);
    try std.testing.expectEqualStrings("components/src", parsed.watch_paths[1]);
    try std.testing.expectEqualStrings("zig", parsed.build_command[0]);
}

test "argument parser defaults a bare zig build to the run step" {
    const bare = [_][]const u8{ "watcher", "src", "--", "zig", "build" };
    const parsed_bare = parseArguments(&bare).?;
    try std.testing.expectEqual(@as(usize, 3), parsed_bare.build_command.len);
    try std.testing.expectEqualStrings("run", parsed_bare.build_command[2]);

    const step = [_][]const u8{ "watcher", "src", "--", "zig", "build", "run-counter" };
    const parsed_step = parseArguments(&step).?;
    try std.testing.expectEqual(@as(usize, 3), parsed_step.build_command.len);
    try std.testing.expectEqualStrings("run-counter", parsed_step.build_command[2]);
}

test "argument parser accepts the root limit and rejects one past it" {
    var at_limit: [watch_root_count_max + 3][]const u8 = undefined;
    at_limit[0] = "watcher";
    for (at_limit[1 .. watch_root_count_max + 1]) |*root| root.* = "src";
    at_limit[watch_root_count_max + 1] = "--";
    at_limit[watch_root_count_max + 2] = "zig";
    try std.testing.expect(parseArguments(&at_limit) != null);

    var over_limit: [watch_root_count_max + 4][]const u8 = undefined;
    over_limit[0] = "watcher";
    for (over_limit[1 .. watch_root_count_max + 2]) |*root| root.* = "src";
    over_limit[watch_root_count_max + 2] = "--";
    over_limit[watch_root_count_max + 3] = "zig";
    try std.testing.expect(parseArguments(&over_limit) == null);
}
