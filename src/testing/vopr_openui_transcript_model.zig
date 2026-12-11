//! A VOPR workload for the Gen UI transcript: the app streams replies into a
//! `Transcript` in file mode, writes sealed replies to the conversation file with the
//! write job, and recalls replies from the file with the recall job. Random clicks drive
//! three buttons: Sync (start due writes), Recall (read a reply back), and Reopen
//! (rescan the file as a restart would). Jobs run on the main thread, so a run is
//! deterministic.
//!
//! The file is an in-memory disk that injects faults: some writes store half their bytes
//! and fail, as a full disk or a crash would, and some reads fail. After every step the
//! model checks the transcript's promise that no reply is lost: every reply begun is in a
//! recent slot or in the file's index; every slot's text is a prefix of what the reply
//! should hold; the disk, scanned independently, holds exactly the indexed records; and
//! every recall that succeeds returns the reply's exact text.
//!
//! Resource sketch: the transcript at `GenUILimits.small` (about 450 KiB, one live
//! program and evaluator and four 16 KiB texts), the file buffers (about 190 KiB), and a
//! 1 MiB disk, all static or in the heap-allocated state. At most `reply_count_max` (96)
//! replies of at most 150 bytes, so the disk and the 1,024-entry index never fill.
const std = @import("std");
const gooey = @import("gooey");
const openui = @import("gooey-openui");
const vopr = @import("vopr.zig");

const assert = std.debug.assert;

const internals = gooey.internals;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;
const Window = internals.window.Window;
const Action = vopr.Action;
const record = openui.record;

const app_limits = blk: {
    var value = gooey.ResourceLimits.small;
    value.openui = .small;
    break :blk value;
};
const genui_limits = app_limits.openui.?;
const Transcript = openui.transcript.Transcript(genui_limits);
const Files = openui.transcript_file.Files(genui_limits, MemoryDisk);
const bounds = record.Bounds.of(genui_limits);

const reply_count_max: u32 = 96;
const reply_bytes_max: u32 = 150;
const bytes_per_frame: u32 = 16;
const frame_ms: u32 = 16;
const disk_bytes_max: u32 = 1 << 20;
const path = "vopr/chat.genui";

comptime {
    // One write and at most `recall_count_max` recalls run at once; the pool holds them,
    // so a spawn never fails with `JobBusy`.
    assert(1 + genui_limits.transcript.recall_count_max <= app_limits.events.job_count_max);
    assert(reply_count_max <= genui_limits.transcript.index_count_max);
    assert(reply_count_max * 4 * (record.header_bytes + reply_bytes_max) <= disk_bytes_max);
    assert(reply_bytes_max <= genui_limits.program.source_bytes_max);
}

/// The text reply `id` should hold, written to `out`; a pure function of the id, so the
/// model can check any slot, record, or recall against it.
fn replyText(id: u64, out: *[reply_bytes_max]u8) []const u8 {
    var writer: std.Io.Writer = .fixed(out);
    const lines: u64 = 1 + id % 4;
    var line: u64 = 0;
    while (line < lines) : (line += 1) {
        // Proof for the `catch unreachable`: four lines of at most 36 bytes fit 150.
        writer.print("r{d} = Text(\"reply {d} line {d}\")\n", .{ line, id, line }) catch
            unreachable;
    }
    assert(writer.end > 0);
    return writer.buffered();
}

/// An in-memory file with deterministic faults: every sixth write stores half its bytes
/// and fails, and every ninth read fails. Each simulation owns one, so paired runs stay
/// independent; main-thread jobs make it single-threaded.
const MemoryDisk = struct {
    bytes: [disk_bytes_max]u8,
    length: u32,
    write_count: u32,
    read_count: u32,

    fn reset(self: *MemoryDisk) void {
        self.length = 0;
        self.write_count = 0;
        self.read_count = 0;
    }

    pub fn scan(
        self: *MemoryDisk,
        _: std.Io,
        file_path: []const u8,
        scan_bounds: record.Bounds,
        chunk: []u8,
        index: []record.Entry,
    ) !record.Scan {
        assert(std.mem.eql(u8, file_path, path));
        var reader: std.Io.Reader = .fixed(self.bytes[0..self.length]);
        const result = try record.scan(scan_bounds, &reader, chunk, index);
        assert(result.valid_bytes <= self.length);
        self.length = @intCast(result.valid_bytes);
        return result;
    }

    pub fn write(
        self: *MemoryDisk,
        _: std.Io,
        file_path: []const u8,
        data: []const u8,
        offset: u64,
    ) !void {
        assert(std.mem.eql(u8, file_path, path));
        assert(offset + data.len <= disk_bytes_max);
        self.write_count += 1;
        const faulty = self.write_count % 6 == 0;
        const stored = if (faulty) data.len / 2 else data.len;
        const start: u32 = @intCast(offset);
        @memcpy(self.bytes[start..][0..stored], data[0..stored]);
        self.length = @max(self.length, start + @as(u32, @intCast(stored)));
        if (faulty) return error.NoSpaceLeft;
    }

    pub fn read(
        self: *MemoryDisk,
        _: std.Io,
        file_path: []const u8,
        buffer: []u8,
        offset: u64,
    ) !usize {
        assert(std.mem.eql(u8, file_path, path));
        self.read_count += 1;
        if (self.read_count % 9 == 0) return error.EndOfStream;
        if (offset >= self.length) return 0;
        const available = self.length - @as(u32, @intCast(offset));
        const got = @min(available, buffer.len);
        @memcpy(buffer[0..got], self.bytes[@intCast(offset)..][0..got]);
        return got;
    }
};

pub const State = struct {
    transcript: Transcript = undefined,
    files: Files.Shared = undefined,
    io: std.Io = undefined,
    streaming: ?u32 = null,
    replies_begun: u32 = 0,
    write: ?struct { slot: openui.transcript.Write, input: Files.Write.Input } = null,
    recall: ?struct { input: Files.Recall.Input, reply_id: u64 } = null,
    recall_cursor: u32 = 0,
    counts: Counts = .{},

    pub const Counts = struct {
        busy: u32 = 0,
        writes_ok: u32 = 0,
        writes_failed: u32 = 0,
        recalls_ok: u32 = 0,
        recalls_failed: u32 = 0,
        mismatches: u32 = 0,
        reopens: u32 = 0,
    };

    /// Starts the next due write if none is running.
    pub fn sync(self: *State, effects: *Effects) void {
        if (self.write != null) return;
        const slot = self.transcript.nextWrite() orelse return;
        const text = self.transcript.text(slot.slot);
        // Proof for the `catch unreachable`: replies fit `bounds` and the write buffer,
        // and no write is pending, so the input is never null.
        const prepared = Files.prepareWrite(&self.files, slot.reply_id, text, &.{});
        const input = (prepared catch unreachable).?;
        self.write = .{ .slot = slot, .input = input };
        // The comptime check proves the pool always has a free slot.
        _ = effects.spawn(Files.Write, &input, .{
            .on_done = effects.handler(State.onWriteDone),
            .context = &self.files,
        }) catch unreachable;
    }

    pub fn onWriteDone(self: *State, effects: *Effects) void {
        const done = effects.jobDone().?;
        const write = self.write.?;
        const ok = done.outcome == .finished;
        // Proof: a reply is indexed once, on its one successful write (this workload
        // never calls `markChanged`), and `reply_count_max` fits the index at comptime.
        Files.finishWrite(&self.files, write.input, ok) catch unreachable;
        self.transcript.finishWrite(write.slot, ok);
        if (ok) self.counts.writes_ok += 1 else self.counts.writes_failed += 1;
        self.write = null;
        self.sync(effects);
    }

    /// Reads the next indexed reply back from the file.
    pub fn startRecall(self: *State, effects: *Effects) void {
        if (self.recall != null) return;
        const storage = &self.files;
        if (storage.index_count == 0) return;
        const entry = storage.index[self.recall_cursor % storage.index_count];
        self.recall_cursor += 1;
        const input = Files.prepareRecall(storage, entry.reply_id) orelse return;
        self.recall = .{ .input = input, .reply_id = entry.reply_id };
        _ = effects.spawn(Files.Recall, &input, .{
            .on_done = effects.handler(State.onRecallDone),
            .context = &self.files,
        }) catch unreachable;
    }

    pub fn onRecallDone(self: *State, effects: *Effects) void {
        const done = effects.jobDone().?;
        const recall = self.recall.?;
        const ok = done.outcome == .finished;
        defer Files.releaseRecall(&self.files, recall.input);
        self.recall = null;
        const found = Files.recalled(&self.files, recall.input, ok) orelse {
            // A failed read is expected; a read that worked must decode.
            if (ok) self.counts.mismatches += 1 else self.counts.recalls_failed += 1;
            return;
        };
        var buffer: [reply_bytes_max]u8 = undefined;
        const want = replyText(recall.reply_id, &buffer);
        const same = found.header.reply_id == recall.reply_id and
            std.mem.eql(u8, found.text, want);
        if (same) self.counts.recalls_ok += 1 else self.counts.mismatches += 1;
    }

    /// Rescans the file as a restart would, once no job is using it.
    pub fn reopen(self: *State, _: *Effects) void {
        if (self.write != null or self.recall != null) return;
        const before = self.files.index_count;
        // Proof: the memory disk's scan only fails on a full index, and the index holds
        // every record the previous scan and writes indexed.
        _ = Files.open(self.io, &self.files, path) catch unreachable;
        if (self.files.index_count != before) self.counts.mismatches += 1;
        self.counts.reopens += 1;
    }
};

fn onInit(state: *State, init: gooey.Init, _: *Effects) void {
    state.* = .{};
    state.io = init.io;
    state.transcript.initInPlace(.file);
    state.files.disk.reset();
    // Proof: an empty memory disk scans to an empty index.
    _ = Files.open(init.io, &state.files, path) catch unreachable;
    assert(state.files.index_count == 0);
}

pub const App = gooey.App(State, render, .{
    .title = "OpenUI transcript",
    .width = 600,
    .height = 400,
    .limits = app_limits,
    .on_init = onInit,
    .jobs = &.{ Files.Write, Files.Recall },
});

/// Streams the current reply a few bytes per frame and starts the next when it seals.
fn advance(state: *State) void {
    const slot = state.streaming orelse {
        if (state.replies_begun == reply_count_max) return;
        state.streaming = state.transcript.begin() catch {
            state.counts.busy += 1;
            return;
        };
        state.replies_begun += 1;
        return;
    };
    var buffer: [reply_bytes_max]u8 = undefined;
    const full = replyText(state.transcript.slots[slot].reply_id, &buffer);
    const have = state.transcript.slots[slot].text_bytes;
    assert(have <= full.len);
    const take = @min(bytes_per_frame, full.len - have);
    // Proof: a reply is at most 150 bytes, far below the source limit.
    state.transcript.append(slot, full[have..][0..take]) catch unreachable;
    if (have + take == full.len) {
        state.transcript.seal(slot);
        state.streaming = null;
    }
}

pub fn render(cx: *Cx) void {
    const state = cx.state(State);
    advance(state);
    if (state.replies_begun < reply_count_max or state.streaming != null) {
        cx.requestRenderAfter(frame_ms);
    }
    button(cx, "Sync", cx.on(State.sync, .{}));
    button(cx, "Recall", cx.on(State.startRecall, .{}));
    button(cx, "Reopen", cx.on(State.reopen, .{}));
}

/// One large clickable box per action, so random pointer input hits them often.
fn button(cx: *Cx, label: []const u8, handler: gooey.Handler) void {
    assert(label.len > 0);
    const background: gooey.Color = .rgb(0.9, 0.9, 0.9);
    cx.render(ui.box(.{
        .key = .{ .name = label },
        .style = .{ .padding = .symmetric(40, 30), .background = .{ .rgba = background } },
        .on_click = handler,
        .a11y = .{ .role = .button, .label = label },
    }, .{ui.text(label, .{ .size = 14 })}));
}

pub const OpenUITranscriptModel = struct {
    index: [genui_limits.transcript.index_count_max]record.Entry,
    chunk: [4096]u8,
    counts: Stats,

    pub const action_kinds: []const vopr.ActionKind = &.{
        .pointer, .key, .scroll, .wait_ns, .tick_main, .present,
    };
    pub const job_runs: internals.jobs.Mode = .main_thread;

    pub const Stats = struct {
        replies: u32,
        counts: State.Counts,

        pub fn format(self: Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            const c = self.counts;
            try writer.print("{d} replies; writes {d} ok, {d} failed; recalls {d} ok, " ++
                "{d} failed; {d} reopens; {d} busy", .{
                self.replies,     c.writes_ok, c.writes_failed, c.recalls_ok,
                c.recalls_failed, c.reopens,   c.busy,
            });
        }
    };

    pub fn init(self: *OpenUITranscriptModel) void {
        self.counts = .{ .replies = 0, .counts = .{} };
        assert(self.counts.replies == 0);
    }

    pub fn stats(self: *const OpenUITranscriptModel) Stats {
        assert(self.counts.replies <= reply_count_max);
        return self.counts;
    }

    pub fn pendingRoom(_: *const OpenUITranscriptModel) u32 {
        return App.limits.events.queue_count_max;
    }

    pub fn queue(_: *OpenUITranscriptModel, action: Action) void {
        assert(action != .tick_main);
        assert(action != .present);
    }

    pub fn beginDrain(_: *OpenUITranscriptModel, window: *Window) void {
        assert(window.phase == .idle);
    }

    pub fn endDrain(_: *OpenUITranscriptModel, _: *Window, _: bool) void {}

    pub fn check(self: *OpenUITranscriptModel, state: *const State, step: u64) void {
        if (state.counts.mismatches > 0) {
            std.debug.panic("vopr transcript: step {d}: a recall or reopen returned the " ++
                "wrong reply", .{step});
        }
        checkSlots(state, step);
        self.checkDisk(state, step);
        checkNoneLost(state, step);
        self.counts = .{ .replies = state.replies_begun, .counts = state.counts };
    }

    /// The disk, scanned on its own, holds exactly the indexed records, in order.
    fn checkDisk(self: *OpenUITranscriptModel, state: *const State, step: u64) void {
        const storage = &state.files;
        assert(storage.end <= storage.disk.length);
        var reader: std.Io.Reader = .fixed(storage.disk.bytes[0..@intCast(storage.end)]);
        const scan = record.scan(bounds, &reader, &self.chunk, &self.index) catch |err|
            std.debug.panic("vopr transcript: step {d}: disk scan failed: {t}", .{ step, err });
        const same_count = scan.count == storage.index_count and scan.stop == .end;
        if (!same_count) {
            std.debug.panic("vopr transcript: step {d}: disk holds {d} records ({t}), the " ++
                "index {d}", .{ step, scan.count, scan.stop, storage.index_count });
        }
        for (self.index[0..scan.count], storage.index[0..scan.count]) |disk, indexed| {
            if (!std.meta.eql(disk, indexed)) {
                std.debug.panic("vopr transcript: step {d}: index differs from disk", .{step});
            }
        }
    }
};

/// Every slot's text is a prefix of its reply, and whole once sealed.
fn checkSlots(state: *const State, step: u64) void {
    for (&state.transcript.slots, 0..) |*slot, index| {
        if (slot.phase == .free) continue;
        var buffer: [reply_bytes_max]u8 = undefined;
        const want = replyText(slot.reply_id, &buffer);
        const have = state.transcript.texts[index][0..slot.text_bytes];
        const prefix = std.mem.startsWith(u8, want, have);
        const whole = slot.phase != .sealed or have.len == want.len;
        if (prefix and whole) continue;
        std.debug.panic("vopr transcript: step {d}: slot {d} holds the wrong text for " ++
            "reply {d}", .{ step, index, slot.reply_id });
    }
}

/// No reply is lost: each one begun is in a recent slot or in the file's index.
fn checkNoneLost(state: *const State, step: u64) void {
    const storage = &state.files;
    var id: u64 = 0;
    while (id < state.transcript.next_reply_id) : (id += 1) {
        assert(id < reply_count_max);
        if (record.find(storage.index[0..storage.index_count], id) != null) continue;
        var held = false;
        for (&state.transcript.slots) |*slot| {
            held = held or (slot.phase != .free and slot.reply_id == id);
        }
        if (held) continue;
        std.debug.panic("vopr transcript: step {d}: reply {d} is in neither a slot nor " ++
            "the file", .{ step, id });
    }
}
