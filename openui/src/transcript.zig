//! A conversation's replies in three tiers (the "Gen UI transcript log" design):
//!
//! - Live: a reply with its own program and evaluator, drawn every frame.
//! - Recent: a reply's text in memory. Every live reply is also recent.
//! - File: every sealed reply is appended to the conversation's file by a write job.
//!
//! This file is the bookkeeping only. It decides which slot a new reply streams into,
//! which sealed replies still need writing, and when the transcript is full. The caller
//! performs each write it hands out and reports the outcome with `finishWrite`; jobs
//! and files live elsewhere, so every transition here is deterministic and testable.
//!
//! A recent slot is reused only when nothing else depends on it: it is sealed, not live,
//! and either written to the file or, without a file, simply the oldest. A write that
//! fails is retried up to `write_attempt_max` times; after that its slot stays pinned
//! and `failed_write_count` reports it, so a full disk stops the chat growing instead of
//! losing replies. When no slot can be reused, `begin` returns `error.TranscriptBusy`.
//!
//! Resource sketch, for `GenUILimits.standard`: 16 recent texts of 64 KiB (1 MiB), 4
//! live programs and evaluators (about 5.6 MiB), and 16 slot records, all reserved when
//! the transcript is created. Every operation scans at most `recent_count_max` (16)
//! slots or `live_count_max` (4) live entries; nothing allocates.
const std = @import("std");
const program_mod = @import("program.zig");
const evaluate = @import("evaluate.zig");

const assert = std.debug.assert;
const GenUILimits = std.meta.Child(@FieldType(@import("gooey").ResourceLimits, "openui"));

/// Attempts per write before its slot is pinned and reported.
pub const write_attempt_max: u8 = 3;

pub const Mode = enum {
    /// Sealed replies are written to the conversation's file before their slot is reused.
    file,
    /// No file: the oldest sealed reply's slot is reused, and its text is gone.
    memory,
};

pub const Error = error{ TranscriptBusy, TextTooLarge };

pub const Write = struct { slot: u32, reply_id: u64 };

pub fn Transcript(comptime limits: GenUILimits) type {
    const tier = limits.transcript;
    const text_bytes_max = limits.program.source_bytes_max;
    const Program = program_mod.Program(limits.program);
    const Evaluator = evaluate.Evaluator(limits.evaluate, Program);
    comptime {
        assert(tier.recent_count_max >= tier.live_count_max + tier.write_count_inflight_max);
        assert(tier.recent_count_max <= std.math.maxInt(u32));
    }
    return struct {
        slots: [tier.recent_count_max]Slot,
        texts: [tier.recent_count_max][text_bytes_max]u8,
        live: [tier.live_count_max]Live,
        mode: Mode,
        next_reply_id: u64,
        /// Increases on every touch, so the smallest `touched` is the least recent.
        clock: u64,
        writes_inflight: u32,
        failed_write_count: u32,

        const Self = @This();

        pub const Phase = enum(u8) { free, streaming, sealed };

        pub const Slot = struct {
            phase: Phase,
            reply_id: u64,
            text_bytes: u32,
            touched: u64,
            /// The live entry drawing this reply, if any.
            live: ?u32,
            /// On disk, current. Always false in `.memory` mode.
            persisted: bool,
            writing: bool,
            attempts: u8,
        };

        pub const Live = struct {
            program: Program,
            evaluator: Evaluator,
            slot: ?u32,
            touched: u64,
        };

        /// Large: create it on the heap during initialization and initialize it here.
        pub noinline fn initInPlace(self: *Self, mode: Mode) void {
            for (&self.slots) |*slot| slot.* = free_slot;
            for (&self.live) |*live| {
                live.program.initInPlace();
                live.evaluator.initInPlace();
                live.slot = null;
                live.touched = 0;
            }
            self.mode = mode;
            self.next_reply_id = 0;
            self.clock = 0;
            self.writes_inflight = 0;
            self.failed_write_count = 0;
            assert(self.slots.len == tier.recent_count_max);
            assert(self.live.len == tier.live_count_max);
        }

        const free_slot: Slot = .{
            .phase = .free,
            .reply_id = 0,
            .text_bytes = 0,
            .touched = 0,
            .live = null,
            .persisted = false,
            .writing = false,
            .attempts = 0,
        };

        /// Starts a reply: claims a recent slot and a live entry, and returns the slot.
        pub fn begin(self: *Self) Error!u32 {
            assert(self.writes_inflight <= tier.write_count_inflight_max);
            const slot = self.reusableSlot() orelse return error.TranscriptBusy;
            const live = self.reusableLive() orelse return error.TranscriptBusy;
            self.release(slot);
            self.detach(live);
            self.clock += 1;
            self.slots[slot] = free_slot;
            self.slots[slot].phase = .streaming;
            self.slots[slot].reply_id = self.next_reply_id;
            self.slots[slot].touched = self.clock;
            self.slots[slot].live = live;
            self.live[live].slot = slot;
            self.live[live].touched = self.clock;
            self.next_reply_id += 1;
            assert(self.slots[slot].phase == .streaming);
            return slot;
        }

        /// Appends streamed text; a reply past the program's source limit is refused whole.
        pub fn append(self: *Self, slot: u32, bytes: []const u8) Error!void {
            assert(slot < self.slots.len);
            const entry = &self.slots[slot];
            assert(entry.phase == .streaming);
            if (bytes.len > text_bytes_max - entry.text_bytes) return error.TextTooLarge;
            @memcpy(self.texts[slot][entry.text_bytes..][0..bytes.len], bytes);
            entry.text_bytes += @intCast(bytes.len);
            assert(entry.text_bytes <= text_bytes_max);
        }

        /// The stream ended: the reply is whole and, with a file, waits to be written.
        pub fn seal(self: *Self, slot: u32) void {
            assert(slot < self.slots.len);
            assert(self.slots[slot].phase == .streaming);
            self.slots[slot].phase = .sealed;
            self.slots[slot].persisted = false;
            assert(!self.slots[slot].writing);
        }

        /// A reply's `@Set` values changed after it was written: write it again, under
        /// the same reply ID, so the newer record supersedes the older.
        pub fn markChanged(self: *Self, slot: u32) void {
            assert(slot < self.slots.len);
            assert(self.slots[slot].phase == .sealed);
            self.slots[slot].persisted = false;
            self.slots[slot].attempts = 0;
        }

        pub fn text(self: *const Self, slot: u32) []const u8 {
            assert(slot < self.slots.len);
            assert(self.slots[slot].phase != .free);
            return self.texts[slot][0..self.slots[slot].text_bytes];
        }

        /// The next write to perform, oldest first, or null when none is due or all
        /// `write_count_inflight_max` are in flight. The slot stays pinned until finished.
        pub fn nextWrite(self: *Self) ?Write {
            if (self.mode == .memory) return null;
            if (self.writes_inflight == tier.write_count_inflight_max) return null;
            var best: ?u32 = null;
            for (&self.slots, 0..) |*slot, index| {
                const due = slot.phase == .sealed and !slot.persisted and !slot.writing and
                    slot.attempts < write_attempt_max;
                if (!due) continue;
                if (best == null or slot.touched < self.slots[best.?].touched) {
                    best = @intCast(index);
                }
            }
            const chosen = best orelse return null;
            self.slots[chosen].writing = true;
            self.writes_inflight += 1;
            assert(self.writes_inflight <= tier.write_count_inflight_max);
            return .{ .slot = chosen, .reply_id = self.slots[chosen].reply_id };
        }

        /// Reports a write's outcome. A failure is retried until `write_attempt_max`.
        pub fn finishWrite(self: *Self, write: Write, ok: bool) void {
            assert(write.slot < self.slots.len);
            const slot = &self.slots[write.slot];
            assert(slot.writing);
            assert(slot.reply_id == write.reply_id);
            assert(self.writes_inflight > 0);
            slot.writing = false;
            self.writes_inflight -= 1;
            if (ok) {
                slot.persisted = true;
                slot.attempts = 0;
                return;
            }
            slot.attempts += 1;
            if (slot.attempts == write_attempt_max) self.failed_write_count += 1;
            assert(slot.attempts <= write_attempt_max);
        }

        /// The reply is on screen again: it becomes the most recent.
        pub fn touch(self: *Self, slot: u32) void {
            assert(slot < self.slots.len);
            assert(self.slots[slot].phase != .free);
            self.clock += 1;
            self.slots[slot].touched = self.clock;
            if (self.slots[slot].live) |live| self.live[live].touched = self.clock;
        }

        pub fn liveOf(self: *Self, slot: u32) ?*Live {
            assert(slot < self.slots.len);
            const live = self.slots[slot].live orelse return null;
            assert(self.live[live].slot.? == slot);
            return &self.live[live];
        }

        /// A free slot, else the least recent one nothing depends on.
        fn reusableSlot(self: *const Self) ?u32 {
            var best: ?u32 = null;
            for (&self.slots, 0..) |*slot, index| {
                if (slot.phase == .free) return @intCast(index);
                if (!self.reusable(slot)) continue;
                if (best == null or slot.touched < self.slots[best.?].touched) {
                    best = @intCast(index);
                }
            }
            return best;
        }

        fn reusable(self: *const Self, slot: *const Slot) bool {
            assert(slot.phase != .free);
            if (slot.phase != .sealed) return false;
            if (slot.live != null) return false;
            if (slot.writing) return false;
            return self.mode == .memory or slot.persisted;
        }

        /// A free live entry, else the least recent one drawing a sealed reply.
        fn reusableLive(self: *const Self) ?u32 {
            var best: ?u32 = null;
            for (&self.live, 0..) |*live, index| {
                const slot = live.slot orelse return @intCast(index);
                if (self.slots[slot].phase != .sealed) continue;
                if (best == null or live.touched < self.live[best.?].touched) {
                    best = @intCast(index);
                }
            }
            return best;
        }

        /// Frees a reused slot; its live entry, if any, drops back to text.
        fn release(self: *Self, slot: u32) void {
            assert(slot < self.slots.len);
            if (self.slots[slot].live) |live| self.live[live].slot = null;
            self.slots[slot].live = null;
            assert(!self.slots[slot].writing);
        }

        /// The live entry's old reply stays recent, as text.
        fn detach(self: *Self, live: u32) void {
            assert(live < self.live.len);
            const slot = self.live[live].slot orelse return;
            assert(self.slots[slot].live.? == live);
            self.slots[slot].live = null;
            self.live[live].slot = null;
        }
    };
}

const test_limits: GenUILimits = blk: {
    var value = GenUILimits.small;
    value.transcript.live_count_max = 1;
    value.transcript.recent_count_max = 3;
    value.transcript.write_count_inflight_max = 2;
    break :blk value;
};
const TestTranscript = Transcript(test_limits);

fn testReply(transcript: *TestTranscript, bytes: []const u8) !u32 {
    const slot = try transcript.begin();
    try transcript.append(slot, bytes);
    transcript.seal(slot);
    return slot;
}

// Goal: a slot is reused only once written. Method: three slots, two writes in flight.
// After three replies, a fourth is busy while none is written, and still busy while the
// writes are in flight; once the oldest write finishes, the fourth reuses its slot.
test "file mode reuses a slot only after its write finishes" {
    const transcript = try std.testing.allocator.create(TestTranscript);
    defer std.testing.allocator.destroy(transcript);

    transcript.initInPlace(.file);
    const first = try testReply(transcript, "a = 1");
    _ = try testReply(transcript, "b = 2");
    _ = try testReply(transcript, "c = 3");
    try std.testing.expectError(error.TranscriptBusy, transcript.begin());
    const write_a = transcript.nextWrite().?;
    const write_b = transcript.nextWrite().?;
    try std.testing.expectEqual(first, write_a.slot);
    // Two writes in flight is the limit.
    try std.testing.expectEqual(@as(?Write, null), transcript.nextWrite());
    try std.testing.expectError(error.TranscriptBusy, transcript.begin());
    transcript.finishWrite(write_a, true);
    try std.testing.expectEqual(first, try transcript.begin());
    try std.testing.expectEqual(@as(u64, 3), transcript.slots[first].reply_id);
    transcript.finishWrite(write_b, true);
}

// Goal: failed writes retry, then pin. Method: fail one write `write_attempt_max` times;
// it is handed out again each time, then never, and the failure is counted once.
test "a write is retried up to write_attempt_max, then pinned and reported" {
    const transcript = try std.testing.allocator.create(TestTranscript);
    defer std.testing.allocator.destroy(transcript);

    transcript.initInPlace(.file);
    const slot = try testReply(transcript, "a = 1");
    for (0..write_attempt_max) |_| {
        const write = transcript.nextWrite().?;
        try std.testing.expectEqual(slot, write.slot);
        transcript.finishWrite(write, false);
    }
    try std.testing.expectEqual(@as(?Write, null), transcript.nextWrite());
    try std.testing.expectEqual(@as(u32, 1), transcript.failed_write_count);
    try std.testing.expect(!transcript.slots[slot].persisted);
}

// Goal: without a file, the oldest sealed reply gives way; a streaming one never does.
// Method: three replies then a fourth reuses the least recently touched slot; with the
// only live entry streaming, a fifth is busy.
test "memory mode reuses the least recent sealed slot, never a streaming one" {
    const transcript = try std.testing.allocator.create(TestTranscript);
    defer std.testing.allocator.destroy(transcript);

    transcript.initInPlace(.memory);
    const first = try testReply(transcript, "a = 1");
    const second = try testReply(transcript, "b = 2");
    _ = try testReply(transcript, "c = 3");
    transcript.touch(first);
    try std.testing.expectEqual(@as(?Write, null), transcript.nextWrite());
    const streaming = try transcript.begin();
    try std.testing.expectEqual(second, streaming);
    try std.testing.expectError(error.TranscriptBusy, transcript.begin());
    try std.testing.expectEqualStrings("a = 1", transcript.text(first));
}

// Goal: text fills the program's source limit exactly and fails one past.
test "append fills the source limit exactly and fails one past" {
    const transcript = try std.testing.allocator.create(TestTranscript);
    defer std.testing.allocator.destroy(transcript);

    transcript.initInPlace(.memory);
    const slot = try transcript.begin();
    const half = test_limits.program.source_bytes_max / 2;
    var bytes: [half]u8 = @splat('x');
    try transcript.append(slot, &bytes);
    try transcript.append(slot, &bytes);
    try std.testing.expectError(error.TextTooLarge, transcript.append(slot, "y"));
    try std.testing.expectEqual(@as(u32, half * 2), transcript.slots[slot].text_bytes);
}
