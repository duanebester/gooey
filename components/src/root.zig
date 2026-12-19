const std = @import("std");

pub const Lucide = @import("lucide.zig").Lucide;
pub const Button = @import("button.zig").Button;
pub const Checkbox = @import("checkbox.zig").Checkbox;
pub const Icon = @import("icon.zig").Icon;
pub const IconButton = @import("icon_button.zig").IconButton;
pub const Badge = @import("badge.zig").Badge;
pub const TitleBar = @import("title_bar.zig").TitleBar;

/// Fixed lists bind a u32 position or an enum in declaration order. Only visible rows
/// construct handlers. The descriptor is static; the frame owns each bound value.
pub const choices = @import("selection.zig").choices;

pub const Options = @import("selection.zig").Options;
pub const Select = @import("select.zig").Select;
pub const select_option_count_max = @import("selection.zig").select_option_count_max;
pub const RadioGroup = @import("radio_group.zig").RadioGroup;
pub const radio_option_count_max = @import("radio_group.zig").radio_option_count_max;
pub const SegmentedControl = @import("segmented_control.zig").SegmentedControl;
pub const segment_count_max = @import("segmented_control.zig").segment_count_max;
pub const Tabs = @import("tabs.zig").Tabs;
pub const tab_count_max = @import("tabs.zig").tab_count_max;
pub const FormField = @import("form_field.zig").FormField;
pub const Switch = @import("switch.zig").Switch;
pub const Slider = @import("slider.zig").Slider;
pub const Tooltip = @import("tooltip.zig").Tooltip;
pub const tooltip_delay_ms_default = @import("tooltip.zig").tooltip_delay_ms_default;
pub const MenuItem = @import("context_menu.zig").MenuItem;
pub const ContextMenu = @import("context_menu.zig").ContextMenu;
pub const menu_item_count_max = @import("context_menu.zig").menu_item_count_max;
pub const Modal = @import("modal.zig").Modal;
pub const ConfirmDialog = @import("confirm_dialog.zig").ConfirmDialog;
pub const Toaster = @import("toast.zig").Toaster;
pub const ToastQueue = @import("toast.zig").ToastQueue;
pub const ToastOptions = @import("toast.zig").ToastOptions;
pub const toast_count_max = @import("toast.zig").toast_count_max;
pub const List = @import("list.zig").List;
pub const list_count_max = @import("list.zig").list_count_max;
pub const TextInput = @import("text_input.zig").TextInput;
pub const SearchInput = @import("search_input.zig").SearchInput;
pub const Combobox = @import("combobox.zig").Combobox;
pub const combobox_match_count_max = @import("combobox.zig").combobox_match_count_max;
pub const TextArea = @import("multiline_text.zig").TextArea;
pub const CodeEditor = @import("multiline_text.zig").CodeEditor;
pub const Alert = @import("alert.zig").Alert;
pub const ProgressBar = @import("progress_bar.zig").ProgressBar;
pub const Spinner = @import("spinner.zig").Spinner;

test {
    std.testing.refAllDecls(@This());
}

test "components compile against the gooey surface" {
    comptime {
        _ = Button;
        _ = Checkbox;
        _ = Icon;
        _ = IconButton;
        _ = Badge;
        _ = RadioGroup;
        _ = Switch;
        _ = Slider;
        _ = Tooltip(Button);
        _ = ContextMenu(Button);
        _ = TextInput;
        _ = TextArea;
        _ = CodeEditor;
    }
}
