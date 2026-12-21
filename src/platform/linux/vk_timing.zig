const std = @import("std");
const build_options = @import("gooey_build_options");
const vk = @import("vulkan.zig");
const vk_types = @import("vk_types.zig");

const assert = std.debug.assert;

/// Built with `-Dgpu-timing=true`. Otherwise the renderer records no queries and this
/// module compiles to nothing.
pub const enabled: bool = build_options.gpu_timing;

/// Frames per report. Reports go to the log, so the window trades noise for spam.
pub const report_frame_count: u32 = 120;

const query_count_per_frame: u32 = 2;

/// GPU time of each frame's render pass, measured by a timestamp before the pass begins
/// and one after it ends, in the frame slot's own pair of queries.
///
/// Resource sketch: one query pool of `2 * frames in flight` timestamps, allocated at
/// init. Per frame: one pool reset and two timestamp writes recorded, one 16 B readback
/// after the slot's fence has signalled (the results are ready, so it never waits). Per
/// report: an insertion sort of `report_frame_count` samples, bounded and allocation-free.
///
/// The first timestamp is written at the top of the pipe. On Mesa's drivers a submission
/// waits for its semaphores before any of its commands start, so the time excludes the
/// swapchain acquire; a driver that waits per stage would add that wait to the sample.
pub const GpuTiming = struct {
    pool: vk.QueryPool = null,
    period_ns: f64 = 0,
    valid_mask: u64 = 0,
    frame_count: u32 = 0,
    written: [vk_types.frame_count_max]bool = @splat(false),
    samples_ns: [report_frame_count]u64 = @splat(0),
    sample_count: u32 = 0,

    pub const InitOptions = struct {
        device: vk.Device,
        physical_device: vk.PhysicalDevice,
        graphics_family: u32,
        frame_count: u32,
    };

    /// Leaves timing off, with a warning, when the graphics queue has no timestamps.
    pub fn init(self: *GpuTiming, options: InitOptions) !void {
        assert(self.pool == null);
        assert(options.frame_count > 0);
        assert(options.frame_count <= vk_types.frame_count_max);
        if (!enabled) return;
        const valid_bits = timestampValidBits(options.physical_device, options.graphics_family);
        if (valid_bits == 0) {
            std.log.warn("Vulkan: -Dgpu-timing is on, but the graphics queue has no " ++
                "timestamps; GPU timing stays off", .{});
            return;
        }
        var properties: vk.PhysicalDeviceProperties = undefined;
        vk.vkGetPhysicalDeviceProperties(options.physical_device, &properties);
        assert(properties.limits.timestampPeriod > 0);
        const info = vk.QueryPoolCreateInfo{
            .sType = vk.VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
            .pNext = null,
            .flags = 0,
            .queryType = vk.VK_QUERY_TYPE_TIMESTAMP,
            .queryCount = query_count_per_frame * options.frame_count,
            .pipelineStatistics = 0,
        };
        const result = vk.vkCreateQueryPool(options.device, &info, null, &self.pool);
        if (!vk.succeeded(result)) return error.QueryPoolCreationFailed;
        assert(self.pool != null);
        self.period_ns = properties.limits.timestampPeriod;
        const all_bits: u64 = std.math.maxInt(u64);
        self.valid_mask = if (valid_bits >= 64) all_bits else all_bits >> @intCast(64 - valid_bits);
        self.frame_count = options.frame_count;
        self.written = @splat(false);
        self.sample_count = 0;
    }

    pub fn deinit(self: *GpuTiming, device: vk.Device) void {
        assert(device != null);
        if (self.pool) |pool| vk.vkDestroyQueryPool(device, pool, null);
        self.pool = null;
    }

    /// Records the slot's start timestamp. Must precede the render pass: a pool reset
    /// is not allowed inside one.
    pub fn begin(self: *GpuTiming, command: vk.CommandBuffer, slot: u32) void {
        const pool = self.pool orelse return;
        assert(command != null);
        assert(slot < self.frame_count);
        assert(!self.written[slot]);
        const first = slot * query_count_per_frame;
        vk.vkCmdResetQueryPool(command, pool, first, query_count_per_frame);
        vk.vkCmdWriteTimestamp(command, vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, pool, first);
    }

    pub fn end(self: *GpuTiming, command: vk.CommandBuffer, slot: u32) void {
        const pool = self.pool orelse return;
        assert(command != null);
        assert(slot < self.frame_count);
        const last = slot * query_count_per_frame + 1;
        vk.vkCmdWriteTimestamp(command, vk.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, pool, last);
        self.written[slot] = true;
    }

    /// Reads the slot's last pair once its fence has signalled and logs a report every
    /// `report_frame_count` samples.
    pub fn collect(self: *GpuTiming, device: vk.Device, slot: u32) void {
        if (self.pool == null) return;
        assert(slot < self.frame_count);
        if (!self.written[slot]) return;
        self.written[slot] = false;
        const sample_ns = self.read(device, slot) orelse return;
        assert(self.sample_count < report_frame_count);
        self.samples_ns[self.sample_count] = sample_ns;
        self.sample_count += 1;
        if (self.sample_count < report_frame_count) return;
        const summary = summarize(&self.samples_ns);
        std.log.info("gpu: render pass over {d} frames: min {d:.3} ms, median {d:.3} ms, " ++
            "max {d:.3} ms", .{
            report_frame_count,
            nsToMs(summary.min_ns),
            nsToMs(summary.median_ns),
            nsToMs(summary.max_ns),
        });
        self.sample_count = 0;
    }

    fn read(self: *const GpuTiming, device: vk.Device, slot: u32) ?u64 {
        assert(device != null);
        // Two timestamps, each followed by its availability word.
        var words: [2 * query_count_per_frame]u64 = @splat(0);
        const flags = vk.VK_QUERY_RESULT_64_BIT | vk.VK_QUERY_RESULT_WITH_AVAILABILITY_BIT;
        const result = vk.vkGetQueryPoolResults(
            device,
            self.pool,
            slot * query_count_per_frame,
            query_count_per_frame,
            @sizeOf(@TypeOf(words)),
            &words,
            2 * @sizeOf(u64),
            flags,
        );
        // The slot's fence has signalled, so both are available unless the device failed.
        if (result != vk.SUCCESS) return null;
        assert(words[1] != 0);
        assert(words[3] != 0);
        const ticks = (words[2] -% words[0]) & self.valid_mask;
        const sample_ns: u64 = @intFromFloat(@as(f64, @floatFromInt(ticks)) * self.period_ns);
        return sample_ns;
    }
};

const Summary = struct { min_ns: u64, median_ns: u64, max_ns: u64 };

/// Sorts in place. The sample count is a small comptime bound, so insertion sort is
/// bounded and needs no scratch storage.
fn summarize(samples_ns: *[report_frame_count]u64) Summary {
    std.sort.insertion(u64, samples_ns, {}, std.sort.asc(u64));
    const summary: Summary = .{
        .min_ns = samples_ns[0],
        .median_ns = samples_ns[report_frame_count / 2],
        .max_ns = samples_ns[report_frame_count - 1],
    };
    assert(summary.min_ns <= summary.median_ns);
    assert(summary.median_ns <= summary.max_ns);
    return summary;
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn timestampValidBits(physical_device: vk.PhysicalDevice, family: u32) u32 {
    assert(physical_device != null);
    const family_count_max: u32 = 64;
    var families: [family_count_max]vk.QueueFamilyProperties = undefined;
    var count: u32 = family_count_max;
    vk.vkGetPhysicalDeviceQueueFamilyProperties(physical_device, &count, &families);
    assert(count <= family_count_max);
    if (family < count) {
        return families[family].timestampValidBits;
    } else {
        unreachable;
    }
}

// A summary must report the true minimum, median and maximum whatever order the frames
// finish in; descending input with one outlier catches a sort that runs the wrong way or
// a median taken before sorting.
test "summarize reports min, median and max of unsorted samples" {
    var samples: [report_frame_count]u64 = undefined;
    for (&samples, 0..) |*sample, index| sample.* = (report_frame_count - index) * 1_000;
    samples[7] = 9_000_000;
    const summary = summarize(&samples);
    try std.testing.expectEqual(@as(u64, 1_000), summary.min_ns);
    try std.testing.expectEqual(@as(u64, 9_000_000), summary.max_ns);
    try std.testing.expectEqual(@as(u64, 61_000), summary.median_ns);
}
