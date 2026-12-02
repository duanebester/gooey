//! Native application menus. An app declares its menu-bar menus at comptime in
//! `gooey.App`'s `menus`; `table` flattens them, after the framework's app menu, into one
//! preorder list of entries that the platform turns into native menus at init.
//!
//! An action item names a `ui.action` and an optional `arg`, exactly as a keymap binding
//! does. Choosing it dispatches that action along the key window's focus path, through the
//! same lookup a matching keystroke uses, so the item runs the shortcut's handler. Its key
//! equivalent is the keystroke the keymap binds to the same action and arg, and it is
//! enabled when that lookup finds a handler. `checked`, when set, reads the app state.
//!
//! Only macOS has a menu bar; other platforms ignore the table.

const std = @import("std");
const actions = @import("actions.zig");
const keymap = @import("keymap.zig");
const limits_mod = @import("limits.zig");
const input = @import("../input/mod.zig");

const assert = std.debug.assert;

pub const Role = enum(u8) {
    /// Dispatches `action` with `arg`.
    action,
    separator,
    /// A menu: `items` are its entries.
    submenu,
    // The app menu's standard roles. The framework adds them; the platform runs each.
    about,
    hide,
    hide_others,
    show_all,
    quit,

    pub fn isStandard(self: Role) bool {
        return @backingInt(self) >= @backingInt(Role.about);
    }
};

pub fn Item(comptime State: type) type {
    return struct {
        title: []const u8 = "",
        role: Role = .action,
        action: u64 = 0,
        arg: u64 = 0,
        /// Shows a check mark when it returns true; read whenever the menu opens.
        checked: ?*const fn (state: *const State) bool = null,
        items: []const Self = &.{},

        const Self = @This();

        pub const separator: Self = .{ .role = .separator };

        /// The Edit menu that text fields need: its items dispatch the framework's edit
        /// actions, which the text engines handle.
        pub const edit: Self = .{ .title = "Edit", .role = .submenu, .items = &.{
            .{ .title = "Undo", .action = actions.undo },
            .{ .title = "Redo", .action = actions.redo },
            .separator,
            .{ .title = "Cut", .action = actions.cut },
            .{ .title = "Copy", .action = actions.copy },
            .{ .title = "Paste", .action = actions.paste },
            .{ .title = "Select All", .action = actions.select_all },
        } };
    };
}

pub const parent_none: u16 = std.math.maxInt(u16);

pub const Entry = struct {
    title: [:0]const u8,
    role: Role,
    action: u64,
    arg: u64,
    /// The submenu entry this entry belongs to; `parent_none` for a menu-bar menu.
    parent: u16,
    /// Levels below the menu bar: 0 for a menu-bar menu, 1 for its items.
    depth: u8,
    child_count: u16,
    /// The keystroke the mac keymap binds to `action` and `arg`, if any.
    keystroke: ?input.Keystroke,
    checkable: bool,
};

pub fn Table(comptime State: type) type {
    return struct {
        entries: []const Entry,
        checked: []const ?*const fn (state: *const State) bool,
        depth_max: u8,
    };
}

/// Flattens the app menu and `menus` in preorder, which is the order the platform adds
/// items. Fails compilation when a menu breaks the rules or the `budget`.
pub fn table(
    comptime State: type,
    comptime app_title: []const u8,
    comptime menus: []const Item(State),
    comptime keys: []const keymap.Compiled,
    comptime budget: *const limits_mod.MenuLimits,
) Table(State) {
    comptime {
        @setEvalBranchQuota(10_000 + 2_000 * limits_mod.menu_item_count_ceiling);
        assert(budget.check() == null);
        for (menus) |menu| {
            if (menu.role != .submenu) @compileError("gooey.App menus: \"" ++ menu.title ++
                "\" is in the menu bar, so it must be a .submenu");
        }
        const top = [_]Item(State){appMenu(State, app_title)} ++ menus;
        var entries: [limits_mod.menu_item_count_ceiling]Entry = undefined;
        var checked: [limits_mod.menu_item_count_ceiling]?*const fn (*const State) bool =
            undefined;
        const Frame = struct { items: []const Item(State), next: u32, parent: u16 };
        var stack: [limits_mod.menu_depth_ceiling + 1]Frame = undefined;
        stack[0] = .{ .items = top, .next = 0, .parent = parent_none };
        var stack_len: u32 = 1;
        var count: u32 = 0;
        var depth_max: u8 = 0;
        while (stack_len > 0) {
            const frame = &stack[stack_len - 1];
            if (frame.next == frame.items.len) {
                stack_len -= 1;
                continue;
            }
            const item = frame.items[frame.next];
            frame.next += 1;
            const depth: u8 = stack_len - 1;
            checkItem(State, item, depth, frame.parent == parent_none, budget);
            if (count == budget.item_count_max) @compileError(std.fmt.comptimePrint(
                "gooey.App menus: more than ResourceLimits.menu.item_count_max = {d} " ++
                    "items, the app menu's {d} included",
                .{ budget.item_count_max, limits_mod.menu_app_item_count },
            ));
            entries[count] = entryOf(State, item, frame.parent, depth, keys);
            checked[count] = item.checked;
            if (frame.parent != parent_none) entries[frame.parent].child_count += 1;
            depth_max = @max(depth_max, depth);
            if (item.role == .submenu) {
                stack[stack_len] = .{ .items = item.items, .next = 0, .parent = count };
                stack_len += 1;
            }
            count += 1;
        }
        const entries_final = entries[0..count].*;
        const checked_final = checked[0..count].*;
        return .{ .entries = &entries_final, .checked = &checked_final, .depth_max = depth_max };
    }
}

fn appMenu(comptime State: type, comptime app_title: []const u8) Item(State) {
    return .{ .title = app_title, .role = .submenu, .items = &.{
        .{ .title = "About " ++ app_title, .role = .about },
        .separator,
        .{ .title = "Hide " ++ app_title, .role = .hide },
        .{ .title = "Hide Others", .role = .hide_others },
        .{ .title = "Show All", .role = .show_all },
        .separator,
        .{ .title = "Quit " ++ app_title, .role = .quit },
    } };
}

fn checkItem(
    comptime State: type,
    comptime item: Item(State),
    comptime depth: u8,
    comptime in_bar: bool,
    comptime budget: *const limits_mod.MenuLimits,
) void {
    const label = "gooey.App menus: \"" ++ item.title ++ "\" ";
    if (item.title.len > budget.title_bytes_max) @compileError(std.fmt.comptimePrint(
        "{s}is {d} bytes, above ResourceLimits.menu.title_bytes_max = {d}",
        .{ label, item.title.len, budget.title_bytes_max },
    ));
    if (!in_bar and depth > budget.depth_max) @compileError(std.fmt.comptimePrint(
        "{s}is {d} levels below the menu bar, above ResourceLimits.menu.depth_max = {d}",
        .{ label, depth, budget.depth_max },
    ));
    switch (item.role) {
        .separator => if (item.title.len != 0 or item.action != 0 or item.items.len != 0) {
            @compileError("gooey.App menus: a separator has no title, action, or items");
        },
        .submenu => {
            if (item.items.len == 0) @compileError(label ++ "is a .submenu with no items");
            if (item.action != 0) @compileError(label ++ "is a .submenu with an action");
            // This also bounds `table`'s stack at depth_max + 1 frames.
            if (depth >= budget.depth_max) @compileError(std.fmt.comptimePrint(
                "{s}nests its items {d} levels below the menu bar, above " ++
                    "ResourceLimits.menu.depth_max = {d}",
                .{ label, depth + 1, budget.depth_max },
            ));
        },
        .action => {
            if (item.title.len == 0) @compileError("gooey.App menus: an item has no title");
            if (item.action == 0) @compileError(label ++
                "has no action; use .action = ui.action(MyAction)");
            if (item.items.len != 0) @compileError(label ++ "has items but is not a .submenu");
        },
        else => {
            assert(item.role.isStandard());
            if (item.action != 0) @compileError(label ++ "has a standard role and an action");
        },
    }
    if (item.checked != null and item.role != .action) {
        @compileError(label ++ "has checked but is not an action item");
    }
}

fn entryOf(
    comptime State: type,
    comptime item: Item(State),
    comptime parent: u16,
    comptime depth: u8,
    comptime keys: []const keymap.Compiled,
) Entry {
    const title = item.title ++ "";
    return .{
        .title = (title ++ "\x00")[0..title.len :0],
        .role = item.role,
        .action = item.action,
        .arg = item.arg,
        .parent = parent,
        .depth = depth,
        .child_count = 0,
        .keystroke = if (item.role == .action) keystrokeFor(keys, item.action, item.arg) else null,
        .checkable = item.checked != null,
    };
}

/// The keystroke whose binding the keymap would pick for `action` and `arg`: the last one,
/// as `keymap.match` lets the last matching binding win.
pub fn keystrokeFor(keys: []const keymap.Compiled, action: u64, arg: u64) ?input.Keystroke {
    assert(action != 0);
    var index = keys.len;
    while (index > 0) {
        index -= 1;
        const binding = &keys[index];
        assert(binding.action != 0);
        if (binding.action == action and binding.arg == arg) return binding.keystroke;
    }
    return null;
}

test "the table puts the app menu first, in preorder, with each item's keymap shortcut" {
    // Builds a table from a View menu with a nested submenu and checks the flattened order,
    // parents, depths, child counts, and key equivalents against the hand-derived layout.
    const State = struct { grid: bool = true };
    const ToggleGrid = struct {};
    const Zoom = struct {};
    const element = @import("element.zig");
    const grid_action = comptime element.action(ToggleGrid);
    const zoom_action = comptime element.action(Zoom);
    const bindings = comptime keymap.compile(&.{
        .{ .keys = "cmd-g", .action = grid_action },
        .{ .keys = "cmd-z", .action = actions.undo },
        .{ .keys = "cmd-shift-g", .action = grid_action },
        .{ .keys = "cmd-1", .action = zoom_action, .arg = 1 },
        .{ .keys = "cmd-2", .action = zoom_action, .arg = 2 },
    }, .mac);
    const Checks = struct {
        fn grid(state: *const State) bool {
            return state.grid;
        }
    };
    const menus = [_]Item(State){ .edit, .{ .title = "View", .role = .submenu, .items = &.{
        .{ .title = "Grid", .action = grid_action, .checked = Checks.grid },
        .{ .title = "Zoom", .role = .submenu, .items = &.{
            .{ .title = "100%", .action = zoom_action, .arg = 1 },
            .{ .title = "200%", .action = zoom_action, .arg = 2 },
            .{ .title = "300%", .action = zoom_action, .arg = 3 },
        } },
    } } };
    const result = comptime table(State, "Demo", &menus, bindings, &limits_mod.MenuLimits.nano);
    const entries = result.entries;
    const app_count = limits_mod.menu_app_item_count;
    try std.testing.expectEqual(@as(usize, app_count + 8 + 6), entries.len);
    try std.testing.expectEqualStrings("Demo", entries[0].title);
    try std.testing.expectEqual(@as(u16, 7), entries[0].child_count);
    try std.testing.expectEqual(Role.quit, entries[app_count - 1].role);
    try std.testing.expectEqualStrings("Quit Demo", entries[app_count - 1].title);
    try std.testing.expectEqual(@as(u8, 0), entries[app_count].depth);
    try std.testing.expectEqual(parent_none, entries[app_count].parent);
    // Undo takes cmd-z from the keymap; Redo has no binding here, so no key equivalent.
    try std.testing.expectEqual(input.KeyCode.z, entries[app_count + 1].keystroke.?.key);
    try std.testing.expectEqual(@as(?input.Keystroke, null), entries[app_count + 2].keystroke);
    const view = app_count + 8;
    try std.testing.expectEqualStrings("View", entries[view].title);
    try std.testing.expectEqual(@as(u16, 2), entries[view].child_count);
    // The later cmd-shift-g binding wins, as it does in keymap.match.
    const grid = entries[view + 1];
    try std.testing.expect(grid.keystroke.?.modifiers.shift);
    try std.testing.expect(grid.checkable);
    try std.testing.expect(result.checked[view + 1].?(&State{}));
    try std.testing.expectEqual(@as(u8, 2), result.depth_max);
    const zoom = view + 2;
    try std.testing.expectEqual(@as(u16, zoom), entries[zoom + 3].parent);
    try std.testing.expectEqual(@as(u8, 2), entries[zoom + 3].depth);
    try std.testing.expectEqual(input.KeyCode.@"2", entries[zoom + 2].keystroke.?.key);
    // The arg distinguishes bindings of one action: 300% has none.
    try std.testing.expectEqual(@as(?input.Keystroke, null), entries[zoom + 3].keystroke);
    try std.testing.expectEqualStrings("300%", std.mem.span(entries[zoom + 3].title.ptr));
}

test "the default Edit menu fits every profile's budget beside the app menu" {
    // The smallest budget must hold the framework's menus, or `.nano` apps fail to build.
    const State = struct {};
    const result = comptime table(
        State,
        "App",
        &.{.edit},
        &.{},
        &limits_mod.MenuLimits.nano,
    );
    try std.testing.expectEqual(@as(usize, limits_mod.menu_app_item_count + 8), result.entries.len);
    try std.testing.expect(result.entries.len <= limits_mod.MenuLimits.nano.item_count_max);
    try std.testing.expectEqual(@as(u8, 1), result.depth_max);
}
