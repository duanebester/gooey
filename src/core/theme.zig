const std = @import("std");
const assert = std.debug.assert;

const Color = @import("../geometry/geometry.zig").Color;

/// One tag of the enum an app names its colors with. The hash tells two enums apart.
pub const AppColorKey = struct {
    enum_hash: u32,
    index: u8,

    pub fn of(comptime tag: anytype) AppColorKey {
        const Tag = @TypeOf(tag);
        if (@typeInfo(Tag) != .@"enum") {
            @compileError("an app color is an enum tag such as Palette.sidebar, found " ++
                @typeName(Tag));
        }
        const index = comptime std.mem.indexOfScalar(Tag, std.enums.values(Tag), tag).?;
        comptime assert(index < AppColors.count_max);
        return .{ .enum_hash = comptime enumHash(Tag), .index = index };
    }

    fn enumHash(comptime Tag: type) u32 {
        return @truncate(std.hash.Wyhash.hash(0, @typeName(Tag)));
    }
};

/// The colors an app adds to a theme: static storage, one color per tag of its enum.
pub const AppColors = struct {
    enum_hash: u32,
    enum_name: []const u8,
    colors: []const Color,

    pub const count_max: u32 = 256;

    /// `values` names a color for every tag of `Tag`; a missing one is a compile error.
    pub fn of(
        comptime Tag: type,
        comptime values: std.enums.EnumFieldStruct(Tag, Color, null),
    ) AppColors {
        const tags = comptime std.enums.values(Tag);
        comptime assert(tags.len > 0);
        comptime assert(tags.len <= count_max);
        const colors = comptime ordered: {
            var ordered: [tags.len]Color = undefined;
            for (tags, 0..) |tag, index| ordered[index] = @field(values, @tagName(tag));
            break :ordered ordered;
        };
        return .{
            .enum_hash = comptime AppColorKey.enumHash(Tag),
            .enum_name = @typeName(Tag),
            .colors = &colors,
        };
    }
};

/// The system's light or dark setting.
pub const Appearance = enum { light, dark };

/// Picks the theme a window shows: the one the app chose, else the one for the system setting.
pub const ThemeSelection = struct {
    light: *const Theme,
    /// Shown while the system is dark. The same as `light` for an app with a single theme.
    dark: *const Theme,
    chosen: ?*const Theme = null,
    /// Hosts report changes even while `chosen` hides them, so following again is up to date.
    /// Light until a host reports, which keeps headless runs deterministic.
    system: Appearance = .light,

    pub fn current(self: *const ThemeSelection) *const Theme {
        if (self.chosen) |theme| return theme;
        return switch (self.system) {
            .light => self.light,
            .dark => self.dark,
        };
    }
};

pub const Theme = struct {
    bg: Color,
    surface: Color,
    overlay: Color,

    primary: Color,
    secondary: Color,
    accent: Color,
    success: Color,
    warning: Color,
    danger: Color,
    on_primary: Color,
    on_danger: Color,

    text: Color,
    subtext: Color,
    muted: Color,

    border: Color,
    border_focus: Color,
    /// Link text in `ui.rich` spans, separate from `primary` so a theme whose accent is not
    /// blue can keep links recognisable.
    link: Color,

    radius_sm: f32 = 4,
    radius_md: f32 = 8,
    radius_lg: f32 = 16,
    font_size_base: u16 = 16,
    /// Optional static overrides. Omitted states continue to resolve from this theme.
    control_palette: ?*const ControlPalette = null,
    control_focus_fallback: ?*const ControlFocusFallback = null,
    /// The app's own colors, read with `.app(Palette.tag)`. Give every theme the app uses a set.
    app_colors: ?AppColors = null,

    /// The colors a theme starts from. `from` derives every one left null.
    pub const Seeds = struct {
        bg: Color,
        text: Color,
        primary: Color,
        accent: ?Color = null,
        success: ?Color = null,
        warning: ?Color = null,
        danger: ?Color = null,
    };

    /// A complete theme from three to seven opaque colors. Fields can still be changed on the
    /// result. `text` on `bg` needs WCAG's 4.5:1, so the derived surfaces stay readable.
    pub fn from(seeds: Seeds) Theme {
        @setEvalBranchQuota(20_000);
        const ratio = contrastRatio(seeds.text, seeds.bg);
        if (ratio < contrast_text_min) {
            if (@inComptime()) @compileError("Theme.from: text on bg is below 4.5:1 contrast");
            std.debug.panic("Theme.from: text on bg has contrast {d:.2}; it needs {d}", .{
                ratio, contrast_text_min,
            });
        }
        assert(seeds.primary.a == 1);
        const dark_seeds = luma(seeds.bg) < luma(seeds.text);
        const base: *const Theme = if (dark_seeds) &dark else &light;
        const danger = seeds.danger orelse base.danger;
        assert(danger.a == 1);
        const secondary = readableTint(seeds.bg, seeds.text, 0.14);
        return .{
            .bg = seeds.bg,
            .surface = readableTint(seeds.bg, seeds.text, 0.05),
            .overlay = readableTint(seeds.bg, seeds.text, 0.10),
            .primary = seeds.primary,
            .secondary = secondary,
            .accent = seeds.accent orelse seeds.primary,
            .success = seeds.success orelse base.success,
            .warning = seeds.warning orelse base.warning,
            .danger = danger,
            .on_primary = readableOn(seeds.primary),
            .on_danger = readableOn(danger),
            .text = seeds.text,
            .subtext = mix(seeds.text, seeds.bg, 0.15),
            .muted = mix(seeds.text, seeds.bg, 0.45),
            .border = mix(seeds.bg, seeds.text, 0.25),
            .border_focus = visibleOn(seeds.primary, seeds.bg, seeds.text),
            .link = visibleOn(seeds.primary, seeds.bg, seeds.text),
        };
    }

    /// `bg` moved toward `text` by at most `weight`, halved until `text` reads on it.
    fn readableTint(canvas: Color, foreground: Color, weight: f32) Color {
        assert(contrastRatio(foreground, canvas) >= contrast_text_min);
        var step = weight;
        for (0..8) |_| {
            const tint = mix(canvas, foreground, step);
            if (contrastRatio(foreground, tint) >= contrast_text_min) return tint;
            step *= 0.5;
        }
        return canvas;
    }

    /// Black or white, whichever reads better on `fill`. The better one is always above 4.5:1.
    fn readableOn(fill: Color) Color {
        const on_white = contrastRatio(.white, fill);
        const on_black = contrastRatio(.black, fill);
        assert(@max(on_white, on_black) >= contrast_text_min);
        return if (on_white >= contrast_text_min) .white else .black;
    }

    /// `color` where it reads as text on `canvas`, else `foreground`, which always does.
    fn visibleOn(color: Color, canvas: Color, foreground: Color) Color {
        assert(contrastRatio(foreground, canvas) >= contrast_text_min);
        return if (contrastRatio(color, canvas) >= contrast_text_min) color else foreground;
    }

    pub fn appColor(self: *const Theme, key: AppColorKey) Color {
        const app = self.app_colors orelse std.debug.panic(
            "an app color was used, but the active theme has no app_colors; " ++
                "set them on every theme the app uses",
            .{},
        );
        if (app.enum_hash != key.enum_hash) {
            std.debug.panic("an app color from another enum was used; the active theme's " ++
                "app_colors come from {s}", .{app.enum_name});
        }
        assert(key.index < app.colors.len);
        return app.colors[key.index];
    }

    const ControlFocusFallback = struct {
        original_border: Color,
        ring: Color,
    };

    pub const ControlSize = enum { small, medium, large };
    pub const ControlRole = enum { primary, secondary, danger, outline, ghost, input };
    pub const ControlState = enum { rest, hovered, pressed, disabled };

    pub const ControlMetrics = struct {
        min_height: f32,
        font_size: u16,
        padding_x: f32,
        gap: f32,
        radius: f32,
    };

    pub const ControlColors = struct {
        background: Color,
        foreground: Color,
        border: ?Color = null,
    };

    pub const ControlPalette = struct {
        primary: States = .{},
        secondary: States = .{},
        danger: States = .{},
        outline: States = .{},
        ghost: States = .{},
        input: States = .{},
        focus: ?Color = null,

        pub const States = struct {
            rest: ?ControlColors = null,
            hovered: ?ControlColors = null,
            pressed: ?ControlColors = null,
            disabled: ?ControlColors = null,
        };
    };

    /// Logical pixel metrics shared by buttons, fields and select triggers.
    pub fn controlMetrics(self: *const Theme, size: ControlSize) ControlMetrics {
        const base = self.font_size_base;
        assert(base > 2);
        assert(base <= std.math.maxInt(u16) - 2);
        assert(self.radius_md >= 0);
        const scale = @as(f32, @floatFromInt(base)) / 16;
        const row: struct { height: f32, font: u16, padding: f32, gap: f32 } = switch (size) {
            .small => .{ .height = 32, .font = base - 2, .padding = 10, .gap = 6 },
            .medium => .{ .height = 36, .font = base, .padding = 12, .gap = 8 },
            .large => .{ .height = 40, .font = base + 2, .padding = 16, .gap = 10 },
        };
        return .{
            .min_height = row.height * scale,
            .font_size = row.font,
            .padding_x = row.padding * scale,
            .gap = row.gap * scale,
            .radius = self.radius_md,
        };
    }

    /// The input role also styles select triggers. Use foreground for readable placeholders.
    /// The caller supplies the effective state: disabled wins over pressed, then hovered.
    pub fn controlColors(self: *const Theme, role: ControlRole, state: ControlState) ControlColors {
        if (self.control_palette) |palette| {
            const states = switch (role) {
                inline else => |tag| &@field(palette, @tagName(tag)),
            };
            const override = switch (state) {
                inline else => |tag| @field(states, @tagName(tag)),
            };
            if (override) |colors| return colors;
        }

        var colors: ControlColors = switch (role) {
            .primary => .{ .background = self.primary, .foreground = self.on_primary },
            .secondary => .{ .background = self.secondary, .foreground = self.text },
            .danger => .{ .background = self.danger, .foreground = self.on_danger },
            .outline, .ghost => .{
                .background = .transparent,
                .foreground = self.text,
                .border = if (role == .outline) self.border else null,
            },
            .input => .{
                .background = self.surface,
                .foreground = self.text,
                .border = self.border,
            },
        };
        switch (state) {
            .rest => {},
            .hovered, .pressed => {
                const pressed = state == .pressed;
                switch (role) {
                    .outline, .ghost, .input => colors.background = if (pressed)
                        self.secondary
                    else
                        mix(self.surface, self.secondary, 0.5),
                    .primary, .secondary, .danger => {
                        shadeControl(&colors, if (pressed) 0.16 else 0.08);
                    },
                }
            },
            .disabled => {
                colors.background.a *= if (role == .input) 0.6 else 0.5;
                colors.foreground.a *= if (role == .input) 0.6 else 0.7;
            },
        }
        return colors;
    }

    pub const AlertTone = enum { default, success, warning, danger };

    pub const AlertColors = struct {
        background: Color,
        foreground: Color,
        border: Color,
        icon: Color,
    };

    /// Alerts tint the page canvas toward their status color and keep body text in
    /// `text`. A 12% tint leaves `text` at 4.5:1 on every built-in theme; the tone
    /// itself marks the border and icon, which are non-text and need no AA ratio.
    pub fn alertColors(self: *const Theme, tone: AlertTone) AlertColors {
        assert(self.bg.a == 1);
        assert(self.text.a == 1);
        const status = switch (tone) {
            .default => return .{
                .background = self.bg,
                .foreground = self.text,
                .border = self.border,
                .icon = self.text,
            },
            .success => self.success,
            .warning => self.warning,
            .danger => self.danger,
        };
        assert(status.a == 1);
        return .{
            .background = mix(self.bg, status, 0.12),
            .foreground = self.text,
            .border = mix(self.bg, status, 0.5),
            .icon = status,
        };
    }

    /// An outer keyboard focus ring can coexist with any enabled pointer state.
    pub fn controlFocusColor(self: *const Theme) Color {
        if (self.control_palette) |palette| {
            if (palette.focus) |focus| return focus;
        }
        if (self.control_focus_fallback) |fallback| {
            if (std.meta.eql(self.border_focus, fallback.original_border)) return fallback.ring;
        }
        return self.border_focus;
    }

    fn shadeControl(colors: *ControlColors, weight: f32) void {
        const background = colors.background;
        const toward: Color = if (luma(background) < luma(colors.foreground)) .black else .white;
        if (background.r != toward.r or background.g != toward.g or background.b != toward.b) {
            // Moving away from the label preserves contrast without fading the fill.
            colors.background = mix(background, toward, weight);
            return;
        }
        // An endpoint can only move inward. Check contrast before keeping a custom label.
        const opposite: Color = if (toward.r == 0) .white else .black;
        colors.background = mix(background, opposite, weight);
        if (background.a == 1 and colors.foreground.a == 1) {
            if (contrastRatio(colors.foreground, colors.background) < contrast_text_min) {
                colors.foreground = opposite;
            }
        }
    }

    fn mix(source: Color, target: Color, weight: f32) Color {
        assert(weight > 0);
        assert(weight < 1);
        return Color.rgba(
            source.r + (target.r - source.r) * weight,
            source.g + (target.g - source.g) * weight,
            source.b + (target.b - source.b) * weight,
            source.a,
        );
    }

    pub const light = Theme{
        .bg = Color.rgb(0.937, 0.945, 0.961),
        .surface = Color.rgb(0.902, 0.914, 0.933),
        .overlay = Color.rgb(0.804, 0.827, 0.867),

        .primary = Color.rgb(0.118, 0.400, 0.961),
        .secondary = Color.rgb(0.800, 0.816, 0.855),
        .accent = Color.rgb(0.533, 0.239, 0.753),
        .success = Color.rgb(0.251, 0.627, 0.169),
        .warning = Color.rgb(0.871, 0.573, 0.122),
        .danger = Color.rgb(0.820, 0.239, 0.239),
        .on_primary = Color.white,
        .on_danger = Color.white,

        .text = Color.rgb(0.298, 0.310, 0.412),
        .subtext = Color.rgb(0.424, 0.435, 0.522),
        .muted = Color.rgb(0.608, 0.620, 0.694),

        .border = Color.rgba(0.608, 0.620, 0.694, 0.3),
        .border_focus = Color.rgb(0.118, 0.400, 0.961),
        .link = Color.rgb(0.118, 0.400, 0.961),

        .radius_sm = 4,
        .radius_md = 8,
        .radius_lg = 16,
        .font_size_base = 16,
    };

    pub const dark = Theme{
        .bg = Color.rgb(0.141, 0.153, 0.227),
        .surface = Color.rgb(0.212, 0.227, 0.310),
        .overlay = Color.rgb(0.282, 0.298, 0.384),

        .primary = Color.rgb(0.541, 0.678, 0.957),
        .secondary = Color.rgb(0.286, 0.302, 0.392),
        .accent = Color.rgb(0.769, 0.565, 0.922),
        .success = Color.rgb(0.651, 0.855, 0.584),
        .warning = Color.rgb(0.933, 0.831, 0.525),
        .danger = Color.rgb(0.929, 0.486, 0.486),
        .on_primary = Color.rgb(0.141, 0.153, 0.227),
        .on_danger = Color.rgb(0.141, 0.153, 0.227),

        .text = Color.rgb(0.792, 0.827, 0.961),
        .subtext = Color.rgb(0.718, 0.757, 0.898),
        .muted = Color.rgb(0.545, 0.584, 0.729),

        .border = Color.rgba(0.545, 0.584, 0.729, 0.3),
        .border_focus = Color.rgb(0.541, 0.678, 0.957),
        .link = Color.rgb(0.541, 0.678, 0.957),

        .radius_sm = 4,
        .radius_md = 8,
        .radius_lg = 16,
        .font_size_base = 16,
    };

    pub const catppuccin_macchiato = catppuccin(&macchiato_palette);

    pub const catppuccin_latte = blk: {
        var theme = catppuccin(&latte_palette);
        // Lavender stays available for unrelated UI; blue reads against the control canvas.
        theme.control_focus_fallback = &.{
            .original_border = theme.border_focus,
            .ring = Color.hex(latte_palette.blue),
        };
        break :blk theme;
    };

    comptime {
        assert(catppuccin_macchiato.isDark());
        assert(!catppuccin_latte.isDark());
        for ([_]*const Theme{ &catppuccin_macchiato, &catppuccin_latte }) |theme| {
            assert(theme.surface.a == 1);
            assert(theme.overlay.a == 1);
        }
        @setEvalBranchQuota(10_000);
        for (built_in) |theme| {
            assert(contrastRatio(theme.on_primary, theme.primary) >= contrast_text_min);
            assert(contrastRatio(theme.on_danger, theme.danger) >= contrast_text_min);
            assert(contrastRatio(theme.text, theme.secondary) >= contrast_text_min);
        }
    }

    const built_in = [_]*const Theme{
        &light,
        &dark,
        &catppuccin_latte,
        &catppuccin_macchiato,
    };

    pub const contrast_text_min: f32 = 4.5;

    pub fn contrastRatio(foreground: Color, background: Color) f32 {
        assert(foreground.a == 1);
        assert(background.a == 1);
        const a = relativeLuminance(foreground);
        const b = relativeLuminance(background);
        const ratio = (@max(a, b) + 0.05) / (@min(a, b) + 0.05);
        assert(ratio >= 1);
        assert(ratio <= 21.0001);
        return ratio;
    }

    fn relativeLuminance(color: Color) f32 {
        const value = 0.2126 * linearize(color.r) + 0.7152 * linearize(color.g) +
            0.0722 * linearize(color.b);
        assert(value >= 0);
        assert(value <= 1.0001);
        return value;
    }

    fn linearize(component: f32) f32 {
        assert(component >= 0);
        assert(component <= 1);
        if (component <= 0.04045) return component / 12.92;
        return std.math.pow(f32, (component + 0.055) / 1.055, 2.4);
    }

    const CatppuccinPalette = struct {
        base: u32,
        mantle: u32,
        crust: u32,
        surface0: u32,
        surface1: u32,
        surface2: u32,
        overlay0: u32,
        overlay1: u32,
        overlay2: u32,
        subtext0: u32,
        subtext1: u32,
        text: u32,
        mauve: u32,
        lavender: u32,
        blue: u32,
        red: u32,
        green: u32,
        yellow: u32,
    };

    const latte_palette = CatppuccinPalette{
        .base = 0xeff1f5,
        .mantle = 0xe6e9ef,
        .crust = 0xdce0e8,
        .surface0 = 0xccd0da,
        .surface1 = 0xbcc0cc,
        .surface2 = 0xacb0be,
        .overlay0 = 0x9ca0b0,
        .overlay1 = 0x8c8fa1,
        .overlay2 = 0x7c7f93,
        .subtext0 = 0x6c6f85,
        .subtext1 = 0x5c5f77,
        .text = 0x4c4f69,
        .mauve = 0x8839ef,
        .lavender = 0x7287fd,
        .blue = 0x1e66f5,
        .red = 0xd20f39,
        .green = 0x40a02b,
        .yellow = 0xdf8e1d,
    };

    const macchiato_palette = CatppuccinPalette{
        .base = 0x24273a,
        .mantle = 0x1e2030,
        .crust = 0x181926,
        .surface0 = 0x363a4f,
        .surface1 = 0x494d64,
        .surface2 = 0x5b6078,
        .overlay0 = 0x6e738d,
        .overlay1 = 0x8087a2,
        .overlay2 = 0x939ab7,
        .subtext0 = 0xa5adcb,
        .subtext1 = 0xb8c0e0,
        .text = 0xcad3f5,
        .mauve = 0xc6a0f6,
        .lavender = 0xb7bdf8,
        .blue = 0x8aadf4,
        .red = 0xed8796,
        .green = 0xa6da95,
        .yellow = 0xeed49f,
    };

    fn catppuccin(palette: *const CatppuccinPalette) Theme {
        assert(palette.base != palette.text);
        assert(palette.mantle != palette.base);
        const is_dark = luma(Color.hex(palette.base)) < luma(Color.hex(palette.text));
        const secondary = if (is_dark) palette.surface1 else palette.surface0;
        return .{
            .bg = Color.hex(palette.base),
            .surface = Color.hex(palette.mantle),
            .overlay = Color.hex(palette.surface1),
            .primary = Color.hex(palette.mauve),
            .secondary = Color.hex(secondary),
            .accent = Color.hex(palette.blue),
            .success = Color.hex(palette.green),
            .warning = Color.hex(palette.yellow),
            .danger = Color.hex(palette.red),
            .on_primary = Color.hex(palette.base),
            .on_danger = Color.hex(palette.base),
            .text = Color.hex(palette.text),
            .subtext = Color.hex(palette.subtext1),
            .muted = Color.hex(palette.overlay0),
            .border = Color.hex(palette.surface2),
            .border_focus = Color.hex(palette.lavender),
            .link = Color.hex(palette.blue),
        };
    }

    pub fn withAlpha(self: *const Theme, color: Color, alpha: f32) Color {
        _ = self;
        return color.withAlpha(alpha);
    }

    pub fn isDark(self: *const Theme) bool {
        return luma(self.bg) < luma(self.text);
    }

    fn luma(color: Color) f32 {
        const value = 0.2126 * color.r + 0.7152 * color.g + 0.0722 * color.b;
        assert(value >= 0);
        assert(value <= 1.0001);
        return value;
    }
};

const testing = @import("std").testing;

test "contrastRatio matches WCAG's published endpoints and a known pair" {
    const ratio = Theme.contrastRatio;
    try testing.expectApproxEqAbs(@as(f32, 21), ratio(Color.black, Color.white), 0.01);
    const primary = Theme.light.primary;
    try testing.expectApproxEqAbs(@as(f32, 1), ratio(primary, primary), 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 4.91), ratio(Color.white, Color.hex(0x1e66f5)), 0.01);
}

test "Theme.light preset has valid colors" {
    const t = Theme.light;

    try testing.expectEqual(@as(f32, 1.0), t.bg.a);
    try testing.expectEqual(@as(f32, 1.0), t.surface.a);
    try testing.expectEqual(@as(f32, 1.0), t.primary.a);
    try testing.expectEqual(@as(f32, 1.0), t.text.a);
    try testing.expect(t.border.a < 1.0);
    try testing.expectEqual(@as(f32, 4), t.radius_sm);
    try testing.expectEqual(@as(f32, 8), t.radius_md);
    try testing.expectEqual(@as(f32, 16), t.radius_lg);
    try testing.expectEqual(@as(u16, 16), t.font_size_base);
}

test "Theme.dark preset has valid colors" {
    const t = Theme.dark;

    try testing.expectEqual(@as(f32, 1.0), t.bg.a);
    try testing.expectEqual(@as(f32, 1.0), t.surface.a);
    try testing.expectEqual(@as(f32, 1.0), t.primary.a);
    try testing.expectEqual(@as(f32, 1.0), t.text.a);
    try testing.expect(t.border.a < 1.0);
}

test "Theme.withAlpha helper" {
    const t = Theme.light;
    const faded = t.withAlpha(t.primary, 0.5);

    try testing.expectEqual(@as(f32, 0.5), faded.a);
    try testing.expectEqual(t.primary.r, faded.r);
    try testing.expectEqual(t.primary.g, faded.g);
    try testing.expectEqual(t.primary.b, faded.b);
}

test "Theme.isDark compares background with text, not a fixed threshold" {
    try testing.expect(!Theme.light.isDark());
    try testing.expect(Theme.dark.isDark());
    var dim = Theme.light;
    dim.bg = Color.rgb(0.55, 0.55, 0.55);
    dim.text = Color.rgb(1, 1, 1);
    try testing.expect(dim.isDark());
    dim.bg = Color.rgb(1, 1, 1);
    dim.text = Color.rgb(0.55, 0.55, 0.55);
    try testing.expect(!dim.isDark());
}

test "Theme light and dark are different" {
    const light = Theme.light;
    const dark = Theme.dark;

    try testing.expect(light.bg.r != dark.bg.r);
    try testing.expect(light.bg.g != dark.bg.g);
    try testing.expect(light.bg.b != dark.bg.b);
    try testing.expect(light.text.r != dark.text.r);
}

test "Theme control sizes share row heights and honor font scale and radius" {
    const base = Theme.light;
    try testing.expectEqual(Theme.ControlMetrics{
        .min_height = 32,
        .font_size = 14,
        .padding_x = 10,
        .gap = 6,
        .radius = 8,
    }, base.controlMetrics(.small));
    try testing.expectEqual(@as(f32, 36), base.controlMetrics(.medium).min_height);
    try testing.expectEqual(@as(f32, 40), base.controlMetrics(.large).min_height);

    var scaled = base;
    scaled.font_size_base = 20;
    scaled.radius_md = 11;
    try testing.expectEqual(Theme.ControlMetrics{
        .min_height = 50,
        .font_size = 22,
        .padding_x = 20,
        .gap = 12.5,
        .radius = 11,
    }, scaled.controlMetrics(.large));
}

test "Theme enabled controls meet AA text contrast in every built-in theme" {
    for (Theme.built_in) |theme| {
        for (std.enums.values(Theme.ControlRole)) |role| {
            for ([_]Theme.ControlState{ .rest, .hovered, .pressed }) |state| {
                const colors = theme.controlColors(role, state);
                // The resting outline and ghost must stay legible on either default canvas.
                const transparent = (role == .outline or role == .ghost) and state == .rest;
                try testing.expectEqual(@as(f32, if (transparent) 0 else 1), colors.background.a);
                try testing.expectEqual(@as(f32, 1), colors.foreground.a);
                for ([_]Color{ theme.bg, theme.surface }) |canvas| {
                    const background = if (transparent) canvas else colors.background;
                    const ratio = Theme.contrastRatio(colors.foreground, background);
                    if (ratio < Theme.contrast_text_min) {
                        std.debug.print("{t} {t} has text contrast {d:.2}\n", .{
                            role, state, ratio,
                        });
                        return error.TestUnexpectedResult;
                    }
                }
            }
            const rest = theme.controlColors(role, .rest);
            const hovered = theme.controlColors(role, .hovered);
            const pressed = theme.controlColors(role, .pressed);
            const disabled = theme.controlColors(role, .disabled);
            for ([_]Color{ theme.bg, theme.surface }) |canvas| {
                const rest_fill = if (rest.background.a == 0) canvas else rest.background;
                try testing.expect(!std.meta.eql(rest_fill, hovered.background));
            }
            try testing.expect(!std.meta.eql(hovered.background, pressed.background));
            try testing.expect(disabled.foreground.a < rest.foreground.a);
        }
        const focus = theme.controlFocusColor();
        try testing.expect(Theme.contrastRatio(focus, theme.bg) >= 3);
        try testing.expect(Theme.contrastRatio(focus, theme.surface) >= 3);
    }
}

test "Theme alert text meets AA contrast on every tone in every built-in theme" {
    // A stronger tint or a text role swap would fail here before it reached a screen.
    for (Theme.built_in) |theme| {
        for (std.enums.values(Theme.AlertTone)) |tone| {
            const colors = theme.alertColors(tone);
            try testing.expectEqual(@as(f32, 1), colors.background.a);
            const ratio = Theme.contrastRatio(colors.foreground, colors.background);
            if (ratio < Theme.contrast_text_min) {
                std.debug.print("alert {t} has text contrast {d:.2}\n", .{ tone, ratio });
                return error.TestUnexpectedResult;
            }
            if (tone != .default) {
                try testing.expect(!std.meta.eql(colors.background, theme.bg));
            }
        }
    }
}

test "Theme control overrides leave unconfigured states and base colors alone" {
    const hovered: Theme.ControlColors = .{
        .background = Color.hex(0x781557),
        .foreground = Color.white,
        .border = Color.hex(0x48123c),
    };
    var theme = Theme.dark;
    theme.primary = Color.hex(0x6dd7af);
    theme.border_focus = Color.hex(0xeed077);
    try testing.expectEqual(theme.border_focus, theme.controlFocusColor());
    try testing.expectEqual(theme.primary, theme.controlColors(.primary, .rest).background);
    try testing.expectEqual(theme.border, theme.controlColors(.outline, .rest).border.?);
    try testing.expectEqual(null, theme.controlColors(.ghost, .rest).border);

    const palette: Theme.ControlPalette = .{
        .primary = .{ .hovered = hovered },
        .focus = Color.hex(0xcdcaee),
    };
    const pressed = theme.controlColors(.primary, .pressed);
    const input = theme.controlColors(.input, .hovered);
    theme.control_palette = &palette;
    try testing.expectEqual(hovered, theme.controlColors(.primary, .hovered));
    try testing.expectEqual(pressed, theme.controlColors(.primary, .pressed));
    try testing.expectEqual(input, theme.controlColors(.input, .hovered));
    try testing.expectEqual(palette.focus.?, theme.controlFocusColor());
    try testing.expectEqual(Color.hex(0xeed077), theme.border_focus);
}

test "Theme Latte keeps a safe focus ring under partial overrides and honors border_focus" {
    // A partial app palette must not drop the preset's contrast-safe ring.
    var theme = Theme.catppuccin_latte;
    const palette: Theme.ControlPalette = .{ .primary = .{ .hovered = .{
        .background = Color.black,
        .foreground = Color.white,
    } } };
    theme.control_palette = &palette;
    const focus = theme.controlFocusColor();
    try testing.expectEqual(Color.hex(0x1e66f5), focus);
    try testing.expect(Theme.contrastRatio(focus, theme.bg) >= 3);
    try testing.expect(Theme.contrastRatio(focus, theme.surface) >= 3);

    // An explicit border_focus customization replaces the preset ring.
    theme.border_focus = Color.hex(0x40a02b);
    try testing.expectEqual(Color.hex(0x40a02b), theme.controlFocusColor());
}

test "Theme black and white fills still give hover and press feedback with readable labels" {
    // Mixing an endpoint toward itself is a no-op, so each pair must still change and stay AA.
    const pairs = [_][2]Color{
        .{ Color.black, Color.white },
        .{ Color.white, Color.black },
        .{ Color.black, Color.hex(0x202020) },
        .{ Color.white, Color.hex(0xe0e0e0) },
    };
    for (pairs) |pair| {
        var theme = Theme.light;
        theme.primary = pair[0];
        theme.on_primary = pair[1];
        const rest = theme.controlColors(.primary, .rest);
        const hovered = theme.controlColors(.primary, .hovered);
        const pressed = theme.controlColors(.primary, .pressed);
        const disabled = theme.controlColors(.primary, .disabled);
        try testing.expect(!std.meta.eql(rest.background, hovered.background));
        try testing.expect(!std.meta.eql(hovered.background, pressed.background));
        // Rest is the app's own pair; only resolved states must restore AA.
        for ([_]Theme.ControlColors{ hovered, pressed }) |colors| {
            const ratio = Theme.contrastRatio(colors.foreground, colors.background);
            try testing.expect(ratio >= Theme.contrast_text_min);
        }
        try testing.expect(disabled.background.a < rest.background.a);
        try testing.expect(disabled.foreground.a < rest.foreground.a);
    }
}

test "Theme.from keeps controls readable from three seeds, light, dark and extreme" {
    // The built-in audit's ratios must hold for whatever canvas and brand color an app picks:
    // near the 4.5:1 floor, at black and white, and for fills that need black labels.
    const seeds = [_]Theme.Seeds{
        .{ .bg = .white, .text = .black, .primary = .hex(0x06684f) },
        .{ .bg = .black, .text = .white, .primary = .hex(0xffe14d) },
        .{ .bg = .hex(0xfbf7ef), .text = .hex(0x3a2f24), .primary = .hex(0xffd166) },
        .{ .bg = .white, .text = .hex(0x767676), .primary = .hex(0x767676) },
        .{ .bg = .hex(0x10151f), .text = .hex(0xd8e0ee), .primary = .hex(0x101a30) },
    };
    for (seeds) |seed| {
        const theme = Theme.from(seed);
        try testing.expectEqual(seed.bg, theme.bg);
        try testing.expectEqual(Theme.luma(seed.bg) < Theme.luma(seed.text), theme.isDark());
        const pairs = [_][2]Color{
            .{ theme.text, theme.surface },   .{ theme.text, theme.overlay },
            .{ theme.text, theme.secondary }, .{ theme.on_primary, theme.primary },
            .{ theme.link, theme.bg },        .{ theme.on_danger, theme.danger },
        };
        for (pairs) |pair| {
            try testing.expect(Theme.contrastRatio(pair[0], pair[1]) >= Theme.contrast_text_min);
        }
        try testing.expect(Theme.contrastRatio(theme.controlFocusColor(), theme.bg) >= 3);
    }
    const themed = comptime Theme.from(.{
        .bg = .white,
        .text = .black,
        .primary = .hex(0x06684f),
        .danger = .hex(0xffb3b3),
    });
    try testing.expectEqual(Color.hex(0xffb3b3), themed.danger);
    try testing.expectEqual(Color.black, themed.on_danger);
}

test "an app color follows the active theme and keeps its enum's order" {
    // Sparse tag values make a tag's value differ from its position.
    const Palette = enum(u8) { sidebar = 7, bubble = 3 };
    const Token = @import("element.zig").ColorToken;
    var day = Theme.light;
    day.app_colors = .of(Palette, .{ .bubble = .hex(0xf6f8fe), .sidebar = .hex(0xe0e0e0) });
    var night = Theme.dark;
    night.app_colors = .of(Palette, .{ .bubble = .hex(0x223344), .sidebar = .hex(0x111111) });
    const bubble: Token = .app(Palette.bubble);
    const sidebar: Token = .app(Palette.sidebar);
    try testing.expectEqual(Color.hex(0xf6f8fe), bubble.resolve(&day));
    try testing.expectEqual(Color.hex(0x223344), bubble.resolve(&night));
    try testing.expectEqual(Color.hex(0xe0e0e0), sidebar.resolve(&day));
    try testing.expectEqual(@as(usize, @sizeOf(Color) + 4), @sizeOf(Token));
}
