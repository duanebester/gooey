const std = @import("std");
const debugger = @import("debugger.zig");
const geometry = @import("../geometry/geometry.zig");
const limits_mod = @import("limits.zig");
const reservation = @import("reservation.zig");
const mesh_edges = @import("../platform/mesh_edges.zig");

const assert = std.debug.assert;

pub const Rgba = [4]f32;

pub const Rect = [4]f32;

pub const Quad = extern struct {
    bounds: Rect,
    fill: Rgba,
    border_color: Rgba,
    corners: [4]f32,
    border_widths: [4]f32,
    offset: [2]f32,
    blur: f32,
    _pad: f32 = 0,
};

pub const Sprite = extern struct {
    bounds: Rect,
    uv: [4]f32,
    tint: Rgba,
    secondary: Rgba,
    corners: [4]f32,
    grayscale: f32,
    opacity: f32,
    _pad: [2]f32 = .{ 0, 0 },
};

pub const Mesh = extern struct {
    fill: Rgba,
    first: u32,
    count: u32,
    width: f32,
    edge_first: u32,
};

pub const MeshPoint = geometry.GpuPoint;

pub const Custom = extern struct {
    bounds: Rect,
    corners: [4]f32,
    opacity: f32,
    params_index: u32,
    _pad: [2]f32 = .{ 0, 0 },
};

pub const TextureDraw = extern struct {
    bounds: Rect,
    uv: [4]f32,
    corners: [4]f32,
    opacity: f32,
    slot: u32,
    quarter_turns: u32,
    _pad: f32 = 0,
};

pub const EdgeModes = u32;

/// A mesh's opacity as a stepped function of shader time, evaluated when the frame is
/// drawn rather than when it is built: a host that redraws its last packed frame
/// animates the mesh without rebuilding the UI. Cycle progress `p` is
/// `fract(time / period + phase)`; the mesh keeps `1 - depth * q` of its alpha, where
/// `q` is `p` rounded down to a multiple of `1 / steps`, or `p` itself when `steps` is 0.
pub const Pulse = struct {
    /// Zero means no pulse. Divides `shader.time_period_s` so the wrap has no seam.
    period_ms: u32,
    phase: f32,
    depth: f32,
    steps: u8,
    /// A two-step pulse that alternates between full alpha and `1 - depth`, instead of
    /// stepping toward it: a caret blink at depth 1. Ramps never reach full depth.
    square: bool = false,

    pub const none: Pulse = .{ .period_ms = 0, .phase = 0, .depth = 0, .steps = 0 };

    pub fn active(self: Pulse) bool {
        return self.period_ms > 0;
    }

    pub fn check(self: Pulse) void {
        if (!self.active()) return;
        assert(self.period_ms <= pulse_period_ms_max);
        assert(@as(u64, shader_time_period_s) * std.time.ms_per_s % self.period_ms == 0);
        assert(self.phase >= -1);
        assert(self.phase <= 1);
        assert(self.depth >= 0);
        assert(self.depth <= 1);
        if (self.square) assert(self.steps == 2);
    }

    /// The share of the mesh's alpha kept at `time_s`, in [1 - depth, 1].
    pub fn scale(self: Pulse, time_s: f32) f32 {
        assert(self.active());
        assert(time_s >= 0);
        const period_ms: f64 = @floatFromInt(self.period_ms);
        const cycles = @as(f64, time_s) * std.time.ms_per_s / period_ms;
        // A phase such as -4/12 is inexact in f32, so a step boundary, including the
        // wrap at 0, can land a hair early; a microsecond-scale nudge keeps it exact.
        const boundary_tolerance_cycles: f64 = 1e-6;
        const progress = @mod(cycles + self.phase + boundary_tolerance_cycles, 1.0);
        const quantized: f32 = if (self.steps > 0) blk: {
            const steps: f64 = @floatFromInt(self.steps);
            const step = @min(@floor(progress * steps), steps - 1);
            // A square pulse's second step is the full depth.
            break :blk @floatCast(if (self.square) step else step / steps);
        } else @floatCast(progress);
        const result = 1 - self.depth * quantized;
        assert(result >= 1 - self.depth - 1e-6);
        assert(result <= 1);
        return result;
    }

    /// Seconds from `time_s` until `scale` next changes: the next step boundary of a
    /// stepped pulse, or zero for a smooth one, which changes every frame. A host that
    /// sleeps this long redraws a 900 ms, 12-step spinner every 75 ms instead of polling
    /// at display rate. Rounding can land a wake a hair early; the redraw then finds no
    /// change and waits again.
    pub fn secondsToChange(self: Pulse, time_s: f32) f32 {
        assert(self.active());
        assert(time_s >= 0);
        if (self.steps == 0) return 0;
        const period_s = @as(f64, @floatFromInt(self.period_ms)) / std.time.ms_per_s;
        const steps: f64 = @floatFromInt(self.steps);
        const boundary_tolerance_cycles: f64 = 1e-6;
        const cycles = @as(f64, time_s) / period_s + self.phase;
        const progress = @mod(cycles + boundary_tolerance_cycles, 1.0);
        const next_step = @floor(progress * steps) + 1;
        const result: f32 = @floatCast((next_step / steps - progress) * period_s);
        assert(result >= 0);
        assert(result <= period_s / steps + 1e-5);
        return result;
    }
};

pub const pulse_period_ms_max: u32 = 60_000;

/// Mirrors `shader.time_period_s`; shader.zig asserts they agree.
pub const shader_time_period_s: u32 = 3_600;

/// One pulsed mesh: its index in `meshes`, its alpha before the pulse, and the logical
/// area its pixels can cover, clipped, so a redraw can repaint only that area.
pub const MeshPulse = struct {
    pulse: Pulse,
    mesh: u32,
    alpha: f32,
    bounds: Rect,
};

/// The logical area the last `pack` or `animate` changed, for a renderer that keeps the
/// previous image and repaints only what changed. A packed frame is `full`.
pub const Damage = union(enum) {
    none,
    rect: Rect,
    full,

    pub fn add(self: *Damage, rect: Rect) void {
        assert(rect[2] >= 0);
        assert(rect[3] >= 0);
        switch (self.*) {
            .full => {},
            .none => self.* = .{ .rect = rect },
            .rect => |current| self.* = .{ .rect = unionRect(current, rect) },
        }
        assert(self.* != .none);
    }
};

fn unionRect(a: Rect, b: Rect) Rect {
    assert(a[2] >= 0);
    assert(b[2] >= 0);
    const left = @min(a[0], b[0]);
    const top = @min(a[1], b[1]);
    const right = @max(a[0] + a[2], b[0] + b[2]);
    const bottom = @max(a[1] + a[3], b[1] + b[3]);
    return .{ left, top, right - left, bottom - top };
}

pub const Pipeline = enum(u8) {
    quad,
    glyph,
    svg,
    image,
    triangles,
    strip_expanded,
    point_instanced,
    custom,
    texture,

    pub fn kind(self: Pipeline) Kind {
        return switch (self) {
            .quad => .quad,
            .glyph, .svg, .image => .sprite,
            .triangles, .strip_expanded, .point_instanced => .mesh,
            .texture => .texture,
            .custom => .custom,
        };
    }
};

pub const Kind = enum { quad, sprite, mesh, texture, custom };

pub const builtin_pipeline_count: u32 = @typeInfo(Pipeline).@"enum".field_names.len - 2;

pub const BuiltinPipeline = enum(u8) {
    quad,
    glyph,
    svg,
    image,
    triangles,
    strip_expanded,
    point_instanced,
};

comptime {
    assert(@backingInt(Pipeline.custom) == builtin_pipeline_count);
    assert(@backingInt(Pipeline.texture) == builtin_pipeline_count + 1);
    const names = @typeInfo(BuiltinPipeline).@"enum".field_names;
    assert(names.len == builtin_pipeline_count);
    for (names, 0..) |name, index| {
        assert(@backingInt(@field(Pipeline, name)) == index);
    }
}

pub const Draw = extern struct {
    pipeline: Pipeline,
    shader: u8 = 0,
    _pad: [2]u8 = .{ 0, 0 },
    clip: u32,
    first: u32,
    count: u32,
};

pub const clip_none: u32 = 0;
pub const clip_unbounded: Rect = .{ -1e9, -1e9, 2e9, 2e9 };

pub const Pool = enum {
    quads,
    shadows,
    glyphs,
    svgs,
    images,
    triangle_meshes,
    polylines,
    point_clouds,
    customs,

    pub fn limitName(self: Pool) []const u8 {
        return switch (self) {
            .quads => "quad_count_frame_max",
            .shadows => "shadow_count_frame_max",
            .glyphs => "glyph_count_frame_max",
            .svgs => "svg_count_frame_max",
            .images => "image_count_frame_max",
            .triangle_meshes => "path_count_frame_max",
            .polylines => "polyline_count_frame_max",
            .point_clouds => "point_cloud_count_frame_max",
            .customs => "custom_draw_count_frame_max",
        };
    }

    pub fn capacity(self: Pool, paint: *const limits_mod.PaintLimits) u32 {
        switch (self) {
            inline else => |pool| {
                const field = comptime pool.limitName();
                const result: u32 = @field(paint, field);
                assert(result > 0);
                assert(result <= @field(limits_mod.PaintLimits.ceiling, field));
                return result;
            },
        }
    }
};

pub const pool_count = @typeInfo(Pool).@"enum".field_names.len;

pub const Capacity = struct {
    paint: limits_mod.PaintLimits,
    paint_record_count_max: u32,
    texture_draw_count_max: u32 = 0,
};

pub const PackedFrame = struct {
    quads: []Quad,
    quad_count: u32,
    sprites: []Sprite,
    sprite_count: u32,
    meshes: []Mesh,
    mesh_count: u32,
    edge_modes: []EdgeModes,
    triangle_count: u32,
    mesh_points: []const MeshPoint,
    customs: []Custom,
    custom_count: u32,
    textures: []TextureDraw,
    texture_count: u32,
    texture_mask: u16,
    pulses: []MeshPulse,
    pulse_count: u32,
    damage: Damage,
    params: []const u8,
    params_stride: u32,
    shader_time_s: f32,
    clips: []Rect,
    clip_count: u32,
    draws: []Draw,
    draw_count: u32,
    counts: [pool_count]u32,
    // The render thread snapshots the app prefix before packing debugger draws.
    app_counts: if (debugger.enabled) struct {
        quads: u32 = 0,
        glyphs: u32 = 0,
    } else void,
    limits: limits_mod.PaintLimits,
    frame_number: u64,
    edge_table: mesh_edges.EdgeTable,
    high_water: HighWater,

    const HighWater = struct {
        quads: u32 = 0,
        sprites: u32 = 0,
        meshes: u32 = 0,
        pulses: u32 = 0,
        triangles: u32 = 0,
        customs: u32 = 0,
        textures: u32 = 0,
        clips: u32 = 0,
        draws: u32 = 0,
    };

    pub noinline fn initInPlace(self: *PackedFrame, capacity: *const Capacity) !void {
        const paint = &capacity.paint;
        assert(paint.check() == null);
        assert(capacity.paint_record_count_max > 0);
        self.quads = try reservation.reserve(Quad, quadCapacity(paint));
        errdefer reservation.release(Quad, self.quads, 0);
        self.sprites = try reservation.reserve(Sprite, spriteCapacity(paint));
        errdefer reservation.release(Sprite, self.sprites, 0);
        self.meshes = try reservation.reserve(Mesh, meshCapacity(paint));
        errdefer reservation.release(Mesh, self.meshes, 0);
        self.pulses = try reservation.reserve(MeshPulse, meshCapacity(paint));
        errdefer reservation.release(MeshPulse, self.pulses, 0);
        self.edge_modes = try reservation.reserve(EdgeModes, triangleCapacity(paint));
        errdefer reservation.release(EdgeModes, self.edge_modes, 0);
        self.customs = try reservation.reserve(Custom, paint.custom_draw_count_frame_max);
        errdefer reservation.release(Custom, self.customs, 0);
        self.textures = if (capacity.texture_draw_count_max > 0)
            try reservation.reserve(TextureDraw, capacity.texture_draw_count_max)
        else
            &.{};
        errdefer if (self.textures.len > 0) reservation.release(TextureDraw, self.textures, 0);
        self.clips = try reservation.reserve(Rect, capacity.paint_record_count_max + 1);
        errdefer reservation.release(Rect, self.clips, 0);
        self.draws = try reservation.reserve(Draw, capacity.paint_record_count_max);
        errdefer reservation.release(Draw, self.draws, 0);
        self.edge_table = .{};
        try self.edge_table.init(edgeCapacity(paint));
        self.limits = paint.*;
        self.high_water = .{};
        self.quad_count = 0;
        self.sprite_count = 0;
        self.mesh_count = 0;
        self.pulse_count = 0;
        self.triangle_count = 0;
        self.custom_count = 0;
        self.texture_count = 0;
        self.texture_mask = 0;
        self.params_stride = paint.shader_params_bytes_max;
        self.clip_count = 0;
        self.draw_count = 0;
        self.frame_number = 0;
        self.reset(0, &.{});
        assert(self.draw_count == 0);
        assert(self.clip_count == 1);
    }

    pub fn deinit(self: *PackedFrame) void {
        assert(self.quad_count <= self.quads.len);
        assert(self.clip_count >= 1);
        self.noteHighWater();
        const high = &self.high_water;
        self.edge_table.deinit();
        reservation.release(Draw, self.draws, high.draws);
        reservation.release(Rect, self.clips, high.clips);
        reservation.release(Custom, self.customs, high.customs);
        if (self.textures.len > 0) {
            reservation.release(TextureDraw, self.textures, high.textures);
        }
        reservation.release(EdgeModes, self.edge_modes, high.triangles);
        reservation.release(MeshPulse, self.pulses, high.pulses);
        reservation.release(Mesh, self.meshes, high.meshes);
        reservation.release(Sprite, self.sprites, high.sprites);
        reservation.release(Quad, self.quads, high.quads);
        self.* = undefined;
    }

    pub fn reset(self: *PackedFrame, frame_number: u64, mesh_points: []const MeshPoint) void {
        assert(frame_number >= self.frame_number);
        assert(self.clips.len > 0);
        self.noteHighWater();
        self.quad_count = 0;
        self.sprite_count = 0;
        self.mesh_count = 0;
        self.pulse_count = 0;
        self.triangle_count = 0;
        self.custom_count = 0;
        self.texture_count = 0;
        self.texture_mask = 0;
        self.draw_count = 0;
        self.counts = @splat(0);
        if (comptime debugger.enabled) self.app_counts = .{};
        self.mesh_points = mesh_points;
        self.params = &.{};
        self.shader_time_s = 0;
        self.damage = .full;
        self.frame_number = frame_number;
        self.clips[clip_none] = clip_unbounded;
        self.clip_count = 1;
    }

    fn noteHighWater(self: *PackedFrame) void {
        assert(self.quad_count <= self.quads.len);
        assert(self.draw_count <= self.draws.len);
        assert(self.clip_count <= self.clips.len);
        const high = &self.high_water;
        high.quads = @max(high.quads, self.quad_count);
        high.sprites = @max(high.sprites, self.sprite_count);
        high.meshes = @max(high.meshes, self.mesh_count);
        high.pulses = @max(high.pulses, self.pulse_count);
        high.triangles = @max(high.triangles, self.triangle_count);
        high.customs = @max(high.customs, self.custom_count);
        high.textures = @max(high.textures, self.texture_count);
        high.clips = @max(high.clips, self.clip_count);
        high.draws = @max(high.draws, self.draw_count);
    }

    pub fn drawList(self: *const PackedFrame) []const Draw {
        assert(self.draw_count <= self.draws.len);
        assert(self.draw_count <= self.quad_count + self.sprite_count + self.mesh_count +
            self.custom_count + self.texture_count);
        return self.draws[0..self.draw_count];
    }

    pub fn quadList(self: *const PackedFrame) []const Quad {
        assert(self.quad_count <= self.quads.len);
        assert(self.quad_count == self.counts[@backingInt(Pool.quads)] +
            self.counts[@backingInt(Pool.shadows)]);
        return self.quads[0..self.quad_count];
    }

    pub fn spriteList(self: *const PackedFrame) []const Sprite {
        assert(self.sprite_count <= self.sprites.len);
        assert(self.sprite_count == self.counts[@backingInt(Pool.glyphs)] +
            self.counts[@backingInt(Pool.svgs)] + self.counts[@backingInt(Pool.images)]);
        return self.sprites[0..self.sprite_count];
    }

    pub fn meshList(self: *const PackedFrame) []const Mesh {
        assert(self.mesh_count <= self.meshes.len);
        assert(self.mesh_count == self.counts[@backingInt(Pool.triangle_meshes)] +
            self.counts[@backingInt(Pool.polylines)] + self.counts[@backingInt(Pool.point_clouds)]);
        return self.meshes[0..self.mesh_count];
    }

    /// One pass over at most mesh_count pulses, with no scratch storage. Compare actual
    /// alpha so mixed phases and periods need no separate timers. Custom shaders can
    /// read time directly, even between steps of a pulse.
    /// Records in `damage` only what this call changed: the host draws after every call
    /// that returns true, so no change goes undrawn.
    pub fn animate(self: *PackedFrame, time_s: f32) bool {
        assert(self.pulse_count <= self.mesh_count);
        assert(time_s >= 0);
        var changed = self.custom_count > 0 and self.shader_time_s != time_s;
        // Custom shaders read the time anywhere on screen.
        self.damage = if (changed) .full else .none;
        for (self.pulses[0..self.pulse_count]) |*entry| {
            assert(entry.mesh < self.mesh_count);
            const alpha = entry.alpha * entry.pulse.scale(time_s);
            const current = &self.meshes[entry.mesh].fill[3];
            if (current.* != alpha) {
                current.* = alpha;
                changed = true;
                self.damage.add(entry.bounds);
            }
        }
        if (!changed) assert(self.damage == .none);
        self.shader_time_s = time_s;
        return changed;
    }

    /// Seconds from `time_s` until `animate` can next change the frame: the soonest pulse
    /// change, or zero when a custom shader reads the time every frame.
    pub fn secondsToChange(self: *const PackedFrame, time_s: f32) f32 {
        assert(self.pulse_count <= self.mesh_count);
        assert(self.pulse_count > 0 or self.custom_count > 0);
        if (self.custom_count > 0) return 0;
        var soonest: f32 = std.math.inf(f32);
        for (self.pulses[0..self.pulse_count]) |*entry| {
            soonest = @min(soonest, entry.pulse.secondsToChange(time_s));
        }
        assert(soonest >= 0);
        assert(soonest <= @as(f32, @floatFromInt(pulse_period_ms_max)) / std.time.ms_per_s);
        return soonest;
    }

    pub fn customList(self: *const PackedFrame) []const Custom {
        assert(self.custom_count <= self.customs.len);
        assert(self.custom_count == self.counts[@backingInt(Pool.customs)]);
        return self.customs[0..self.custom_count];
    }

    pub fn textureList(self: *const PackedFrame) []const TextureDraw {
        assert(self.texture_count <= self.textures.len);
        if (self.texture_count == 0) assert(self.texture_mask == 0);
        return self.textures[0..self.texture_count];
    }

    pub fn customParams(self: *const PackedFrame, custom: *const Custom) []const u8 {
        assert(self.params_stride > 0);
        const offset = @as(u64, custom.params_index) * self.params_stride;
        assert(offset + self.params_stride <= self.params.len);
        return self.params[@intCast(offset)..][0..self.params_stride];
    }

    pub fn edgeModeList(self: *const PackedFrame) []const EdgeModes {
        assert(self.triangle_count <= self.edge_modes.len);
        if (self.triangle_count > 0) assert(self.counts[@backingInt(Pool.triangle_meshes)] > 0);
        return self.edge_modes[0..self.triangle_count];
    }

    pub fn clipList(self: *const PackedFrame) []const Rect {
        assert(self.clip_count >= 1);
        assert(self.clip_count <= self.clips.len);
        return self.clips[0..self.clip_count];
    }

    pub fn meshPoints(self: *const PackedFrame, mesh: *const Mesh) []const MeshPoint {
        assert(mesh.count > 0);
        assert(mesh.first + mesh.count <= self.mesh_points.len);
        return self.mesh_points[mesh.first..][0..mesh.count];
    }

    pub fn drawRange(
        self: *const PackedFrame,
        draw: *const Draw,
        comptime kind: Kind,
    ) KindSlice(kind) {
        assert(draw.pipeline.kind() == kind);
        assert(draw.count > 0);
        const items = switch (kind) {
            .quad => self.quadList(),
            .sprite => self.spriteList(),
            .mesh => self.meshList(),
            .texture => self.textureList(),
            .custom => self.customList(),
        };
        assert(draw.first + draw.count <= items.len);
        return items[draw.first..][0..draw.count];
    }
};

fn KindSlice(comptime kind: Kind) type {
    return switch (kind) {
        .quad => []const Quad,
        .sprite => []const Sprite,
        .mesh => []const Mesh,
        .texture => []const TextureDraw,
        .custom => []const Custom,
    };
}

pub fn quadCapacity(paint: *const limits_mod.PaintLimits) u32 {
    const count = @as(u64, paint.quad_count_frame_max) + paint.shadow_count_frame_max;
    assert(count > 0);
    assert(count <= std.math.maxInt(u32));
    return @intCast(count);
}

pub fn spriteCapacity(paint: *const limits_mod.PaintLimits) u32 {
    const count = @as(u64, paint.glyph_count_frame_max) + paint.svg_count_frame_max +
        paint.image_count_frame_max;
    assert(count > 0);
    assert(count <= std.math.maxInt(u32));
    return @intCast(count);
}

pub fn meshCapacity(paint: *const limits_mod.PaintLimits) u32 {
    const count = @as(u64, paint.path_count_frame_max) + paint.polyline_count_frame_max +
        paint.point_cloud_count_frame_max;
    assert(count > 0);
    assert(count <= std.math.maxInt(u32));
    return @intCast(count);
}

pub fn triangleCapacity(paint: *const limits_mod.PaintLimits) u32 {
    const vertex_count = paint.path_vertex_count_frame_max;
    assert(vertex_count > 0);
    const count = @max(@divFloor(vertex_count, 3), 1);
    if (vertex_count >= 3) assert(count * 3 <= vertex_count);
    return count;
}

pub fn edgeCapacity(paint: *const limits_mod.PaintLimits) u32 {
    const count = @max(paint.path_vertex_count_frame_max, 3);
    assert(count >= 3);
    assert(count >= paint.path_vertex_count_frame_max);
    return count;
}

pub fn paintBytes(paint: *const limits_mod.PaintLimits) u64 {
    var bytes: u64 = 0;
    bytes += @as(u64, quadCapacity(paint)) * @sizeOf(Quad);
    bytes += @as(u64, spriteCapacity(paint)) * @sizeOf(Sprite);
    bytes += @as(u64, meshCapacity(paint)) * @sizeOf(Mesh);
    bytes += @as(u64, triangleCapacity(paint)) * @sizeOf(EdgeModes);
    bytes += mesh_edges.table_bytes(edgeCapacity(paint));
    bytes += @as(u64, paint.custom_draw_count_frame_max) * @sizeOf(Custom);
    assert(bytes > 0);
    return bytes;
}

pub fn meshPointCapacity(paint: *const limits_mod.PaintLimits) u32 {
    const count = @as(u64, paint.path_vertex_count_frame_max) +
        paint.polyline_point_count_frame_max + paint.point_count_frame_max;
    assert(count > 0);
    assert(count <= std.math.maxInt(u32));
    return @intCast(count);
}

comptime {
    assert(@sizeOf(Quad) == 96);
    assert(@sizeOf(Sprite) == 96);
    assert(@sizeOf(Mesh) == 32);
    assert(@sizeOf(Draw) == 16);
    assert(@sizeOf(Custom) == 48);
    assert(@offsetOf(Custom, "params_index") == 36);
    assert(@sizeOf(TextureDraw) == 64);
    assert(@offsetOf(TextureDraw, "opacity") == 48);
    assert(@offsetOf(TextureDraw, "slot") == 52);
    assert(@offsetOf(TextureDraw, "quarter_turns") == 56);
    assert(limits_mod.MAX_TEXTURE_SLOTS <= @bitSizeOf(@FieldType(PackedFrame, "texture_mask")));
    assert(limits_mod.MAX_TEXTURE_SLOTS <= std.math.maxInt(@FieldType(Draw, "shader")) + 1);
    assert(limits_mod.MAX_SHADERS <= std.math.maxInt(@FieldType(Draw, "shader")) + 1);
    assert(@sizeOf(MeshPoint) == 8);
    assert(@offsetOf(Quad, "offset") == 80);
    assert(@offsetOf(Quad, "offset") % 8 == 0);
    assert(@offsetOf(Quad, "blur") == 88);
    assert(@offsetOf(Sprite, "grayscale") == 80);
    assert(@offsetOf(Mesh, "first") == 16);
}

// A spinner dot `index` of 12 used to get alpha 1 - age / 12 * 0.85, where age is
// (head - index) mod 12 and head is floor(12 * time / period). Its pulse must give the
// same alpha at every time, including just before and after each step and across the
// cycle wrap; a sign error in the phase or a rounding of the step would fail here.
test "a stepped pulse reproduces the spinner's head and fade" {
    const period_ms: u32 = 900;
    const times_ms = [_]f64{ 0, 74.9, 75.1, 449.9, 450.1, 899.9, 900.1, 1_234.5 };
    for (times_ms) |time_ms| {
        const head: u32 = @intFromFloat(@floor(@mod(time_ms, 900) / 75));
        for (0..12) |index| {
            const pulse: Pulse = .{
                .period_ms = period_ms,
                .phase = -@as(f32, @floatFromInt(index)) / 12,
                .depth = 0.85,
                .steps = 12,
            };
            pulse.check();
            const age = (head + 12 - @as(u32, @intCast(index))) % 12;
            const expected = 1 - @as(f32, @floatFromInt(age)) / 12 * 0.85;
            const time_s: f32 = @floatCast(time_ms / 1000);
            try std.testing.expectApproxEqAbs(expected, pulse.scale(time_s), 1e-5);
        }
    }
}

// Redrawing a frame rewrites only its pulsed meshes, from their unpulsed alpha, so a
// second call at another time does not compound the first.
test "animate rewrites pulsed mesh alpha from the base alpha" {
    var frame: PackedFrame = undefined;
    try frame.initInPlace(&.{
        .paint = limits_mod.PaintLimits.nano,
        .paint_record_count_max = 8,
    });
    defer frame.deinit();
    const mesh: Mesh = .{
        .fill = .{ 1, 1, 1, 0.5 },
        .first = 0,
        .count = 3,
        .width = 0,
        .edge_first = 0,
    };
    frame.meshes[0] = mesh;
    frame.meshes[1] = mesh;
    frame.meshes[1].fill[3] = 0.8;
    frame.mesh_count = 2;
    const pulse: Pulse = .{ .period_ms = 1_000, .phase = 0, .depth = 1, .steps = 0 };
    frame.pulses[0] = .{ .pulse = pulse, .mesh = 1, .alpha = 0.8, .bounds = .{ 0, 0, 1, 1 } };
    frame.pulse_count = 1;
    try std.testing.expect(frame.animate(0.25));
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), frame.meshes[1].fill[3], 1e-5);
    try std.testing.expect(frame.animate(0.75));
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), frame.meshes[1].fill[3], 1e-5);
    try std.testing.expectEqual(@as(f32, 0.5), frame.meshes[0].fill[3]);
    try std.testing.expectEqual(@as(f32, 0.75), frame.shader_time_s);

    // A 900 ms spinner changes every ninth 120 Hz tick, including the wrap.
    frame.pulses[0].pulse = .{ .period_ms = 900, .steps = 12, .phase = 0, .depth = 0.85 };
    try std.testing.expect(frame.animate(0));
    for (1..109) |tick| {
        const time_s = @as(f32, @floatFromInt(tick)) / 120;
        try std.testing.expectEqual(tick % 9 == 0, frame.animate(time_s));
    }
    frame.custom_count = 1;
    try std.testing.expect(frame.animate(0.91));
    frame.custom_count = 0;
    frame.mesh_count = 0;
    frame.pulse_count = 0;
}

// A stepped pulse changes only at its step boundaries, so the wait lands exactly on the
// next one, from just after a boundary as well as just before. The phase shifts every
// boundary, and a smooth pulse changes every frame.
test "secondsToChange reaches the next step boundary" {
    const spinner: Pulse = .{ .period_ms = 900, .phase = 0, .depth = 0.85, .steps = 12 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.075), spinner.secondsToChange(0), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.065), spinner.secondsToChange(0.01), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.001), spinner.secondsToChange(0.074), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.075), spinner.secondsToChange(0.9), 1e-4);
    const blink: Pulse = .{
        .period_ms = 1_000,
        .phase = -0.25,
        .depth = 1,
        .steps = 2,
        .square = true,
    };
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), blink.secondsToChange(0), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), blink.secondsToChange(0.25), 1e-4);
    try std.testing.expectEqual(@as(f32, 1), blink.scale(0.3));
    try std.testing.expectEqual(@as(f32, 0), blink.scale(0.8));
    var ramp = blink;
    ramp.square = false;
    try std.testing.expectEqual(@as(f32, 0.5), ramp.scale(0.8));
    const smooth: Pulse = .{ .period_ms = 1_000, .phase = 0, .depth = 1, .steps = 0 };
    try std.testing.expectEqual(@as(f32, 0), smooth.secondsToChange(0.3));
}
