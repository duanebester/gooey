//! The native menu bar, built once at init from the app's comptime menu table
//! (`core/menu.zig`). Every NSMenu and NSMenuItem is created in `initInPlace`, and the bar
//! keeps one handle per entry in storage sized by `ResourceLimits.menu.item_count_max`; at
//! run time it only validates and dispatches items.
//!
//! An action item's tag is its entry index. Choosing it hands the entry's action to the
//! bound `Sink`, which pushes it onto the key window's event queue; validation asks the
//! sink whether the focus path handles the action and whether the entry is checked. The
//! window's view claims a keystroke the keymap handles before AppKit offers it to the menu
//! (`performKeyEquivalent:`), so a shortcut runs once, through the keymap, and the item's
//! key equivalent only labels it. AppKit would still consume the shortcut of a disabled item,
//! so the main menu declines it (`performKeyEquivalent`) and the key reaches `on_key`.

const std = @import("std");
const objc = @import("objc");
const menu = @import("../../core/menu.zig");
const limits_mod = @import("../../core/limits.zig");
const core_events = @import("../../core/events.zig");
const input = @import("../../input/mod.zig");

const assert = std.debug.assert;

pub const Sink = struct {
    context: *anyopaque,
    perform: *const fn (context: *anyopaque, command: core_events.ActionCommand) void,
    claims: *const fn (context: *anyopaque, action: u64) bool,
    checked: *const fn (context: *anyopaque, index: u16) bool,
};

const modifier_shift: c_ulong = 1 << 17;
const modifier_control: c_ulong = 1 << 18;
const modifier_option: c_ulong = 1 << 19;
const modifier_command: c_ulong = 1 << 20;
const modifier_mask = modifier_shift | modifier_control | modifier_option | modifier_command;

const control_state_on: isize = 1;
const control_state_off: isize = 0;

var target_class: ?objc.Class = null;
var main_menu_class: ?objc.Class = null;

const Super = extern struct { receiver: objc.c.id, class: objc.c.Class };

/// `[super performKeyEquivalent:]`.
extern "c" fn objc_msgSendSuper(super: *const Super, sel: objc.c.SEL, event: objc.c.id) bool;

pub const MenuBar = struct {
    entries: []const menu.Entry,
    /// One NSMenuItem per entry, retained; the tail past `entries.len` is unused.
    items: []objc.Object,
    /// The NSMenu of each `.submenu` entry, retained; `null` ids elsewhere.
    submenus: []objc.Object,
    main_menu: objc.Object,
    target: objc.Object,
    sink: ?Sink,

    const Self = @This();

    pub const Options = struct {
        budget: *const limits_mod.MenuLimits,
        entries: []const menu.Entry,
        app: objc.Object,
        /// The quit item closes this window, which stops the app as its close button does.
        quit_window: objc.Object,
    };

    pub fn initInPlace(self: *Self, gpa: std.mem.Allocator, options: *const Options) !void {
        assert(options.budget.check() == null);
        assert(options.entries.len > 0);
        assert(options.entries.len <= options.budget.item_count_max);
        assert(options.app.value != null);
        assert(options.quit_window.value != null);
        const main_class = try registerMainMenuClass();
        self.items = try gpa.alloc(objc.Object, options.budget.item_count_max);
        errdefer gpa.free(self.items);
        self.submenus = try gpa.alloc(objc.Object, options.budget.item_count_max);
        errdefer gpa.free(self.submenus);

        const class = try registerTargetClass();
        self.target = class.msgSend(objc.Object, "new", .{});
        if (self.target.value == null) return error.MenuTargetUnavailable;
        errdefer self.target.release();
        const self_id: objc.c.id = @ptrCast(self);
        self.target.setInstanceVariable("_gooeyMenuBar", objc.Object.fromId(self_id));
        self.main_menu = main_class.msgSend(objc.Object, "new", .{});
        if (self.main_menu.value == null) return error.MenuUnavailable;
        errdefer self.main_menu.release();
        self.main_menu.setInstanceVariable("_gooeyMenuBar", objc.Object.fromId(self_id));
        self.entries = options.entries;
        self.sink = null;

        const pool = objc.AutoreleasePool.init();
        defer pool.deinit();
        for (options.entries, 0..) |*entry, index| {
            errdefer self.releaseItems(index);
            try self.addEntry(entry, @intCast(index), options);
        }
        options.app.msgSend(void, "setMainMenu:", .{self.main_menu.value});
        assert(options.app.msgSend(objc.c.id, "mainMenu", .{}) == self.main_menu.value);
        assert(self.main_menu.msgSend(isize, "numberOfItems", .{}) > 0);
    }

    pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
        assert(self.entries.len <= self.items.len);
        self.sink = null;
        self.releaseItems(self.entries.len);
        self.main_menu.release();
        self.target.release();
        gpa.free(self.submenus);
        gpa.free(self.items);
    }

    /// Routes chosen and validated items to `sink`; `null` disables every action item.
    pub fn bind(self: *Self, sink: ?Sink) void {
        assert(self.target.value != null);
        self.sink = sink;
    }

    fn releaseItems(self: *Self, count: usize) void {
        assert(count <= self.entries.len);
        for (self.items[0..count], self.submenus[0..count]) |item, submenu| {
            if (submenu.value != null) submenu.release();
            item.release();
        }
    }

    fn addEntry(self: *Self, entry: *const menu.Entry, index: u16, options: *const Options) !void {
        assert(index < self.entries.len);
        if (entry.parent != menu.parent_none) assert(entry.parent < index);
        const item = try createItem(entry, index);
        self.items[index] = item;
        self.submenus[index] = .{ .value = null };
        switch (entry.role) {
            .separator, .submenu => {},
            .action => setTarget(item, self.target, "performMenuItem:"),
            .about => setTarget(item, options.app, "orderFrontStandardAboutPanel:"),
            .hide => setTarget(item, options.app, "hide:"),
            .hide_others => setTarget(item, options.app, "hideOtherApplications:"),
            .show_all => setTarget(item, options.app, "unhideAllApplications:"),
            .quit => setTarget(item, options.quit_window, "performClose:"),
        }
        if (entry.role == .submenu) {
            assert(entry.child_count > 0);
            const submenu = try createMenu(entry.title);
            self.submenus[index] = submenu;
            item.msgSend(void, "setSubmenu:", .{submenu.value});
        }
        const parent = if (entry.parent == menu.parent_none)
            self.main_menu
        else
            self.submenus[entry.parent];
        assert(parent.value != null);
        parent.msgSend(void, "addItem:", .{item.value});
    }

    fn performMenuItem(target: objc.c.id, _: objc.c.SEL, sender: objc.c.id) callconv(.c) void {
        const self = fromTarget(target);
        const entry = self.entryOf(sender);
        assert(entry.role == .action);
        assert(entry.action != 0);
        const sink = self.sink orelse return;
        sink.perform(sink.context, .{ .action = entry.action, .arg = entry.arg });
    }

    fn validateMenuItem(target: objc.c.id, _: objc.c.SEL, item: objc.c.id) callconv(.c) bool {
        const self = fromTarget(target);
        const entry = self.entryOf(item);
        assert(entry.role == .action);
        const sink = self.sink orelse return false;
        if (entry.checkable) {
            const index: u16 = @intCast(objc.Object.fromId(item).msgSend(isize, "tag", .{}));
            const on = sink.checked(sink.context, index);
            const state = if (on) control_state_on else control_state_off;
            objc.Object.fromId(item).msgSend(void, "setState:", .{state});
        }
        return sink.claims(sink.context, entry.action);
    }

    /// Overrides `NSMenu`'s: declines a key that only disabled action items show, which
    /// AppKit would consume without running anything. One pass over the menu's entries.
    fn performKeyEquivalent(
        main_menu: objc.c.id,
        sel: objc.c.SEL,
        event: objc.c.id,
    ) callconv(.c) bool {
        assert(main_menu != null);
        assert(event != null);
        const pointer = objc.Object.fromId(main_menu).getInstanceVariable("_gooeyMenuBar");
        const self: *const Self = @ptrCast(@alignCast(pointer.value.?));
        assert(self.main_menu.value == main_menu);
        if (self.onlyDisabled(objc.Object.fromId(event))) return false;
        const NSMenu = objc.getClass("NSMenu").?;
        return objc_msgSendSuper(&.{ .receiver = main_menu, .class = NSMenu.value }, sel, event);
    }

    /// Whether at least one entry shows the event's shortcut and none of those can run.
    fn onlyDisabled(self: *const Self, event: objc.Object) bool {
        const flags = event.msgSend(c_ulong, "modifierFlags", .{}) & modifier_mask;
        // The key's own character in the current layout, as AppKit matches equivalents.
        const none: c_ulong = 0;
        const string = event.msgSend(objc.Object, "charactersByApplyingModifiers:", .{none});
        if (string.value == null) return false;
        const bytes = string.msgSend(?[*:0]const u8, "UTF8String", .{}) orelse return false;
        const characters = std.mem.span(bytes);
        if (characters.len == 0) return false;
        var disabled = false;
        for (self.entries) |*entry| {
            const shortcut = standardShortcut(entry.role) orelse shortcutOf(entry.keystroke);
            if (shortcut.modifiers != flags) continue;
            if (!std.mem.eql(u8, shortcut.characters, characters)) continue;
            if (entry.role != .action) return false;
            if (self.sink) |sink| {
                if (sink.claims(sink.context, entry.action)) return false;
            }
            disabled = true;
        }
        return disabled;
    }

    fn entryOf(self: *const Self, item: objc.c.id) *const menu.Entry {
        assert(item != null);
        const tag = objc.Object.fromId(item).msgSend(isize, "tag", .{});
        assert(tag >= 0);
        assert(tag < self.entries.len);
        return &self.entries[@intCast(tag)];
    }

    fn fromTarget(target: objc.c.id) *Self {
        const pointer = objc.Object.fromId(target).getInstanceVariable("_gooeyMenuBar");
        const self: *Self = @ptrCast(@alignCast(pointer.value.?));
        assert(self.target.value == target);
        return self;
    }

    fn registerTargetClass() !objc.Class {
        if (target_class) |class| return class;
        const NSObject = objc.getClass("NSObject") orelse return error.ClassNotFound;
        var class = objc.allocateClassPair(NSObject, "GooeyMenuTarget") orelse
            return error.ClassAllocationFailed;
        if (!class.addIvar("_gooeyMenuBar")) return error.IvarAddFailed;
        if (!class.addMethod("performMenuItem:", performMenuItem)) return error.MethodAddFailed;
        if (!class.addMethod("validateMenuItem:", validateMenuItem)) {
            return error.MethodAddFailed;
        }
        objc.registerClassPair(class);
        target_class = class;
        return class;
    }

    fn registerMainMenuClass() !objc.Class {
        if (main_menu_class) |class| return class;
        const NSMenu = objc.getClass("NSMenu") orelse return error.ClassNotFound;
        var class = objc.allocateClassPair(NSMenu, "GooeyMainMenu") orelse
            return error.ClassAllocationFailed;
        if (!class.addIvar("_gooeyMenuBar")) return error.IvarAddFailed;
        if (!class.addMethod("performKeyEquivalent:", performKeyEquivalent)) {
            return error.MethodAddFailed;
        }
        objc.registerClassPair(class);
        main_menu_class = class;
        return class;
    }
};

fn createItem(entry: *const menu.Entry, index: u16) !objc.Object {
    const NSMenuItem = objc.getClass("NSMenuItem") orelse return error.ClassNotFound;
    if (entry.role == .separator) {
        const separator = NSMenuItem.msgSend(objc.Object, "separatorItem", .{});
        if (separator.value == null) return error.MenuItemUnavailable;
        return separator.msgSend(objc.Object, "retain", .{});
    }
    const shortcut = standardShortcut(entry.role) orelse shortcutOf(entry.keystroke);
    const item = NSMenuItem.msgSend(objc.Object, "alloc", .{}).msgSend(
        objc.Object,
        "initWithTitle:action:keyEquivalent:",
        .{ nsString(entry.title), @as(?*anyopaque, null), nsString(shortcut.characters) },
    );
    if (item.value == null) return error.MenuItemUnavailable;
    item.msgSend(void, "setKeyEquivalentModifierMask:", .{shortcut.modifiers});
    item.msgSend(void, "setTag:", .{@as(isize, index)});
    assert(item.msgSend(isize, "tag", .{}) == index);
    return item;
}

fn createMenu(title: [:0]const u8) !objc.Object {
    const NSMenu = objc.getClass("NSMenu") orelse return error.ClassNotFound;
    const submenu = NSMenu.msgSend(objc.Object, "alloc", .{}).msgSend(
        objc.Object,
        "initWithTitle:",
        .{nsString(title)},
    );
    if (submenu.value == null) return error.MenuUnavailable;
    return submenu;
}

fn setTarget(item: objc.Object, target: objc.Object, comptime action: [:0]const u8) void {
    assert(item.value != null);
    assert(target.value != null);
    item.msgSend(void, "setTarget:", .{target.value});
    item.msgSend(void, "setAction:", .{objc.sel(action).value});
}

fn nsString(text: [:0]const u8) objc.c.id {
    const NSString = objc.getClass("NSString").?;
    const string = NSString.msgSend(objc.c.id, "stringWithUTF8String:", .{text.ptr});
    assert(string != null);
    return string;
}

const Shortcut = struct { characters: [:0]const u8, modifiers: c_ulong };

const shortcut_none: Shortcut = .{ .characters = "", .modifiers = 0 };

/// The app menu's standard shortcuts, which macOS apps share and no keymap declares.
fn standardShortcut(role: menu.Role) ?Shortcut {
    return switch (role) {
        .hide => .{ .characters = "h", .modifiers = modifier_command },
        .hide_others => .{ .characters = "h", .modifiers = modifier_command | modifier_option },
        .quit => .{ .characters = "q", .modifiers = modifier_command },
        .about, .show_all, .separator, .submenu => shortcut_none,
        .action => null,
    };
}

fn shortcutOf(keystroke: ?input.Keystroke) Shortcut {
    const stroke = keystroke orelse return shortcut_none;
    const characters = keyEquivalent(stroke.key) orelse return shortcut_none;
    var modifiers: c_ulong = 0;
    if (stroke.modifiers.cmd) modifiers |= modifier_command;
    if (stroke.modifiers.ctrl) modifiers |= modifier_control;
    if (stroke.modifiers.alt) modifiers |= modifier_option;
    if (stroke.modifiers.shift) modifiers |= modifier_shift;
    assert(characters.len > 0);
    return .{ .characters = characters, .modifiers = modifiers };
}

/// AppKit's key equivalent for a key: its unshifted character, or a function-key code
/// (`NSUpArrowFunctionKey` and friends) for keys without one. Keypad keys have none
/// that differs from the main keys, so they show no equivalent.
pub fn keyEquivalent(key: input.KeyCode) ?[:0]const u8 {
    return switch (key) {
        .minus => "-",
        .equal => "=",
        .left_bracket => "[",
        .right_bracket => "]",
        .backslash => "\\",
        .semicolon => ";",
        .quote => "'",
        .comma => ",",
        .period => ".",
        .slash => "/",
        .grave => "`",
        .@"return" => "\r",
        .tab => "\t",
        .space => " ",
        .delete => "\x08",
        .forward_delete => "\x7f",
        .escape => "\x1b",
        .up => "\u{F700}",
        .down => "\u{F701}",
        .left => "\u{F702}",
        .right => "\u{F703}",
        .f1 => "\u{F704}",
        .f2 => "\u{F705}",
        .f3 => "\u{F706}",
        .f4 => "\u{F707}",
        .f5 => "\u{F708}",
        .f6 => "\u{F709}",
        .f7 => "\u{F70A}",
        .f8 => "\u{F70B}",
        .f9 => "\u{F70C}",
        .f10 => "\u{F70D}",
        .f11 => "\u{F70E}",
        .f12 => "\u{F70F}",
        .home => "\u{F729}",
        .end => "\u{F72B}",
        .page_up => "\u{F72C}",
        .page_down => "\u{F72D}",
        else => characterKey(key),
    };
}

/// Letter and digit keys are the `KeyCode` tags of one character.
fn characterKey(key: input.KeyCode) ?[:0]const u8 {
    const name = std.enums.tagName(input.KeyCode, key) orelse return null;
    if (name.len != 1) return null;
    const index = std.mem.indexOfScalar(u8, character_keys, name[0]) orelse unreachable;
    assert(character_strings[index][0] == name[0]);
    return character_strings[index];
}

const character_keys = "abcdefghijklmnopqrstuvwxyz0123456789";

const character_strings: [character_keys.len][:0]const u8 = blk: {
    var strings: [character_keys.len][:0]const u8 = undefined;
    for (character_keys, 0..) |character, index| strings[index] = &[_:0]u8{character};
    break :blk strings;
};

test "key equivalents use the unshifted character or AppKit's function-key code" {
    try std.testing.expectEqualStrings("z", keyEquivalent(.z).?);
    try std.testing.expectEqualStrings("7", keyEquivalent(.@"7").?);
    try std.testing.expectEqualStrings("[", keyEquivalent(.left_bracket).?);
    try std.testing.expectEqualStrings("\u{F700}", keyEquivalent(.up).?);
    try std.testing.expectEqualStrings("\u{F70F}", keyEquivalent(.f12).?);
    try std.testing.expectEqual(@as(?[:0]const u8, null), keyEquivalent(.keypad_5));
    try std.testing.expectEqual(@as(?[:0]const u8, null), keyEquivalent(.f13));
    const shortcut = shortcutOf(input.Keystroke.parse("cmd-shift-z").?);
    try std.testing.expectEqualStrings("z", shortcut.characters);
    try std.testing.expectEqual(modifier_command | modifier_shift, shortcut.modifiers);
}
