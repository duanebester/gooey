# Accessibility

Gooey 0.4.0 describes its UI to screen readers through fields on elements. A box takes an
optional `a11y` annotation (`ui.A11y`), and a handler asks the screen reader to speak with
`Effects.announce`. There is no push and pop builder and no separate accessibility id: the
box's own `ElementId` and laid-out bounds identify the node.

The public names are:

- `gooey.ui.A11y`: the annotation struct that `ui.Box.a11y` takes.
- `gooey.accessibility.Role`, `State`, `Live`, `HeadingLevel`, and `Orientation`, and
  nothing else. `gooey.ui.Role` is the same enum as `gooey.accessibility.Role`.

The framework's tree, bridges, and debug helpers live in `gooey.internals.accessibility`.
Nothing in `gooey.internals` is pinned by `src/api_check.zig`, so do not build on it.

## Contents

- [How it works](#how-it-works)
- [Components that are already accessible](#components-that-are-already-accessible)
- [Making a custom element accessible](#making-a-custom-element-accessible)
- [Announcements and live regions](#announcements-and-live-regions)
- [Roles, states, and live values](#roles-states-and-live-values)
- [Platform bridges](#platform-bridges)
- [Capacity limits](#capacity-limits)
- [Testing](#testing)
- [Known gaps](#known-gaps)
- [References](#references)

## How it works

1. **Build.** When a box with `a11y` is built, its strings are copied into the frame's
   text bytes, so a label may come from a buffer local to the render function.
2. **Emit.** Each box with `a11y` becomes one accessibility node with the box's laid-out
   bounds and its depth among accessible ancestors. `focused` is set when the box holds
   keyboard focus. Boxes without `a11y` add no node and no nesting level, and `ui.text`
   adds no node at all: visible text is not read unless a box around it names it.
3. **Publish.** When a frame is presented, the main thread asks the platform bridge
   whether a screen reader is running. It asks on the first frame and then at most once
   per second of the window's clock (`screen_reader.poll_interval_ns`). When none runs,
   that check is the whole cost. When one runs, the nodes go into a fixed-size tree that
   diffs against the previous frame and hands the bridge only new, changed, and removed
   elements, the frame's announcements, and the focus change.

The tree matches elements across frames by a fingerprint of role, label, parent, and
position among siblings. A changed `label` therefore reads as a new element, not as a
change to the old one. This matters for live regions (see below).

## Components that are already accessible

The `gooey-components` package sets `a11y` for you. Each component that has an
`accessible_name` field uses it as the screen-reader name and otherwise falls back to the
field shown in the table.

| Component    | Role       | Name fallback      | Description field        | Other fields set |
| ------------ | ---------- | ------------------ | ------------------------ | ---------------- |
| `Button`     | `button`   | `label`            | none                     | `disabled`       |
| `Checkbox`   | `checkbox` | `label`            | `accessible_description` | `checked`        |
| `Select`     | `combobox` | `placeholder`      | `accessible_description` | value, expanded  |
| `TextInput`  | `textbox`  | `placeholder`      | `accessible_description` | value (the text) |
| `TextArea`   | `textarea` | `placeholder` only | none                     | value (the text) |
| `CodeEditor` | `textarea` | `placeholder` only | none                     | value (the text) |
| `Modal`      | `dialog`   | `key`              | `accessible_description` | none             |

`TextArea` and `CodeEditor` have no `accessible_name`; `CodeEditor` says "Code editor"
when its placeholder is empty. `Select` also sets `has_popup` and `disabled`, and its value
is the chosen option, or the placeholder when nothing is chosen. Its open menu is a
`listbox` of `option` nodes, each with its label and set position, and the chosen one
`selected`; near the window's bottom it opens above the combobox. `List`
adds no node of its own; each row annotates itself. The charts package adds no node
either: `accessible_title`, `accessible_description`, `describe(buf)`, and
`summarize(buf)` produce text, and the app puts that text on a box's `a11y`.

From `src/examples/accessible_form.zig`, a labelled group of buttons:

```zig
const FormActions = struct {
    pub fn render(_: FormActions, cx: *Cx) void {
        cx.render(ui.box(.{
            .style = .{ .direction = .row, .gap = 16 },
            .a11y = .{ .role = .group, .label = "Form actions" },
        }, .{
            Button{
                .label = "Submit",
                .accessible_name = "Submit registration form",
                .size = .large,
                .on_click = cx.on(State.submit, .{}),
            },
            Button{
                .label = "Reset",
                .accessible_name = "Reset form to default values",
                .variant = .secondary,
                .size = .large,
                .on_click = cx.on(State.reset, .{}),
            },
        }));
    }
};
```

A text field and a select with names and descriptions, from the same file:

```zig
TextInput{
    .key = "name",
    .bind = s.name.binding(cx),
    .placeholder = "Enter your full name",
    .accessible_name = "Full name, required field",
    .accessible_description = if (errors.name) "Error: Name is required" else null,
    .width = 300,
    .border_color = if (errors.name) error_color else null,
},
```

```zig
Select{
    .key = "experience",
    .options = components.choices(&State.experience_options, State.selectExperience),
    .selected = self.experience_level,
    .placeholder = "Select your experience level",
    // The default 200 is narrower than this placeholder (~202 pt
    // of text) plus padding and the chevron.
    .width = 260,
    .accessible_name = "Experience level",
    .accessible_description = "Select how experienced you are with our products",
},
```

## Making a custom element accessible

Set `a11y` on the box that the user interacts with, so the node's bounds match the click
target. `role` is required; every other field has a default.

| `ui.A11y` field | Type           | Meaning                                            |
| --------------- | -------------- | -------------------------------------------------- |
| `role`          | `Role`         | What the element is. Required.                     |
| `label`         | `?[]const u8`  | The name a screen reader speaks. Part of identity. |
| `value`         | `?[]const u8`  | Current value, such as a field's text or a choice. |
| `description`   | `?[]const u8`  | Help text read after the name.                     |
| `checked`       | `bool`         | A checkbox, radio, or switch is on.                |
| `selected`      | `bool`         | Chosen in a collection, such as a listbox option.  |
| `disabled`      | `bool`         | The element does not respond to input.             |
| `expanded`      | `bool`         | A disclosure, such as a combobox, is open.         |
| `has_popup`     | `bool`         | Activating the element opens a popup.              |
| `heading_level` | `HeadingLevel` | `.none` (default) or `.h1` to `.h6`.               |
| `live`          | `Live`         | How changes inside the element are reported.       |
| `pos_in_set`    | `?u16`         | One-based position among `set_size` siblings.      |
| `set_size`      | `?u16`         | Number of siblings in the set.                     |
| `href`          | `?[]const u8`  | A link target. VoiceOver reads it as the URL.      |

A heading, from `src/examples/accessible_form.zig`. The label repeats the visible text
because the `ui.text` child is not read:

```zig
const Heading = struct {
    text: []const u8,
    level: @FieldType(ui.A11y, "heading_level"),
    size: u16,
    weight: @FieldType(ui.Text, "weight"),
    color: ui.Color,

    pub fn render(self: Heading, cx: *Cx) void {
        cx.render(ui.box(.{
            .a11y = .{ .role = .heading, .label = self.text, .heading_level = self.level },
        }, .{
            ui.text(self.text, .{
                .size = self.size,
                .weight = self.weight,
                .color = .{ .rgba = self.color },
            }),
        }));
    }
};
```

A clickable header cell exposed as a button, from `src/examples/data_table_example.zig`:

```zig
cx.render(ui.box(.{
    .key = .{ .name = name },
    .on_click = cx.on(State.sortBy, .{ .arg = @as(u32, index) }),
    .a11y = .{ .role = .button, .label = label },
    .style = cell_style(width, header_height),
}, .{ui.text(label, .{ .size = 13, .weight = .semibold, .color = .text })}));
```

A radio option with its state and set position, from `src/examples/accessible_form.zig`
(the visual children are elided):

```zig
cx.render(ui.box(.{
    .key = .{ .name = self.label },
    .style = .{ .direction = .row, .gap = 8, .alignment = .center_cross },
    .focusable = true,
    .tab_stop = self.selected,
    .on_click = self.on_select,
    .on_key = self.on_key,
    .a11y = .{
        .role = .radio,
        .label = self.label,
        .checked = self.selected,
        .pos_in_set = self.pos_in_set,
        .set_size = self.set_size,
    },
}, .{
    // ... the circle and the label text ...
}));
```

The enclosing radio group is a box with `.a11y = .{ .role = .group, .label = self.label }`.
Only the selected option is a Tab stop, so Tab enters the group there and leaves it in one
press, and each option's `on_key` handler (`RadioKeys` in the example) selects the next or
previous option on the arrow keys, wrapping, and moves focus to it, as a native radio group
does.

Keyboard access is separate from the annotation. Tab and Shift+Tab move focus in tree
order among boxes with `focusable = true`, skipping those that also set `tab_stop = false`,
which a click or `effects.focus` still focuses and the control's own keys reach, as a
listbox's arrow keys reach its options. Enter or Space clicks the focused box: its
`on_click` runs as a pointer click's would. Both happen only when no `on_key` handler on the
focus path stopped the key, so a text field keeps Space and an editor keeps Tab. A held key's
repeats and Cmd, Ctrl, or Alt chords do not click. A custom control that keyboard users must
reach needs only `focusable = true` beside its `on_click`.

While a modal is open, Tab cycles through the modal's controls only, and focus left behind
it is dropped, so a key cannot reach what the pointer cannot.

When the focused element stops rendering or stops taking focus, such as a deleted row's
button or an option chosen with the pointer, focus passes to its nearest focusable
ancestor, such as the option's combobox; else to the next Tab stop after it in the frame
it left, such as the next row's control; else to the previous one. The next Tab continues
from there, and keyboard focus keeps its ring.

Focus that the keyboard moved, by Tab or by a handler reacting to a key, draws a focus ring:
2 px of the theme's `border_focus`, 2 px outside the focused box and following its corners.
A pointer press focuses too, but draws no ring, as a browser's `:focus-visible` does. The
keyboard's move also scrolls the innermost scroll box around the focused box, so the box
and its ring are in view, and so does a later layout change that moves or resizes the box
within that scroll box's content, such as error text appearing above it. A wheel scroll
does not move the box within the content, so it scrolls keyboard focus away freely.

A control with keys of its own, such as `Select`, gives its box an `on_key` handler bound
to state it retained with `cx.retain`, and presses its own parts with `effects.click(id)`,
which runs that element's `on_click`. `Select` keeps focus on the combobox until the menu
opens, then on the highlighted option, so a screen reader follows the highlight:

| Focus on  | Key                     | Does                                              |
| --------- | ----------------------- | ------------------------------------------------- |
| combobox  | Enter, Space, Down, Up  | opens on the selected option, or the first        |
| combobox  | Enter, Space (open)     | closes                                            |
| option    | Down, Up, Home, End     | moves to the next, previous, first, or last       |
| option    | Enter, Space            | chooses it and returns to the combobox            |
| either    | Esc (open)              | closes and returns to the combobox                |
| either    | Tab, Shift+Tab (open)   | closes and moves to the next or previous control  |

## Announcements and live regions

### Announcements

A handler that takes `*Effects` can ask the screen reader to speak. From
`src/examples/accessible_form.zig`, wired with `cx.on(State.submit, .{})`:

```zig
/// Announces the outcome: errors assertively, success politely.
pub fn submit(self: *State, effects: *Effects) void {
    if (self.validate()) {
        self.form_submitted = true;
        self.show_success = true;
        effects.announce("Form submitted successfully!", .polite);
    } else {
        effects.announce("Please fix the errors in the form", .assertive);
    }
}
```

The rules, all asserted or enforced in `src/core/handler.zig` and `src/core/records.zig`:

- The text must not be empty, and the politeness must be `.polite` or `.assertive`.
- One announcement per handler call.
- The text is copied after the handler returns, so point it at a constant or app state,
  not at a buffer on the handler's stack.
- The next built frame carries the announcement, and only that frame; the screen reader
  receives it when that frame is flipped on.
- Announcements waiting for a build behave as two live regions (contract §4,
  "Announcements"): one assertive, which a newer assertive one replaces, and up to
  `a11y.announcement_polite_pending_max` polite ones, of which a newer one replaces the
  oldest. The survivors are spoken in the order they were announced.
- A text longer than `a11y.announcement_message_bytes_max` (128 bytes at `standard`)
  panics, naming the field.

`.polite` waits for the screen reader to finish speaking. `.assertive` interrupts it.

### Live regions

An element is a live region when its `live` is `.polite` or `.assertive`. Roles `.alert`
and `.status` are live by default (assertive and polite) even with `live = .off`.

The tree announces a live region when an element it already knows changes its value,
description, or state. It speaks the `value`, or the `label` when there is no value. It
does not announce an element that has just appeared, and since `label` is part of an
element's identity, a changed label counts as a new element. So:

- Keep a live region's `label` fixed and put the changing text in `value`.
- For a message that appears, such as a validation error, also call `effects.announce`
  from the handler that caused it.

`accessible_form` does both. Its error message is an assertive alert:

```zig
/// An assertive live region, so the error is read when it appears.
const ErrorMessage = struct {
    message: []const u8,

    pub fn render(self: ErrorMessage, cx: *Cx) void {
        assert(self.message.len > 0);
        cx.render(ui.box(.{
            .style = .{ .direction = .row, .gap = 4, .alignment = .center_cross },
            .a11y = .{ .role = .alert, .label = self.message, .live = .assertive },
        }, .{
            ui.text("\u{26A0}", .{ .size = 12, .color = .{ .rgba = error_color } }),
            ui.text(self.message, .{ .size = 12, .color = .{ .rgba = error_color } }),
        }));
    }
};
```

The alert appears in the same frame as the `submit` announcement above, which is what the
screen reader speaks.

## Roles, states, and live values

These lists are copied from `src/accessibility/types.zig`.

`Role`:

- Atomic widgets: `button`, `checkbox`, `radio`, `switch_`, `link`.
- Text input: `textbox` (single line), `textarea` (multi-line), `searchbox`, `spinbutton`.
- Selection: `combobox`, `listbox`, `option`, `menu`, `menuitem`, `menubar`.
- Navigation: `tab`, `tablist`, `tabpanel`.
- Disclosure: `tree`, `treeitem`.
- Sliders: `slider`, `scrollbar`.
- Structure: `group`, `region`, `dialog`, `alertdialog`, `toolbar`, `tooltip`.
- Status: `alert`, `status`, `progressbar`.
- Document: `heading`, `paragraph`, `list`, `listitem`, `img`, `separator`.
- Special: `presentation` (explicitly not accessible), `none`.

Each role maps to a platform role in `Role.toNSRole`, `Role.toUiaControlType`, and
`Role.toAriaRole`.

`State` is a 16-bit packed struct: `focused`, `selected`, `checked`, `pressed`, `expanded`,
`disabled`, `readonly`, `required`, `invalid`, `busy`, `hidden`, `has_popup`. The core sets
`focused` from keyboard focus and copies `selected` (0.4.2), `checked`, `disabled`,
`expanded`, and `has_popup` from `ui.A11y`. `ui.A11y` has no field for the other six, so
they are always false.

`Live`: `off`, `polite`, `assertive`.

`HeadingLevel` (the type of `ui.A11y.heading_level`): `none`, `h1`, `h2`, `h3`, `h4`, `h5`,
`h6`.

## Platform bridges

All bridges live in `src/accessibility/`.

| Platform | Bridge               | API              | Status                                     |
| -------- | -------------------- | ---------------- | ------------------------------------------ |
| macOS    | `mac_bridge.zig`     | NSAccessibility  | Tree, announcements, press                 |
| Windows  | `windows_bridge.zig` | UI Automation    | Tree, announcements, press and focus       |
| Web      | `web_bridge.zig`     | Hidden ARIA DOM  | Partial attributes, announcements, actions |
| Linux    | none                 | none             | No screen-reader support                   |

**macOS.** The bridge keeps a pool of `NSAccessibilityElement` objects keyed by
fingerprint. It sets role, label, value (a toggle without a value reports `checked` as 0 or
1), enabled, focused, `selected` for options, tabs, and tree items, screen frame, parent,
and children. Text fields also answer the selected range, character count, and line and
range queries. It posts focus-changed, value-changed, and selected-text-changed
notifications, and sends announcements with high priority for `.assertive` and medium
for `.polite`. A link's `href` is its URL attribute. VoiceOver's press (VO-Space)
posts a press action. It does not expose `description`,
`heading_level`, `expanded`, `has_popup`, or set positions. It runs only while
`NSWorkspace.isVoiceOverEnabled` is true.

**Windows.** The bridge serves UI Automation providers from a snapshot of the tree. It
exposes control type, name, help text (`description`), focus, enabled, live setting,
heading level, set position and size, ARIA role, bounds in screen pixels, and hit testing.
Patterns by role: Invoke (buttons, links, menu items), Value, Range Value, Toggle, Expand
Collapse, and Selection Item. Invoke and Toggle post a press action and SetFocus a focus
action; they return at once, and a disabled node refuses them.
Announcements are notification events, which need Windows 10 1709. It runs once a client
asks for the root or while `UiaClientsAreListening` is true.

**Web.** The bridge mirrors the tree into a visually hidden DOM under `#gooey-a11y-root`
with ARIA roles. It sets `aria-label`, the state attributes (`aria-checked`,
`aria-disabled`, `aria-expanded`, `aria-haspopup`, and the others from `State`), bounds,
and DOM focus, and speaks announcements through a live region. A click on a hidden
element, which is how screen readers activate one, posts a press action, and focusing it
posts a focus action. It does not set the value,
`description`, heading level, `live`, or set positions. The web host always reports a
screen reader as present, so the tree is published on every frame.

**Linux.** There is no bridge. The AT-SPI bridge never joined the accessibility bus, so it
was removed rather than kept as a stub. Frames still record accessibility nodes (the tests
read them), but nothing is published, and Orca cannot see a Gooey app.

### Actions

A bridge posts an assistive technology's action on a node through an `ActionSink`, naming
the node by the `ElementId` the core gave it. The action waits in the completion ring,
beside its counted slots, and wakes the host like a job result; the next drain routes it
as gpui's `handle_a11y_action` does (`router.routeA11yAction`):

- **Press** runs the node's `on_click`, as Return on a focused control does. A node with
  no `on_click`, such as a labelled card whose clickable area is a child, gets a left
  click at the center of its bounds instead, and the pointer's real position is restored.
- **Focus** moves keyboard focus to a focusable node, ring shown, as Tab does.

A node gone from the rendered frame ignores the action: the user acted on a tree one frame
old. At most `events.a11y_action_pending_max` (2) actions wait for one drain; past it
`post` returns false and the bridge reports a failed action, which the user can repeat.
Setting a value and expanding have no action yet.

## Capacity limits

Every capacity comes from the app's `ResourceLimits` (`src/core/limits.zig`), so a
profile change resizes the frame's node pool, the tree and the platform bridge together.

| Limit                                  | Value             | Past the limit              |
| -------------------------------------- | ----------------- | --------------------------- |
| `a11y.element_count_max`               | 128 to 16,384     | Panics: "elements"          |
| `a11y.announcement_polite_pending_max` | 3 to 63 per build | The oldest is replaced      |
| `a11y.announcement_message_bytes_max`  | 128 B to 256 B    | Panics: longer than slot    |
| `a11y.value_bytes_max`                 | 1 KiB to 32 KiB   | Cut to the caret's lines    |
| `build.box_depth_max`                  | the tree's depth  | Panics: "box depth"         |
| `build.text_bytes_frame_max`           | 16 KiB to 4 MiB   | Panics: "text bytes"        |
| `poll_interval_ns`                     | 1 s               | None: it is the poll period |

By profile, `nano`, `small`, `standard`, `large`, and `ceiling`: elements 128, 512, 2,048,
8,192, and 16,384; pending polite announcements 3, 7, 15, 15, and 63, plus one assertive;
announcement text 128, 128, 128, 256, and 256 bytes; value bytes 1 KiB, 4 KiB, 8 KiB,
16 KiB, and 32 KiB.

A text field's value longer than `a11y.value_bytes_max`, such as a `CodeEditor`'s
document, is cut to the whole lines around its `A11y.selection`, as native text views
expose the text near the caret rather than the document, and the selection the screen
reader reports moves with the cut. The cut moves only when the caret crosses a multiple
of half the budget, so most caret steps read as selection changes, not value changes.
`check()` holds `a11y.value_bytes_max` to at most `build.text_bytes_frame_max`.

`check()` holds `a11y.element_count_max` to at most `build.element_count_frame_max`
(every node is an element).
The frame's node pool, the tree's element tables and each bridge's element slots are all
`a11y.element_count_max`, so the frame's pool is the only check that can fire; it fires
whether or not a screen reader runs. The tree also holds one live-region announcement per
element on top of the explicit ones, so it drops none. Node strings share the frame's
text bytes. `poll_interval_ns` is in `src/core/screen_reader.zig`.

The tree reserves its tables at window initialization from pages that stay non-resident
until a screen reader runs, about 0.48 MiB of address space at `standard`.

The Windows bridge adds its own bounds (`windows_snapshot.zig`, `windows_provider.zig`):
`name_bytes_max` 256, `value_bytes_max` 512, and `description_bytes_max` 256, truncated at
a code point boundary; `change_count_max` 128 property events per frame, past which it
invalidates the whole tree; and twice `a11y.element_count_max` providers, past which it
returns `E_OUTOFMEMORY` to the client and warns once instead of panicking, because the
demand comes from another process.

## Testing

### Manual checklist

- Every control a pointer user can operate has a role and a spoken name.
- Visible text that matters is named by an enclosing box's `label`.
- `checked`, `disabled`, and `expanded` follow the same state that draws the control.
- Headings use `heading_level`, and groups of related controls use `.group`.
- Errors and results are announced when they appear.
- Tab reaches every control in a sensible order, and Enter or Space operates it.
- The focus ring shows where keyboard focus is on every theme the app offers.
- Color is not the only signal of state or error.

### Screen readers

Run the form with `zig build run-accessible-form` on macOS or Windows.

- **macOS, VoiceOver.** Toggle with Cmd+F5. VO is Control+Option: VO+arrows move, VO+Space
  activates, VO+U opens the rotor. VoiceOver ignores synthetic key events, so step through
  by hand.
- **Windows, Narrator or NVDA.** Start Narrator with Ctrl+Win+Enter. So far the tree has
  been checked only with the .NET `UIAutomationClient` from PowerShell, not with Narrator
  or NVDA.
- **Web.** `zig build wasm` builds the todo example for the browser. Inspect
  `#gooey-a11y-root` in the browser's accessibility panel, or use VoiceOver or NVDA in the
  browser.
- **Linux.** There is nothing to test with Orca.

### In-repo tests

`zig build test` runs these, among others:

- `src/testing/goldens/core_checks.zig`, "accessible_form validates, announces, and
  submits on the core": drives the form through the router and checks roles, names,
  descriptions, set positions, `checked` and `expanded`, the assertive announcement, and
  the success alert.
- The same file, "setTheme reaches the next build and announcements ride exactly one
  frame": checks that an announcement is carried by exactly one frame and that
  `heading_level`, `live`, and `href` reach the rendered frame.
- The golden files in `src/testing/goldens/` print an `a11y` section after each step with
  every node's role, bounds, and name. `zig build goldens` rewrites them.
- `src/accessibility/` has unit and integration tests for the tree, fingerprints, and
  bridges; `zig build test-windows` covers the Windows snapshot, providers, and bridge.
- `zig build bench-accessibility` runs the accessibility benchmarks.

These tests read the rendered frame through `gooey.internals`, which is fine for tests in
this repository but is not API.

## Known gaps

- Only the innermost scroll box scrolls to keyboard focus. Focus the pointer gave, which
  draws no ring, is not scrolled to when a layout change moves it.
- Focus that leaves tries the nearest 32 Tab stops on each side; past those, or when a modal
  covers it, it is dropped and the next Tab starts from the first control.
- `Select` has no type-ahead.
- Bridges route press and focus only; set value, expand, and select are not supported.
  macOS has no focus action, because VoiceOver moves its own cursor without asking.
- Linux has no screen-reader support.
- macOS: VoiceOver reports a 0x0 frame for many elements, including headings and radio
  buttons. It does not read plain arrow or Option+arrow caret moves in a `TextInput`,
  because the bridge lacks per-character bounds and text attributes.
- Windows: not yet tried with Narrator or NVDA. Text fields expose only the Value pattern;
  relationships and selection containers are not exposed.
- Web: value, `description`, heading level, and set positions are not exported, and no
  web build of `accessible_form` exists.
- Only macOS publishes `href`; UI Automation has no link-target property and the web
  bridge does not set one.
- `State.pressed`, `readonly`, `required`, `invalid`, `busy`, and `hidden` have no
  `ui.A11y` field, so the core never sets them.
- There is no public query for whether a screen reader is running (contract C8, deferred).

## References

- [WAI-ARIA 1.2](https://www.w3.org/TR/wai-aria-1.2/)
- [ARIA Authoring Practices Guide](https://www.w3.org/WAI/ARIA/apg/)
- [Apple Accessibility](https://developer.apple.com/documentation/accessibility)
- [UI Automation](https://learn.microsoft.com/en-us/windows/win32/winauto/entry-uiauto-win32)
- [WCAG](https://www.w3.org/WAI/standards-guidelines/wcag/)
