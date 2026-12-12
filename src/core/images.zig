const std = @import("std");
const builtin = @import("builtin");
const events = @import("events.zig");
const limits_mod = @import("limits.zig");
const reservation = @import("reservation.zig");
const image_mod = @import("../image/mod.zig");

const assert = std.debug.assert;

const ImageAtlas = image_mod.ImageAtlas;
pub const ImageKey = image_mod.ImageKey;

/// A decode worker reads and decodes path images (`Painter.image`) on native.
pub const supported = !builtin.single_threaded and !builtin.cpu.arch.isWasm();

/// Fed images decode everywhere: on native by the worker, on the web by the browser,
/// which the host drives through the stepped calls one image at a time.
pub const decodes_fed = supported or builtin.cpu.arch.isWasm();

pub const worker_stack_bytes: usize = 8 * 1024 * 1024;

pub const WakeService = struct {
    context: *anyopaque,
    wake: *const fn (context: *anyopaque) void,
};

/// The key for an image the app feeds, from a name it chooses: a URL, a database ID, or a
/// content hash. The same name always yields the same key.
pub fn keyOf(name: []const u8) ImageKey {
    assert(name.len > 0);
    const key = ImageKey.initFromPath(name, null, null, 1);
    assert(key.target_width == 0);
    return key;
}

pub fn keyFor(path: []const u8) ImageKey {
    assert(path.len > 0);
    const key = ImageKey.initFromPath(path, null, null, 1);
    assert(key.target_width == 0);
    return key;
}

/// Feeding an image is an operating error when it does not fit: fed bytes come from the
/// network or a model, so the app gets an error to handle instead of a panic.
pub const FeedError = error{ ImageTooLarge, ImageBusy };

/// Where an image stands, for an app showing a placeholder or retrying.
pub const Status = enum { none, pending, ready, failed };

const Entry = struct {
    state: State,
    source: Source,
    source_hash: u64,
    path_len: u32,
    path: []u8,
    /// `fed` only: the feed slot holding the encoded bytes, and their length.
    feed_slot: u32,
    feed_bytes: u32,

    const State = enum(u8) { free, pending, failed };
    /// `path`: Gooey reads the file (`Painter.image`). `fed`: the app handed over bytes.
    const Source = enum(u8) { path, fed };

    fn pathSlice(self: *const Entry) []const u8 {
        assert(self.state != .free);
        assert(self.path_len <= self.path.len);
        return self.path[0..self.path_len];
    }
};

pub const Land = enum { none, landed, deferred };

pub const Mode = enum { worker, stepped };

pub const Loader = struct {
    io: std.Io,
    /// An owned resource directory bound before the first request, if the host has one.
    asset_dir: ?std.Io.Dir,
    mode: Mode,
    stepped_staging_held: bool,
    entries: []Entry,
    path_bytes: []u8,
    requests: []u32,
    request_head: std.atomic.Value(u32),
    request_tail: std.atomic.Value(u32),
    request_ready: std.Io.Semaphore,
    staging_free: std.Io.Semaphore,
    staging: []u8,
    staging_used_max: usize,
    /// One slot of `image_feed_bytes_max` per fed image in flight, each a reservation
    /// touched only when fed. The main thread fills a slot before queuing its entry; the
    /// worker reads it; the main thread frees it when the decode lands.
    feed_slots: [][]u8,
    feed_busy: []bool,
    feed_used_max: []u32,
    completions: *events.CompletionRing,
    landed: ?events.ImageDecoded,
    wake_mutex: std.Io.Mutex,
    wake: ?WakeService,
    stopping: std.atomic.Value(bool),
    thread: if (supported) std.Thread else void,
    landed_count: u32,

    pub fn initInPlace(
        self: *Loader,
        gpa: std.mem.Allocator,
        io: std.Io,
        completions: *events.CompletionRing,
        limits: *const limits_mod.AtlasLimits,
        mode: Mode,
    ) !void {
        assert(limits.image_request_count_max > 0);
        assert(limits.image_decode_bytes_max > 0);
        assert(limits.image_path_bytes_max > 0);
        if (mode == .stepped) assert(decodes_fed);
        // The web has no worker thread: only its host, stepping the loader, decodes.
        if (builtin.cpu.arch.isWasm()) assert(mode == .stepped);
        self.io = io;
        self.asset_dir = null;
        self.mode = mode;
        self.stepped_staging_held = false;
        self.entries = try gpa.alloc(Entry, limits.image_request_count_max);
        errdefer gpa.free(self.entries);
        const path_total = @as(usize, limits.image_request_count_max) * limits.image_path_bytes_max;
        self.path_bytes = try gpa.alloc(u8, path_total);
        errdefer gpa.free(self.path_bytes);
        const path_bytes_max = limits.image_path_bytes_max;
        for (self.entries, 0..) |*entry, index| {
            entry.state = .free;
            entry.path = self.path_bytes[index * path_bytes_max ..][0..path_bytes_max];
        }
        const ring_count = std.math.ceilPowerOfTwoAssert(u32, limits.image_request_count_max);
        self.requests = try gpa.alloc(u32, ring_count);
        errdefer gpa.free(self.requests);
        self.request_head = .init(0);
        self.request_tail = .init(0);
        self.request_ready = .{ .permits = 0 };
        self.staging_free = .{ .permits = 1 };
        // Path images decode only where the worker runs; elsewhere staging serves fed
        // images alone, so an app that never feeds (the web's common case) reserves none.
        const staging_needed = supported or (decodes_fed and limits.image_feed_count_max > 0);
        self.staging = if (staging_needed)
            try reservation.reserve(u8, limits.image_decode_bytes_max)
        else
            &.{};
        errdefer if (staging_needed) reservation.release(u8, self.staging, 0);
        self.staging_used_max = 0;
        try self.initFeedSlots(gpa, limits);
        errdefer self.deinitFeedSlots(gpa);
        self.completions = completions;
        self.landed = null;
        self.wake_mutex = .init;
        self.wake = null;
        self.stopping = .init(false);
        self.landed_count = 0;
        if (supported and mode == .worker) {
            self.thread = try std.Thread.spawn(.{
                .stack_size = worker_stack_bytes,
                .allocator = null,
            }, workerMain, .{self});
        }
        assert(self.requests.len >= self.entries.len);
    }

    pub fn deinit(self: *Loader, gpa: std.mem.Allocator) void {
        self.stopping.store(true, .release);
        if (supported and self.mode == .worker) {
            const thread = self.thread;
            self.request_ready.post(self.io);
            self.staging_free.post(self.io);
            thread.join();
        }
        if (self.asset_dir) |dir| dir.close(self.io);
        if (self.staging.len > 0) reservation.release(u8, self.staging, self.staging_used_max);
        self.deinitFeedSlots(gpa);
        gpa.free(self.requests);
        gpa.free(self.path_bytes);
        gpa.free(self.entries);
        self.* = undefined;
    }

    pub fn bindWake(self: *Loader, service: ?WakeService) void {
        self.wake_mutex.lockUncancelable(self.io);
        defer self.wake_mutex.unlock(self.io);
        if (service != null) assert(self.wake == null);
        self.wake = service;
    }

    pub fn request(self: *Loader, path: []const u8, key: ImageKey, frame_number: u64) void {
        assert(path.len > 0);
        assert(self.requests.len >= self.entries.len);
        if (!supported) std.debug.panic("Painter.image(\"{s}\") reads a file, which the " ++
            "web cannot; fetch the bytes and use Effects.feedImage", .{path});
        const path_bytes_max = self.entries[0].path.len;
        if (path.len > path_bytes_max) std.debug.panic("Painter.image path of {d} bytes " ++
            "exceeds ResourceLimits.atlas.image_path_bytes_max {d}, frame {d}: \"{s}\"", .{
            path.len,
            path_bytes_max,
            frame_number,
            path,
        });
        if (self.find(key.source_hash) != null) return;
        const index = self.freeEntry() orelse std.debug.panic("image loader pool 'requests' " ++
            "exhausted: capacity {d} images waiting or failed, 1 requested (\"{s}\") in " ++
            "frame {d}. Raise ResourceLimits.atlas.image_request_count_max.", .{
            self.entries.len,
            path,
            frame_number,
        });
        const entry = &self.entries[index];
        assert(entry.state == .free or entry.source == .fed);
        entry.state = .pending;
        entry.source = .path;
        entry.source_hash = key.source_hash;
        entry.path_len = @intCast(path.len);
        entry.feed_slot = 0;
        entry.feed_bytes = 0;
        @memcpy(entry.path[0..path.len], path);
        self.enqueue(index);
    }

    fn initFeedSlots(
        self: *Loader,
        gpa: std.mem.Allocator,
        limits: *const limits_mod.AtlasLimits,
    ) !void {
        assert(limits.image_feed_count_max <= limits.image_request_count_max);
        assert(limits.image_feed_bytes_max < limits.image_decode_bytes_max);
        const count = if (decodes_fed) limits.image_feed_count_max else 0;
        self.feed_slots = try gpa.alloc([]u8, count);
        errdefer gpa.free(self.feed_slots);
        self.feed_busy = try gpa.alloc(bool, count);
        errdefer gpa.free(self.feed_busy);
        self.feed_used_max = try gpa.alloc(u32, count);
        errdefer gpa.free(self.feed_used_max);
        var reserved: u32 = 0;
        errdefer for (self.feed_slots[0..reserved]) |slot| reservation.release(u8, slot, 0);
        while (reserved < count) : (reserved += 1) {
            self.feed_slots[reserved] = try reservation.reserve(u8, limits.image_feed_bytes_max);
        }
        @memset(self.feed_busy, false);
        @memset(self.feed_used_max, 0);
        assert(self.feed_slots.len == self.feed_busy.len);
    }

    fn deinitFeedSlots(self: *Loader, gpa: std.mem.Allocator) void {
        assert(self.feed_slots.len == self.feed_used_max.len);
        for (self.feed_slots, self.feed_used_max) |slot, used| {
            reservation.release(u8, slot, used);
        }
        gpa.free(self.feed_used_max);
        gpa.free(self.feed_busy);
        gpa.free(self.feed_slots);
    }

    /// Copies an encoded image into a feed slot and queues its decode under `key`. A key
    /// already pending is a no-op (the caller skips keys already drawn), so feeding every
    /// frame is safe; a failed fed key is decoded again. The caller may free `bytes` on
    /// return, but the atlas may later evict the image, so it keeps a way to feed again.
    pub fn feed(self: *Loader, key: ImageKey, bytes: []const u8) FeedError!void {
        assert(bytes.len > 0);
        assert(self.feed_slots.len == self.feed_busy.len);
        // Zero slots is the budget saying this app never feeds: a retry could never
        // succeed, so this is a configuration mistake, not a busy pool.
        if (self.feed_slots.len == 0) std.debug.panic("Effects.feedImage with feeding " ++
            "disabled: ResourceLimits.atlas.image_feed_count_max is 0, 1 requested ({d} B). " ++
            "Raise image_feed_count_max.", .{bytes.len});
        if (bytes.len > self.feed_slots[0].len) return error.ImageTooLarge;
        const found = self.find(key.source_hash);
        if (found) |existing| {
            const entry = &self.entries[existing];
            if (entry.state != .failed or entry.source != .fed) return;
        }
        // Claim nothing until both a slot and an entry are certain, so a busy feed leaves
        // a failed key failed instead of half-reset.
        const slot = std.mem.indexOfScalar(bool, self.feed_busy, false) orelse {
            return error.ImageBusy;
        };
        const index = found orelse self.freeEntry() orelse return error.ImageBusy;
        const length: u32 = @intCast(bytes.len);
        @memcpy(self.feed_slots[slot][0..length], bytes);
        self.feed_busy[slot] = true;
        self.feed_used_max[slot] = @max(self.feed_used_max[slot], length);
        const entry = &self.entries[index];
        entry.* = .{
            .state = .pending,
            .source = .fed,
            .source_hash = key.source_hash,
            .path_len = 0,
            .path = entry.path,
            .feed_slot = @intCast(slot),
            .feed_bytes = length,
        };
        self.enqueue(@intCast(index));
        assert(self.feed_busy[slot]);
    }

    /// Ready once drawn from the atlas; pending or failed while the loader tracks it.
    pub fn status(self: *const Loader, atlas: *ImageAtlas, key: ImageKey) Status {
        assert(self.requests.len >= self.entries.len);
        if (atlas.get(key) != null) return .ready;
        const index = self.find(key.source_hash) orelse return .none;
        const state = self.entries[index].state;
        assert(state != .free);
        return if (state == .pending) .pending else .failed;
    }

    fn enqueue(self: *Loader, index: u32) void {
        assert(index < self.entries.len);
        assert(self.entries[index].state == .pending);
        const head = self.request_head.load(.monotonic);
        assert(head -% self.request_tail.load(.acquire) < self.entries.len);
        self.requests[head & (@as(u32, @intCast(self.requests.len)) - 1)] = index;
        self.request_head.store(head +% 1, .release);
        if (self.mode == .worker) self.request_ready.post(self.io);
    }

    fn freeFeedSlot(self: *Loader, entry: *const Entry) void {
        if (entry.source != .fed) return;
        assert(entry.feed_slot < self.feed_busy.len);
        assert(self.feed_busy[entry.feed_slot]);
        self.feed_busy[entry.feed_slot] = false;
    }

    pub fn takeStepped(self: *Loader) ?u32 {
        assert(self.mode == .stepped);
        assert(self.requests.len >= self.entries.len);
        if (self.stepped_staging_held) return null;
        const tail = self.request_tail.load(.monotonic);
        if (tail == self.request_head.load(.monotonic)) return null;
        self.stepped_staging_held = true;
        const index = self.takeRequest();
        assert(self.entries[index].state == .pending);
        return index;
    }

    /// The encoded bytes of a fed entry a stepping host took, to hand to its decoder.
    pub fn fedBytes(self: *const Loader, index: u32) []const u8 {
        assert(index < self.entries.len);
        const entry = &self.entries[index];
        assert(entry.state == .pending);
        assert(entry.source == .fed);
        assert(entry.feed_bytes <= self.feed_slots[entry.feed_slot].len);
        return self.feed_slots[entry.feed_slot][0..entry.feed_bytes];
    }

    pub fn stagingStepped(self: *Loader, pixel_bytes: u32) []u8 {
        assert(self.mode == .stepped);
        assert(self.stepped_staging_held);
        assert(pixel_bytes > 0);
        assert(pixel_bytes <= self.staging.len);
        self.staging_used_max = @max(self.staging_used_max, pixel_bytes);
        return self.staging[0..pixel_bytes];
    }

    pub fn land(self: *Loader, atlas: *ImageAtlas) Land {
        const decoded = self.landed orelse return .none;
        assert(decoded.entry < self.entries.len);
        const entry = &self.entries[decoded.entry];
        assert(entry.state == .pending);
        if (decoded.failure) |failure| {
            self.landFailure(entry, failure);
            return .none;
        }
        const pixel_bytes = @as(usize, decoded.width) * decoded.height * 4;
        assert(decoded.pixel_offset <= self.staging.len);
        assert(pixel_bytes <= self.staging.len - decoded.pixel_offset);
        const side_max = atlas.atlas.size - 2;
        if (decoded.width > side_max or decoded.height > side_max) {
            if (entry.source == .path) panicTooLarge(entry, decoded, atlas.atlas.size);
            self.landFailure(entry, error.ImageTooLarge);
            return .none;
        }
        const pixels = self.staging[decoded.pixel_offset..][0..pixel_bytes];
        const key = ImageKey{
            .source_hash = entry.source_hash,
            .target_width = 0,
            .target_height = 0,
        };
        _ = atlas.cacheRgba(key, decoded.width, decoded.height, pixels) catch |err| switch (err) {
            error.UploadDeferred => return .deferred,
        };
        self.freeFeedSlot(entry);
        entry.state = .free;
        self.release();
        self.landed_count += 1;
        return .landed;
    }

    fn landFailure(self: *Loader, entry: *Entry, failure: anyerror) void {
        assert(entry.state == .pending);
        if (entry.source == .fed) {
            std.log.warn("fed image {x} failed: {s}; it draws nothing", .{
                entry.source_hash,
                @errorName(failure),
            });
            self.freeFeedSlot(entry);
            entry.state = .failed;
            self.release();
            return;
        }
        if (failure == error.StagingExhausted) {
            std.debug.panic("image \"{s}\" does not fit the decode staging: capacity {d} B. " ++
                "Raise ResourceLimits.atlas.image_decode_bytes_max.", .{
                entry.pathSlice(),
                self.staging.len,
            });
        }
        std.log.warn("Painter.image(\"{s}\") failed: {s}; it draws nothing", .{
            entry.pathSlice(),
            @errorName(failure),
        });
        entry.state = .failed;
        self.release();
    }

    fn release(self: *Loader) void {
        assert(self.landed != null);
        self.landed = null;
        switch (self.mode) {
            .worker => self.staging_free.post(self.io),
            .stepped => {
                assert(self.stepped_staging_held);
                self.stepped_staging_held = false;
            },
        }
    }

    fn find(self: *const Loader, source_hash: u64) ?u32 {
        for (self.entries, 0..) |*entry, index| {
            if (entry.state != .free and entry.source_hash == source_hash) {
                return @intCast(index);
            }
        }
        return null;
    }

    /// A free entry, or else a failed fed one. Fed bytes come from the network or a model,
    /// so failures are operating errors an app can repeat without bound; a failed fed
    /// entry holds no slot and no work, so it yields its entry, and its key then reads
    /// `.none`. A failed path entry is kept: it stops `Painter.image` retrying every frame.
    fn freeEntry(self: *const Loader) ?u32 {
        for (self.entries, 0..) |*entry, index| {
            if (entry.state == .free) return @intCast(index);
        }
        for (self.entries, 0..) |*entry, index| {
            if (entry.state == .failed and entry.source == .fed) return @intCast(index);
        }
        return null;
    }

    fn workerMain(self: *Loader) void {
        assert(supported);
        while (true) {
            self.request_ready.waitUncancelable(self.io);
            if (self.stopping.load(.acquire)) return;
            self.staging_free.waitUncancelable(self.io);
            if (self.stopping.load(.acquire)) return;
            const index = self.takeRequest();
            const decoded = self.decode(index);
            self.completions.pushImage(decoded);
            self.wakeHost();
        }
    }

    fn takeRequest(self: *Loader) u32 {
        const tail = self.request_tail.load(.monotonic);
        assert(tail != self.request_head.load(.acquire));
        const index = self.requests[tail & (@as(u32, @intCast(self.requests.len)) - 1)];
        self.request_tail.store(tail +% 1, .release);
        assert(index < self.entries.len);
        return index;
    }

    fn wakeHost(self: *Loader) void {
        self.wake_mutex.lockUncancelable(self.io);
        defer self.wake_mutex.unlock(self.io);
        if (self.wake) |service| service.wake(service.context);
    }

    fn decode(self: *Loader, index: u32) events.ImageDecoded {
        const entry = &self.entries[index];
        assert(entry.state == .pending);
        var peak = PeakAllocator{ .fixed = undefined, .peak = 0 };
        const dir = self.asset_dir orelse std.Io.Dir.cwd();
        const image = switch (entry.source) {
            .path => decodeInto(self.io, dir, entry.pathSlice(), self.staging, &peak),
            .fed => fed: {
                const bytes = self.feed_slots[entry.feed_slot][0..entry.feed_bytes];
                break :fed decodeBytes(bytes, self.staging, &peak);
            },
        };
        self.staging_used_max = @max(self.staging_used_max, peak.base + peak.peak);
        const decoded = image catch |err| return .{
            .entry = index,
            .width = 0,
            .height = 0,
            .pixel_offset = 0,
            .failure = err,
        };
        const offset = @intFromPtr(decoded.pixels.ptr) - @intFromPtr(self.staging.ptr);
        assert(offset + decoded.pixels.len <= self.staging.len);
        assert(decoded.pixels.len == @as(usize, decoded.width) * decoded.height * 4);
        return .{
            .entry = index,
            .width = decoded.width,
            .height = decoded.height,
            .pixel_offset = @intCast(offset),
            .failure = null,
        };
    }
};

const Decoded = struct { width: u32, height: u32, pixels: []const u8 };

fn decodeInto(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    staging: []u8,
    peak: *PeakAllocator,
) !Decoded {
    var file = try dir.openFile(io, path, .{});
    defer file.close(io);
    const file_bytes = try file.length(io);
    if (file_bytes >= staging.len) return error.StagingExhausted;
    const bytes = staging[0..@intCast(file_bytes)];
    peak.base = bytes.len;
    const read = try file.readPositionalAll(io, bytes, 0);
    if (read != bytes.len) return error.EndOfStream;
    peak.fixed = .init(staging[bytes.len..]);
    const image = image_mod.loader.loadFromMemory(peak.allocator(), bytes) catch |err| {
        return if (err == error.OutOfMemory) error.StagingExhausted else err;
    };
    assert(image.width > 0);
    assert(image.height > 0);
    return .{ .width = image.width, .height = image.height, .pixels = image.pixels };
}

/// Decodes bytes the app fed; the pixels land at the start of staging.
fn decodeBytes(bytes: []const u8, staging: []u8, peak: *PeakAllocator) !Decoded {
    assert(bytes.len > 0);
    assert(staging.len > bytes.len);
    peak.base = 0;
    peak.fixed = .init(staging);
    const image = image_mod.loader.loadFromMemory(peak.allocator(), bytes) catch |err| {
        return if (err == error.OutOfMemory) error.StagingExhausted else err;
    };
    assert(image.width > 0);
    assert(image.height > 0);
    return .{ .width = image.width, .height = image.height, .pixels = image.pixels };
}

const PeakAllocator = struct {
    fixed: std.heap.FixedBufferAllocator,
    base: usize = 0,
    peak: usize,

    fn allocator(self: *PeakAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(context));
        const result = self.fixed.allocator().rawAlloc(len, alignment, ra);
        self.peak = @max(self.peak, self.fixed.end_index);
        return result;
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(context));
        const result = self.fixed.allocator().rawResize(memory, alignment, len, ra);
        self.peak = @max(self.peak, self.fixed.end_index);
        return result;
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(context));
        const result = self.fixed.allocator().rawRemap(memory, alignment, len, ra);
        self.peak = @max(self.peak, self.fixed.end_index);
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(context));
        self.fixed.allocator().rawFree(memory, alignment, ra);
    }
};

fn panicTooLarge(entry: *const Entry, decoded: events.ImageDecoded, atlas_size: u32) noreturn {
    std.debug.panic("image \"{s}\" is {d}x{d} px: the image atlas holds at most {d} px " ++
        "per side ({d} px atlas). Raise ResourceLimits.atlas.image_size or use a " ++
        "smaller image.", .{
        entry.pathSlice(),
        decoded.width,
        decoded.height,
        atlas_size - 2,
        atlas_size,
    });
}
