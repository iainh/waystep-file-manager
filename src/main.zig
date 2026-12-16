//! waystep-file-manager: a spatial file manager in the manner of BeOS's
//! Tracker, drawn with WayStep's WINGs. Each folder opens in its own
//! window, which keeps its size, view and icon places; a second launch
//! hands its paths to the file manager already running.

const std = @import("std");
const c = @import("c");
const build_options = @import("build_options");
const toolkit = @import("toolkit");
const app_mod = @import("app.zig");
const ops = @import("ops.zig");
const Folder = @import("folder.zig").Folder;

const gpa = std.heap.c_allocator;

fn usage() u8 {
    std.debug.print(
        \\Usage: waystep-file-manager [--disks] [PATH | URI]...
        \\
        \\Opens each folder in its window and shows each file selected in its
        \\folder's window. With no paths, opens the home folder.
        \\
        \\  --disks      open the Disks window
        \\  --version    print the version
        \\
    , .{});
    return 2;
}

pub fn main(init: std.process.Init) u8 {
    const arena = init.arena.allocator();
    const args = init.minimal.args.toSlice(arena) catch return 1;
    const env = init.environ_map;
    const home = env.get("HOME") orelse "/";
    var paths: std.ArrayList([]const u8) = .empty;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            std.debug.print("waystep-file-manager {s}\n", .{build_options.version});
            return 0;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            _ = usage();
            return 0;
        } else if (std.mem.eql(u8, a, "--disks")) {
            paths.append(arena, Folder.disks_path) catch return 1;
        } else if (a.len > 1 and a[0] == '-') {
            return usage();
        } else {
            paths.append(arena, absolute(arena, a) orelse continue) catch return 1;
        }
    }
    if (app_mod.App.handOff(env, paths.items)) return 0;
    toolkit.ui.scroller_arrows.* = .read(gpa, init.io, env);
    @import("style.zig").palette = .withAccent(toolkit.ui.readAccent(gpa, init.io, env));
    const app = app_mod.App.create(init.io, env, home) catch |e| {
        std.debug.print("waystep-file-manager: {t}\n", .{e});
        return 1;
    };
    app.listen();
    defer app.stopListening();
    if (paths.items.len == 0) _ = app.openFolder(home);
    for (paths.items) |p| app.openArg(p);
    if (app.windows.items.len == 0 and app.panels.items.len == 0) return 1;
    app.disp.run();
    app.shutdown();
    return 0;
}

/// A path or file URI as an absolute path: the other file manager, if
/// one runs, has another working directory.
fn absolute(arena: std.mem.Allocator, arg: []const u8) ?[]const u8 {
    var s = arg;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    if (std.mem.startsWith(u8, s, "file://")) {
        s = s["file://".len..];
        // file://host/path: the host is ours.
        if (std.mem.indexOfScalar(u8, s, '/')) |slash| s = s[slash..];
        s = ops.percentDecode(s, &db) orelse return null;
    }
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const r = app_mod.realPath(s, &rb);
    if (r.len > 0 and r[0] == '/') return arena.dupe(u8, r) catch null;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = std.mem.span(@as([*:0]const u8, @ptrCast(c.getcwd(&cb, cb.len) orelse return null)));
    return std.fs.path.resolve(arena, &.{ cwd, s }) catch null;
}

test {
    _ = @import("toolkit").client;
    _ = @import("mime.zig");
    _ = @import("icons.zig");
    _ = @import("apps.zig");
    _ = @import("folder.zig");
    _ = @import("state.zig");
    _ = @import("grid.zig");
    _ = @import("wrap.zig");
    _ = @import("ops.zig");
    _ = @import("style.zig");
    _ = @import("menu.zig");
    _ = @import("thumbs.zig");
    _ = @import("panels.zig");
    _ = @import("window.zig");
    _ = app_mod;
}
