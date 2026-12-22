//! Window layout, routing, and presentation for the desktop UI.
const std = @import("std");
const builtin = @import("builtin");
const App = @import("oriel").App;
const events = @import("app_events.zig").events;
const Settings = @import("settings.zig").Settings;
const log = std.log.scoped(.ghostpen);

/// One app window ("main") with every page in its sidebar, instead of a
/// window per page (`interfaceMode`; always on Android). Chosen before
/// `oriel.main`, from the settings: it picks the main window's options.
var single_window = builtin.abi.isAndroid();
/// In single-window mode, captions and dictation keep their own floating
/// windows when these are on (`captions.float`, `dictation.float`).
var float_captions = true;
var float_dictation = true;
/// The page the app window last went to (single-window mode), for a page
/// that loads after the `ghostpen://navigate` went out.
var current_route: []const u8 = "/actions";

/// The window that shows `label`'s page: its own, or in single-window mode
/// the app window ("main"), except for captions and dictation set to float.
pub fn windowFor(label: []const u8) []const u8 {
    if (!single_window) return label;
    const eql = std.mem.eql;
    if (eql(u8, label, "captions") and float_captions) return label;
    if (eql(u8, label, "dictation") and float_dictation) return label;
    return "main";
}

/// The app window's route for `label`'s page (`#/<route>` in App.tsx).
fn routeFor(label: []const u8) []const u8 {
    const routes = [_]struct { []const u8, []const u8 }{
        .{ "main", "/actions" },        .{ "settings", "/settings" }, .{ "playground", "/playground" },
        .{ "meetings", "/meetings" },   .{ "summary", "/summary" },   .{ "captions", "/captions" },
        .{ "dictation", "/dictation" }, .{ "research", "/research" },
    };
    for (routes) |r| if (std.mem.eql(u8, r[0], label)) return r[1];
    return "/actions";
}

/// Show (and focus) a window by label, centering the menu. In single-window
/// mode a page shows in the app window, which goes to it (main thread).
pub fn showWindow(label: []const u8, center: bool) void {
    const target = windowFor(label);
    const w = App.ensureWindow(target) catch |err| return log.err("window {s}: {s}", .{ target, @errorName(err) });
    const in_app = single_window and std.mem.eql(u8, target, "main");
    if (center and !in_app) w.center();
    w.show();
    w.focus();
    if (in_app) {
        current_route = routeFor(label);
        events.emitTo("main", .@"ghostpen://navigate", current_route) catch {};
    }
}

/// The menu: a frameless floating panel, shown by the trigger.
pub const windows_config: App.WindowOptions = .{
    .title = "GhostPen",
    .width = 460,
    .height = 720,
    .resizable = false,
    .decorations = false,
    // Linux: a normal window (fixed size, so tiling compositors float it),
    // not a layer surface: those three options make it one on Wayland, and
    // the compositor's close (Hyprland's Super+Q) then skipped the menu and
    // closed the window behind it. It takes the focus when shown either way.
    .always_on_top = builtin.os.tag != .linux,
    .skip_taskbar = builtin.os.tag != .linux,
    .placement = if (builtin.os.tag == .linux) null else .{},
    // The page paints only its rounded panel (.menu): the corners show
    // what's behind the window.
    .transparent = true,
    .visible = false,
    .hide_on_close = true,
};

/// Single-window mode: the app window, every page in its sidebar.
pub const single_config: App.WindowOptions = .{
    .title = "GhostPen",
    .url = "index.html?mode=single#/actions",
    .width = 1100,
    .height = 760,
    .visible = false,
    // Closing it leaves GhostPen in the tray (Quit is there).
    .hide_on_close = !builtin.abi.isAndroid(),
};

pub fn configure(s: Settings) void {
    if (s.singleWindow()) single_window = true;
    float_captions = s.captions.float;
    float_dictation = s.dictation.float;
}

pub fn applyPlatformPolicy() void {
    // Android has no floating windows (yet): captions and dictation are pages.
    if (builtin.abi.isAndroid()) {
        float_captions = false;
        float_dictation = false;
    }
}

pub fn isSingle() bool {
    return single_window;
}

pub fn ui_state(_: std.mem.Allocator) struct { single: bool, android: bool, route: []const u8, float_captions: bool, float_dictation: bool } {
    return .{
        .single = single_window,
        .android = builtin.abi.isAndroid(),
        .route = current_route,
        .float_captions = float_captions,
        .float_dictation = float_dictation,
    };
}
