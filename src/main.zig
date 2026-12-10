//! waystep-file-manager: a spatial file manager in the manner of BeOS's
//! Tracker, drawn with WayStep's WINGs.

const std = @import("std");
const display = @import("display.zig");

pub fn main() u8 {
    const d = display.Display.connect() catch |e| {
        std.debug.print("waystep-file-manager: {t}\n", .{e});
        return 1;
    };
    _ = d;
    return 0;
}

test {
    _ = display;
    _ = @import("mime.zig");
    _ = @import("icons.zig");
    _ = @import("apps.zig");
    _ = @import("folder.zig");
    _ = @import("state.zig");
    _ = @import("ops.zig");
    _ = @import("style.zig");
}
