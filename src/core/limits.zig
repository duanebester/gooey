const std = @import("std");
const assert = std.debug.assert;

const packed_frame = @import("packed_frame.zig");
const FontVariant = @import("../text/types.zig").FontVariant;
const ShapedGlyph = @import("../text/types.zig").ShapedGlyph;

pub const MAX_QUADS_PER_FRAME: u32 = 65536;

pub const MAX_GLYPHS_PER_FRAME: u32 = 65536;

pub const MAX_SHADOWS_PER_FRAME: u32 = 4096;

pub const MAX_SVGS_PER_FRAME: u32 = 8192;

pub const MAX_IMAGES_PER_FRAME: u32 = 4096;

pub const MAX_PATHS_PER_FRAME: u32 = 4096;

pub const MAX_POLYLINES_PER_FRAME: u32 = 4096;

pub const MAX_POINT_CLOUDS_PER_FRAME: u32 = 4096;

pub const MAX_CLIP_STACK_DEPTH: u32 = 32;

pub const MAX_SHADERS: u32 = 64;

pub const MAX_CUSTOM_DRAWS_PER_FRAME: u32 = 16_384;

pub const MAX_SHADER_PARAMS_BYTES: u32 = 64;

pub const shader_params_alignment: u32 = 16;

pub const MAX_FRAMEBUFFER_WIDTH: u32 = 7680;

pub const MAX_FRAMEBUFFER_HEIGHT: u32 = 4320;

pub const MAX_FRAMES_IN_FLIGHT: u32 = 3;

pub const MIN_FRAMES_IN_FLIGHT: u32 = 2;

pub const MAX_ATLAS_SIZE: u32 = 4096;

pub const MIN_ATLAS_SIZE: u32 = 64;

pub const MAX_SVG_ICON_SIZE: u32 = 256;

pub const MAX_SVG_PATH_BYTES: u32 = 64 * 1024;

pub const MAX_SVG_PATH_VERTEX_COUNT: u32 = 32 * 1024;

pub const MAX_GLYPH_SIZE: u32 = 256;

pub const MAX_ATLAS_UPLOAD_BYTES_PER_FRAME: u32 = 48 * 1024 * 1024;

pub const MAX_IMAGE_REQUESTS: u32 = 256;

pub const MAX_IMAGE_DECODE_BYTES: u32 = 96 * 1024 * 1024;

pub const MAX_SVG_ENTRIES: u32 = 16_384;

pub const MAX_SVG_RASTERIZATIONS_PER_FRAME: u32 = 64;

pub const MAX_IMAGE_ENTRIES: u32 = 4_096;

pub const MAX_IMAGE_PATH_BYTES: u32 = 4_096;

pub const MAX_TEXTURE_SLOTS: u32 = 16;

pub const MAX_TEXTURE_DRAWS_PER_FRAME: u32 = 256;

pub const MAX_TEXTURE_FRAME_DIMENSION: u32 = 8192;

pub const MAX_TEXTURE_PINNED_BYTES: u64 = 1024 * 1024 * 1024;

pub const MAX_VIDEO_PLAYERS: u32 = 8;

pub const atlas_open_frame_count_max: u32 = 1;

/// The most windows an app can open at once (`ResourceLimits.window.count_max`).
pub const window_count_ceiling: u32 = 8;

pub const image_decode_outstanding_max: u32 = 1;

comptime {
    assert(window_count_ceiling >= 1);
    assert(window_count_ceiling <= std.math.maxInt(u8));
    assert(image_decode_outstanding_max == 1);
    assert(MAX_IMAGE_DECODE_BYTES > MAX_ATLAS_SIZE * MAX_ATLAS_SIZE * 4);
    assert(MAX_SVG_RASTERIZATIONS_PER_FRAME <= MAX_SVG_ENTRIES);
    assert(MAX_IMAGE_REQUESTS <= MAX_IMAGE_ENTRIES);
    assert(atlas_open_frame_count_max >= 1);
    assert(atlas_open_frame_count_max * MAX_SVGS_PER_FRAME <= MAX_SVG_ENTRIES);
    assert(atlas_open_frame_count_max * MAX_IMAGES_PER_FRAME <= MAX_IMAGE_ENTRIES);
    assert(MAX_ATLAS_UPLOAD_BYTES_PER_FRAME * 3 == MAX_ATLAS_SIZE * MAX_ATLAS_SIZE * 9);
    assert(MAX_SHADER_PARAMS_BYTES % shader_params_alignment == 0);
    assert(MAX_SHADERS <= std.math.maxInt(u8));
}

pub const ResourceLimits = struct {
    paint: PaintLimits,
    window: WindowLimits,
    frame: FrameLimits,
    atlas: AtlasLimits,
    build: BuildLimits,
    records: RecordLimits,
    retained: RetainedLimits,
    events: EventLimits,
    text: TextLimits,
    entities: EntityLimits,
    a11y: A11yLimits,
    menu: MenuLimits,
    textures: TextureLimits = .none,
    media: MediaLimits = .none,
    /// Generated UI (the gooey-openui package): null unless the app renders model replies.
    openui: ?GenUILimits = null,

    pub const profile_names = rung_names ++ [_][]const u8{
        "embedded", "iphone_standard", "video_4k", "genui",
    };

    pub const rung_names = [_][]const u8{ "nano", "small", "standard", "large", "ceiling" };

    pub const embedded: ResourceLimits = .{
        .paint = PaintLimits.embedded,
        .window = WindowLimits.embedded,
        .frame = FrameLimits.nano,
        .atlas = AtlasLimits.embedded,
        .build = BuildLimits.nano,
        .records = RecordLimits.nano,
        .retained = RetainedLimits.nano,
        .events = EventLimits.nano,
        .text = TextLimits.embedded,
        .entities = EntityLimits.nano,
        .a11y = A11yLimits.nano,
        .menu = MenuLimits.nano,
    };

    /// `standard`'s budgets in a framebuffer that holds every iPhone at its native 3x scale
    /// in both orientations (see `WindowLimits.iphone_standard`). A phone's GPU working set
    /// holds `standard`'s frame reservation many times over, so only the window differs.
    pub const iphone_standard: ResourceLimits = blk: {
        var value = standard;
        value.window = WindowLimits.iphone_standard;
        break :blk value;
    };

    pub const video_4k: ResourceLimits = blk: {
        var value = large;
        value.textures = .video_4k;
        value.media = .one_video;
        break :blk value;
    };

    /// Generated UI: `large` with the text path raised to the ceilings. A model's reply can
    /// be long prose plus many components, and generated content must degrade, never
    /// exhaust a pool, so frame text, glyphs, shaped runs, and measured strings get the
    /// most the framework allows. Windows, events, and retained state stay at `large`.
    pub const genui: ResourceLimits = blk: {
        var value = large;
        value.build.text_bytes_frame_max = BuildLimits.ceiling.text_bytes_frame_max;
        // The ceiling less the debugger overlay's 300 glyphs, which Debug builds reserve
        // on top of the app's budget.
        value.paint.glyph_count_frame_max = MAX_GLYPHS_PER_FRAME - 300;
        value.text = TextLimits.ceiling;
        value.text.glyph_cache_count_max = TextLimits.ceiling.glyph_cache_count_max - 300;
        value.openui = GenUILimits.standard;
        break :blk value;
    };

    pub const nano: ResourceLimits = .{
        .paint = PaintLimits.nano,
        .window = WindowLimits.nano,
        .frame = FrameLimits.nano,
        .atlas = AtlasLimits.nano,
        .build = BuildLimits.nano,
        .records = RecordLimits.nano,
        .retained = RetainedLimits.nano,
        .events = EventLimits.nano,
        .text = TextLimits.nano,
        .entities = EntityLimits.nano,
        .a11y = A11yLimits.nano,
        .menu = MenuLimits.nano,
    };

    pub const small: ResourceLimits = .{
        .paint = PaintLimits.small,
        .window = WindowLimits.small,
        .frame = FrameLimits.small,
        .atlas = AtlasLimits.small,
        .build = BuildLimits.small,
        .records = RecordLimits.small,
        .retained = RetainedLimits.small,
        .events = EventLimits.small,
        .text = TextLimits.small,
        .entities = EntityLimits.small,
        .a11y = A11yLimits.small,
        .menu = MenuLimits.small,
    };

    pub const standard: ResourceLimits = .{
        .paint = PaintLimits.standard,
        .window = WindowLimits.standard,
        .frame = FrameLimits.standard,
        .atlas = AtlasLimits.standard,
        .build = BuildLimits.standard,
        .records = RecordLimits.standard,
        .retained = RetainedLimits.standard,
        .events = EventLimits.standard,
        .text = TextLimits.standard,
        .entities = EntityLimits.standard,
        .a11y = A11yLimits.standard,
        .menu = MenuLimits.standard,
    };

    pub const large: ResourceLimits = .{
        .paint = PaintLimits.large,
        .window = WindowLimits.large,
        .frame = FrameLimits.large,
        .atlas = AtlasLimits.large,
        .build = BuildLimits.large,
        .records = RecordLimits.large,
        .retained = RetainedLimits.large,
        .events = EventLimits.large,
        .text = TextLimits.large,
        .entities = EntityLimits.large,
        .a11y = A11yLimits.large,
        .menu = MenuLimits.large,
    };

    pub const ceiling: ResourceLimits = .{
        .paint = PaintLimits.ceiling,
        .window = WindowLimits.ceiling,
        .frame = FrameLimits.ceiling,
        .atlas = AtlasLimits.ceiling,
        .build = BuildLimits.ceiling,
        .records = RecordLimits.ceiling,
        .retained = RetainedLimits.ceiling,
        .events = EventLimits.ceiling,
        .text = TextLimits.ceiling,
        .entities = EntityLimits.ceiling,
        .a11y = A11yLimits.ceiling,
        .menu = MenuLimits.ceiling,
    };

    pub fn check(self: *const ResourceLimits) ?Violation {
        if (self.paint.check()) |violation| return violation;
        if (self.window.check()) |violation| return violation;
        if (self.frame.check()) |violation| return violation;
        if (self.atlas.check()) |violation| return violation;
        if (checkCeilings(BuildLimits, .build, &self.build)) |violation| return violation;
        if (checkCeilings(RecordLimits, .records, &self.records)) |violation| return violation;
        if (checkCeilings(RetainedLimits, .retained, &self.retained)) |violation| return violation;
        if (checkCeilings(EventLimits, .events, &self.events)) |violation| return violation;
        if (self.text.check()) |violation| return violation;
        if (checkCeilings(EntityLimits, .entities, &self.entities)) |violation| return violation;
        if (checkCeilings(A11yLimits, .a11y, &self.a11y)) |violation| return violation;
        if (self.menu.check()) |violation| return violation;
        if (self.textures.check()) |violation| return violation;
        if (self.media.check()) |violation| return violation;
        if (self.openui) |openui| {
            if (openui.check()) |violation| return violation;
            // Generated UI nests its boxes inside the app's own, so it needs headroom.
            const depth = openui.render.box_depth_max;
            if (depth >= self.build.box_depth_max) {
                const bound = self.build.box_depth_max;
                return relationship(.openui, "render.box_depth_max", depth, bound);
            }
        }
        if (self.checkTextureRelationships()) |violation| return violation;
        return self.checkCoreRelationships();
    }

    fn checkCoreRelationships(self: *const ResourceLimits) ?Violation {
        const element_count = self.build.element_count_frame_max;
        const span_count = self.build.span_count_frame_max;
        // A link span adds a hit record per line it covers: at most one per span, plus one
        // per wrapped line it continues onto. Layout's wrapped lines share the glyph budget.
        const hit_bound = element_count + span_count + self.paint.glyph_count_frame_max;
        assert(hit_bound > element_count);
        if (self.records.hit_record_count_frame_max > hit_bound) {
            return relationship(
                .records,
                "hit_record_count_frame_max",
                self.records.hit_record_count_frame_max,
                hit_bound,
            );
        }
        // A link span adds one handler, its `on_click`.
        const handler_bound = element_count * handler_count_element_max + span_count;
        if (self.records.handler_count_frame_max > handler_bound) {
            return relationship(
                .records,
                "handler_count_frame_max",
                self.records.handler_count_frame_max,
                handler_bound,
            );
        }
        if (self.records.handler_count_frame_max < self.textFieldHandlerCount()) {
            return .{
                .budget = .records,
                .field = "handler_count_frame_max",
                .rule = .below_text_field_handlers,
                .value = self.records.handler_count_frame_max,
                .bound = self.textFieldHandlerCount(),
            };
        }
        if (self.checkBuildRelationships()) |violation| return violation;
        if (self.checkA11yRelationships()) |violation| return violation;
        if (self.checkAtlasCacheRelationships()) |violation| return violation;
        if (self.text.preedit_bytes_max > self.events.text_bytes_max) {
            return relationship(
                .text,
                "preedit_bytes_max",
                self.text.preedit_bytes_max,
                self.events.text_bytes_max,
            );
        }
        if (self.checkEventRelationships()) |violation| return violation;
        return self.checkPaintRecordRelationships();
    }

    /// Build budgets bounded by the frame's element count or text bytes.
    fn checkBuildRelationships(self: *const ResourceLimits) ?Violation {
        const element_count = self.build.element_count_frame_max;
        assert(element_count > 0);
        assert(self.build.text_bytes_frame_max > 0);
        // A keyed link claims a key beside the keyed elements.
        const key_bound = element_count + self.build.span_count_frame_max;
        if (self.build.key_count_frame_max > key_bound) {
            const keys = self.build.key_count_frame_max;
            return relationship(.build, "key_count_frame_max", keys, key_bound);
        }
        if (self.build.layer_count_frame_max > element_count) {
            return relationship(
                .build,
                "layer_count_frame_max",
                self.build.layer_count_frame_max,
                element_count,
            );
        }
        if (self.build.box_depth_max > element_count) {
            return relationship(.build, "box_depth_max", self.build.box_depth_max, element_count);
        }
        if (self.build.grid_count_frame_max > element_count) {
            return relationship(
                .build,
                "grid_count_frame_max",
                self.build.grid_count_frame_max,
                element_count,
            );
        }
        if (self.build.span_count_frame_max > self.build.text_bytes_frame_max) {
            return relationship(
                .build,
                "span_count_frame_max",
                self.build.span_count_frame_max,
                self.build.text_bytes_frame_max,
            );
        }
        return null;
    }

    fn checkPaintRecordRelationships(self: *const ResourceLimits) ?Violation {
        const record_count = self.records.paint_record_count_frame_max;
        if (self.paint.custom_draw_count_frame_max > record_count) {
            return relationship(
                .paint,
                "custom_draw_count_frame_max",
                self.paint.custom_draw_count_frame_max,
                record_count,
            );
        }
        if (record_count < self.build.element_count_frame_max) {
            return .{
                .budget = .records,
                .field = "paint_record_count_frame_max",
                .rule = .below_relationship,
                .value = record_count,
                .bound = self.build.element_count_frame_max,
            };
        }
        return null;
    }

    fn checkTextureRelationships(self: *const ResourceLimits) ?Violation {
        const textures = &self.textures;
        const record_count = self.records.paint_record_count_frame_max;
        if (textures.draw_count_frame_max > record_count) {
            const draws = textures.draw_count_frame_max;
            return relationship(.textures, "draw_count_frame_max", draws, record_count);
        }
        const pinned_bytes = textures.pinnedBytes(self.frame.in_flight_count);
        if (pinned_bytes > MAX_TEXTURE_PINNED_BYTES) {
            const mib = 1024 * 1024;
            return .{
                .budget = .textures,
                .field = "slot_count_max",
                .rule = .above_pinned_bytes,
                .value = @intCast(std.math.divCeil(u64, pinned_bytes, mib) catch unreachable),
                .bound = @intCast(@divExact(MAX_TEXTURE_PINNED_BYTES, mib)),
            };
        }
        const players = self.media.video_player_count_max;
        if (players > textures.slot_count_max) {
            return relationship(.media, "video_player_count_max", players, textures.slot_count_max);
        }
        if (players > 0 and !textures.formats.nv12) {
            return .{
                .budget = .textures,
                .field = "formats",
                .rule = .missing_nv12,
                .value = textures.formats.bits(),
                .bound = (TextureFormats{ .nv12 = true }).bits(),
            };
        }
        return null;
    }

    pub const text_field_handlers = text_field_handler_count_max;

    pub fn textFieldHandlerCount(self: *const ResourceLimits) u32 {
        const field_count = self.text.input.count_max + self.text.area.count_max +
            self.text.editor.count_max;
        assert(field_count <= std.math.maxInt(u32) / text_field_handler_count_max);
        return field_count * text_field_handler_count_max;
    }

    fn checkAtlasCacheRelationships(self: *const ResourceLimits) ?Violation {
        // Each window keeps its own frame open on the shared atlases.
        const open_frames = atlas_open_frame_count_max * self.window.count_max;
        const svg_bound = open_frames * self.paint.svg_count_frame_max;
        if (self.atlas.svg_entry_count_max < svg_bound) {
            return .{
                .budget = .atlas,
                .field = "svg_entry_count_max",
                .rule = .below_relationship,
                .value = self.atlas.svg_entry_count_max,
                .bound = svg_bound,
            };
        }
        const image_bound = open_frames * self.paint.image_count_frame_max;
        if (self.atlas.image_entry_count_max < image_bound) {
            return .{
                .budget = .atlas,
                .field = "image_entry_count_max",
                .rule = .below_relationship,
                .value = self.atlas.image_entry_count_max,
                .bound = image_bound,
            };
        }
        return null;
    }

    fn checkEventRelationships(self: *const ResourceLimits) ?Violation {
        const completion_bound = self.events.dialog_count_max + image_decode_outstanding_max +
            self.events.job_result_count_max + self.events.job_count_max;
        if (self.events.completion_count_max < completion_bound) {
            return .{
                .budget = .events,
                .field = "completion_count_max",
                .rule = .below_relationship,
                .value = self.events.completion_count_max,
                .bound = completion_bound,
            };
        }
        if (self.events.queue_count_max < input_burst_count_max) {
            return .{
                .budget = .events,
                .field = "queue_count_max",
                .rule = .below_relationship,
                .value = self.events.queue_count_max,
                .bound = input_burst_count_max,
            };
        }
        if (self.events.touch_count_max < touch_count_gesture_min) {
            return .{
                .budget = .events,
                .field = "touch_count_max",
                .rule = .below_relationship,
                .value = self.events.touch_count_max,
                .bound = touch_count_gesture_min,
            };
        }
        return null;
    }

    fn checkA11yRelationships(self: *const ResourceLimits) ?Violation {
        // A link span adds one `.link` node beside the elements' nodes.
        const node_bound = self.build.element_count_frame_max + self.build.span_count_frame_max;
        assert(node_bound > self.build.span_count_frame_max);
        if (self.a11y.element_count_max > node_bound) {
            return relationship(
                .a11y,
                "element_count_max",
                self.a11y.element_count_max,
                node_bound,
            );
        }
        if (self.a11y.value_bytes_max > self.build.text_bytes_frame_max) {
            return relationship(
                .a11y,
                "value_bytes_max",
                self.a11y.value_bytes_max,
                self.build.text_bytes_frame_max,
            );
        }
        return null;
    }

    pub fn assertValid(self: *const ResourceLimits) void {
        if (self.check()) |violation| {
            std.debug.panic("invalid ResourceLimits.{t}.{s} = {d}: rule {t}, bound {d}", .{
                violation.budget,
                violation.field,
                violation.value,
                violation.rule,
                violation.bound,
            });
        }
    }

    pub fn validate(comptime self: ResourceLimits) void {
        comptime {
            if (self.check()) |violation| @compileError(violation.describe());
        }
    }
};

pub const PaintLimits = struct {
    quad_count_frame_max: u32,
    shadow_count_frame_max: u32,
    glyph_count_frame_max: u32,
    svg_count_frame_max: u32,
    image_count_frame_max: u32,
    path_count_frame_max: u32,
    polyline_count_frame_max: u32,
    point_cloud_count_frame_max: u32,
    path_vertex_count_frame_max: u32,
    polyline_point_count_frame_max: u32,
    point_count_frame_max: u32,
    clip_depth_max: u32,
    shader_count_max: u32,
    custom_draw_count_frame_max: u32,
    shader_params_bytes_max: u32,

    pub const nano: PaintLimits = .{
        .quad_count_frame_max = 256,
        .shadow_count_frame_max = 16,
        .glyph_count_frame_max = 1_024,
        .svg_count_frame_max = 16,
        .image_count_frame_max = 4,
        .path_count_frame_max = 16,
        .polyline_count_frame_max = 4,
        .point_cloud_count_frame_max = 4,
        .path_vertex_count_frame_max = 1_024,
        .polyline_point_count_frame_max = 1_024,
        .point_count_frame_max = 1_024,
        .clip_depth_max = 8,
        .shader_count_max = 4,
        .custom_draw_count_frame_max = 64,
        .shader_params_bytes_max = 64,
    };

    pub const embedded: PaintLimits = .{
        .quad_count_frame_max = 128,
        .shadow_count_frame_max = 8,
        .glyph_count_frame_max = 1_024,
        .svg_count_frame_max = 16,
        .image_count_frame_max = 8,
        .path_count_frame_max = 16,
        .polyline_count_frame_max = 4,
        .point_cloud_count_frame_max = 4,
        .path_vertex_count_frame_max = 1_024,
        .polyline_point_count_frame_max = 64,
        .point_count_frame_max = 64,
        .clip_depth_max = 8,
        .shader_count_max = 2,
        .custom_draw_count_frame_max = 16,
        .shader_params_bytes_max = 64,
    };

    pub const small: PaintLimits = .{
        .quad_count_frame_max = 1_024,
        .shadow_count_frame_max = 64,
        .glyph_count_frame_max = 4_096,
        .svg_count_frame_max = 128,
        .image_count_frame_max = 32,
        .path_count_frame_max = 128,
        .polyline_count_frame_max = 32,
        .point_cloud_count_frame_max = 32,
        .path_vertex_count_frame_max = 8_192,
        .polyline_point_count_frame_max = 8_192,
        .point_count_frame_max = 8_192,
        .clip_depth_max = 16,
        .shader_count_max = 8,
        .custom_draw_count_frame_max = 256,
        .shader_params_bytes_max = 64,
    };

    pub const standard: PaintLimits = .{
        .quad_count_frame_max = 4_096,
        .shadow_count_frame_max = 512,
        .glyph_count_frame_max = 8_192,
        .svg_count_frame_max = 1_024,
        .image_count_frame_max = 256,
        .path_count_frame_max = 1_024,
        .polyline_count_frame_max = 256,
        .point_cloud_count_frame_max = 256,
        .path_vertex_count_frame_max = 16_384,
        .polyline_point_count_frame_max = 32_768,
        .point_count_frame_max = 16_384,
        .clip_depth_max = 16,
        .shader_count_max = 16,
        .custom_draw_count_frame_max = 1_024,
        .shader_params_bytes_max = 64,
    };

    pub const large: PaintLimits = .{
        .quad_count_frame_max = 32_768,
        .shadow_count_frame_max = 2_048,
        .glyph_count_frame_max = 65_236,
        .svg_count_frame_max = 4_096,
        .image_count_frame_max = 1_024,
        .path_count_frame_max = 4_096,
        .polyline_count_frame_max = 1_024,
        .point_cloud_count_frame_max = 1_024,
        .path_vertex_count_frame_max = 262_144,
        .polyline_point_count_frame_max = 524_288,
        .point_count_frame_max = 262_144,
        .clip_depth_max = 32,
        .shader_count_max = 32,
        .custom_draw_count_frame_max = 4_096,
        .shader_params_bytes_max = 64,
    };

    pub const ceiling: PaintLimits = .{
        .quad_count_frame_max = MAX_QUADS_PER_FRAME,
        .shadow_count_frame_max = MAX_SHADOWS_PER_FRAME,
        .glyph_count_frame_max = MAX_GLYPHS_PER_FRAME,
        .svg_count_frame_max = MAX_SVGS_PER_FRAME,
        .image_count_frame_max = MAX_IMAGES_PER_FRAME,
        .path_count_frame_max = MAX_PATHS_PER_FRAME,
        .polyline_count_frame_max = MAX_POLYLINES_PER_FRAME,
        .point_cloud_count_frame_max = MAX_POINT_CLOUDS_PER_FRAME,
        .path_vertex_count_frame_max = MAX_PATHS_PER_FRAME * MAX_PATH_VERTICES,
        .polyline_point_count_frame_max = 32 * 1024 * 1024,
        .point_count_frame_max = 256 * 1024 * 1024,
        .clip_depth_max = MAX_CLIP_STACK_DEPTH,
        .shader_count_max = MAX_SHADERS,
        .custom_draw_count_frame_max = MAX_CUSTOM_DRAWS_PER_FRAME,
        .shader_params_bytes_max = MAX_SHADER_PARAMS_BYTES,
    };

    pub fn check(self: *const PaintLimits) ?Violation {
        inline for (@typeInfo(PaintLimits).@"struct".field_names) |field_name| {
            const value: u32 = @field(self, field_name);
            const bound: u32 = @field(ceiling, field_name);
            if (value == 0) {
                return .{
                    .budget = .paint,
                    .field = field_name,
                    .rule = .zero,
                    .value = value,
                    .bound = 1,
                };
            }
            if (value > bound) {
                return .{
                    .budget = .paint,
                    .field = field_name,
                    .rule = .above_ceiling,
                    .value = value,
                    .bound = bound,
                };
            }
        }
        if (self.glyph_count_frame_max < MAX_GLYPHS_PER_RUN) {
            return .{
                .budget = .paint,
                .field = "glyph_count_frame_max",
                .rule = .below_relationship,
                .value = self.glyph_count_frame_max,
                .bound = MAX_GLYPHS_PER_RUN,
            };
        }
        if (self.shader_params_bytes_max % shader_params_alignment != 0) {
            return .{
                .budget = .paint,
                .field = "shader_params_bytes_max",
                .rule = .not_multiple,
                .value = self.shader_params_bytes_max,
                .bound = shader_params_alignment,
            };
        }
        return null;
    }

    pub fn paintBytes(self: *const PaintLimits) u64 {
        const packed_bytes = packed_frame.paintBytes(self);
        const point_bytes = @as(u64, packed_frame.meshPointCapacity(self)) *
            @sizeOf(packed_frame.MeshPoint);
        const params_bytes = @as(u64, self.custom_draw_count_frame_max) *
            self.shader_params_bytes_max;
        const bytes = packed_bytes + 2 * point_bytes + 2 * params_bytes;
        assert(bytes > packed_bytes);
        return bytes;
    }

    comptime {
        assert(nano.check() == null);
        assert(small.check() == null);
        assert(standard.check() == null);
        assert(large.check() == null);
        assert(ceiling.check() == null);
        assert(embedded.check() == null);
    }
};

pub const WindowLimits = struct {
    framebuffer_width_max: u32,
    framebuffer_height_max: u32,
    /// Windows open at once, the main window included. Every named profile sets 1; an app
    /// that opens more raises it, up to `window_count_ceiling`.
    count_max: u32,

    pub const nano: WindowLimits = .{
        .framebuffer_width_max = 2560,
        .framebuffer_height_max = 1600,
        .count_max = 1,
    };

    pub const embedded: WindowLimits = .{
        .framebuffer_width_max = 1280,
        .framebuffer_height_max = 800,
        .count_max = 1,
    };

    pub const small: WindowLimits = .{
        .framebuffer_width_max = 3840,
        .framebuffer_height_max = 2160,
        .count_max = 1,
    };

    pub const standard: WindowLimits = .{
        .framebuffer_width_max = 3840,
        .framebuffer_height_max = 2400,
        .count_max = 1,
    };

    pub const large: WindowLimits = .{
        .framebuffer_width_max = 5120,
        .framebuffer_height_max = 2880,
        .count_max = 1,
    };

    /// Square, because rotation swaps a phone's sides: the largest iPhone (16 Pro Max,
    /// 440x956 points at 3x) is 1320x2868 pixels upright and 2868x1320 on its side. Every
    /// iPad (13-inch: 2064x2752) fits too.
    pub const iphone_standard: WindowLimits = .{
        .framebuffer_width_max = iphone_side_px_max,
        .framebuffer_height_max = iphone_side_px_max,
        .count_max = 1,
    };

    const iphone_side_px_max: u32 = 956 * 3;

    /// The framework ceilings, except `count_max`: the profile keeps one window, because
    /// each extra window multiplies the atlas caches' open-frame bound and the ceiling
    /// caches hold one. `check` bounds `count_max` by `window_count_ceiling`.
    pub const ceiling: WindowLimits = .{
        .framebuffer_width_max = MAX_FRAMEBUFFER_WIDTH,
        .framebuffer_height_max = MAX_FRAMEBUFFER_HEIGHT,
        .count_max = 1,
    };

    pub fn check(self: *const WindowLimits) ?Violation {
        inline for (@typeInfo(WindowLimits).@"struct".field_names) |field_name| {
            const value: u32 = @field(self, field_name);
            const is_count = comptime std.mem.eql(u8, field_name, "count_max");
            const bound: u32 = if (is_count) window_count_ceiling else @field(ceiling, field_name);
            if (value == 0) {
                return .{
                    .budget = .window,
                    .field = field_name,
                    .rule = .zero,
                    .value = value,
                    .bound = 1,
                };
            }
            if (value > bound) {
                return .{
                    .budget = .window,
                    .field = field_name,
                    .rule = .above_ceiling,
                    .value = value,
                    .bound = bound,
                };
            }
        }
        return null;
    }

    pub fn framebufferPixelCountMax(self: *const WindowLimits) u64 {
        assert(self.framebuffer_width_max <= MAX_FRAMEBUFFER_WIDTH);
        assert(self.framebuffer_height_max <= MAX_FRAMEBUFFER_HEIGHT);
        return @as(u64, self.framebuffer_width_max) * self.framebuffer_height_max;
    }

    comptime {
        assert(nano.check() == null);
        assert(small.check() == null);
        assert(standard.check() == null);
        assert(large.check() == null);
        assert(ceiling.check() == null);
        assert(embedded.check() == null);
        assert(iphone_standard.check() == null);
        assert(iphone_standard.framebuffer_width_max == iphone_standard.framebuffer_height_max);
    }
};

pub const FrameLimits = struct {
    in_flight_count: u32,

    pub const nano: FrameLimits = .{ .in_flight_count = 2 };
    pub const small: FrameLimits = .{ .in_flight_count = 2 };
    pub const standard: FrameLimits = .{ .in_flight_count = 3 };
    pub const large: FrameLimits = .{ .in_flight_count = 3 };
    pub const ceiling: FrameLimits = .{ .in_flight_count = MAX_FRAMES_IN_FLIGHT };

    pub fn check(self: *const FrameLimits) ?Violation {
        if (self.in_flight_count < MIN_FRAMES_IN_FLIGHT) {
            return .{
                .budget = .frame,
                .field = "in_flight_count",
                .rule = .below_relationship,
                .value = self.in_flight_count,
                .bound = MIN_FRAMES_IN_FLIGHT,
            };
        }
        if (self.in_flight_count > MAX_FRAMES_IN_FLIGHT) {
            return .{
                .budget = .frame,
                .field = "in_flight_count",
                .rule = .above_ceiling,
                .value = self.in_flight_count,
                .bound = MAX_FRAMES_IN_FLIGHT,
            };
        }
        return null;
    }

    comptime {
        assert(MIN_FRAMES_IN_FLIGHT <= MAX_FRAMES_IN_FLIGHT);
        assert(nano.check() == null);
        assert(small.check() == null);
        assert(standard.check() == null);
        assert(large.check() == null);
        assert(ceiling.check() == null);
    }
};

pub const TextureFormats = packed struct(u8) {
    bgra8: bool = false,
    nv12: bool = false,
    _reserved: u6 = 0,

    pub const none: TextureFormats = .{};
    pub const all: TextureFormats = .{ .bgra8 = true, .nv12 = true };

    pub fn isEmpty(self: TextureFormats) bool {
        return !self.bgra8 and !self.nv12;
    }

    pub fn bits(self: TextureFormats) u32 {
        return @as(u8, @bitCast(self));
    }
};

pub const TextureLimits = struct {
    slot_count_max: u32,
    draw_count_frame_max: u32,
    frame_width_max: u32,
    frame_height_max: u32,
    formats: TextureFormats,

    pub const none: TextureLimits = .{
        .slot_count_max = 0,
        .draw_count_frame_max = 0,
        .frame_width_max = 0,
        .frame_height_max = 0,
        .formats = .none,
    };

    pub const video_1080p: TextureLimits = .{
        .slot_count_max = 1,
        .draw_count_frame_max = 4,
        .frame_width_max = 1920,
        .frame_height_max = 1080,
        .formats = .all,
    };

    pub const video_4k: TextureLimits = .{
        .slot_count_max = 1,
        .draw_count_frame_max = 4,
        .frame_width_max = 4096,
        .frame_height_max = 2160,
        .formats = .all,
    };

    pub const ceiling: TextureLimits = .{
        .slot_count_max = MAX_TEXTURE_SLOTS,
        .draw_count_frame_max = MAX_TEXTURE_DRAWS_PER_FRAME,
        .frame_width_max = MAX_TEXTURE_FRAME_DIMENSION,
        .frame_height_max = MAX_TEXTURE_FRAME_DIMENSION,
        .formats = .all,
    };

    pub fn check(self: *const TextureLimits) ?Violation {
        inline for (.{
            "slot_count_max",
            "draw_count_frame_max",
            "frame_width_max",
            "frame_height_max",
        }) |field_name| {
            const value: u32 = @field(self, field_name);
            const bound: u32 = @field(ceiling, field_name);
            if (value > bound) return textureViolation(field_name, .above_ceiling, value, bound);
        }
        if (self.slot_count_max == 0) return self.checkUnused();
        return self.checkUsed();
    }

    fn checkUnused(self: *const TextureLimits) ?Violation {
        assert(self.slot_count_max == 0);
        inline for (.{ "draw_count_frame_max", "frame_width_max", "frame_height_max" }) |name| {
            const value: u32 = @field(self, name);
            if (value > 0) return textureViolation(name, .above_relationship, value, 0);
        }
        if (!self.formats.isEmpty()) {
            return textureViolation("formats", .above_relationship, self.formats.bits(), 0);
        }
        return null;
    }

    fn checkUsed(self: *const TextureLimits) ?Violation {
        assert(self.slot_count_max > 0);
        if (self.draw_count_frame_max < self.slot_count_max) {
            const draws = self.draw_count_frame_max;
            return textureViolation("draw_count_frame_max", .below_relationship, draws, 1);
        }
        if (self.frame_width_max == 0) return textureViolation("frame_width_max", .zero, 0, 1);
        if (self.frame_height_max == 0) return textureViolation("frame_height_max", .zero, 0, 1);
        if (self.formats.isEmpty()) return textureViolation("formats", .zero, 0, 1);
        return null;
    }

    pub fn pinnedBytes(self: *const TextureLimits, in_flight_count: u32) u64 {
        assert(in_flight_count >= MIN_FRAMES_IN_FLIGHT);
        assert(in_flight_count <= MAX_FRAMES_IN_FLIGHT);
        const frame_bytes = @as(u64, self.frame_width_max) * self.frame_height_max * 4;
        const bytes = @as(u64, self.slot_count_max) * (in_flight_count + 1) * frame_bytes;
        if (self.slot_count_max > 0) assert(bytes >= frame_bytes);
        return bytes;
    }

    comptime {
        assert(none.check() == null);
        assert(video_1080p.check() == null);
        assert(video_4k.check() == null);
        assert(ceiling.check() == null);
        assert(MAX_TEXTURE_SLOTS <= 16);
    }
};

fn textureViolation(
    comptime field: []const u8,
    rule: Violation.Rule,
    value: u32,
    bound: u32,
) Violation {
    return .{ .budget = .textures, .field = field, .rule = rule, .value = value, .bound = bound };
}

/// Generated UI capacities, one budget per stage of gooey-openui: parsing a reply into a
/// program, evaluating it, and rendering the result. Core only holds and checks them;
/// the package sizes its fixed storage from them at comptime and checks the
/// relationships among them (`openui.program.validate` and the like).
pub const GenUILimits = struct {
    program: Program,
    evaluate: Evaluate,
    render: Render,
    transcript: Transcript,

    pub const Program = struct {
        source_bytes_max: u32,
        token_count_max: u32,
        statement_count_max: u32,
        node_count_max: u32,
        extra_count_max: u32,
        unresolved_count_max: u32,

        pub const small: Program = .{
            .source_bytes_max = 16 * 1024,
            .token_count_max = 4096,
            .statement_count_max = 256,
            .node_count_max = 4096,
            .extra_count_max = 4096,
            .unresolved_count_max = 64,
        };

        /// Long replies: 64 KiB of OpenUI per response.
        pub const standard: Program = .{
            .source_bytes_max = 64 * 1024,
            .token_count_max = 16 * 1024,
            .statement_count_max = 1024,
            .node_count_max = 16 * 1024,
            .extra_count_max = 16 * 1024,
            .unresolved_count_max = 256,
        };

        /// Four times `standard`: 256 KiB of OpenUI, about 1 MiB of program storage, reserved
        /// on the heap at init. A name lookup scans statements, so resolving is at most
        /// 4,096 comparisons per reference.
        pub const ceiling: Program = .{
            .source_bytes_max = 256 * 1024,
            .token_count_max = 64 * 1024,
            .statement_count_max = 4096,
            .node_count_max = 64 * 1024,
            .extra_count_max = 64 * 1024,
            .unresolved_count_max = 1024,
        };
    };

    pub const Evaluate = struct {
        /// Elements, object pairs, component props, and action steps across one run.
        value_count_max: u32,
        string_bytes_max: u32,
        /// Pending tasks of the post-order walk; bounds nesting depth times fan-out.
        work_count_max: u32,
        /// Operands waiting for their parent; bounds nesting depth times arity.
        stack_count_max: u32,
        /// Tasks per run, across state defaults and the root.
        step_count_max: u32,
        /// `$` names, declared or read.
        state_count_max: u32,
        /// Elements one `@Sort` call may sort.
        sort_count_max: u32,
        /// Bytes of one user-set string value kept across runs (`@Set`).
        override_text_bytes_max: u32,
        /// `@Each` loops open at once, counting loops in referenced statements.
        loop_depth_max: u32,

        pub const small: Evaluate = .{
            .value_count_max = 4096,
            .string_bytes_max = 16 * 1024,
            .work_count_max = 1024,
            .stack_count_max = 1024,
            .step_count_max = 16 * 1024,
            .state_count_max = 64,
            .sort_count_max = 256,
            .override_text_bytes_max = 256,
            .loop_depth_max = 8,
        };

        /// Four times `small`'s values and steps, and 256 KiB of strings, so a long
        /// reply's prose and joined text fit in one run.
        pub const standard: Evaluate = .{
            .value_count_max = 16 * 1024,
            .string_bytes_max = 256 * 1024,
            .work_count_max = 4096,
            .stack_count_max = 4096,
            .step_count_max = 64 * 1024,
            .state_count_max = 256,
            .sort_count_max = 1024,
            .override_text_bytes_max = 1024,
            .loop_depth_max = 16,
        };

        /// Four times `standard`, with 1 MiB of strings. `@Sort` is an insertion sort, so
        /// 4,096 elements cost at most about 8.4 million comparisons in one run. Override
        /// text stays at 1 KiB, so every override's text still fits the string arena.
        pub const ceiling: Evaluate = .{
            .value_count_max = 64 * 1024,
            .string_bytes_max = 1024 * 1024,
            .work_count_max = 16 * 1024,
            .stack_count_max = 16 * 1024,
            .step_count_max = 256 * 1024,
            .state_count_max = 1024,
            .sort_count_max = 4096,
            .override_text_bytes_max = 1024,
            .loop_depth_max = 64,
        };
    };

    pub const Render = struct {
        box_depth_max: u32,
        visit_count_max: u32,
        stack_count_max: u32,
        push_count_max: u32,
        text_bytes_max: u32,

        pub const small: Render = .{
            .box_depth_max = 32,
            .visit_count_max = 512,
            .stack_count_max = 1024,
            .push_count_max = 4096,
            .text_bytes_max = 256,
        };

        /// 2,048 components a frame and 16 KiB per string, a long paragraph, inside the
        /// genui profile's 4 MiB of frame text. The walk stack stays 64 KiB.
        pub const standard: Render = .{
            .box_depth_max = 48,
            .visit_count_max = 2048,
            .stack_count_max = 2048,
            .push_count_max = 16 * 1024,
            .text_bytes_max = 16 * 1024,
        };

        /// Box depth stops one below core's `box_depth_ceiling`, so generated UI always
        /// nests inside at least one app box. The walk stack lives on the native stack at
        /// 32 bytes an entry, so it stays at `standard`'s 2,048 (64 KiB), well inside WASM's
        /// 1 MiB stack.
        pub const ceiling: Render = .{
            .box_depth_max = box_depth_ceiling - 1,
            .visit_count_max = 8192,
            .stack_count_max = 2048,
            .push_count_max = 64 * 1024,
            .text_bytes_max = 64 * 1024,
        };
    };

    /// Replies in three tiers: live (evaluated and drawn), recent (text in memory), and
    /// the conversation's file, written and read by jobs.
    pub const Transcript = struct {
        /// Replies with their own program and evaluator, drawn every frame.
        live_count_max: u32,
        /// Reply texts in memory, live ones included.
        recent_count_max: u32,
        /// Replies being read back from the file at once.
        recall_count_max: u32,
        /// Records the file may hold, superseded ones included, 16 bytes each in memory.
        index_count_max: u32,
        /// Appends in flight at once; their slots cannot be reused until they finish.
        write_count_inflight_max: u32,

        pub const small: Transcript = .{
            .live_count_max = 1,
            .recent_count_max = 4,
            .recall_count_max = 1,
            .index_count_max = 1024,
            .write_count_inflight_max = 1,
        };
        pub const standard: Transcript = .{
            .live_count_max = 4,
            .recent_count_max = 16,
            .recall_count_max = 2,
            .index_count_max = 16 * 1024,
            .write_count_inflight_max = 2,
        };
        pub const ceiling: Transcript = .{
            .live_count_max = 16,
            .recent_count_max = 256,
            .recall_count_max = 8,
            .index_count_max = 256 * 1024,
            .write_count_inflight_max = 8,
        };
    };

    pub const small: GenUILimits = .{
        .program = Program.small,
        .evaluate = Evaluate.small,
        .render = Render.small,
        .transcript = Transcript.small,
    };
    pub const standard: GenUILimits = .{
        .program = Program.standard,
        .evaluate = Evaluate.standard,
        .render = Render.standard,
        .transcript = Transcript.standard,
    };
    pub const ceiling: GenUILimits = .{
        .program = Program.ceiling,
        .evaluate = Evaluate.ceiling,
        .render = Render.ceiling,
        .transcript = Transcript.ceiling,
    };

    pub fn check(self: *const GenUILimits) ?Violation {
        if (checkCeilings(Program, .openui, &self.program)) |violation| return violation;
        if (checkCeilings(Evaluate, .openui, &self.evaluate)) |violation| return violation;
        if (checkCeilings(Render, .openui, &self.render)) |violation| return violation;
        const transcript = &self.transcript;
        if (checkCeilings(Transcript, .openui, transcript)) |violation| return violation;
        // A seal needs a recent slot that is neither live nor still being written.
        const recent_needed = transcript.live_count_max + transcript.write_count_inflight_max;
        if (transcript.recent_count_max < recent_needed) {
            return .{
                .budget = .openui,
                .field = "transcript.recent_count_max",
                .rule = .below_relationship,
                .value = transcript.recent_count_max,
                .bound = recent_needed,
            };
        }
        return null;
    }

    comptime {
        assert(small.check() == null);
        assert(standard.check() == null);
        assert(ceiling.check() == null);
        // Ceilings sit above `standard`, so an app can grow past it.
        for (.{ "program", "evaluate", "render", "transcript" }) |stage| {
            const Stage = @TypeOf(@field(standard, stage));
            for (@typeInfo(Stage).@"struct".field_names) |name| {
                const value = @field(@field(standard, stage), name);
                assert(value <= @field(@field(ceiling, stage), name));
            }
        }
        assert(Render.ceiling.box_depth_max < box_depth_ceiling);
    }
};

pub const MediaLimits = struct {
    video_player_count_max: u32,

    pub const none: MediaLimits = .{ .video_player_count_max = 0 };
    pub const one_video: MediaLimits = .{ .video_player_count_max = 1 };
    pub const ceiling: MediaLimits = .{ .video_player_count_max = MAX_VIDEO_PLAYERS };

    pub fn check(self: *const MediaLimits) ?Violation {
        if (self.video_player_count_max > MAX_VIDEO_PLAYERS) {
            return .{
                .budget = .media,
                .field = "video_player_count_max",
                .rule = .above_ceiling,
                .value = self.video_player_count_max,
                .bound = MAX_VIDEO_PLAYERS,
            };
        }
        return null;
    }

    comptime {
        assert(none.check() == null);
        assert(ceiling.check() == null);
        assert(MAX_VIDEO_PLAYERS <= MAX_TEXTURE_SLOTS);
    }
};

pub const AtlasLimits = struct {
    upload_bytes_frame_max: u32,
    text_size: u32,
    svg_size: u32,
    image_size: u32,
    svg_icon_size_max: u32,
    svg_path_bytes_max: u32,
    svg_path_vertex_count_max: u32,
    image_request_count_max: u32,
    image_decode_bytes_max: u32,
    svg_entry_count_max: u32,
    svg_rasterization_count_frame_max: u32,
    image_entry_count_max: u32,
    image_path_bytes_max: u32,

    pub const nano: AtlasLimits = .{
        .upload_bytes_frame_max = 256 * 1024,
        .text_size = 512,
        .svg_size = 256,
        .image_size = 256,
        .svg_icon_size_max = 64,
        .svg_path_bytes_max = 2 * 1024,
        .svg_path_vertex_count_max = 4 * 1024,
        .image_request_count_max = 4,
        .image_decode_bytes_max = 512 * 1024,
        .svg_entry_count_max = 64,
        .svg_rasterization_count_frame_max = 4,
        .image_entry_count_max = 8,
        .image_path_bytes_max = 1_024,
    };

    pub const embedded: AtlasLimits = .{
        .upload_bytes_frame_max = 384 * 384 * 4,
        .text_size = 512,
        .svg_size = 256,
        .image_size = 384,
        .svg_icon_size_max = 64,
        .svg_path_bytes_max = 2 * 1024,
        .svg_path_vertex_count_max = 4 * 1024,
        .image_request_count_max = 4,
        .image_decode_bytes_max = 384 * 384 * 4 * 3 / 2,
        .svg_entry_count_max = 64,
        .svg_rasterization_count_frame_max = 4,
        .image_entry_count_max = 16,
        .image_path_bytes_max = 1_024,
    };

    pub const small: AtlasLimits = .{
        .upload_bytes_frame_max = 1024 * 1024,
        .text_size = 1_024,
        .svg_size = 512,
        .image_size = 512,
        .svg_icon_size_max = 128,
        .svg_path_bytes_max = 4 * 1024,
        .svg_path_vertex_count_max = 8 * 1024,
        .image_request_count_max = 8,
        .image_decode_bytes_max = 2 * 1024 * 1024,
        .svg_entry_count_max = 256,
        .svg_rasterization_count_frame_max = 4,
        .image_entry_count_max = 32,
        .image_path_bytes_max = 1_024,
    };

    pub const standard: AtlasLimits = .{
        .upload_bytes_frame_max = 1024 * 1024,
        .text_size = 2_048,
        .svg_size = 1_024,
        .image_size = 1_024,
        .svg_icon_size_max = 256,
        .svg_path_bytes_max = 8 * 1024,
        .svg_path_vertex_count_max = 16 * 1024,
        .image_request_count_max = 16,
        .image_decode_bytes_max = 8 * 1024 * 1024,
        .svg_entry_count_max = 1_024,
        .svg_rasterization_count_frame_max = 4,
        .image_entry_count_max = 256,
        .image_path_bytes_max = 1_024,
    };

    pub const large: AtlasLimits = .{
        .upload_bytes_frame_max = 16 * 1024 * 1024,
        .text_size = 4_096,
        .svg_size = 2_048,
        .image_size = 2_048,
        .svg_icon_size_max = 256,
        .svg_path_bytes_max = 16 * 1024,
        .svg_path_vertex_count_max = 16 * 1024,
        .image_request_count_max = 64,
        .image_decode_bytes_max = 24 * 1024 * 1024,
        .svg_entry_count_max = 4_096,
        .svg_rasterization_count_frame_max = 16,
        .image_entry_count_max = 1_024,
        .image_path_bytes_max = 1_024,
    };

    pub const ceiling: AtlasLimits = .{
        .upload_bytes_frame_max = MAX_ATLAS_UPLOAD_BYTES_PER_FRAME,
        .text_size = MAX_ATLAS_SIZE,
        .svg_size = MAX_ATLAS_SIZE,
        .image_size = MAX_ATLAS_SIZE,
        .svg_icon_size_max = MAX_SVG_ICON_SIZE,
        .svg_path_bytes_max = MAX_SVG_PATH_BYTES,
        .svg_path_vertex_count_max = MAX_SVG_PATH_VERTEX_COUNT,
        .image_request_count_max = MAX_IMAGE_REQUESTS,
        .image_decode_bytes_max = MAX_IMAGE_DECODE_BYTES,
        .svg_entry_count_max = MAX_SVG_ENTRIES,
        .svg_rasterization_count_frame_max = MAX_SVG_RASTERIZATIONS_PER_FRAME,
        .image_entry_count_max = MAX_IMAGE_ENTRIES,
        .image_path_bytes_max = MAX_IMAGE_PATH_BYTES,
    };

    pub fn check(self: *const AtlasLimits) ?Violation {
        inline for (@typeInfo(AtlasLimits).@"struct".field_names) |field_name| {
            const value: u32 = @field(self, field_name);
            const bound: u32 = @field(ceiling, field_name);
            if (value == 0) {
                return .{
                    .budget = .atlas,
                    .field = field_name,
                    .rule = .zero,
                    .value = 0,
                    .bound = 1,
                };
            }
            if (value > bound) {
                return .{
                    .budget = .atlas,
                    .field = field_name,
                    .rule = .above_ceiling,
                    .value = value,
                    .bound = bound,
                };
            }
        }
        inline for (.{ "text_size", "svg_size", "image_size" }) |field_name| {
            const value: u32 = @field(self, field_name);
            if (value % MIN_ATLAS_SIZE != 0) {
                return .{
                    .budget = .atlas,
                    .field = field_name,
                    .rule = .not_multiple,
                    .value = value,
                    .bound = MIN_ATLAS_SIZE,
                };
            }
        }
        return self.checkRelationships();
    }

    pub fn assertValid(self: *const AtlasLimits) void {
        if (self.check()) |violation| {
            std.debug.panic("invalid ResourceLimits.atlas.{s} = {d}: rule {t}, bound {d}", .{
                violation.field,
                violation.value,
                violation.rule,
                violation.bound,
            });
        }
    }

    fn checkRelationships(self: *const AtlasLimits) ?Violation {
        if (self.svg_rasterization_count_frame_max > self.svg_entry_count_max) {
            return relationship(
                .atlas,
                "svg_rasterization_count_frame_max",
                self.svg_rasterization_count_frame_max,
                self.svg_entry_count_max,
            );
        }
        if (self.image_entry_count_max < self.image_request_count_max) {
            return .{
                .budget = .atlas,
                .field = "image_entry_count_max",
                .rule = .below_relationship,
                .value = self.image_entry_count_max,
                .bound = self.image_request_count_max,
            };
        }
        if (self.svg_size < self.svg_icon_size_max + 2) {
            return .{
                .budget = .atlas,
                .field = "svg_size",
                .rule = .below_relationship,
                .value = self.svg_size,
                .bound = self.svg_icon_size_max + 2,
            };
        }
        if (self.upload_bytes_frame_max < self.itemUploadBytesMax()) {
            return .{
                .budget = .atlas,
                .field = "upload_bytes_frame_max",
                .rule = .below_relationship,
                .value = self.upload_bytes_frame_max,
                .bound = self.itemUploadBytesMax(),
            };
        }
        return null;
    }

    pub fn itemUploadBytesMax(self: *const AtlasLimits) u32 {
        assert(self.svg_icon_size_max <= MAX_SVG_ICON_SIZE);
        const glyph_side: u32 = MAX_GLYPH_SIZE + 2;
        const icon_side: u32 = self.svg_icon_size_max + 2;
        return @max(glyph_side * glyph_side, icon_side * icon_side * 4);
    }

    pub fn textureBytes(self: *const AtlasLimits) u64 {
        assert(self.text_size <= MAX_ATLAS_SIZE);
        assert(self.image_size <= MAX_ATLAS_SIZE);
        var bytes: u64 = @as(u64, self.text_size) * self.text_size;
        bytes += @as(u64, self.svg_size) * self.svg_size * 4;
        bytes += @as(u64, self.image_size) * self.image_size * 4;
        return bytes;
    }

    comptime {
        assert(nano.check() == null);
        assert(small.check() == null);
        assert(standard.check() == null);
        assert(large.check() == null);
        assert(ceiling.check() == null);
        assert(embedded.check() == null);
    }
};

pub const element_count_frame_ceiling: u32 = 65_535;

pub const box_depth_ceiling: u32 = 128;

comptime {
    assert(box_depth_ceiling <= std.math.maxInt(u8));
    assert(element_count_frame_ceiling + 1 == 65_536);
}

pub const run_codepoint_count_max: u32 = 1024;

pub fn textScratchBytes(events: *const EventLimits) u32 {
    assert(events.dialog_path_bytes_max > 0);
    assert(events.dialog_path_count_max > 0);
    const run_bytes: u32 = run_codepoint_count_max * @sizeOf(ShapedGlyph);
    const dialog_bytes: u32 = 2 * events.dialog_path_bytes_max +
        @sizeOf([]const u8) * events.dialog_path_count_max;
    const scratch_bytes = 4 * run_bytes + dialog_bytes;
    assert(scratch_bytes > dialog_bytes);
    return scratch_bytes;
}

pub const handler_count_element_max: u32 = 3;

pub const text_field_handler_count_max: u32 = 9;

pub const MAX_COMPONENT_DEPTH: u32 = 128;

pub const layer_count_ceiling: u32 = std.math.maxInt(u8);
pub const grid_count_ceiling: u32 = 1_024;
/// A layout text addresses its runs with `u16`s (`TextData.runs_start`).
pub const span_count_ceiling: u32 = std.math.maxInt(u16);

pub const BuildLimits = struct {
    element_count_frame_max: u32,
    component_depth_max: u32,
    key_count_frame_max: u32,
    text_bytes_frame_max: u32,
    layer_count_frame_max: u32,
    box_depth_max: u32,
    grid_count_frame_max: u32,
    /// Styled spans of `ui.rich` texts per frame, 80 bytes each on the build side (a
    /// layout run, its paint, and its link), reserved once per window.
    span_count_frame_max: u32,

    pub const nano: BuildLimits = .{
        .element_count_frame_max = 512,
        .component_depth_max = 64,
        .key_count_frame_max = 256,
        .text_bytes_frame_max = 16 * 1024,
        .layer_count_frame_max = 8,
        .box_depth_max = 64,
        .grid_count_frame_max = 8,
        .span_count_frame_max = 128,
    };
    pub const small: BuildLimits = .{
        .element_count_frame_max = 2_048,
        .component_depth_max = 64,
        .key_count_frame_max = 1_024,
        .text_bytes_frame_max = 64 * 1024,
        .layer_count_frame_max = 16,
        .box_depth_max = 64,
        .grid_count_frame_max = 32,
        .span_count_frame_max = 1_024,
    };
    pub const standard: BuildLimits = .{
        .element_count_frame_max = 4_096,
        .component_depth_max = 64,
        .key_count_frame_max = 4_096,
        .text_bytes_frame_max = 256 * 1024,
        .layer_count_frame_max = 32,
        .box_depth_max = 64,
        .grid_count_frame_max = 128,
        .span_count_frame_max = 4_096,
    };
    pub const large: BuildLimits = .{
        .element_count_frame_max = 16_383,
        .component_depth_max = 64,
        .key_count_frame_max = 16_383,
        .text_bytes_frame_max = 1024 * 1024,
        .layer_count_frame_max = 64,
        .box_depth_max = 64,
        .grid_count_frame_max = 512,
        .span_count_frame_max = 16_384,
    };
    pub const ceiling: BuildLimits = .{
        .element_count_frame_max = element_count_frame_ceiling,
        .component_depth_max = MAX_COMPONENT_DEPTH,
        .key_count_frame_max = element_count_frame_ceiling,
        .text_bytes_frame_max = 4 * 1024 * 1024,
        .layer_count_frame_max = layer_count_ceiling,
        .box_depth_max = box_depth_ceiling,
        .grid_count_frame_max = grid_count_ceiling,
        .span_count_frame_max = span_count_ceiling,
    };
};

pub const RecordLimits = struct {
    paint_record_count_frame_max: u32,
    hit_record_count_frame_max: u32,
    handler_count_frame_max: u32,

    pub const nano: RecordLimits = .{
        .paint_record_count_frame_max = 4_096,
        .hit_record_count_frame_max = 512,
        .handler_count_frame_max = 512,
    };
    pub const small: RecordLimits = .{
        .paint_record_count_frame_max = 8_192,
        .hit_record_count_frame_max = 2_048,
        .handler_count_frame_max = 2_048,
    };
    pub const standard: RecordLimits = .{
        .paint_record_count_frame_max = 28_672,
        .hit_record_count_frame_max = 4_096,
        .handler_count_frame_max = 4_096,
    };
    pub const large: RecordLimits = .{
        .paint_record_count_frame_max = 65_536,
        .hit_record_count_frame_max = 16_383,
        .handler_count_frame_max = 16_384,
    };
    pub const ceiling: RecordLimits = .{
        .paint_record_count_frame_max = 262_144,
        .hit_record_count_frame_max = element_count_frame_ceiling,
        .handler_count_frame_max = element_count_frame_ceiling * handler_count_element_max,
    };
};

pub const RetainedLimits = struct {
    slot_count_64: u32,
    slot_count_256: u32,
    slot_count_1024: u32,
    slot_count_4096: u32,
    sweep_delay_frames: u32,

    pub const nano: RetainedLimits = .{
        .slot_count_64 = 128,
        .slot_count_256 = 64,
        .slot_count_1024 = 16,
        .slot_count_4096 = 4,
        .sweep_delay_frames = 8,
    };
    pub const small: RetainedLimits = .{
        .slot_count_64 = 512,
        .slot_count_256 = 256,
        .slot_count_1024 = 64,
        .slot_count_4096 = 16,
        .sweep_delay_frames = 8,
    };
    pub const standard: RetainedLimits = .{
        .slot_count_64 = 2_048,
        .slot_count_256 = 1_024,
        .slot_count_1024 = 256,
        .slot_count_4096 = 64,
        .sweep_delay_frames = 8,
    };
    pub const large: RetainedLimits = .{
        .slot_count_64 = 8_192,
        .slot_count_256 = 4_096,
        .slot_count_1024 = 1_024,
        .slot_count_4096 = 256,
        .sweep_delay_frames = 8,
    };
    pub const ceiling: RetainedLimits = .{
        .slot_count_64 = 65_536,
        .slot_count_256 = 16_384,
        .slot_count_1024 = 4_096,
        .slot_count_4096 = 1_024,
        .sweep_delay_frames = 600,
    };
};

pub const input_burst_count_max: u32 = 256;

/// The framework ceiling on tracked touches: more than any touch screen reports (iPad
/// reports at most 11 fingers).
pub const touch_count_ceiling: u32 = 16;

/// Pinch and two-finger pan need two tracked touches, so no budget may track fewer.
pub const touch_count_gesture_min: u32 = 2;

comptime {
    assert(touch_count_gesture_min <= touch_count_ceiling);
    assert(touch_count_ceiling <= std.math.maxInt(u8));
}

pub const EventLimits = struct {
    queue_count_max: u32,
    completion_count_max: u32,
    text_bytes_max: u32,
    dialog_path_count_max: u32,
    dialog_path_bytes_max: u32,
    dialog_count_max: u32,
    job_count_max: u32,
    job_input_bytes_max: u32,
    job_result_count_max: u32,
    job_result_bytes_max: u32,
    /// Fingers tracked at once on a touch screen. A touch past it is a capacity
    /// error that stops the app, as every exhausted pool does.
    touch_count_max: u32,

    pub const nano: EventLimits = .{
        .queue_count_max = 256,
        .completion_count_max = 16,
        .text_bytes_max = 4 * 1024,
        .dialog_path_count_max = 16,
        .dialog_path_bytes_max = 2 * 1024,
        .dialog_count_max = 2,
        .job_count_max = 2,
        .job_input_bytes_max = 256,
        .job_result_count_max = 8,
        .job_result_bytes_max = 1 * 1024,
        .touch_count_max = 2,
    };
    pub const small: EventLimits = .{
        .queue_count_max = 256,
        .completion_count_max = 32,
        .text_bytes_max = 8 * 1024,
        .dialog_path_count_max = 32,
        .dialog_path_bytes_max = 4 * 1024,
        .dialog_count_max = 4,
        .job_count_max = 4,
        .job_input_bytes_max = 1 * 1024,
        .job_result_count_max = 16,
        .job_result_bytes_max = 2 * 1024,
        .touch_count_max = 5,
    };
    pub const standard: EventLimits = .{
        .queue_count_max = 256,
        .completion_count_max = 64,
        .text_bytes_max = 16 * 1024,
        .dialog_path_count_max = 64,
        .dialog_path_bytes_max = 8 * 1024,
        .dialog_count_max = 8,
        .job_count_max = 8,
        .job_input_bytes_max = 4 * 1024,
        .job_result_count_max = 32,
        .job_result_bytes_max = 4 * 1024,
        .touch_count_max = 10,
    };
    pub const large: EventLimits = .{
        .queue_count_max = 512,
        .completion_count_max = 128,
        .text_bytes_max = 64 * 1024,
        .dialog_path_count_max = 256,
        .dialog_path_bytes_max = 32 * 1024,
        .dialog_count_max = 8,
        .job_count_max = 16,
        .job_input_bytes_max = 16 * 1024,
        .job_result_count_max = 64,
        .job_result_bytes_max = 16 * 1024,
        .touch_count_max = 10,
    };
    pub const ceiling: EventLimits = .{
        .queue_count_max = 4_096,
        .completion_count_max = 1_024,
        .text_bytes_max = 1024 * 1024,
        .dialog_path_count_max = 1_024,
        .dialog_path_bytes_max = 64 * 1024,
        .dialog_count_max = 64,
        .job_count_max = 64,
        .job_input_bytes_max = 256 * 1024,
        .job_result_count_max = 256,
        .job_result_bytes_max = 64 * 1024,
        .touch_count_max = touch_count_ceiling,
    };
};

pub const TextKindLimits = struct {
    count_max: u32,
    bytes_max: u32,
    undo_depth_max: u32,
};

pub const TextLimits = struct {
    fonts: FontLimits,
    glyph_cache_count_max: u32,
    shaped_run_count_max: u32,
    measure_slot_count_max: u32,
    text_size_slot_count_max: u32,
    preedit_bytes_max: u32,
    input: TextKindLimits,
    area: TextKindLimits,
    editor: TextKindLimits,

    const cache_field_names = .{
        "glyph_cache_count_max",
        "shaped_run_count_max",
        "measure_slot_count_max",
        "text_size_slot_count_max",
        "preedit_bytes_max",
    };

    pub const nano: TextLimits = .{
        .fonts = FontLimits.nano,
        .glyph_cache_count_max = 512,
        .shaped_run_count_max = 64,
        .measure_slot_count_max = 256,
        .text_size_slot_count_max = 256,
        .preedit_bytes_max = 256,
        .input = .{ .count_max = 4, .bytes_max = 1024, .undo_depth_max = 32 },
        .area = .{ .count_max = 0, .bytes_max = 16 * 1024, .undo_depth_max = 32 },
        .editor = .{ .count_max = 0, .bytes_max = 64 * 1024, .undo_depth_max = 64 },
    };
    pub const embedded: TextLimits = blk: {
        var value = nano;
        value.fonts = FontLimits.embedded;
        break :blk value;
    };
    pub const small: TextLimits = .{
        .fonts = FontLimits.small,
        .glyph_cache_count_max = 1_024,
        .shaped_run_count_max = 128,
        .measure_slot_count_max = 1_024,
        .text_size_slot_count_max = 1_024,
        .preedit_bytes_max = 256,
        .input = .{ .count_max = 16, .bytes_max = 4 * 1024, .undo_depth_max = 64 },
        .area = .{ .count_max = 2, .bytes_max = 64 * 1024, .undo_depth_max = 64 },
        .editor = .{ .count_max = 0, .bytes_max = 256 * 1024, .undo_depth_max = 128 },
    };
    pub const standard: TextLimits = .{
        .fonts = FontLimits.standard,
        .glyph_cache_count_max = 4_096,
        .shaped_run_count_max = 256,
        .measure_slot_count_max = 2_048,
        .text_size_slot_count_max = 4_096,
        .preedit_bytes_max = 1_024,
        .input = .{ .count_max = 64, .bytes_max = 8 * 1024, .undo_depth_max = 64 },
        .area = .{ .count_max = 4, .bytes_max = 128 * 1024, .undo_depth_max = 128 },
        .editor = .{ .count_max = 0, .bytes_max = 1024 * 1024, .undo_depth_max = 256 },
    };
    pub const large: TextLimits = .{
        .fonts = FontLimits.large,
        .glyph_cache_count_max = 8_192,
        .shaped_run_count_max = 512,
        .measure_slot_count_max = 4_096,
        .text_size_slot_count_max = 8_192,
        .preedit_bytes_max = 1_024,
        .input = .{ .count_max = 128, .bytes_max = 8 * 1024, .undo_depth_max = 128 },
        .area = .{ .count_max = 8, .bytes_max = 128 * 1024, .undo_depth_max = 256 },
        .editor = .{ .count_max = 0, .bytes_max = 4 * 1024 * 1024, .undo_depth_max = 512 },
    };
    pub const ceiling: TextLimits = .{
        .fonts = FontLimits.ceiling,
        .glyph_cache_count_max = 16_384,
        .shaped_run_count_max = 1_024,
        .measure_slot_count_max = 16_384,
        .text_size_slot_count_max = 65_536,
        .preedit_bytes_max = 4_000,
        .input = .{ .count_max = 1_024, .bytes_max = 64 * 1024, .undo_depth_max = 1_024 },
        .area = .{ .count_max = 256, .bytes_max = 1024 * 1024, .undo_depth_max = 1_024 },
        .editor = .{ .count_max = 64, .bytes_max = 16 * 1024 * 1024, .undo_depth_max = 4_096 },
    };

    pub fn check(self: *const TextLimits) ?Violation {
        if (self.fonts.check()) |violation| return violation;
        if (self.checkCaches()) |violation| return violation;
        inline for (.{ "input", "area", "editor" }) |kind| {
            const value: *const TextKindLimits = &@field(self, kind);
            const bound: *const TextKindLimits = &@field(ceiling, kind);
            inline for (@typeInfo(TextKindLimits).@"struct".field_names) |field_name| {
                const field_value: u32 = @field(value, field_name);
                const field_bound: u32 = @field(bound, field_name);
                const zero_allowed = comptime std.mem.eql(u8, field_name, "count_max");
                if (field_value == 0 and !zero_allowed) {
                    return .{
                        .budget = .text,
                        .field = kind ++ "." ++ field_name,
                        .rule = .zero,
                        .value = 0,
                        .bound = 1,
                    };
                }
                if (field_value > field_bound) {
                    return .{
                        .budget = .text,
                        .field = kind ++ "." ++ field_name,
                        .rule = .above_ceiling,
                        .value = field_value,
                        .bound = field_bound,
                    };
                }
            }
        }
        return null;
    }

    fn checkCaches(self: *const TextLimits) ?Violation {
        inline for (cache_field_names) |name| {
            const value: u32 = @field(self, name);
            const bound: u32 = @field(ceiling, name);
            if (value == 0) {
                return .{ .budget = .text, .field = name, .rule = .zero, .value = 0, .bound = 1 };
            }
            if (value > bound) {
                return .{
                    .budget = .text,
                    .field = name,
                    .rule = .above_ceiling,
                    .value = value,
                    .bound = bound,
                };
            }
        }
        inline for (.{ "measure_slot_count_max", "text_size_slot_count_max" }) |name| {
            const slots: u32 = @field(self, name);
            if (slots <= measure_probe_count) {
                return .{
                    .budget = .text,
                    .field = name,
                    .rule = .below_relationship,
                    .value = slots,
                    .bound = measure_probe_count + 1,
                };
            }
            if (!std.math.isPowerOfTwo(slots)) {
                return .{
                    .budget = .text,
                    .field = name,
                    .rule = .not_power_of_two,
                    .value = slots,
                    .bound = std.math.ceilPowerOfTwoAssert(u32, slots),
                };
            }
        }
        return null;
    }
};

pub const measure_probe_count: u32 = 8;

comptime {
    assert(std.math.isPowerOfTwo(TextLimits.ceiling.measure_slot_count_max));
    assert(std.math.isPowerOfTwo(TextLimits.ceiling.text_size_slot_count_max));
    assert(2 * TextLimits.ceiling.glyph_cache_count_max < std.math.maxInt(u16));
}

pub const EntityLimits = struct {
    count_per_type_max: u32,

    pub const nano: EntityLimits = .{ .count_per_type_max = 16 };
    pub const small: EntityLimits = .{ .count_per_type_max = 64 };
    pub const standard: EntityLimits = .{ .count_per_type_max = 256 };
    pub const large: EntityLimits = .{ .count_per_type_max = 1_024 };
    pub const ceiling: EntityLimits = .{ .count_per_type_max = 4_096 };
};

pub const A11yLimits = struct {
    element_count_max: u32,
    announcement_polite_pending_max: u32,
    announcement_message_bytes_max: u32,
    value_bytes_max: u32,

    pub const nano: A11yLimits = .{
        .element_count_max = 128,
        .announcement_polite_pending_max = 3,
        .announcement_message_bytes_max = 128,
        .value_bytes_max = 1024,
    };
    pub const small: A11yLimits = .{
        .element_count_max = 512,
        .announcement_polite_pending_max = 7,
        .announcement_message_bytes_max = 128,
        .value_bytes_max = 4 * 1024,
    };
    pub const standard: A11yLimits = .{
        .element_count_max = 2_048,
        .announcement_polite_pending_max = 15,
        .announcement_message_bytes_max = 128,
        .value_bytes_max = 8 * 1024,
    };
    pub const large: A11yLimits = .{
        .element_count_max = 8_192,
        .announcement_polite_pending_max = 15,
        .announcement_message_bytes_max = 256,
        .value_bytes_max = 16 * 1024,
    };
    pub const ceiling: A11yLimits = .{
        .element_count_max = a11y_element_count_ceiling,
        .announcement_polite_pending_max = 63,
        .announcement_message_bytes_max = 256,
        .value_bytes_max = a11y_value_bytes_ceiling,
    };
};

pub const a11y_value_bytes_ceiling: u32 = 32 * 1024;

pub const a11y_element_count_ceiling: u32 = 16_384;

comptime {
    assert(a11y_element_count_ceiling < std.math.maxInt(u16));
    assert(2 * a11y_element_count_ceiling <= std.math.maxInt(u16));
    assert(a11y_value_bytes_ceiling <= std.math.maxInt(u16));
    const pending_ceiling = A11yLimits.ceiling.announcement_polite_pending_max + 1;
    assert(pending_ceiling + a11y_element_count_ceiling < std.math.maxInt(u16));
    assert(@as(u64, pending_ceiling) * A11yLimits.ceiling.announcement_message_bytes_max <=
        std.math.maxInt(u32));
}

/// The native menu bar's budget (macOS). Menus are declared at comptime in `gooey.App`'s
/// `menus`; the platform builds every native menu and item at init and keeps one handle per
/// item, so `item_count_max` sizes that storage. Every app also gets the framework's app
/// menu (`menu_app_item_count` items), so the budget must hold it.
pub const MenuLimits = struct {
    /// Menu-bar titles, submenus, items, and separators, the app menu's included.
    item_count_max: u32,
    /// The longest title of any one item, in UTF-8 bytes.
    title_bytes_max: u32,
    /// Nesting levels below the menu bar: an item in a menu-bar menu is at depth 1.
    depth_max: u32,

    pub const nano: MenuLimits = .{ .item_count_max = 32, .title_bytes_max = 64, .depth_max = 2 };
    pub const small: MenuLimits = .{
        .item_count_max = 64,
        .title_bytes_max = 64,
        .depth_max = 3,
    };
    pub const standard: MenuLimits = .{
        .item_count_max = 128,
        .title_bytes_max = 128,
        .depth_max = 3,
    };
    pub const large: MenuLimits = .{
        .item_count_max = 256,
        .title_bytes_max = 128,
        .depth_max = 4,
    };
    pub const ceiling: MenuLimits = .{
        .item_count_max = menu_item_count_ceiling,
        .title_bytes_max = 256,
        .depth_max = menu_depth_ceiling,
    };

    pub fn check(self: *const MenuLimits) ?Violation {
        if (checkCeilings(MenuLimits, .menu, self)) |violation| return violation;
        if (self.item_count_max < menu_app_item_count) {
            return .{
                .budget = .menu,
                .field = "item_count_max",
                .rule = .below_relationship,
                .value = self.item_count_max,
                .bound = menu_app_item_count,
            };
        }
        // Each level of nesting needs a submenu item above it; the ceilings already keep
        // depth_max below any item count that holds the app menu (asserted below).
        assert(self.depth_max < self.item_count_max);
        return null;
    }

    comptime {
        assert(nano.check() == null);
        assert(small.check() == null);
        assert(standard.check() == null);
        assert(large.check() == null);
        assert(ceiling.check() == null);
    }
};

/// Item indexes are `u16` in the platform's tags and the comptime table.
pub const menu_item_count_ceiling: u32 = 512;

pub const menu_depth_ceiling: u32 = 4;

/// The framework's app menu: its menu-bar title, About, Hide, Hide Others, Show All, Quit,
/// and two separators.
pub const menu_app_item_count: u32 = 8;

comptime {
    assert(menu_item_count_ceiling <= std.math.maxInt(u16));
    assert(menu_depth_ceiling <= std.math.maxInt(u8));
    assert(menu_app_item_count <= MenuLimits.nano.item_count_max);
    assert(menu_depth_ceiling < menu_app_item_count);
}

fn checkCeilings(comptime T: type, comptime budget: Violation.Budget, self: *const T) ?Violation {
    inline for (@typeInfo(T).@"struct".field_names) |field_name| {
        const value: u32 = @field(self, field_name);
        const bound: u32 = @field(T.ceiling, field_name);
        if (value == 0) {
            return .{
                .budget = budget,
                .field = field_name,
                .rule = .zero,
                .value = 0,
                .bound = 1,
            };
        }
        if (value > bound) {
            return .{
                .budget = budget,
                .field = field_name,
                .rule = .above_ceiling,
                .value = value,
                .bound = bound,
            };
        }
    }
    return null;
}

fn relationship(
    comptime budget: Violation.Budget,
    comptime field: []const u8,
    value: u32,
    bound: u32,
) Violation {
    return .{
        .budget = budget,
        .field = field,
        .rule = .above_relationship,
        .value = value,
        .bound = bound,
    };
}

comptime {
    @setEvalBranchQuota(6_000);
    for (ResourceLimits.profile_names) |name| {
        assert(@field(ResourceLimits, name).check() == null);
    }
    assert(BuildLimits.standard.component_depth_max == 64);
    assert(BuildLimits.ceiling.component_depth_max == 128);
}

pub const Violation = struct {
    budget: Budget,
    field: []const u8,
    rule: Rule,
    value: u32,
    bound: u32,

    pub const Budget = enum {
        paint,
        window,
        frame,
        atlas,
        build,
        records,
        retained,
        events,
        text,
        entities,
        a11y,
        menu,
        textures,
        media,
        openui,
    };
    pub const Rule = enum {
        zero,
        above_ceiling,
        below_relationship,
        above_relationship,
        below_text_field_handlers,
        not_multiple,
        not_power_of_two,
        duplicate,
        missing_regular,
        above_pinned_bytes,
        missing_nv12,
    };

    pub fn describe(comptime self: Violation) []const u8 {
        return switch (self.rule) {
            .zero => std.fmt.comptimePrint(
                "ResourceLimits.{t}.{s} must be at least 1, got 0",
                .{ self.budget, self.field },
            ),
            .above_ceiling => std.fmt.comptimePrint(
                "ResourceLimits.{t}.{s} = {d} exceeds the framework ceiling {d}",
                .{ self.budget, self.field, self.value, self.bound },
            ),
            .below_relationship => std.fmt.comptimePrint(
                "ResourceLimits.{t}.{s} = {d} is below the required minimum {d}",
                .{ self.budget, self.field, self.value, self.bound },
            ),
            .above_relationship => std.fmt.comptimePrint(
                "ResourceLimits.{t}.{s} = {d} exceeds {d}, set by a related budget",
                .{ self.budget, self.field, self.value, self.bound },
            ),
            .below_text_field_handlers => std.fmt.comptimePrint(
                "ResourceLimits.{t}.{s} = {d} is below {d}: every TextInput, TextArea, and " ++
                    "CodeEditor in ResourceLimits.text (input + area + editor count_max) " ++
                    "registers up to {d} handlers per frame; raise {s} or lower those counts",
                .{
                    self.budget,
                    self.field,
                    self.value,
                    self.bound,
                    text_field_handler_count_max,
                    self.field,
                },
            ),
            .not_multiple => std.fmt.comptimePrint(
                "ResourceLimits.{t}.{s} = {d} is not a multiple of {d}",
                .{ self.budget, self.field, self.value, self.bound },
            ),
            .not_power_of_two => std.fmt.comptimePrint(
                "ResourceLimits.{t}.{s} = {d} is not a power of two; use {d}",
                .{ self.budget, self.field, self.value, self.bound },
            ),
            .duplicate => std.fmt.comptimePrint(
                "ResourceLimits.{t}.{s} lists a font variant twice",
                .{ self.budget, self.field },
            ),
            .missing_regular => std.fmt.comptimePrint(
                "ResourceLimits.{t}.{s} lacks .regular, which supplies line metrics",
                .{ self.budget, self.field },
            ),
            .above_pinned_bytes => std.fmt.comptimePrint(
                "ResourceLimits.{t} can pin {d} MiB of GPU frames per window (slot_count_max " ++
                    "x (frame.in_flight_count + 1) x frame_width_max x frame_height_max x 4 " ++
                    "B), above the framework ceiling of {d} MiB",
                .{ self.budget, self.value, self.bound },
            ),
            .missing_nv12 => std.fmt.comptimePrint(
                "ResourceLimits.{t}.{s} lacks .nv12, which video players decode to",
                .{ self.budget, self.field },
            ),
        };
    }
};

pub const MAX_GLYPHS_PER_RUN: u32 = 1024;

pub const FontLimits = struct {
    variants: []const FontVariant,
    mono_variants: []const FontVariant = &.{},

    pub const standard: FontLimits = .{
        .variants = &.{ .regular, .medium, .semibold, .bold, .italic, .bold_italic },
    };

    pub const nano: FontLimits = .{ .variants = &.{.regular} };

    pub const embedded: FontLimits = .{ .variants = &.{ .regular, .bold } };

    pub const small: FontLimits = .{ .variants = &.{ .regular, .medium, .semibold, .bold } };

    pub const large: FontLimits = standard;

    pub const iphone_standard: FontLimits = standard;

    pub const video_4k: FontLimits = large;

    pub const genui: FontLimits = ceiling;

    pub const ceiling: FontLimits = .{ .variants = &all_variants };

    const all_variants: [FontVariant.count]FontVariant = blk: {
        var result: [FontVariant.count]FontVariant = undefined;
        for (&result, 0..) |*variant, index| variant.* = @fromBackingInt(@intCast(index));
        break :blk result;
    };

    pub fn check(self: *const FontLimits) ?Violation {
        if (checkVariants("fonts.variants", self.variants, 1)) |violation| return violation;
        return checkVariants("fonts.mono_variants", self.mono_variants, 0);
    }

    fn checkVariants(
        comptime field: []const u8,
        variants: []const FontVariant,
        comptime count_min: u32,
    ) ?Violation {
        const count: u32 = @intCast(@min(variants.len, std.math.maxInt(u32)));
        if (count < count_min) return fontViolation(field, .zero, count, count_min);
        if (count > FontVariant.count) {
            return fontViolation(field, .above_ceiling, count, FontVariant.count);
        }
        if (count == 0) return null;
        if (hasDuplicate(variants)) return fontViolation(field, .duplicate, count, count - 1);
        for (variants) |variant| {
            if (variant == .regular) return null;
        }
        return fontViolation(field, .missing_regular, count, count);
    }

    fn fontViolation(
        comptime field: []const u8,
        rule: Violation.Rule,
        value: u32,
        bound: u32,
    ) Violation {
        assert(rule != .not_multiple);
        assert(rule != .not_power_of_two);
        return .{ .budget = .text, .field = field, .rule = rule, .value = value, .bound = bound };
    }

    fn hasDuplicate(variants: []const FontVariant) bool {
        assert(variants.len <= FontVariant.count);
        var seen: [FontVariant.count]bool = @splat(false);
        for (variants) |variant| {
            if (seen[@backingInt(variant)]) return true;
            seen[@backingInt(variant)] = true;
        }
        return false;
    }

    comptime {
        assert(nano.check() == null);
        assert(small.check() == null);
        assert(standard.check() == null);
        assert(large.check() == null);
        assert(ceiling.check() == null);
    }
};

pub const MAX_PATH_VERTICES: u32 = 512;

pub const MAX_PATH_TRIANGLES: u32 = MAX_PATH_VERTICES - 2;

pub const MAX_PATH_INDICES: u32 = MAX_PATH_TRIANGLES * 3;

pub const MAX_STROKE_INPUT: u32 = 512;

pub const MAX_STROKE_OUTPUT: u32 = 1024;

pub const ROUND_SEGMENTS: u32 = 8;

pub const MAX_STROKE_TRIANGLES: u32 = MAX_STROKE_OUTPUT;

pub const MAX_STROKE_INDICES: u32 = MAX_STROKE_TRIANGLES * 3;

pub const MAX_LINE_WIDTH: f32 = 1000.0;

pub const MAX_POINT_RADIUS: f32 = 1000.0;

comptime {
    std.debug.assert(MAX_GLYPHS_PER_FRAME >= MAX_GLYPHS_PER_RUN);
    std.debug.assert(MAX_CLIP_STACK_DEPTH <= 64);

    std.debug.assert(MAX_PATHS_PER_FRAME >= 1024);

    std.debug.assert(MAX_PATH_TRIANGLES == MAX_PATH_VERTICES - 2);
    std.debug.assert(MAX_PATH_INDICES == MAX_PATH_TRIANGLES * 3);

    std.debug.assert(MAX_STROKE_OUTPUT >= MAX_STROKE_INPUT);
    std.debug.assert(MAX_STROKE_TRIANGLES == MAX_STROKE_OUTPUT);
    std.debug.assert(MAX_STROKE_INDICES == MAX_STROKE_TRIANGLES * 3);
    std.debug.assert(ROUND_SEGMENTS >= 4);
}

test "limit relationships" {
    try std.testing.expectEqual(MAX_PATH_TRIANGLES, MAX_PATH_VERTICES - 2);
    try std.testing.expectEqual(MAX_PATH_INDICES, MAX_PATH_TRIANGLES * 3);
}

// Goal: the largest iPhone draws at its native 3x scale upright and on its side, one
// pixel more on either side does not fit, and every budget but the window is `standard`'s.
test "iphone_standard holds the largest iPhone at 3x in both orientations" {
    const window = ResourceLimits.iphone_standard.window;
    const upright = [2]u32{ 440 * 3, 956 * 3 };
    for ([_][2]u32{ upright, .{ upright[1], upright[0] } }) |size| {
        try std.testing.expect(size[0] <= window.framebuffer_width_max);
        try std.testing.expect(size[1] <= window.framebuffer_height_max);
    }
    try std.testing.expect(upright[1] + 1 > window.framebuffer_width_max);
    try std.testing.expect(upright[1] + 1 > window.framebuffer_height_max);
    // The standard profile is what clamped a portrait iPhone below 3x.
    try std.testing.expect(upright[1] > ResourceLimits.standard.window.framebuffer_height_max);
    var rest = ResourceLimits.iphone_standard;
    rest.window = ResourceLimits.standard.window;
    try std.testing.expect(std.meta.eql(rest, ResourceLimits.standard));
}

test "named profiles are valid and ordered" {
    inline for (ResourceLimits.profile_names) |name| {
        try std.testing.expect(@field(ResourceLimits, name).check() == null);
        try std.testing.expect(@field(FontLimits, name).check() == null);
    }
    const rungs = ResourceLimits.rung_names;
    inline for (rungs[0 .. rungs.len - 1], rungs[1..]) |lower_name, upper_name| {
        const lower = @field(ResourceLimits, lower_name);
        const upper = @field(ResourceLimits, upper_name);
        inline for (.{ "paint", "window", "frame", "atlas" }) |budget| {
            const Budget = @TypeOf(@field(lower, budget));
            inline for (@typeInfo(Budget).@"struct".field_names) |field_name| {
                const lower_value = @field(@field(lower, budget), field_name);
                const upper_value = @field(@field(upper, budget), field_name);
                try std.testing.expect(lower_value <= upper_value);
            }
        }
        const lower_faces = @field(FontLimits, lower_name).variants.len;
        try std.testing.expect(lower_faces <= @field(FontLimits, upper_name).variants.len);
    }
    try std.testing.expectEqual(@as(u32, 2), ResourceLimits.small.frame.in_flight_count);
    try std.testing.expectEqual(@as(u32, 3), ResourceLimits.standard.frame.in_flight_count);
    try std.testing.expectEqual(@as(usize, 1), FontLimits.nano.variants.len);
    try std.testing.expectEqual(@as(usize, 4), FontLimits.small.variants.len);
}

test "the embedded profile fits board panels and stages its largest image in one frame" {
    const embedded = ResourceLimits.embedded;
    try std.testing.expect(embedded.check() == null);
    try std.testing.expect(embedded.window.framebuffer_width_max >= 1024);
    try std.testing.expect(embedded.window.framebuffer_height_max >= 600);
    try std.testing.expect(embedded.window.framebuffer_width_max < 1920);
    const side = embedded.atlas.image_size;
    try std.testing.expect(side * side * 4 <= embedded.atlas.upload_bytes_frame_max);
    try std.testing.expect((side + 1) * (side + 1) * 4 > embedded.atlas.upload_bytes_frame_max);
    try std.testing.expect(side * side * 4 <= embedded.atlas.image_decode_bytes_max);
    try std.testing.expectEqual(@as(usize, 2), embedded.text.fonts.variants.len);
    try std.testing.expectEqual(FontVariant.regular, embedded.text.fonts.variants[0]);
    try std.testing.expect(embedded.window.framebuffer_width_max <
        ResourceLimits.nano.window.framebuffer_width_max);
    try std.testing.expect(embedded.atlas.image_size > ResourceLimits.nano.atlas.image_size);
}

test "check holds every queue to the largest input burst" {
    var limits = ResourceLimits.nano;
    limits.events.queue_count_max = input_burst_count_max;
    try std.testing.expectEqual(@as(?Violation, null), limits.check());
    limits.events.queue_count_max = input_burst_count_max - 1;
    const violation = limits.check().?;
    try std.testing.expectEqual(Violation.Budget.events, violation.budget);
    try std.testing.expectEqualStrings("queue_count_max", violation.field);
    try std.testing.expectEqual(Violation.Rule.below_relationship, violation.rule);
    try std.testing.expectEqual(input_burst_count_max - 1, violation.value);
    try std.testing.expectEqual(input_burst_count_max, violation.bound);
}

test "check reports each negative case precisely" {
    var limits = ResourceLimits.standard;
    limits.paint.svg_count_frame_max = 0;
    const zero = limits.check().?;
    try std.testing.expectEqual(Violation.Rule.zero, zero.rule);
    try std.testing.expectEqualStrings("svg_count_frame_max", zero.field);

    limits = ResourceLimits.standard;
    limits.paint.quad_count_frame_max = MAX_QUADS_PER_FRAME + 1;
    const above = limits.check().?;
    try std.testing.expectEqual(Violation.Rule.above_ceiling, above.rule);
    try std.testing.expectEqual(MAX_QUADS_PER_FRAME, above.bound);

    limits.paint.quad_count_frame_max = MAX_QUADS_PER_FRAME;
    try std.testing.expect(limits.check() == null);

    limits = ResourceLimits.standard;
    limits.paint.glyph_count_frame_max = MAX_GLYPHS_PER_RUN - 1;
    const below = limits.check().?;
    try std.testing.expectEqual(Violation.Rule.below_relationship, below.rule);
    limits.paint.glyph_count_frame_max = MAX_GLYPHS_PER_RUN;
    try std.testing.expect(limits.check() == null);

    limits = ResourceLimits.standard;
    limits.paint.clip_depth_max = MAX_CLIP_STACK_DEPTH + 1;
    try std.testing.expectEqualStrings("clip_depth_max", limits.check().?.field);
    inline for (.{
        "path_vertex_count_frame_max",
        "polyline_point_count_frame_max",
        "point_count_frame_max",
    }) |field| {
        limits = ResourceLimits.standard;
        @field(limits.paint, field) = 0;
        try std.testing.expectEqual(Violation.Rule.zero, limits.check().?.rule);
        try std.testing.expectEqualStrings(field, limits.check().?.field);
        @field(limits.paint, field) = @field(PaintLimits.ceiling, field);
        try std.testing.expect(limits.check() == null);
        @field(limits.paint, field) += 1;
        try std.testing.expectEqual(Violation.Rule.above_ceiling, limits.check().?.rule);
        try std.testing.expectEqualStrings(field, limits.check().?.field);
    }

    limits = ResourceLimits.standard;
    limits.frame.in_flight_count = MIN_FRAMES_IN_FLIGHT - 1;
    try std.testing.expectEqual(Violation.Budget.frame, limits.check().?.budget);
    try std.testing.expectEqual(Violation.Rule.below_relationship, limits.check().?.rule);
    limits.frame.in_flight_count = MIN_FRAMES_IN_FLIGHT;
    try std.testing.expect(limits.check() == null);
    limits.frame.in_flight_count = MAX_FRAMES_IN_FLIGHT;
    try std.testing.expect(limits.check() == null);
    limits.frame.in_flight_count = MAX_FRAMES_IN_FLIGHT + 1;
    try std.testing.expectEqual(Violation.Rule.above_ceiling, limits.check().?.rule);
    try std.testing.expectEqualStrings("in_flight_count", limits.check().?.field);

    inline for (.{ "framebuffer_width_max", "framebuffer_height_max" }) |field| {
        limits = ResourceLimits.standard;
        @field(limits.window, field) = 0;
        try std.testing.expectEqual(Violation.Budget.window, limits.check().?.budget);
        try std.testing.expectEqual(Violation.Rule.zero, limits.check().?.rule);
        try std.testing.expectEqualStrings(field, limits.check().?.field);
        @field(limits.window, field) = @field(WindowLimits.ceiling, field);
        try std.testing.expect(limits.check() == null);
        @field(limits.window, field) += 1;
        try std.testing.expectEqual(Violation.Rule.above_ceiling, limits.check().?.rule);
        try std.testing.expectEqualStrings(field, limits.check().?.field);
    }

    limits = ResourceLimits.standard;
    const item_bytes_max = limits.atlas.itemUploadBytesMax();
    try std.testing.expectEqual(@as(u32, 258 * 258 * 4), item_bytes_max);
    limits.atlas.upload_bytes_frame_max = item_bytes_max - 1;
    try std.testing.expectEqual(Violation.Budget.atlas, limits.check().?.budget);
    try std.testing.expectEqual(Violation.Rule.below_relationship, limits.check().?.rule);
    limits.atlas.upload_bytes_frame_max = item_bytes_max;
    try std.testing.expect(limits.check() == null);
    limits.atlas.upload_bytes_frame_max = MAX_ATLAS_UPLOAD_BYTES_PER_FRAME;
    try std.testing.expect(limits.check() == null);
    limits.atlas.upload_bytes_frame_max += 1;
    try std.testing.expectEqual(Violation.Rule.above_ceiling, limits.check().?.rule);

    limits = ResourceLimits.large;
    limits.paint.quad_count_frame_max = PaintLimits.ceiling.quad_count_frame_max;
    inline for (.{
        "path_vertex_count_frame_max",
        "polyline_point_count_frame_max",
        "point_count_frame_max",
    }) |field| {
        @field(limits.paint, field) = @field(PaintLimits.standard, field);
    }
    try std.testing.expect(limits.check() == null);
    limits.paint.quad_count_frame_max += 1;
    try std.testing.expectEqual(Violation.Rule.above_ceiling, limits.check().?.rule);
    try std.testing.expectEqualStrings("quad_count_frame_max", limits.check().?.field);
}

test "check bounds each a11y field by its ceiling and its relationships" {
    inline for (.{
        "element_count_max",
        "announcement_polite_pending_max",
        "announcement_message_bytes_max",
        "value_bytes_max",
    }) |field| {
        var limits = ResourceLimits.ceiling;
        try std.testing.expect(limits.check() == null);
        const field_ceiling = @field(A11yLimits.ceiling, field);
        @field(limits.a11y, field) = 0;
        try std.testing.expectEqual(Violation.Rule.zero, limits.check().?.rule);
        try std.testing.expectEqualStrings(field, limits.check().?.field);
        @field(limits.a11y, field) = field_ceiling + 1;
        const above = limits.check().?;
        try std.testing.expectEqual(Violation.Budget.a11y, above.budget);
        try std.testing.expectEqualStrings(field, above.field);
        try std.testing.expectEqual(Violation.Rule.above_ceiling, above.rule);
        try std.testing.expectEqual(field_ceiling, above.bound);
    }

    // Each link span adds one node, so nodes may exceed elements by the span budget.
    var limits = ResourceLimits.nano;
    const node_bound = limits.build.element_count_frame_max + limits.build.span_count_frame_max;
    limits.a11y.element_count_max = node_bound;
    try std.testing.expect(limits.check() == null);
    limits.a11y.element_count_max += 1;
    const nodes = limits.check().?;
    try std.testing.expectEqualStrings("element_count_max", nodes.field);
    try std.testing.expectEqual(Violation.Rule.above_relationship, nodes.rule);
    try std.testing.expectEqual(node_bound, nodes.bound);

    limits = ResourceLimits.nano;
    limits.a11y.value_bytes_max = limits.build.text_bytes_frame_max;
    try std.testing.expect(limits.check() == null);
    limits.a11y.value_bytes_max += 1;
    const value = limits.check().?;
    try std.testing.expectEqualStrings("value_bytes_max", value.field);
    try std.testing.expectEqual(Violation.Rule.above_relationship, value.rule);
    try std.testing.expectEqual(limits.build.text_bytes_frame_max, value.bound);
}

test "check bounds the menu budget by its ceilings, the app menu, and the item count" {
    // Each field fails at zero and one past its ceiling; the item count must hold the
    // framework's app menu exactly, and nesting may not outrun the items that open it.
    inline for (.{ "item_count_max", "title_bytes_max", "depth_max" }) |field| {
        var limits = ResourceLimits.ceiling;
        try std.testing.expect(limits.check() == null);
        @field(limits.menu, field) = 0;
        try std.testing.expectEqual(Violation.Rule.zero, limits.check().?.rule);
        @field(limits.menu, field) = @field(MenuLimits.ceiling, field) + 1;
        const above = limits.check().?;
        try std.testing.expectEqual(Violation.Budget.menu, above.budget);
        try std.testing.expectEqualStrings(field, above.field);
        try std.testing.expectEqual(Violation.Rule.above_ceiling, above.rule);
    }
    var limits = ResourceLimits.nano;
    limits.menu.item_count_max = menu_app_item_count;
    try std.testing.expect(limits.check() == null);
    limits.menu.item_count_max = menu_app_item_count - 1;
    const short = limits.check().?;
    try std.testing.expectEqualStrings("item_count_max", short.field);
    try std.testing.expectEqual(Violation.Rule.below_relationship, short.rule);
    try std.testing.expectEqual(menu_app_item_count, short.bound);
}

test "check bounds each text cache field by its ceiling and its relationships" {
    inline for (.{
        "glyph_cache_count_max",
        "shaped_run_count_max",
        "measure_slot_count_max",
        "text_size_slot_count_max",
        "preedit_bytes_max",
    }) |field| {
        var limits = ResourceLimits.ceiling;
        try std.testing.expect(limits.check() == null);
        const field_ceiling = @field(TextLimits.ceiling, field);
        @field(limits.text, field) = 0;
        try std.testing.expectEqual(Violation.Rule.zero, limits.check().?.rule);
        try std.testing.expectEqualStrings(field, limits.check().?.field);
        @field(limits.text, field) = field_ceiling + 1;
        const above = limits.check().?;
        try std.testing.expectEqual(Violation.Budget.text, above.budget);
        try std.testing.expectEqualStrings(field, above.field);
        try std.testing.expectEqual(Violation.Rule.above_ceiling, above.rule);
        try std.testing.expectEqual(field_ceiling, above.bound);
    }

    var limits = ResourceLimits.nano;
    inline for (.{ "measure_slot_count_max", "text_size_slot_count_max" }) |field| {
        limits = ResourceLimits.nano;
        @field(limits.text, field) = 16;
        try std.testing.expect(limits.check() == null);
        @field(limits.text, field) = measure_probe_count;
        const window = limits.check().?;
        try std.testing.expectEqualStrings(field, window.field);
        try std.testing.expectEqual(Violation.Rule.below_relationship, window.rule);
        try std.testing.expectEqual(measure_probe_count + 1, window.bound);
        @field(limits.text, field) = measure_probe_count + 1;
        const odd = limits.check().?;
        try std.testing.expectEqualStrings(field, odd.field);
        try std.testing.expectEqual(Violation.Rule.not_power_of_two, odd.rule);
        try std.testing.expectEqual(@as(u32, 16), odd.bound);
    }

    limits = ResourceLimits.nano;
    limits.events.text_bytes_max = 2 * 1024;
    limits.text.preedit_bytes_max = limits.events.text_bytes_max;
    try std.testing.expect(limits.check() == null);
    limits.text.preedit_bytes_max += 1;
    const preedit = limits.check().?;
    try std.testing.expectEqualStrings("preedit_bytes_max", preedit.field);
    try std.testing.expectEqual(Violation.Rule.above_relationship, preedit.rule);
    try std.testing.expectEqual(limits.events.text_bytes_max, preedit.bound);
}

test "check bounds the window count by its ceiling and every window's open atlas frame" {
    // Exactly the ceiling passes and one more fails; a second window doubles the SVG and
    // image caches' open-frame bound, so a budget sized for one window stops passing.
    var limits = ResourceLimits.standard;
    limits.window.count_max = 0;
    try std.testing.expectEqual(Violation.Rule.zero, limits.check().?.rule);
    limits.window.count_max = window_count_ceiling + 1;
    const above = limits.check().?;
    try std.testing.expectEqual(Violation.Budget.window, above.budget);
    try std.testing.expectEqualStrings("count_max", above.field);
    try std.testing.expectEqual(Violation.Rule.above_ceiling, above.rule);
    try std.testing.expectEqual(window_count_ceiling, above.bound);

    limits = ResourceLimits.standard;
    limits.atlas.svg_entry_count_max = limits.paint.svg_count_frame_max;
    limits.atlas.image_entry_count_max = 2 * limits.paint.image_count_frame_max;
    try std.testing.expect(limits.check() == null);
    limits.window.count_max = 2;
    const svg = limits.check().?;
    try std.testing.expectEqualStrings("svg_entry_count_max", svg.field);
    try std.testing.expectEqual(2 * limits.paint.svg_count_frame_max, svg.bound);
    limits.atlas.svg_entry_count_max = 2 * limits.paint.svg_count_frame_max;
    try std.testing.expect(limits.check() == null);
    limits.window.count_max = 3;
    try std.testing.expectEqualStrings("svg_entry_count_max", limits.check().?.field);
}

test "check bounds each atlas cache field by its ceiling and its relationships" {
    inline for (.{
        "svg_entry_count_max",
        "svg_rasterization_count_frame_max",
        "image_entry_count_max",
        "image_path_bytes_max",
    }) |field| {
        var limits = ResourceLimits.ceiling;
        try std.testing.expect(limits.check() == null);
        const field_ceiling = @field(AtlasLimits.ceiling, field);
        @field(limits.atlas, field) = 0;
        try std.testing.expectEqual(Violation.Rule.zero, limits.check().?.rule);
        try std.testing.expectEqualStrings(field, limits.check().?.field);
        @field(limits.atlas, field) = field_ceiling + 1;
        const above = limits.check().?;
        try std.testing.expectEqual(Violation.Budget.atlas, above.budget);
        try std.testing.expectEqualStrings(field, above.field);
        try std.testing.expectEqual(Violation.Rule.above_ceiling, above.rule);
        try std.testing.expectEqual(field_ceiling, above.bound);
    }

    var limits = ResourceLimits.small;
    const icons_open = atlas_open_frame_count_max * limits.paint.svg_count_frame_max;
    limits.atlas.svg_entry_count_max = icons_open;
    try std.testing.expect(limits.check() == null);
    limits.atlas.svg_entry_count_max -= 1;
    const icons = limits.check().?;
    try std.testing.expectEqualStrings("svg_entry_count_max", icons.field);
    try std.testing.expectEqual(Violation.Rule.below_relationship, icons.rule);
    try std.testing.expectEqual(limits.paint.svg_count_frame_max, icons.bound);

    limits = ResourceLimits.small;
    limits.atlas.image_entry_count_max = limits.paint.image_count_frame_max;
    try std.testing.expect(limits.check() == null);
    limits.atlas.image_entry_count_max -= 1;
    const images = limits.check().?;
    try std.testing.expectEqualStrings("image_entry_count_max", images.field);
    try std.testing.expectEqual(Violation.Rule.below_relationship, images.rule);
    try std.testing.expectEqual(limits.paint.image_count_frame_max, images.bound);

    limits = ResourceLimits.small;
    limits.paint.image_count_frame_max = 1;
    limits.atlas.image_entry_count_max = limits.atlas.image_request_count_max;
    try std.testing.expect(limits.check() == null);
    limits.atlas.image_entry_count_max -= 1;
    const requests = limits.check().?;
    try std.testing.expectEqualStrings("image_entry_count_max", requests.field);
    try std.testing.expectEqual(limits.atlas.image_request_count_max, requests.bound);

    limits = ResourceLimits.small;
    limits.paint.svg_count_frame_max = 16;
    limits.atlas.svg_entry_count_max = 32;
    limits.atlas.svg_rasterization_count_frame_max = limits.atlas.svg_entry_count_max;
    try std.testing.expect(limits.check() == null);
    limits.atlas.svg_rasterization_count_frame_max += 1;
    const work = limits.check().?;
    try std.testing.expectEqualStrings("svg_rasterization_count_frame_max", work.field);
    try std.testing.expectEqual(Violation.Rule.above_relationship, work.rule);
    try std.testing.expectEqual(limits.atlas.svg_entry_count_max, work.bound);
}

test "check bounds dialog_count_max by its ceiling and the completion ring" {
    var limits = ResourceLimits.ceiling;
    limits.events.dialog_count_max = 0;
    try std.testing.expectEqual(Violation.Rule.zero, limits.check().?.rule);
    try std.testing.expectEqualStrings("dialog_count_max", limits.check().?.field);
    limits.events.dialog_count_max = EventLimits.ceiling.dialog_count_max;
    try std.testing.expect(limits.check() == null);
    limits.events.dialog_count_max += 1;
    const above = limits.check().?;
    try std.testing.expectEqual(Violation.Budget.events, above.budget);
    try std.testing.expectEqual(Violation.Rule.above_ceiling, above.rule);
    try std.testing.expectEqual(EventLimits.ceiling.dialog_count_max, above.bound);

    limits = ResourceLimits.nano;
    limits.events.dialog_count_max = 5;
    try std.testing.expect(limits.check() == null);
    limits.events.dialog_count_max += 1;
    const ring = limits.check().?;
    try std.testing.expectEqualStrings("completion_count_max", ring.field);
    try std.testing.expectEqual(Violation.Rule.below_relationship, ring.rule);
    try std.testing.expectEqual(@as(u32, 17), ring.bound);
}

test "check bounds the job fields by their ceilings and the completion ring" {
    inline for (.{
        "job_count_max",
        "job_input_bytes_max",
        "job_result_count_max",
        "job_result_bytes_max",
    }) |name| {
        var limits = ResourceLimits.ceiling;
        @field(limits.events, name) = 0;
        try std.testing.expectEqualStrings(name, limits.check().?.field);
        @field(limits.events, name) = @field(EventLimits.ceiling, name);
        try std.testing.expect(limits.check() == null);
        @field(limits.events, name) += 1;
        const above = limits.check().?;
        try std.testing.expectEqualStrings(name, above.field);
        try std.testing.expectEqual(Violation.Rule.above_ceiling, above.rule);
    }
    var limits = ResourceLimits.nano;
    const room = limits.events.completion_count_max - limits.events.dialog_count_max -
        image_decode_outstanding_max - limits.events.job_count_max;
    limits.events.job_result_count_max = room;
    try std.testing.expect(limits.check() == null);
    limits.events.job_result_count_max += 1;
    const ring = limits.check().?;
    try std.testing.expectEqualStrings("completion_count_max", ring.field);
    try std.testing.expectEqual(limits.events.completion_count_max + 1, ring.bound);
}

test "check bounds spans by their ceiling and the frame's text bytes" {
    // Every span holds at least one byte, so a frame cannot use more spans than text bytes.
    var limits = ResourceLimits.nano;
    limits.build.span_count_frame_max = 0;
    try std.testing.expectEqual(Violation.Rule.zero, limits.check().?.rule);
    limits.build.span_count_frame_max = limits.build.text_bytes_frame_max;
    try std.testing.expect(limits.check() == null);
    limits.build.span_count_frame_max += 1;
    const spans = limits.check().?;
    try std.testing.expectEqualStrings("span_count_frame_max", spans.field);
    try std.testing.expectEqual(Violation.Rule.above_relationship, spans.rule);
    try std.testing.expectEqual(limits.build.text_bytes_frame_max, spans.bound);

    limits = ResourceLimits.ceiling;
    limits.build.span_count_frame_max = span_count_ceiling + 1;
    try std.testing.expectEqual(Violation.Rule.above_ceiling, limits.check().?.rule);
}

test "check bounds box depth and layers by their ceilings and the element count" {
    var limits = ResourceLimits.standard;
    limits.build.box_depth_max = 0;
    try std.testing.expectEqual(Violation.Rule.zero, limits.check().?.rule);
    try std.testing.expectEqualStrings("box_depth_max", limits.check().?.field);
    limits.build.box_depth_max = box_depth_ceiling;
    try std.testing.expect(limits.check() == null);
    limits.build.box_depth_max = box_depth_ceiling + 1;
    try std.testing.expectEqual(Violation.Rule.above_ceiling, limits.check().?.rule);
    try std.testing.expectEqual(box_depth_ceiling, limits.check().?.bound);

    limits = ResourceLimits.nano;
    limits.build.element_count_frame_max = 100;
    limits.build.key_count_frame_max = 100;
    limits.records.hit_record_count_frame_max = 100;
    limits.records.handler_count_frame_max = 100;
    limits.a11y.element_count_max = 100;
    limits.build.box_depth_max = 100;
    try std.testing.expect(limits.check() == null);
    limits.build.box_depth_max = 101;
    const depth = limits.check().?;
    try std.testing.expectEqual(Violation.Budget.build, depth.budget);
    try std.testing.expectEqualStrings("box_depth_max", depth.field);
    try std.testing.expectEqual(Violation.Rule.above_relationship, depth.rule);
    try std.testing.expectEqual(@as(u32, 100), depth.bound);

    limits.build.box_depth_max = 64;
    limits.build.layer_count_frame_max = 100;
    try std.testing.expect(limits.check() == null);
    limits.build.layer_count_frame_max = 101;
    const layers = limits.check().?;
    try std.testing.expectEqualStrings("layer_count_frame_max", layers.field);
    try std.testing.expectEqual(Violation.Rule.above_relationship, layers.rule);
    try std.testing.expectEqual(@as(u32, 100), layers.bound);

    limits = ResourceLimits.ceiling;
    try std.testing.expect(limits.check() == null);
    try std.testing.expectEqual(element_count_frame_ceiling, limits.build.element_count_frame_max);
    limits.build.element_count_frame_max += 1;
    try std.testing.expectEqual(Violation.Rule.above_ceiling, limits.check().?.rule);
    try std.testing.expectEqualStrings("element_count_frame_max", limits.check().?.field);
}

test "check holds the handler budget to nine per text field" {
    var limits = ResourceLimits.standard;
    try std.testing.expectEqual(@as(u32, 68 * 9), limits.textFieldHandlerCount());
    limits.text.editor.count_max = 2;
    const fields_handlers = limits.textFieldHandlerCount();
    try std.testing.expectEqual(@as(u32, 70 * 9), fields_handlers);
    limits.records.handler_count_frame_max = fields_handlers;
    try std.testing.expect(limits.check() == null);
    limits.records.handler_count_frame_max = fields_handlers - 1;
    const violation = limits.check().?;
    try std.testing.expectEqual(Violation.Budget.records, violation.budget);
    try std.testing.expectEqualStrings("handler_count_frame_max", violation.field);
    try std.testing.expectEqual(Violation.Rule.below_text_field_handlers, violation.rule);
    try std.testing.expectEqual(fields_handlers - 1, violation.value);
    try std.testing.expectEqual(fields_handlers, violation.bound);
    limits.records.handler_count_frame_max = fields_handlers;
    limits.text.input.count_max += 1;
    try std.testing.expectEqual(Violation.Rule.below_text_field_handlers, limits.check().?.rule);
    inline for (ResourceLimits.profile_names) |name| {
        const profile = @field(ResourceLimits, name);
        const handlers = profile.records.handler_count_frame_max;
        try std.testing.expect(profile.textFieldHandlerCount() <= handlers);
    }
}

test "derived budget quantities" {
    const paint = PaintLimits.standard;
    try std.testing.expectEqual(@as(u32, 4_608), packed_frame.quadCapacity(&paint));
    try std.testing.expectEqual(@as(u32, 272), packed_frame.quadCapacity(&PaintLimits.nano));
    const rungs = ResourceLimits.rung_names;
    inline for (rungs[0 .. rungs.len - 1], rungs[1..]) |lower_name, upper_name| {
        const lower_bytes = @field(PaintLimits, lower_name).paintBytes();
        try std.testing.expect(lower_bytes < @field(PaintLimits, upper_name).paintBytes());
    }
    const nano_custom_bytes = 64 * 48 + 2 * 64 * 64;
    const nano_bytes = 272 * 96 + 1_044 * 96 + 24 * 32 + 341 * 4 + 1_537 * 20 + 2 * 3_072 * 8 +
        nano_custom_bytes;
    try std.testing.expectEqual(@as(u64, nano_bytes), PaintLimits.nano.paintBytes());
    try std.testing.expect(PaintLimits.small.paintBytes() < 1_186 * 1024);
    try std.testing.expect(paint.paintBytes() < 3_070 * 1024);
    try std.testing.expect(PaintLimits.large.paintBytes() < 35 * 1024 * 1024);

    const run_bytes = 1_024 * @sizeOf(ShapedGlyph);
    const nano_dialog = 2 * 2_048 + 16 * @sizeOf([]const u8);
    const nano_scratch = textScratchBytes(&EventLimits.nano);
    try std.testing.expectEqual(@as(u32, 4 * run_bytes + nano_dialog), nano_scratch);
    try std.testing.expect(nano_scratch < textScratchBytes(&EventLimits.large));
    try std.testing.expect(textScratchBytes(&EventLimits.ceiling) < 512 * 1024);
}

test "text.fonts reports each broken face set under its own field" {
    var limits = ResourceLimits.nano;
    limits.text.fonts = .{ .variants = &.{.regular}, .mono_variants = &.{ .regular, .bold } };
    try std.testing.expect(limits.check() == null);
    limits.text.fonts = FontLimits.ceiling;
    try std.testing.expect(limits.check() == null);
    try std.testing.expectEqual(@as(usize, FontVariant.count), FontLimits.ceiling.variants.len);

    const Case = struct { fonts: FontLimits, field: []const u8, rule: Violation.Rule };
    const cases = [_]Case{
        .{ .fonts = .{ .variants = &.{} }, .field = "fonts.variants", .rule = .zero },
        .{
            .fonts = .{ .variants = &.{ .regular, .regular } },
            .field = "fonts.variants",
            .rule = .duplicate,
        },
        .{
            .fonts = .{ .variants = &.{.bold} },
            .field = "fonts.variants",
            .rule = .missing_regular,
        },
        .{
            .fonts = .{ .variants = &.{.regular}, .mono_variants = &.{ .regular, .regular } },
            .field = "fonts.mono_variants",
            .rule = .duplicate,
        },
        .{
            .fonts = .{ .variants = &.{.regular}, .mono_variants = &.{.bold} },
            .field = "fonts.mono_variants",
            .rule = .missing_regular,
        },
    };
    inline for (cases) |case| {
        limits.text.fonts = case.fonts;
        const violation = limits.check().?;
        try std.testing.expectEqual(Violation.Budget.text, violation.budget);
        try std.testing.expectEqualStrings(case.field, violation.field);
        try std.testing.expectEqual(case.rule, violation.rule);
    }
    const too_many = FontLimits.all_variants ++ [_]FontVariant{.regular};
    limits.text.fonts = .{ .variants = too_many[0..] };
    try std.testing.expectEqual(Violation.Rule.above_ceiling, limits.check().?.rule);
    try std.testing.expectEqual(@as(u32, FontVariant.count), limits.check().?.bound);
    inline for (ResourceLimits.profile_names) |name| {
        const fonts = @field(ResourceLimits, name).text.fonts;
        try std.testing.expectEqual(@as(usize, 0), fonts.mono_variants.len);
        try std.testing.expectEqual(@field(FontLimits, name).variants.len, fonts.variants.len);
    }
}

test "check lets link spans raise hits, handlers, and keys past the element budget" {
    // A link span adds a hit record per line it covers, one handler, and a key when keyed,
    // so each pool may exceed its element bound by the span budget and no further.
    var limits = ResourceLimits.nano;
    const elements = limits.build.element_count_frame_max;
    const spans = limits.build.span_count_frame_max;
    const hits = elements + spans + limits.paint.glyph_count_frame_max;
    const handlers = elements * handler_count_element_max + spans;
    const keys = elements + spans;
    limits.records.hit_record_count_frame_max = hits;
    limits.records.handler_count_frame_max = handlers;
    limits.build.key_count_frame_max = keys;
    try std.testing.expect(limits.check() == null);
    const Case = struct { field: []const u8, bound: u32 };
    const cases = [_]Case{
        .{ .field = "hit_record_count_frame_max", .bound = hits },
        .{ .field = "handler_count_frame_max", .bound = handlers },
        .{ .field = "key_count_frame_max", .bound = keys },
    };
    for (cases, 0..) |case, index| {
        var over = limits;
        switch (index) {
            0 => over.records.hit_record_count_frame_max += 1,
            1 => over.records.handler_count_frame_max += 1,
            else => over.build.key_count_frame_max += 1,
        }
        const violation = over.check().?;
        try std.testing.expectEqualStrings(case.field, violation.field);
        try std.testing.expectEqual(Violation.Rule.above_relationship, violation.rule);
        try std.testing.expectEqual(case.bound, violation.bound);
    }
}

test "only the 4K video profile opts into texture slots and players" {
    inline for (ResourceLimits.profile_names) |name| {
        if (comptime std.mem.eql(u8, name, "video_4k")) continue;
        const profile = @field(ResourceLimits, name);
        try std.testing.expectEqual(@as(u32, 0), profile.textures.slot_count_max);
        try std.testing.expectEqual(@as(u32, 0), profile.media.video_player_count_max);
        try std.testing.expectEqual(@as(u64, 0), profile.textures.pinnedBytes(2));
    }
    const profile = ResourceLimits.video_4k;
    try std.testing.expectEqual(@as(u32, 1), profile.textures.slot_count_max);
    try std.testing.expectEqual(@as(u32, 1), profile.media.video_player_count_max);
    try std.testing.expectEqual(@as(u32, 4096), profile.textures.frame_width_max);
    try std.testing.expectEqual(@as(u32, 2160), profile.textures.frame_height_max);
    const pinned_bytes = profile.textures.pinnedBytes(profile.frame.in_flight_count);
    try std.testing.expectEqual(@as(u64, 135 * 1024 * 1024), pinned_bytes);
}

test "texture slots and their draws, frame size, and formats are set together" {
    var unused = TextureLimits.none;
    unused.draw_count_frame_max = 1;
    try expectViolation(unused.check(), "draw_count_frame_max", .above_relationship, 0);
    unused = .none;
    unused.formats = .{ .bgra8 = true };
    try expectViolation(unused.check(), "formats", .above_relationship, 0);
    var used = TextureLimits.video_1080p;
    used.draw_count_frame_max = used.slot_count_max;
    try std.testing.expect(used.check() == null);
    used.draw_count_frame_max -= 1;
    try expectViolation(used.check(), "draw_count_frame_max", .below_relationship, 1);
    used = .video_1080p;
    used.formats = .none;
    try expectViolation(used.check(), "formats", .zero, 1);
    used = .video_1080p;
    used.frame_height_max = 0;
    try expectViolation(used.check(), "frame_height_max", .zero, 1);
    used = .ceiling;
    used.frame_width_max = MAX_TEXTURE_FRAME_DIMENSION + 1;
    try expectViolation(used.check(), "frame_width_max", .above_ceiling, 8192);
}

test "texture slots pin at most the GPU ceiling across the frames in flight" {
    var limits = ResourceLimits.large;
    try std.testing.expectEqual(@as(u32, 3), limits.frame.in_flight_count);
    limits.textures = .{
        .slot_count_max = 1,
        .draw_count_frame_max = 1,
        .frame_width_max = 8192,
        .frame_height_max = 8192,
        .formats = .all,
    };
    try std.testing.expectEqual(MAX_TEXTURE_PINNED_BYTES, limits.textures.pinnedBytes(3));
    try std.testing.expect(limits.check() == null);
    limits.textures.slot_count_max = 2;
    limits.textures.draw_count_frame_max = 2;
    try expectViolation(limits.check(), "slot_count_max", .above_pinned_bytes, 1024);
    try std.testing.expectEqual(@as(u32, 2048), limits.check().?.value);
}

test "texture draws, players, and formats follow their related budgets" {
    var limits = ResourceLimits.nano;
    limits.textures = .video_1080p;
    limits.media = .one_video;
    try std.testing.expect(limits.check() == null);
    var few_records = limits;
    few_records.records.paint_record_count_frame_max = 8;
    few_records.textures.draw_count_frame_max = 8;
    try std.testing.expect(few_records.checkTextureRelationships() == null);
    few_records.textures.draw_count_frame_max = 9;
    const violation = few_records.checkTextureRelationships();
    try expectViolation(violation, "draw_count_frame_max", .above_relationship, 8);
    limits.textures = .video_1080p;
    limits.media.video_player_count_max = 2;
    try expectViolation(limits.check(), "video_player_count_max", .above_relationship, 1);
    limits.media = .one_video;
    limits.textures.formats = .{ .bgra8 = true };
    try expectViolation(limits.check(), "formats", .missing_nv12, 2);
}

fn expectViolation(
    violation: ?Violation,
    field: []const u8,
    rule: Violation.Rule,
    bound: u32,
) !void {
    const found = violation orelse return error.TestExpectedViolation;
    try std.testing.expectEqualStrings(field, found.field);
    try std.testing.expectEqual(rule, found.rule);
    try std.testing.expectEqual(bound, found.bound);
}

// Goal: the generated-UI budget is checked with the rest. Method: only the genui profile
// opts in; an app box depth one above the render depth passes, and equal fails with the
// relationship; a zero field fails too.
test "the openui budget needs box depth headroom and nonzero fields" {
    inline for (ResourceLimits.profile_names) |name| {
        const profile = @field(ResourceLimits, name);
        const opted = comptime std.mem.eql(u8, name, "genui");
        try std.testing.expectEqual(opted, profile.openui != null);
    }
    var limits = ResourceLimits.genui;
    const depth = limits.openui.?.render.box_depth_max;
    limits.build.box_depth_max = depth + 1;
    try std.testing.expect(limits.check() == null);
    limits.build.box_depth_max = depth;
    const violation = limits.check().?;
    try std.testing.expectEqual(Violation.Budget.openui, violation.budget);
    try std.testing.expectEqual(Violation.Rule.above_relationship, violation.rule);
    limits.openui = GenUILimits.standard;
    limits.openui.?.evaluate.loop_depth_max = 0;
    try std.testing.expectEqual(Violation.Rule.zero, limits.check().?.rule);
    // Recent slots must cover live ones plus writes in flight: exactly enough passes.
    limits = ResourceLimits.genui;
    const transcript = &limits.openui.?.transcript;
    transcript.recent_count_max = transcript.live_count_max + transcript.write_count_inflight_max;
    try std.testing.expect(limits.check() == null);
    transcript.recent_count_max -= 1;
    const short = limits.check().?;
    try std.testing.expectEqual(Violation.Rule.below_relationship, short.rule);
    try std.testing.expectEqualStrings("transcript.recent_count_max", short.field);
}
