//! The iOS window: a UIWindow on the app's window scene whose root view is a `GooeyMetalView`,
//! a UIView backed by a CAMetalLayer that the shared Metal renderer draws into.
//!
//! The window fills its scene. Its size is in points and its drawable in pixels, at the
//! screen's scale factor, clamped to `ResourceLimits.window` as on macOS. Rotation and
//! other size changes arrive as layout passes on the view; `readLayout` reports the new
//! size, scale, and safe-area insets, and the presenter resizes the drawable on the next
//! frame, as on macOS.

const std = @import("std");
const objc = @import("objc");
const geometry = @import("../../geometry/geometry.zig");
const backend = @import("../../core/backend.zig");
const limits_mod = @import("../../core/limits.zig");
const shader_mod = @import("../../core/shader.zig");
const metal = @import("../macos/metal/metal.zig");
const metal_host = @import("../macos/metal_host.zig");
const platform = @import("platform.zig");
const uikit = @import("uikit.zig");
const element = @import("../../core/element.zig");
const Appearance = @import("../../core/theme.zig").Appearance;

const assert = std.debug.assert;

pub const Window = struct {
    allocator: std.mem.Allocator,
    ui_window: objc.Object,
    view: objc.Object,
    metal_layer: objc.Object,
    renderer: metal.Renderer,
    /// Logical size in points.
    size: geometry.Size(f64),
    /// Pixels per point of the scene's screen.
    scale_factor: f64,
    /// Where the software keyboard is going, in screen coordinates; empty while hidden.
    keyboard_frame: uikit.CGRect,
    /// A zero-size view the metal view offers as its input view while no text field has
    /// focus, so it stays first responder for hardware keys without showing the keyboard.
    no_keyboard_view: objc.Object,

    pub const Options = struct {
        limits: limits_mod.ResourceLimits,
        shaders: []const *const shader_mod.Spec,
    };

    /// Creates the window on `scene`, a connecting UIWindowScene, and makes it key and
    /// visible. The renderer's storage is reserved here, during initialization.
    pub fn init(
        allocator: std.mem.Allocator,
        scene: objc.Object,
        options: *const Options,
    ) !*Window {
        assert(scene.value != null);
        assert(options.limits.window.count_max >= 1);
        const self = try allocator.create(Window);
        errdefer allocator.destroy(self);

        self.allocator = allocator;
        try self.createViews(scene);
        errdefer self.releaseViews();

        var render_limits = backend.RenderLimits.fromResourceLimits(&options.limits);
        render_limits.shaders = options.shaders;
        const viewport = metal_host.framebufferViewport(.{
            .width = self.size.width,
            .height = self.size.height,
            .scale_factor = self.scale_factor,
        }, &render_limits.window);
        try self.renderer.initInPlace(&.{
            .native = self.metal_layer.value,
            .size_px = viewport.size_px,
            .scale_factor = viewport.scale_factor,
        }, &render_limits);

        self.ui_window.msgSend(void, "makeKeyAndVisible", .{});
        assert(self.size.width >= 1);
        assert(self.size.height >= 1);
        return self;
    }

    fn createViews(self: *Window, scene: objc.Object) !void {
        assert(scene.value != null);
        const UIWindow = objc.getClass("UIWindow") orelse return error.ClassNotFound;
        const window = UIWindow.msgSend(objc.Object, "alloc", .{})
            .msgSend(objc.Object, "initWithWindowScene:", .{scene.value});
        if (window.value == null) return error.WindowCreationFailed;
        errdefer window.release();

        const screen = scene.msgSend(objc.Object, "screen", .{});
        assert(screen.value != null);
        const scale_factor = screen.msgSend(f64, "scale", .{});
        assert(scale_factor >= 1);
        const bounds = window.msgSend(uikit.CGRect, "bounds", .{});
        if (bounds.size.width < 1 or bounds.size.height < 1) return error.WindowSizeEmpty;

        const view = try createMetalView(bounds, scale_factor);
        errdefer view.release();
        const UIViewController = objc.getClass("UIViewController") orelse
            return error.ClassNotFound;
        const controller = UIViewController.msgSend(objc.Object, "new", .{});
        if (controller.value == null) return error.WindowCreationFailed;
        controller.msgSend(void, "setView:", .{view.value});
        // The window retains its root view controller, which retains the view.
        window.msgSend(void, "setRootViewController:", .{controller.value});
        controller.release();

        const UIView = objc.getClass("UIView") orelse return error.ClassNotFound;
        const no_keyboard_view = UIView.msgSend(objc.Object, "alloc", .{})
            .msgSend(objc.Object, "initWithFrame:", .{std.mem.zeroes(uikit.CGRect)});
        if (no_keyboard_view.value == null) return error.ViewCreationFailed;
        platform.observeKeyboard(view);

        self.no_keyboard_view = no_keyboard_view;
        self.keyboard_frame = std.mem.zeroes(uikit.CGRect);
        self.ui_window = window;
        self.view = view;
        self.metal_layer = view.msgSend(objc.Object, "layer", .{});
        self.size = geometry.Size(f64).init(bounds.size.width, bounds.size.height);
        self.scale_factor = scale_factor;
        assert(self.metal_layer.value != null);
    }

    fn createMetalView(bounds: uikit.CGRect, scale_factor: f64) !objc.Object {
        assert(bounds.size.width >= 1);
        assert(scale_factor >= 1);
        const view_class = objc.getClass(platform.metal_view_class_name) orelse
            return error.ClassNotFound;
        const view = view_class.msgSend(objc.Object, "alloc", .{})
            .msgSend(objc.Object, "initWithFrame:", .{bounds});
        if (view.value == null) return error.ViewCreationFailed;
        // UIView propagates its content scale to its backing layer's contentsScale.
        view.msgSend(void, "setContentScaleFactor:", .{scale_factor});
        const layer = view.msgSend(objc.Object, "layer", .{});
        const CAMetalLayer = objc.getClass("CAMetalLayer").?;
        assert(layer.msgSend(bool, "isKindOfClass:", .{CAMetalLayer.value}));
        layer.msgSend(void, "setPixelFormat:", .{uikit.pixel_format_bgra8_unorm});
        // Every core frame clears the whole drawable, so the layer composites as opaque.
        layer.msgSend(void, "setOpaque:", .{true});
        // Two fingers must reach the view for core to recognise a pinch.
        view.msgSend(void, "setMultipleTouchEnabled:", .{true});
        return view;
    }

    /// The view's size in points, its screen's scale, the edges system UI covers, and the
    /// system's light or dark setting. The bottom edge includes the software keyboard while
    /// it shows.
    pub const Layout = struct {
        size: geometry.Size(f64),
        scale_factor: f64,
        safe_area: element.Edges,
        appearance: Appearance,
    };

    pub fn readLayout(self: *const Window) Layout {
        assert(self.view.value != null);
        const bounds = self.view.msgSend(uikit.CGRect, "bounds", .{});
        const traits = self.view.msgSend(objc.Object, "traitCollection", .{});
        const scale_factor = traits.msgSend(f64, "displayScale", .{});
        const style = traits.msgSend(c_long, "userInterfaceStyle", .{});
        const insets = self.view.msgSend(uikit.UIEdgeInsets, "safeAreaInsets", .{});
        assert(insets.top >= 0);
        assert(insets.bottom >= 0);
        // The keyboard covers the home indicator, so the larger of the two is the inset.
        const bottom = @max(insets.bottom, self.keyboardOverlap(bounds));
        return .{
            .size = geometry.Size(f64).init(bounds.size.width, bounds.size.height),
            // A view not yet in a window reports scale 0; keep the screen's until it is.
            .scale_factor = if (scale_factor >= 1) scale_factor else self.scale_factor,
            .safe_area = .{
                .top = @floatCast(insets.top),
                .right = @floatCast(insets.right),
                .bottom = @floatCast(bottom),
                .left = @floatCast(insets.left),
            },
            .appearance = if (style == uikit.user_interface_style_dark) .dark else .light,
        };
    }

    /// How far the keyboard reaches up from the view's bottom edge, in points. The frame is
    /// kept in screen coordinates and converted here, so a rotation that moves the view
    /// under a keyboard already shown reads the right overlap.
    fn keyboardOverlap(self: *const Window, bounds: uikit.CGRect) f64 {
        assert(bounds.size.height >= 0);
        const frame = self.keyboard_frame;
        if (frame.size.width < 1 or frame.size.height < 1) return 0;
        const scene = self.ui_window.msgSend(objc.Object, "windowScene", .{});
        if (scene.value == null) return 0;
        const screen = scene.msgSend(objc.Object, "screen", .{});
        const space = screen.msgSend(objc.Object, "coordinateSpace", .{});
        assert(space.value != null);
        const local = self.view.msgSend(uikit.CGRect, "convertRect:fromCoordinateSpace:", .{
            frame,
            space.value,
        });
        const bounds_bottom = bounds.origin.y + bounds.size.height;
        const overlap = std.math.clamp(bounds_bottom - local.origin.y, 0, bounds.size.height);
        // A floating or undocked iPad keyboard ends above the bottom edge and covers no
        // strip of it; it overlays content instead of insetting it.
        const docked = local.origin.y + local.size.height >= bounds_bottom - 1;
        assert(overlap >= 0);
        return if (docked) overlap else 0;
    }

    /// Adopts a new size and scale from `readLayout`; the drawable follows on the next
    /// frame the presenter draws.
    pub fn applySize(self: *Window, size: geometry.Size(f64), scale_factor: f64) void {
        assert(size.width >= 1);
        assert(size.height >= 1);
        assert(scale_factor >= 1);
        if (scale_factor != self.scale_factor) {
            self.view.msgSend(void, "setContentScaleFactor:", .{scale_factor});
        }
        self.size = size;
        self.scale_factor = scale_factor;
    }

    /// Asks the scene to rotate to `mask`, a `UIInterfaceOrientationMask`. The rotation
    /// arrives later as a layout pass.
    pub fn requestOrientation(self: *const Window, mask: c_ulong) void {
        assert(mask != 0);
        const scene = self.ui_window.msgSend(objc.Object, "windowScene", .{});
        assert(scene.value != null);
        const Preferences = objc.getClass("UIWindowSceneGeometryPreferencesIOS") orelse return;
        const preferences = Preferences.msgSend(objc.Object, "alloc", .{})
            .msgSend(objc.Object, "initWithInterfaceOrientations:", .{mask});
        assert(preferences.value != null);
        defer preferences.release();
        scene.msgSend(void, "requestGeometryUpdateWithPreferences:errorHandler:", .{
            preferences.value,
            @as(?*anyopaque, null),
        });
    }

    pub fn deinit(self: *Window) void {
        assert(self.ui_window.value != null);
        assert(self.view.value != null);
        self.renderer.deinit();
        self.releaseViews();
        self.allocator.destroy(self);
    }

    fn releaseViews(self: *Window) void {
        assert(self.ui_window.value != null);
        platform.unobserveKeyboard(self.view);
        self.no_keyboard_view.release();
        self.no_keyboard_view = .{ .value = null };
        self.ui_window.msgSend(void, "setHidden:", .{true});
        self.view.release();
        self.ui_window.release();
        self.view = .{ .value = null };
        self.ui_window = .{ .value = null };
    }
};
