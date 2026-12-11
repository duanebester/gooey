//! The conversation file behind a `Transcript`: the startup scan and the write and
//! recall jobs.
//!
//! A job's input is copied into a small slot and may hold no pointers, so a record of up
//! to a few hundred KiB cannot travel as input. The app owns one `Files(...).Shared` per
//! open conversation, reserved at init, and passes it as the spawn's `context`; a job's
//! input names a buffer in it by index. Ownership alternates: the main thread fills a
//! write buffer or names a recall buffer only while no job uses it, a job reads or fills
//! it until it returns, and the main thread reads it again only in the job's `on_done`.
//!
//! Writes go one at a time: each appends at the end the previous write left, so a failed
//! write leaves no gap for a later record to land after. A failure is retried at the same
//! offset (`Transcript.finishWrite`), and a cut-off record from a crash is trimmed by the
//! next startup scan. Up to `recall_count_max` recalls may read at once.
//!
//! Resource sketch, for `GenUILimits.standard`: one write buffer and two recall buffers of
//! `record.Bounds.recordBytesMax` (about 344 KiB each), a 64 KiB scan chunk, and a 256 KiB
//! index, reserved at init. A write is one positional write plus a sync; a recall is one
//! positional read and a CRC; a scan reads the file once.
const std = @import("std");
const gooey = @import("gooey");
const record = @import("record.zig");

const assert = std.debug.assert;
const GenUILimits = std.meta.Child(@FieldType(gooey.ResourceLimits, "openui"));

pub const path_bytes_max: u32 = 1024;
const scan_chunk_bytes: u32 = 64 * 1024;

/// The real disk: a file at `path`, opened per operation.
pub const OsDisk = struct {
    pub fn scan(
        _: *OsDisk,
        io: std.Io,
        path: []const u8,
        bounds: record.Bounds,
        chunk: []u8,
        index: []record.Entry,
    ) !record.Scan {
        assert(path.len > 0);
        const options: std.Io.Dir.CreateFileOptions = .{ .read = true, .truncate = false };
        const file = try std.Io.Dir.cwd().createFile(io, path, options);
        defer file.close(io);

        var reader = file.reader(io, &.{});
        const result = try record.scan(bounds, &reader.interface, chunk, index);
        if (result.stop != .end) try file.setLength(io, result.valid_bytes);
        return result;
    }

    pub fn write(_: *OsDisk, io: std.Io, path: []const u8, bytes: []const u8, offset: u64) !void {
        assert(bytes.len > 0);
        const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);

        try file.writePositionalAll(io, bytes, offset);
        try file.sync(io);
    }

    pub fn read(_: *OsDisk, io: std.Io, path: []const u8, buffer: []u8, offset: u64) !usize {
        assert(buffer.len > 0);
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);

        return file.readPositionalAll(io, buffer, offset);
    }
};

/// `Disk` is `OsDisk` in apps; a simulation passes an in-memory disk that injects faults.
/// Each `Shared` holds its own `Disk`, so two conversations never share one.
pub fn Files(comptime limits: GenUILimits, comptime Disk: type) type {
    const bounds = comptime record.Bounds.of(limits);
    const record_bytes_max = bounds.recordBytesMax();
    const tier = limits.transcript;
    return struct {
        pub const Shared = struct {
            disk: Disk,
            path: [path_bytes_max]u8,
            path_len: u32,
            write_buffer: [record_bytes_max]u8,
            recall_buffers: [tier.recall_count_max][record_bytes_max]u8,
            recall_busy: [tier.recall_count_max]bool,
            index: [tier.index_count_max]record.Entry,
            index_count: u32,
            /// Where the next record goes: the end of the last whole record.
            end: u64,
            write_pending: bool,
            chunk: [scan_chunk_bytes]u8,

            pub fn pathSlice(self: *const Shared) []const u8 {
                assert(self.path_len > 0);
                assert(self.path_len <= path_bytes_max);
                return self.path[0..self.path_len];
            }
        };

        /// Opens or creates the file and indexes it. Initialization only: `storage` is
        /// heap memory reserved by the app, and a damaged tail is trimmed so appends
        /// follow the last whole record.
        pub fn open(io: std.Io, storage: *Shared, path: []const u8) !record.Scan {
            assert(path.len > 0);
            if (path.len > path_bytes_max) return error.PathTooLong;
            @memcpy(storage.path[0..path.len], path);
            storage.path_len = @intCast(path.len);
            storage.recall_busy = @splat(false);
            storage.write_pending = false;
            const result = try storage.disk.scan(io, path, bounds, &storage.chunk, &storage.index);
            storage.index_count = result.count;
            storage.end = result.valid_bytes;
            assert(storage.index_count <= tier.index_count_max);
            return result;
        }

        /// Encodes a reply into the write buffer and returns the job input, or null while
        /// a write is pending. The caller spawns `Write` with it.
        pub fn prepareWrite(
            storage: *Shared,
            reply_id: u64,
            text: []const u8,
            overrides: []const record.Override,
        ) record.EncodeError!?Write.Input {
            if (storage.write_pending) return null;
            const buffer = &storage.write_buffer;
            const bytes = try record.encode(bounds, reply_id, text, overrides, buffer);
            storage.write_pending = true;
            assert(bytes.len <= record_bytes_max);
            return .{ .offset = storage.end, .bytes = @intCast(bytes.len), .reply_id = reply_id };
        }

        /// From the write job's `on_done`: on success the record joins the index.
        pub fn finishWrite(
            storage: *Shared,
            input: Write.Input,
            ok: bool,
        ) error{IndexCapacityExhausted}!void {
            assert(storage.write_pending);
            assert(input.offset == storage.end);
            storage.write_pending = false;
            if (!ok) return;
            if (storage.index_count == tier.index_count_max) return error.IndexCapacityExhausted;
            const entry: record.Entry = .{ .reply_id = input.reply_id, .offset = input.offset };
            storage.index[storage.index_count] = entry;
            storage.index_count += 1;
            storage.end += input.bytes;
        }

        /// The recall input for a reply's newest record, or null when it is not in the
        /// file or every recall buffer is busy. The caller spawns `Recall` with it.
        pub fn prepareRecall(storage: *Shared, reply_id: u64) ?Recall.Input {
            const entry = record.find(storage.index[0..storage.index_count], reply_id) orelse
                return null;
            const buffer = std.mem.indexOfScalar(bool, &storage.recall_busy, false) orelse
                return null;
            storage.recall_busy[buffer] = true;
            return .{ .offset = entry.offset, .buffer = @intCast(buffer) };
        }

        /// From the recall job's `on_done`: the decoded record, valid until
        /// `releaseRecall`, or null when the read failed or the record is damaged.
        pub fn recalled(storage: *const Shared, input: Recall.Input, ok: bool) ?record.Record {
            assert(input.buffer < tier.recall_count_max);
            assert(storage.recall_busy[input.buffer]);
            if (!ok) return null;
            const buffer = &storage.recall_buffers[input.buffer];
            const header = record.parseHeader(bounds, buffer[0..record.header_bytes]) orelse
                return null;
            const bytes = buffer[0 .. record.header_bytes + header.payloadBytes()];
            return record.decode(bounds, bytes) catch null;
        }

        pub fn releaseRecall(storage: *Shared, input: Recall.Input) void {
            assert(input.buffer < tier.recall_count_max);
            assert(storage.recall_busy[input.buffer]);
            storage.recall_busy[input.buffer] = false;
        }

        pub const Write = struct {
            pub const Input = struct { offset: u64, bytes: u32, reply_id: u64 };
            pub const Result = struct { written: u32 };
            pub const posts_max: u32 = 0;

            pub fn run(input: *const Input, job: *gooey.Job(Result)) !void {
                const io = job.io();
                const storage = job.context(Shared);
                assert(input.bytes <= record_bytes_max);
                const bytes = storage.write_buffer[0..input.bytes];
                try storage.disk.write(io, storage.pathSlice(), bytes, input.offset);
            }
        };

        pub const Recall = struct {
            pub const Input = struct { offset: u64, buffer: u32 };
            pub const Result = struct { read: u32 };
            pub const posts_max: u32 = 0;

            /// Reads the most a record can be; a shorter read at the end of the file is
            /// fine, since the header says how much is the record.
            pub fn run(input: *const Input, job: *gooey.Job(Result)) !void {
                const io = job.io();
                const storage = job.context(Shared);
                assert(input.buffer < tier.recall_count_max);
                const buffer = &storage.recall_buffers[input.buffer];
                const got = try storage.disk.read(io, storage.pathSlice(), buffer, input.offset);
                if (got < record.header_bytes) return error.EndOfStream;
            }
        };
    };
}

// Goal: the file side round-trips through a real file without jobs. Method: open a fresh
// file, write two records the way the write job does, reopen it, and check the index,
// the end offset, and a recall of the newest record for an edited reply. Then append a
// cut-off tail and check reopening trims it.
test "a conversation file indexes, recalls edits, and trims a cut-off tail" {
    const io = std.testing.io;
    const F = Files(GenUILimits.small, OsDisk);
    const storage = try std.testing.allocator.create(F.Shared);
    defer std.testing.allocator.destroy(storage);

    storage.disk = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ dir_path, "chat.genui" });
    defer std.testing.allocator.free(path);

    _ = try F.open(io, storage, path);
    for ([_][]const u8{ "a = 1", "a = 2" }) |text| {
        const input = (try F.prepareWrite(storage, 7, text, &.{})).?;
        const second = try F.prepareWrite(storage, 7, text, &.{});
        try std.testing.expectEqual(@as(?F.Write.Input, null), second);
        const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        try file.writePositionalAll(io, storage.write_buffer[0..input.bytes], input.offset);
        file.close(io);
        try F.finishWrite(storage, input, true);
    }
    const end = storage.end;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    try file.writePositionalAll(io, "OUIT\x01", end);
    file.close(io);

    const scan = try F.open(io, storage, path);
    try std.testing.expectEqual(record.Stop.truncated, scan.stop);
    try std.testing.expectEqual(@as(u32, 2), storage.index_count);
    try std.testing.expectEqual(end, storage.end);
    const recall = F.prepareRecall(storage, 7).?;
    const read = try std.Io.Dir.cwd().openFile(io, path, .{});
    _ = try read.readPositionalAll(io, &storage.recall_buffers[recall.buffer], recall.offset);
    read.close(io);
    const found = F.recalled(storage, recall, true).?;
    try std.testing.expectEqualStrings("a = 2", found.text);
    F.releaseRecall(storage, recall);
    try std.testing.expectEqual(@as(?F.Recall.Input, null), F.prepareRecall(storage, 99));
}
