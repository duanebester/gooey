//! Gooey's iOS platform: UIKit for the app, scene, window, and view; the macOS backend's
//! Metal renderer, CoreText text, and CoreGraphics images and SVG for everything drawn.

pub const platform = @import("platform.zig");
pub const window = @import("window.zig");
pub const uikit = @import("uikit.zig");
pub const core_host = @import("core_host.zig");
pub const touch = @import("touch.zig");
pub const play = @import("play.zig");

pub const metal = @import("../macos/metal/metal.zig");

pub const Platform = platform.IosPlatform;
pub const PlatformWindow = window.Window;

pub const IosPlatform = platform.IosPlatform;
pub const Window = window.Window;
pub const Renderer = metal.Renderer;
