//! A conversation's recent replies: a fixed FIFO of reply texts in memory.
//!
//! Gooey keeps only the latest `recent_count_max` replies. Saving older ones, to a file,
//! a database, or nowhere, is the app's policy: once it has what it needs from a sealed
//! reply, it calls `release`, and the slot may be reused. A slot is never reused before
//! its release, so no reply is dropped behind the app's back; when every slot is held,
//! `begin` returns `error.TranscriptBusy`. An app that keeps nothing releases right after
//! `seal`, which makes the transcript a plain ring of the latest replies.
//!
//! Resource sketch: `recent_count_max` texts of `program.source_bytes_max` bytes each,
//! plus one small record per slot, reserved when the transcript is created. Every
//! operation scans at most `recent_count_max` slots; nothing allocates.
const std = @import("std");

const assert = std.debug.assert;
const GenUILimits = std.meta.Child(@FieldType(@import("gooey").ResourceLimits, "openui"));

pub const Error = error{ TranscriptBusy, TextTooLarge };

pub fn Transcript(comptime limits: GenUILimits) type {
    const slot_count = limits.transcript.recent_count_max;
    const text_bytes_max = limits.program.source_bytes_max;
    comptime {
        assert(slot_count > 0);
        assert(text_bytes_max > 0);
    }
    return struct {
        slots: [slot_count]Slot,
        texts: [slot_count][text_bytes_max]u8,
        next_reply_id: u64,

        const Self = @This();

        /// `free` and `released` slots may be reused; `streaming` and `sealed` are held.
        pub const Phase = enum(u8) { free, streaming, sealed, released };

        pub const Slot = struct {
            phase: Phase,
            /// Increases with every `begin`, so the smallest is the oldest reply.
            reply_id: u64,
            text_bytes: u32,
        };

        const free_slot: Slot = .{ .phase = .free, .reply_id = 0, .text_bytes = 0 };

        /// Large: create it on the heap during initialization and initialize it here.
        pub noinline fn initInPlace(self: *Self) void {
            for (&self.slots) |*slot| slot.* = free_slot;
            self.next_reply_id = 0;
            assert(self.slots.len == slot_count);
            assert(self.slots[0].phase == .free);
        }

        /// Starts a reply in a free slot, else in the oldest released one.
        pub fn begin(self: *Self) Error!u32 {
            const slot = self.reusableSlot() orelse return error.TranscriptBusy;
            assert(slot < slot_count);
            const phase = self.slots[slot].phase;
            assert(phase == .free or phase == .released);
            // The reused text is overwritten by `append` up to `text_bytes`, and `text`
            // never reads past it, so old bytes are never visible to the new reply.
            self.slots[slot] = .{
                .phase = .streaming,
                .reply_id = self.next_reply_id,
                .text_bytes = 0,
            };
            self.next_reply_id += 1;
            assert(self.slots[slot].phase == .streaming);
            return slot;
        }

        /// Appends streamed text; a reply past the program's source limit is refused whole.
        pub fn append(self: *Self, slot: u32, bytes: []const u8) Error!void {
            assert(slot < slot_count);
            const entry = &self.slots[slot];
            assert(entry.phase == .streaming);
            assert(entry.text_bytes <= text_bytes_max);
            if (bytes.len > text_bytes_max - entry.text_bytes) return error.TextTooLarge;
            @memcpy(self.texts[slot][entry.text_bytes..][0..bytes.len], bytes);
            entry.text_bytes += @intCast(bytes.len);
            assert(entry.text_bytes <= text_bytes_max);
        }

        /// The stream ended: the reply is whole, and held until the app releases it.
        pub fn seal(self: *Self, slot: u32) void {
            assert(slot < slot_count);
            assert(self.slots[slot].phase == .streaming);
            self.slots[slot].phase = .sealed;
            assert(self.slots[slot].text_bytes <= text_bytes_max);
        }

        /// The app is done with the reply: its slot may be reused, oldest first. Its text
        /// stays readable until then.
        pub fn release(self: *Self, slot: u32) void {
            assert(slot < slot_count);
            assert(self.slots[slot].phase == .sealed);
            self.slots[slot].phase = .released;
            assert(self.slots[slot].reply_id < self.next_reply_id);
        }

        pub fn text(self: *const Self, slot: u32) []const u8 {
            assert(slot < slot_count);
            assert(self.slots[slot].phase != .free);
            return self.texts[slot][0..self.slots[slot].text_bytes];
        }

        /// A free slot, else the oldest released one, else null.
        fn reusableSlot(self: *const Self) ?u32 {
            var best: ?u32 = null;
            for (&self.slots, 0..) |*slot, index| {
                if (slot.phase == .free) return @intCast(index);
                if (slot.phase != .released) continue;
                if (best == null or slot.reply_id < self.slots[best.?].reply_id) {
                    best = @intCast(index);
                }
            }
            if (best) |found| assert(self.slots[found].phase == .released);
            return best;
        }
    };
}

const test_limits: GenUILimits = blk: {
    var value = @import("test_limits.zig").limits;
    value.transcript.recent_count_max = 3;
    break :blk value;
};
const TestTranscript = Transcript(test_limits);

fn testReply(transcript: *TestTranscript, bytes: []const u8) !u32 {
    const slot = try transcript.begin();
    try transcript.append(slot, bytes);
    transcript.seal(slot);
    return slot;
}

// Goal: a slot is reused only after the app releases it, oldest released first. Method:
// fill all three slots; a fourth reply is busy. Release the newest then the oldest; the
// fourth reuses the oldest, the fifth the newest, and a sixth is busy again because the
// middle reply is still held, whatever its age.
test "a transcript reuses released slots oldest first and never a held one" {
    const transcript = try std.testing.allocator.create(TestTranscript);
    defer std.testing.allocator.destroy(transcript);

    transcript.initInPlace();
    const first = try testReply(transcript, "a = 1");
    const second = try testReply(transcript, "b = 2");
    const third = try testReply(transcript, "c = 3");
    try std.testing.expectError(error.TranscriptBusy, transcript.begin());
    transcript.release(third);
    transcript.release(first);
    try std.testing.expectEqualStrings("a = 1", transcript.text(first));
    try std.testing.expectEqual(first, try testReply(transcript, "d = 4"));
    try std.testing.expectEqual(@as(u64, 3), transcript.slots[first].reply_id);
    try std.testing.expectEqual(third, try transcript.begin());
    try std.testing.expectError(error.TranscriptBusy, transcript.begin());
    try std.testing.expectEqualStrings("b = 2", transcript.text(second));
}

// Goal: text fills the program's source limit exactly and fails one past.
test "append fills the source limit exactly and fails one past" {
    const transcript = try std.testing.allocator.create(TestTranscript);
    defer std.testing.allocator.destroy(transcript);

    transcript.initInPlace();
    const slot = try transcript.begin();
    const half = test_limits.program.source_bytes_max / 2;
    var bytes: [half]u8 = @splat('x');
    try transcript.append(slot, &bytes);
    try transcript.append(slot, &bytes);
    try std.testing.expectError(error.TextTooLarge, transcript.append(slot, "y"));
    try std.testing.expectEqual(@as(u32, half * 2), transcript.slots[slot].text_bytes);
}
