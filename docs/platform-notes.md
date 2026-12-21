# Platform notes

See the [platform compatibility matrix](platform-compatibility.md) for reference chat checks.

Facts the code depends on that are not visible in it.

- `src/text/text_system.zig` (shape cache hit): cached glyphs are copied before the mutex is
  released, because another thread can evict the entry afterwards (use-after-free race).
- `src/platform/macos/core_host.zig` (`start`): the main thread spin-waits for the render
  loop so the first tick cannot race the CADisplayLink onto its run loop.
- `src/platform/macos/metal/atlas_textures.zig`: atlas upload ordering relies on Metal hazard
  tracking being enabled on the texture.
- `src/platform/linux/vk_surface_wayland.zig` (`swapchainDestroyEnd`): the double roundtrip
  drains `wl_buffer.release` events for Mesa's internal per-image buffers; a libwayland
  "queue destroyed while proxies still attached" warning can still appear and is not a leak.
- `src/platform/linux/clipboard.zig`: the drag-and-drop stub callbacks prevent null-pointer
  crashes on compositors such as Hyprland that dispatch those events.
- `src/platform/macos/input_view.zig`: `characters` stays null for Cmd key equivalents,
  because reading them can crash.
- `src/text/types.zig`: at the release-tracking capacity in release builds, fonts are leaked
  instead of crashing.
- `src/core/app.zig` and every `src/platform/*/core_host.zig`: the app and host must stay at
  their address after init, because handlers, `Cx`, and bound callbacks capture pointers.

## Apple video

Run the example with `GOOEY_VIDEO=/path/to/clip.mp4 zig build run-video-player`. For iOS,
place the clip at `video/clip.mp4` under the directory passed to `-Dios-assets` and run
`zig build ios-sim -Dexample=video-player -Dios-assets=<directory>`.

`ResourceLimits.video_4k` opts into one player and one texture slot up to 4096 × 2160.
The slot can pin 135 MiB at the BGRA8 ceiling: the current frame plus three GPU submissions.
Metal wraps IOSurface planes without copying or uploading pixels. Each display tick checks
for at most one new frame per slot; wrapping it creates at most two OS texture objects.
Each GPU submission retains those planes until its command buffer completes. Keep fragment
derivatives ahead of non-uniform discards in the texture shader.

Gooey reserves its own bookkeeping at init. AVFoundation still creates an `AVPlayerItem`
per open, CoreVideo creates texture wrappers per new frame, and macOS acquires an OS activity
token while playing to prevent idle display sleep. `TextureSlots.withdraw` waits for an
active render pull before tearing down its producer; that wait has no time limit.

## Pulsed animation

A pulsed mesh (`Painter.trianglesPulse`, `Painter.circlePulse`) changes opacity over time
without a rebuild when its host redraws the last packed frame. Such a host sets
`Window.redraws_pulses` before its event loop and calls `PackedFrame.animate` each tick.
It skips unchanged steps unless custom shaders, new textures or a failed presentation need
a redraw. Other hosts rebuild at display rate while a frame holds a pulse, as
`animation.loop` does, so they animate correctly at the old cost.

| Host | Redraws pulses |
| --- | --- |
| macOS (Metal) | Yes: the display link runs for each changed step and `FramePresenter` redraws |
| Web (WebGPU) | Yes: each animation frame checks for changes |
| iOS (Metal) | Yes: as on macOS |
| Linux Wayland (Vulkan, CPU) | Yes: the render thread redraws each changed step |
| Linux (fbdev, EVE) | No |
| Windows (Vulkan, DX11) | No |

The Linux Wayland host waits for the compositor's frame callback before each pulse redraw,
without the 50 ms timeout a built frame gets, so a window the compositor stops drawing
stops animating.

The Apple hosts pause the display link between steps more than 25 ms apart. The deadline
timer wakes the main thread at the next step, which restarts the link, so the redraw still
lands on vsync and an occluded window neither ticks nor draws. A blinking caret runs the link
twice a second, and a spinner 13 times. Smooth pulses and animated custom shaders keep the
link running.

Remaining work:

- [ ] Windows: redraw the last packed frame on a vsync-paced timer while
  `packed_frame.pulse_count > 0`, then set `redraws_pulses`.
- [ ] Move quads and sprites onto pulses, for loaders drawn as boxes or icons.
