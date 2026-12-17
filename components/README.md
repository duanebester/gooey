# Gooey Components

Library controls (`components.Button`, `components.TextInput`, ...) and the
Lucide icon set (`components.Lucide`).

Try every control live in the [components gallery](https://duanebester.github.io/gooey/components/), built from
`src/examples/components.zig` with `zig build wasm-components`.

```zig
const gooey = @import("gooey");
const components = @import("gooey-components");

const Button = components.Button;

fn render(cx: *gooey.Cx) void {
    cx.render(Button{
        .label = "Save",
        .on_click = cx.on(State.save, .{}),
    });
}
```

Add both modules from the same Gooey dependency so component and application
types share one Gooey module instance:

```zig
.imports = &.{
    .{ .name = "gooey", .module = gooey_dependency.module("gooey") },
    .{
        .name = "gooey-components",
        .module = gooey_dependency.module("gooey-components"),
    },
},
```

## Try the controls

Run `zig build run-components` from the repository root, or build the browser gallery with
`zig build wasm-components` and serve `zig-out/web/components`. Switch themes and sizes while
typing to compare the same toolbar without resetting its state.

`Button`, `Select` and `TextInput` accept `.size = .small`, `.medium` (default) or `.large`.
At a theme base size of 16, the standard rows measure 32, 36 and 40 logical pixels. Leave
`padding` unset on fields and selects to use those heights. Explicit padding still works;
the field always reserves enough room for the loaded font, which also drives caret positioning.

Button variants are `.primary`, `.secondary`, `.outline`, `.ghost` and `.danger`. To customize
one state, point `theme.control_palette` at a static `gooey.Theme.ControlPalette`. For example,
set `.primary.hovered` to a background and foreground pair. Unspecified states still use the
theme colors. Set `.focus` separately to keep keyboard focus visible during pointer interaction.
