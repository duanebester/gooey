const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");

const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;
const Theme = gooey.Theme;
const assert = std.debug.assert;

pub const App = gooey.App(State, render, .{
    .title = "Components · Gooey",
    .width = 760,
    .height = 540,
    .limits = limits,
    .keymap = gooey.keymaps.text_default,
    .fonts = .{ .mono = .{ .system = .monospace } },
});

pub const main = App.main;

// One input and three fixed menus share the small profile. Even with all menus open,
// the gallery has under 128 elements, fewer than 48 static text runs, and no image,
// network, or disk work. Input and preedit each cap at 256 bytes, leaving room for
// gallery text in the 4,096-glyph paint budget. Both font families load at startup.
// The published gallery fills the browser window, so it takes the ceiling window budget.
// A smaller cap forces a blurry fractional scale: a 6K display's full window is
// 6016x3384 px at 2x, and 7680x4320 also covers 8K at 1x. On the web this budget only
// caps the canvas size; the browser sizes the GPU surface to the real window.
const limits: gooey.ResourceLimits = blk: {
    var profile: gooey.ResourceLimits = .small;
    profile.window = gooey.ResourceLimits.ceiling.window;
    profile.text.fonts.mono_variants = &.{ .regular, .semibold };
    profile.text.input.bytes_max = 256;
    break :blk profile;
};

const custom_theme: Theme = blk: {
    var theme = Theme.light;
    theme.primary = ui.Color.hex(0x06684f);
    theme.accent = ui.Color.hex(0x007f60);
    theme.border_focus = theme.accent;
    theme.link = theme.accent;
    theme.font_size_base = 18;
    theme.radius_sm = 10;
    theme.radius_md = 18;
    theme.radius_lg = 24;
    break :blk theme;
};

const Palette = enum {
    light,
    dark,
    latte,
    macchiato,
    custom,

    const labels = &.{ "Light", "Dark", "Catppuccin Latte", "Catppuccin Macchiato", "Custom Mint" };

    fn theme(self: Palette) *const Theme {
        return switch (self) {
            .light => &Theme.light,
            .dark => &Theme.dark,
            .latte => &Theme.catppuccin_latte,
            .macchiato => &Theme.catppuccin_macchiato,
            .custom => &custom_theme,
        };
    }
};

const Availability = enum {
    all,
    enabled,
    disabled,

    const labels = &.{ "All states", "Enabled", "Disabled" };
};

const Sample = enum {
    primary,
    secondary,
    outline,
    ghost,
    danger,
    disabled,

    const values = std.enums.values(Sample);

    fn label(self: Sample) []const u8 {
        return switch (self) {
            .primary => "Primary",
            .secondary => "Secondary",
            .outline => "Outline",
            .ghost => "Ghost",
            .danger => "Danger",
            .disabled => "Disabled",
        };
    }
};

const Field = gooey.TextBuffer(limits.text.input.bytes_max);

const State = struct {
    palette: Palette = .light,
    size: Theme.ControlSize = .medium,
    query: Field = .{},
    availability: Availability = .all,
    visible: std.EnumSet(Sample) = .full,
    last_pressed: ?Sample = null,
    toggle_checked: bool = true,
    toggle_on: bool = false,
    starred: bool = false,
    toggle_choice: u32 = 0,
    plan: Plan = .free,
    settings_tab: SettingsTab = .account,
    notes_read_only: Field = .init("Release notes are locked.\nSelect and copy them."),
    notes_disabled: Field = .init("Comments are closed."),
    volume: f32 = 40,
    // A late default shows the menu opening scrolled to its selected row.
    fruit: u32 = 28,
    search: Field = .{},
    fruit_query: Field = .{},
    fruit_pick: ?u32 = null,
    // Looping indicators stay off by default so the gallery idles between inputs.
    busy: bool = false,
    archive_open: bool = false,
    toasts: components.ToastQueue = .{},

    const fruits = &.{
        "Apple",      "Apricot",   "Banana",    "Blackberry",   "Blueberry", "Cherry",
        "Coconut",    "Cranberry", "Date",      "Dragon fruit", "Fig",       "Grape",
        "Grapefruit", "Guava",     "Kiwi",      "Lemon",        "Lime",      "Lychee",
        "Mango",      "Melon",     "Nectarine", "Orange",       "Papaya",    "Peach",
        "Pear",       "Pineapple", "Plum",      "Pomegranate",  "Raspberry", "Strawberry",
    };

    fn select_fruit(self: *State, fruit: u32) void {
        assert(fruit < fruits.len);
        self.fruit = fruit;
    }

    fn pick_fruit(self: *State, fruit: u32) void {
        assert(fruit < fruits.len);
        self.fruit_pick = fruit;
    }

    fn toggle_star(self: *State) void {
        self.starred = !self.starred;
    }

    fn ask_archive(self: *State, dialog: gooey.ElementId, effects: *Effects) void {
        self.archive_open = true;
        effects.focus(components.ConfirmDialog.focus_target(dialog));
    }

    fn archive(self: *State, effects: *Effects) void {
        assert(self.archive_open);
        self.archive_open = false;
        self.toast(.{ .title = "Project archived", .tone = .success }, effects);
    }

    fn keep(self: *State) void {
        assert(self.archive_open);
        self.archive_open = false;
    }

    fn toast_tone(self: *State, tone: Theme.AlertTone, effects: *Effects) void {
        self.toast(switch (tone) {
            .default, .success => .{ .title = "Changes saved", .tone = .success },
            .warning => .{ .title = "Storage almost full", .tone = .warning },
            .danger => .{ .title = "Upload failed", .description = "Try again.", .tone = .danger },
        }, effects);
    }

    // Four toasts fit; a fifth waits for one to expire rather than evicting it.
    fn toast(self: *State, options: components.ToastOptions, effects: *Effects) void {
        self.toasts.push(options, effects) catch |err| switch (err) {
            error.ToastQueueFull => effects.announce("Too many notifications", .polite),
        };
    }

    fn toggle_busy(self: *State) void {
        self.busy = !self.busy;
    }

    fn toggle_check(self: *State) void {
        self.toggle_checked = !self.toggle_checked;
    }

    fn toggle_switch(self: *State) void {
        self.toggle_on = !self.toggle_on;
    }

    fn select_choice(self: *State, choice: u32) void {
        assert(choice < 3);
        self.toggle_choice = choice;
    }

    fn select_plan(self: *State, plan: Plan) void {
        self.plan = plan;
    }

    fn select_settings_tab(self: *State, tab: SettingsTab) void {
        self.settings_tab = tab;
    }

    fn select_palette(self: *State, palette: Palette, effects: *Effects) void {
        self.palette = palette;
        effects.setTheme(palette.theme());
    }

    fn select_size(self: *State, size: Theme.ControlSize) void {
        self.size = size;
    }

    fn select_availability(self: *State, availability: Availability) void {
        self.availability = availability;
    }

    fn apply_filters(self: *State, effects: *Effects) void {
        const query = std.mem.trim(u8, self.query.text(), " \t");
        var visible: std.EnumSet(Sample) = .empty;
        for (Sample.values) |sample| {
            const available = switch (self.availability) {
                .all => true,
                .enabled => sample != .disabled,
                .disabled => sample == .disabled,
            };
            if (!available) continue;
            if (query.len > sample.label().len) continue;
            if (std.ascii.findIgnoreCase(sample.label(), query) != null) visible.insert(sample);
        }
        self.visible = visible;
        self.last_pressed = null;
        const message = if (visible.count() == 0) "No matching buttons" else "Filters applied";
        effects.announce(message, .polite);
    }

    fn press_sample(self: *State, sample: Sample, effects: *Effects) void {
        assert(sample != .disabled);
        if (!self.visible.contains(sample)) return;
        self.last_pressed = sample;
        effects.announce(sample.label(), .polite);
    }
};

const Plan = enum {
    free,
    pro,
    team,

    const labels: []const []const u8 = &.{ "Free", "Pro", "Team" };
};

const SettingsTab = enum {
    account,
    password,
    billing,

    const labels: []const []const u8 = &.{ "Account", "Password", "Billing" };
};

const controls_row: ui.Style = .{
    .direction = .row,
    .width = .fill,
    .wrap = true,
    .gap = 8,
    .alignment = .center_cross,
};

fn render(cx: *Cx) void {
    cx.render(ui.box(.{
        .key = .{ .name = "gallery" },
        .style = .{
            .width = .fill,
            .height = .fill,
            .background = .bg,
            .scroll = .{},
            .alignment = .center_cross,
            // The notch, home indicator and rounded corners on iOS; zero elsewhere.
            .padding = cx.safeArea().plus(.all(24)),
        },
    }, .{ui.box(.{ .style = .{ .width = .fill, .width_max = 680, .gap = 16 } }, .{
        Header{},
        Toolbar{},
        ButtonGallery{},
        IconGallery{},
        ToggleGallery{},
        SegmentGallery{},
        TabsGallery{},
        TextAreaGallery{},
        RangeGallery{},
        SearchGallery{},
        FeedbackGallery{},
        OverlayGallery{},
    })}));
}

const Header = struct {
    pub fn render(_: Header, cx: *Cx) void {
        const state = cx.state(State);
        const family: @FieldType(ui.Text, "family") = if (state.palette == .custom) .mono else .app;
        const title = "Component gallery";
        cx.render(ui.box(.{ .style = .{ .width = .fill, .gap = 8 } }, .{
            ui.text("GOOEY / PLAYGROUND", .{
                .size = 12,
                .weight = .semibold,
                .color = .link,
                .family = family,
            }),
            ui.box(.{ .style = controls_row }, .{
                ui.box(.{
                    .style = .{ .width = .fill, .width_min = 262 },
                    .a11y = .{ .role = .heading, .label = title, .heading_level = .h1 },
                }, .{ui.text(title, .{ .size = 29, .weight = .semibold, .family = family })}),
                components.Select{
                    .key = "theme",
                    .accessible_name = "Theme",
                    .options = components.choices(Palette.labels, State.select_palette),
                    .selected = @backingInt(state.palette),
                    .width = 236,
                },
                components.Select{
                    .key = "size",
                    .accessible_name = "Control size",
                    .options = components.choices(
                        &.{ "Small", "Medium", "Large" },
                        State.select_size,
                    ),
                    .selected = @backingInt(state.size),
                    .width = 116,
                },
            }),
            ui.text("Compare controls across themes and sizes.", .{
                .size = 14,
                .color = .subtext,
                .wrap = .words,
                .family = family,
            }),
        }));
    }
};

const Toolbar = struct {
    pub fn render(_: Toolbar, cx: *Cx) void {
        const state = cx.state(State);
        cx.render(ui.box(panel(cx.theme(), "Filter buttons"), .{
            ui.text("Filter buttons", .{ .weight = .semibold }),
            ui.box(.{ .style = controls_row }, .{
                // A minimum width makes the field wrap onto its own row on narrow
                // windows instead of clipping its placeholder.
                ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .width_min = 220 } }, .{
                    components.TextInput{
                        .key = "query",
                        .bind = state.query.binding(cx),
                        .placeholder = "Search by label…",
                        .accessible_name = "Button label",
                        .width = null,
                        .size = state.size,
                    },
                }),
                components.Select{
                    .key = "availability",
                    .accessible_name = "Button state",
                    .options = components.choices(Availability.labels, State.select_availability),
                    .selected = @backingInt(state.availability),
                    .width = 152,
                    .size = state.size,
                },
                components.Button{
                    .label = "Apply filters",
                    .size = state.size,
                    .on_click = cx.on(State.apply_filters, .{}),
                },
            }),
        }));
    }
};

const ButtonGallery = struct {
    pub fn render(_: ButtonGallery, cx: *Cx) void {
        const state = cx.state(State);
        const has_matches = state.visible.count() > 0;
        cx.render(ui.box(panel(cx.theme(), "Button examples"), .{
            ui.text("Buttons", .{ .weight = .semibold }),
            if (!has_matches)
                ui.text("No buttons match. Change your filters and apply again.", .{
                    .size = 14,
                    .color = .subtext,
                    .wrap = .words,
                })
            else
                null,
            if (has_matches) ui.box(.{ .style = controls_row }, .{ButtonSamples{}}) else null,
            if (has_matches) ui.box(.{ .style = .{
                .width = .fill,
                .height = .{ .fixed = 1 },
                .background = .border,
            } }, .{}) else null,
            if (has_matches) ButtonStatus{} else null,
        }));
    }
};

const IconGallery = struct {
    pub fn render(_: IconGallery, cx: *Cx) void {
        const state = cx.state(State);
        const Lucide = components.Lucide;
        cx.render(ui.box(panel(cx.theme(), "Icon examples"), .{
            ui.text("Icons and badges", .{ .weight = .semibold }),
            ui.box(.{ .style = controls_row }, .{
                components.IconButton{
                    .icon = if (state.starred) Lucide.star_off else Lucide.star,
                    .accessible_name = if (state.starred) "Unstar" else "Star",
                    .key = "star",
                    .size = state.size,
                    .on_click = cx.on(State.toggle_star, .{}),
                },
                components.IconButton{
                    .icon = Lucide.settings,
                    .accessible_name = "Settings",
                    .variant = .outline,
                    .size = state.size,
                },
                components.IconButton{
                    .icon = Lucide.trash_2,
                    .accessible_name = "Delete",
                    .variant = .danger,
                    .size = state.size,
                    .disabled = true,
                },
                components.Icon{ .path = Lucide.circle_check, .color = .success },
                components.Badge{ .label = if (state.starred) "Starred" else "New" },
                components.Badge{ .label = "Draft", .variant = .secondary },
                components.Badge{ .label = "Beta", .variant = .outline },
                components.Badge{ .label = "Failed", .variant = .danger },
            }),
        }));
    }
};

const ButtonSamples = struct {
    pub fn render(_: ButtonSamples, cx: *Cx) void {
        const state = cx.state(State);
        for (Sample.values) |sample| {
            if (!state.visible.contains(sample)) continue;
            cx.render(components.Button{
                .label = sample.label(),
                .size = state.size,
                .variant = switch (sample) {
                    .primary, .disabled => .primary,
                    .secondary => .secondary,
                    .outline => .outline,
                    .ghost => .ghost,
                    .danger => .danger,
                },
                .disabled = sample == .disabled,
                .on_click = cx.on(State.press_sample, .{ .arg = sample }),
            });
        }
    }
};

const ButtonStatus = struct {
    pub fn render(_: ButtonStatus, cx: *Cx) void {
        const state = cx.state(State);
        const style: ui.Text = .{ .size = 13, .color = .subtext, .wrap = .words };
        if (state.last_pressed) |sample| {
            cx.render(ui.rich(&.{
                .{ .text = "Last pressed: " },
                .{ .text = sample.label(), .color = .text, .weight = .semibold },
            }, style));
        } else {
            cx.render(ui.text(if (state.visible.count() == 1 and state.visible.contains(.disabled))
                "The disabled button cannot be activated."
            else
                "Press a button to try it.", style));
        }
    }
};

const ToggleGallery = struct {
    pub fn render(_: ToggleGallery, cx: *Cx) void {
        const state = cx.state(State);
        cx.render(ui.box(panel(cx.theme(), "Toggle examples"), .{
            ui.text("Checkbox, switch and radio", .{ .weight = .semibold }),
            ui.box(.{ .style = controls_row }, .{
                components.Checkbox{
                    .key = .{ .name = "toggle-check" },
                    .checked = state.toggle_checked,
                    .label = "Email me",
                    .size = state.size,
                    .on_click = cx.on(State.toggle_check, .{}),
                },
                components.Checkbox{
                    .key = .{ .name = "toggle-check-disabled" },
                    .checked = true,
                    .label = "Locked",
                    .size = state.size,
                    .disabled = true,
                },
                components.Switch{
                    .key = .{ .name = "toggle-switch" },
                    .checked = state.toggle_on,
                    .label = "Dark mode",
                    .size = state.size,
                    .on_click = cx.on(State.toggle_switch, .{}),
                },
                components.Switch{
                    .key = .{ .name = "toggle-switch-disabled" },
                    .checked = false,
                    .label = "Unavailable",
                    .size = state.size,
                    .disabled = true,
                },
            }),
            components.RadioGroup{
                .key = "toggle-radio",
                .label = "Delivery",
                .options = components.choices(
                    &.{ "Standard", "Express", "Pickup" },
                    State.select_choice,
                ),
                .selected = state.toggle_choice,
                .size = state.size,
            },
        }));
    }
};

// Team shows the error state; the locked copy shows a disabled control.
const SegmentGallery = struct {
    pub fn render(_: SegmentGallery, cx: *Cx) void {
        const state = cx.state(State);
        cx.render(ui.box(panel(cx.theme(), "Segmented control examples"), .{
            ui.text("Segmented control and form field", .{ .weight = .semibold }),
            components.FormField(components.SegmentedControl){
                .label = "Plan",
                .description = "Billed monthly; change it at any time.",
                .error_message = if (state.plan == .team)
                    "Team plans need an admin email."
                else
                    null,
                .size = state.size,
                .child = .{
                    .key = "plan",
                    .options = components.choices(Plan.labels, State.select_plan),
                    .selected = @backingInt(state.plan),
                    .size = state.size,
                },
            },
            components.SegmentedControl{
                .key = "plan-locked",
                .accessible_name = "Locked plan",
                .options = components.choices(Plan.labels, State.select_plan),
                .selected = @backingInt(state.plan),
                .size = state.size,
                .disabled = true,
            },
        }));
    }
};

// Only the selected tab's body builds; the other panels never reach the tree.
const TabsGallery = struct {
    pub fn render(_: TabsGallery, cx: *Cx) void {
        const state = cx.state(State);
        cx.render(ui.box(panel(cx.theme(), "Tabs examples"), .{
            ui.text("Tabs", .{ .weight = .semibold }),
            components.Tabs(SettingsBody){
                .key = "settings-tabs",
                .accessible_name = "Settings",
                .options = components.choices(SettingsTab.labels, State.select_settings_tab),
                .selected = @backingInt(state.settings_tab),
                .panel = .{ .tab = state.settings_tab },
                .size = state.size,
            },
        }));
    }
};

const SettingsBody = struct {
    tab: SettingsTab,

    pub fn render(self: SettingsBody, cx: *Cx) void {
        cx.render(ui.text(switch (self.tab) {
            .account => "Change your name and email here.",
            .password => "Change your password here. You will be signed out after saving.",
            .billing => "Review your plan and payment method.",
        }, .{ .size = 13, .color = .subtext, .wrap = .words }));
    }
};

// Both areas fill the small profile's two text-area engines.
const TextAreaGallery = struct {
    pub fn render(_: TextAreaGallery, cx: *Cx) void {
        const state = cx.state(State);
        cx.render(ui.box(panel(cx.theme(), "Text area examples"), .{
            ui.text("Read-only and disabled text areas", .{ .weight = .semibold }),
            ui.box(.{ .style = controls_row }, .{
                components.TextArea{
                    .key = "notes-read-only",
                    .bind = state.notes_read_only.binding(cx),
                    .placeholder = "Release notes",
                    .size = state.size,
                    .width = null,
                    .rows = 3,
                    .read_only = true,
                },
                components.TextArea{
                    .key = "notes-disabled",
                    .bind = state.notes_disabled.binding(cx),
                    .placeholder = "Comments",
                    .size = state.size,
                    .width = null,
                    .rows = 3,
                    .disabled = true,
                },
            }),
        }));
    }
};

// Thirty fruits scroll inside the menu's eight-row height; typing letters jumps to them.
const RangeGallery = struct {
    pub fn render(_: RangeGallery, cx: *Cx) void {
        const state = cx.state(State);
        cx.render(ui.box(panel(cx.theme(), "Slider and long select examples"), .{
            ui.text("Slider and long select", .{ .weight = .semibold }),
            ui.box(.{ .style = controls_row }, .{
                components.Slider{
                    .key = "volume",
                    .bind = &state.volume,
                    .step = 5,
                    .size = state.size,
                    .accessible_name = "Volume",
                },
                components.Slider{
                    .key = "volume-disabled",
                    .bind = &state.volume,
                    .size = state.size,
                    .disabled = true,
                    .accessible_name = "Locked volume",
                },
                components.Select{
                    .key = "fruit",
                    .accessible_name = "Fruit",
                    .options = components.choices(State.fruits, State.select_fruit),
                    .selected = state.fruit,
                    .width = 180,
                    .size = state.size,
                },
            }),
        }));
    }
};

// Typing in the combobox filters the thirty fruits; Escape clears the search field.
const SearchGallery = struct {
    pub fn render(_: SearchGallery, cx: *Cx) void {
        const state = cx.state(State);
        cx.render(ui.box(panel(cx.theme(), "Search and combobox examples"), .{
            ui.text("Search and combobox", .{ .weight = .semibold }),
            ui.box(.{ .style = controls_row }, .{
                components.SearchInput{
                    .key = "search",
                    .bind = state.search.binding(cx),
                    .placeholder = "Search docs...",
                    .size = state.size,
                },
                components.Combobox{
                    .key = "fruit-combobox",
                    .options = components.choices(State.fruits, State.pick_fruit),
                    .query = state.fruit_query.binding(cx),
                    .selected = if (state.fruit_pick) |index| index else null,
                    .placeholder = "Find a fruit...",
                    .accessible_name = "Favorite fruit",
                    .size = state.size,
                },
            }),
        }));
    }
};

// Alerts are static; the bar and spinner animate only while "Show activity" is on.
const FeedbackGallery = struct {
    pub fn render(_: FeedbackGallery, cx: *Cx) void {
        const state = cx.state(State);
        const Lucide = components.Lucide;
        cx.render(ui.box(panel(cx.theme(), "Feedback examples"), .{
            ui.text("Alerts, progress and spinner", .{ .weight = .semibold }),
            components.Alert{
                .title = "Heads up",
                .description = "Alerts follow the theme in every palette.",
                .icon = components.Alert.icon_path(Lucide.info),
            },
            components.Alert{
                .title = "Saved",
                .description = "Your changes are stored.",
                .variant = .success,
                .icon = components.Alert.icon_path(Lucide.circle_check),
            },
            components.Alert{
                .title = "Storage almost full",
                .variant = .warning,
                .icon = components.Alert.icon_path(Lucide.triangle_alert),
            },
            components.Alert{
                .title = "Upload failed",
                .description = "Check your connection and try again.",
                .variant = .danger,
                .icon = components.Alert.icon_path(Lucide.circle_alert),
            },
            ui.box(.{ .style = controls_row }, .{
                components.ProgressBar{
                    .key = "progress-fixed",
                    .value = 0.6,
                    .size = state.size,
                    .accessible_name = "Export",
                },
                if (state.busy) components.ProgressBar{
                    .key = "progress-sweep",
                    .size = state.size,
                    .accessible_name = "Syncing",
                } else null,
                if (state.busy) components.Spinner{
                    .key = "spinner",
                    .size = state.size,
                } else null,
                components.Button{
                    .label = if (state.busy) "Hide activity" else "Show activity",
                    .key = "busy",
                    .variant = .outline,
                    .size = state.size,
                    .on_click = cx.on(State.toggle_busy, .{}),
                },
            }),
        }));
    }
};

// The dialog returns focus to its opener; toasts expire on their own or by dismissal.
const OverlayGallery = struct {
    pub fn render(_: OverlayGallery, cx: *Cx) void {
        const state = cx.state(State);
        const id = cx.id(.{ .name = "overlays" });
        // Keyed boxes give the Archive button a stable id for the dialog's focus return.
        var box = panel(cx.theme(), "Dialog and toast examples");
        box.key = .{ .name = "panel" };
        const opener = id.child(.{ .name = "panel" }).child(.{ .name = "actions" })
            .child(.{ .name = "archive" });
        cx.render(ui.box(.{ .key = .{ .name = "overlays" }, .style = .{ .width = .fill } }, .{
            ui.box(box, .{
                ui.text("Confirm dialog and toasts", .{ .weight = .semibold }),
                ui.box(.{ .key = .{ .name = "actions" }, .style = controls_row }, .{
                    components.Button{
                        .label = "Archive project",
                        .key = "archive",
                        .variant = .danger,
                        .size = state.size,
                        .on_click = cx.on(State.ask_archive, .{
                            .arg = id.child(.{ .name = "ask" }),
                        }),
                    },
                    components.Button{
                        .label = "Success toast",
                        .variant = .outline,
                        .size = state.size,
                        .on_click = cx.on(State.toast_tone, .{ .arg = .success }),
                    },
                    components.Button{
                        .label = "Warning toast",
                        .variant = .outline,
                        .size = state.size,
                        .on_click = cx.on(State.toast_tone, .{ .arg = .warning }),
                    },
                    components.Button{
                        .label = "Danger toast",
                        .variant = .outline,
                        .size = state.size,
                        .on_click = cx.on(State.toast_tone, .{ .arg = .danger }),
                    },
                }),
            }),
            components.ConfirmDialog{
                .key = "ask",
                .open = state.archive_open,
                .title = "Archive this project?",
                .description = "Members lose access until an owner restores it.",
                .confirm_label = "Archive",
                .danger = true,
                .on_confirm = cx.on(State.archive, .{}),
                .on_cancel = cx.on(State.keep, .{}),
                .return_focus = opener,
            },
            components.Toaster{ .queue = &state.toasts },
        }));
    }
};

fn panel(theme: *const Theme, label: []const u8) ui.Box {
    assert(label.len > 0);
    assert(theme.radius_lg >= theme.radius_md);
    return .{
        .style = .{
            .width = .fill,
            .padding = .all(16),
            .gap = 12,
            .corner_radius = .all(theme.radius_lg),
            .border = .{ .width = 1, .color = .border },
        },
        .a11y = .{ .role = .group, .label = label },
    };
}
