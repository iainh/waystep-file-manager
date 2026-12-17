//! Disks through UDisks2 (org.freedesktop.UDisks2 on the system bus), as
//! GNOME's volume monitor uses it: the drives, partitions and encrypted
//! volumes its ObjectManager reports, kept up to date from its signals;
//! which of them the Disks window shows; and mounting, unlocking,
//! unmounting, ejecting and powering off.
//!
//! It runs on the windows' thread, as the control centre's nm.zig does:
//! `fd` is polled with the windows', and `ready` reads and handles what
//! came. Every call is asynchronous, so a polkit prompt for an internal
//! disk never holds up the windows; its reply is handled when it comes.

const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const panels = @import("panels.zig");
const folder_mod = @import("folder.zig");

const gpa = std.heap.c_allocator;
const eql = std.mem.eql;

const service = "org.freedesktop.UDisks2";
const block_iface = service ++ ".Block";
const fs_iface = service ++ ".Filesystem";
const crypto_iface = service ++ ".Encrypted";
const drive_iface = service ++ ".Drive";
const om_iface = "org.freedesktop.DBus.ObjectManager";

/// What UDisks reports of one object: a block device (with its file
/// system or encryption, when it has one) or a drive.
pub const Object = struct {
    path: [:0]u8,
    // org.freedesktop.UDisks2.Block
    block: bool = false,
    device: []u8 = &.{},
    /// The drive's object, "/" for none.
    drive: []u8 = &.{},
    size: u64 = 0,
    /// "filesystem", "crypto", "other" (swap), "raid" or "".
    usage: []u8 = &.{},
    label: []u8 = &.{},
    hint_name: []u8 = &.{},
    hint_icon: []u8 = &.{},
    hint_ignore: bool = false,
    hint_system: bool = false,
    /// The encrypted block this is the unlocked contents of, "/" for none.
    backing: []u8 = &.{},
    // org.freedesktop.UDisks2.Filesystem
    filesystem: bool = false,
    /// Where it is mounted, each ending in a NUL; empty when it is not.
    mount_points: []u8 = &.{},
    // org.freedesktop.UDisks2.Encrypted
    encrypted: bool = false,
    /// The unlocked block, "/" while locked.
    cleartext: []u8 = &.{},
    // org.freedesktop.UDisks2.Drive
    is_drive: bool = false,
    removable: bool = false,
    ejectable: bool = false,
    can_power_off: bool = false,

    /// The first mount point, if mounted.
    pub fn mountPoint(o: *const Object) ?[]const u8 {
        if (o.mount_points.len == 0) return null;
        return o.mount_points[0 .. std.mem.indexOfScalar(u8, o.mount_points, 0) orelse o.mount_points.len];
    }

    /// Encrypted and not unlocked.
    pub fn locked(o: *const Object) bool {
        return o.encrypted and !isPath(o.cleartext);
    }

    fn free(o: *Object) void {
        const info = @typeInfo(Object).@"struct";
        inline for (info.field_names, info.field_types) |name, t| {
            if (t == []u8 or t == [:0]u8) gpa.free(@field(o, name));
        }
    }

    fn set(o: *Object, iface: []const u8, key: []const u8, v: *c.DBusMessageIter) void {
        if (eql(u8, iface, block_iface)) {
            if (eql(u8, key, "Device")) setString(&o.device, dbus.byteString(v)) else if (eql(u8, key, "Drive")) setString(&o.drive, dbus.string(v)) else if (eql(u8, key, "Size")) {
                o.size = dbus.basic(u64, v, c.DBUS_TYPE_UINT64) orelse o.size;
            } else if (eql(u8, key, "IdUsage")) setString(&o.usage, dbus.string(v)) else if (eql(u8, key, "IdLabel")) setString(&o.label, dbus.string(v)) else if (eql(u8, key, "HintName")) setString(&o.hint_name, dbus.string(v)) else if (eql(u8, key, "HintIconName")) setString(&o.hint_icon, dbus.string(v)) else if (eql(u8, key, "HintIgnore")) {
                o.hint_ignore = dbus.boolean(v, o.hint_ignore);
            } else if (eql(u8, key, "HintSystem")) {
                o.hint_system = dbus.boolean(v, o.hint_system);
            } else if (eql(u8, key, "CryptoBackingDevice")) setString(&o.backing, dbus.string(v));
        } else if (eql(u8, iface, fs_iface)) {
            if (eql(u8, key, "MountPoints")) o.readMountPoints(v);
        } else if (eql(u8, iface, crypto_iface)) {
            if (eql(u8, key, "CleartextDevice")) setString(&o.cleartext, dbus.string(v));
        } else if (eql(u8, iface, drive_iface)) {
            if (eql(u8, key, "Removable")) o.removable = dbus.boolean(v, o.removable) else if (eql(u8, key, "Ejectable")) o.ejectable = dbus.boolean(v, o.ejectable) else if (eql(u8, key, "CanPowerOff")) o.can_power_off = dbus.boolean(v, o.can_power_off);
        }
    }

    /// MountPoints, an aay of NUL-terminated paths.
    fn readMountPoints(o: *Object, v: *c.DBusMessageIter) void {
        if (c.dbus_message_iter_get_arg_type(v) != c.DBUS_TYPE_ARRAY) return;
        var list: std.ArrayList(u8) = .empty;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(v, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_ARRAY) : (_ = c.dbus_message_iter_next(&arr)) {
            const p = dbus.byteString(&arr);
            if (p.len == 0) continue;
            list.appendSlice(gpa, p) catch {};
            list.append(gpa, 0) catch {};
        }
        gpa.free(o.mount_points);
        o.mount_points = list.toOwnedSlice(gpa) catch &.{};
    }
};

/// A path other than "/" or "".
fn isPath(p: []const u8) bool {
    return p.len > 1;
}

/// Replaces an allocated string; it stays as it was when out of memory.
fn setString(field: *[]u8, s: []const u8) void {
    const n = gpa.dupe(u8, s) catch return;
    gpa.free(field.*);
    field.* = n;
}

/// What a step of a job asks UDisks to do.
pub const Op = enum {
    mount,
    unmount,
    lock,
    unlock,
    eject,
    power_off,

    fn method(op: Op) struct { [*:0]const u8, [*:0]const u8 } {
        return switch (op) {
            .mount => .{ fs_iface, "Mount" },
            .unmount => .{ fs_iface, "Unmount" },
            .lock => .{ crypto_iface, "Lock" },
            .unlock => .{ crypto_iface, "Unlock" },
            .eject => .{ drive_iface, "Eject" },
            .power_off => .{ drive_iface, "PowerOff" },
        };
    }

    /// The alert's title when it fails.
    pub fn title(op: Op) []const u8 {
        return switch (op) {
            .mount => "Cannot Mount",
            .unmount => "Cannot Unmount",
            .lock => "Cannot Lock",
            .unlock => "Cannot Unlock",
            .eject => "Cannot Eject",
            .power_off => "Cannot Power Off",
        };
    }

    fn verb(op: Op) []const u8 {
        return switch (op) {
            .mount => "mount",
            .unmount => "unmount",
            .lock => "lock",
            .unlock => "unlock",
            .eject => "eject",
            .power_off => "power off",
        };
    }

    fn done(op: Op) []const u8 {
        return switch (op) {
            .mount => "mounted",
            .unmount => "unmounted",
            .lock => "locked",
            .unlock => "unlocked",
            .eject => "ejected",
            .power_off => "powered off",
        };
    }
};

/// Why a call failed, in words for the person who asked; null when there
/// is nothing to say, as when they dismissed polkit's prompt.
pub fn explain(buf: []u8, op: Op, step: Op, name: []const u8, err_name: []const u8, message: []const u8) ?[]const u8 {
    const short = if (std.mem.lastIndexOfScalar(u8, err_name, '.')) |i| err_name[i + 1 ..] else err_name;
    const udisks = std.mem.startsWith(u8, err_name, service ++ ".Error.");
    if (udisks) {
        if (eql(u8, short, "NotAuthorizedDismissed") or eql(u8, short, "Cancelled")) return null;
        if (step == .unmount and eql(u8, short, "NotMounted")) return null;
        if (eql(u8, short, "DeviceBusy"))
            return std.fmt.bufPrint(buf, "\u{201c}{s}\u{201d} is in use. Close the files and programs that are using it, then try again.", .{name}) catch null;
        if (eql(u8, short, "NotAuthorized") or eql(u8, short, "NotAuthorizedCanObtain"))
            return std.fmt.bufPrint(buf, "You are not allowed to {s} \u{201c}{s}\u{201d}.", .{ op.verb(), name }) catch null;
        if (step == .unlock and (std.mem.indexOf(u8, message, "passphrase") != null or std.mem.indexOf(u8, message, "Operation not permitted") != null or std.mem.indexOf(u8, message, "No key") != null))
            return "The passphrase is not right. Check it and try again.";
    } else if (std.mem.startsWith(u8, err_name, "org.freedesktop.DBus.Error.")) {
        if (eql(u8, short, "ServiceUnknown") or eql(u8, short, "NameHasNoOwner") or eql(u8, short, "Disconnected"))
            return "The disk service, UDisks, is not running.";
        if (eql(u8, short, "NoReply") or eql(u8, short, "Timeout"))
            return std.fmt.bufPrint(buf, "UDisks did not answer, so \u{201c}{s}\u{201d} may not have been {s}.", .{ name, op.done() }) catch null;
    }
    // UDisks' own words, without "Error mounting /dev/sdb1 at …:".
    var detail = std.mem.trim(u8, message, " \n.");
    if (std.mem.startsWith(u8, detail, "Error ")) if (std.mem.lastIndexOf(u8, detail, ": ")) |i| {
        detail = detail[i + 2 ..];
    };
    if (detail.len == 0) return std.fmt.bufPrint(buf, "\u{201c}{s}\u{201d} could not be {s}.", .{ name, op.done() }) catch null;
    var first: [1]u8 = .{std.ascii.toUpper(detail[0])};
    return std.fmt.bufPrint(buf, "\u{201c}{s}\u{201d} could not be {s}. {s}{s}.", .{ name, op.done(), &first, detail[1..] }) catch null;
}

/// A step: an operation on an object, or on the object the step before
/// answered with (the unlocked block, after Unlock).
const Step = struct { op: Op, path: ?[:0]u8 };

/// Calls made one after another, as unmounting and locking a drive's
/// volumes before ejecting it; the first to fail ends the job.
const Job = struct {
    u: *Udisks,
    steps: std.ArrayList(Step) = .empty,
    at: usize = 0,
    /// The volume's name, for errors.
    name: []u8,
    /// What the job does as a whole, for errors.
    op: Op,
    /// Open the folder of the volume mounted.
    open: bool = false,
    /// The passphrase panel of an Unlock, told how it went.
    panel: ?*anyopaque = null,
    /// An Unlock's passphrase, wiped when the job ends.
    secret: ?[:0]u8 = null,
    /// What the last step answered.
    result: ?[:0]u8 = null,

    fn add(j: *Job, op: Op, path: ?[]const u8) void {
        const p = if (path) |x| gpa.dupeSentinel(u8, x, 0) catch return else null;
        j.steps.append(gpa, .{ .op = op, .path = p }) catch if (p) |x| gpa.free(x);
    }

    fn destroy(j: *Job) void {
        for (j.steps.items) |s| if (s.path) |p| gpa.free(p);
        j.steps.deinit(gpa);
        gpa.free(j.name);
        if (j.secret) |s| {
            std.crypto.secureZero(u8, s);
            gpa.free(s);
        }
        if (j.result) |r| gpa.free(r);
        gpa.destroy(j);
    }
};

pub const Udisks = struct {
    app: ?*App = null,
    conn: ?*c.DBusConnection = null,
    fd: i32 = -1,
    objects: std.ArrayList(Object) = .empty,
    /// The objects changed since the windows were last told.
    dirty: bool = false,

    /// Connects to the system bus and asks UDisks for its objects. `u`
    /// must not move.
    pub fn connect(u: *Udisks, app: *App) void {
        u.app = app;
        const conn = c.dbus_bus_get_private(c.DBUS_BUS_SYSTEM, null) orelse return;
        u.conn = conn;
        c.dbus_connection_set_dispatch_status_function(conn, onDispatchStatus, u, null);
        c.dbus_connection_set_exit_on_disconnect(conn, 0);
        var fd: c_int = -1;
        if (c.dbus_connection_get_unix_fd(conn, &fd) != 0) u.fd = fd;
        _ = c.dbus_connection_add_filter(conn, onSignal, u, null);
        for ([_][*:0]const u8{
            "type='signal',sender='org.freedesktop.UDisks2',interface='org.freedesktop.DBus.ObjectManager'",
            "type='signal',sender='org.freedesktop.UDisks2',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged'",
            "type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.freedesktop.UDisks2'",
        }) |rule| c.dbus_bus_add_match(conn, rule, null);
        u.start();
        u.pump();
    }

    /// The socket is readable: reads and handles what came.
    pub fn ready(u: *Udisks) void {
        const conn = u.conn orelse return;
        _ = c.dbus_connection_read_write(conn, 0);
        u.pump();
        if (c.dbus_connection_get_is_connected(conn) == 0) {
            // The bus went away: poll a descriptor that is never readable.
            const dead = c.eventfd(0, c.EFD_CLOEXEC);
            if (dead >= 0 and u.fd >= 0) {
                _ = c.dup2(dead, u.fd);
                _ = c.close(dead);
            }
            u.clear();
            u.conn = null;
        }
        if (u.dirty) {
            u.dirty = false;
            if (u.app) |app| app.refreshDisks();
        }
    }

    fn onDispatchStatus(_: ?*c.DBusConnection, status: c.DBusDispatchStatus, data: ?*anyopaque) callconv(.c) void {
        const u: *Udisks = @ptrCast(@alignCast(data));
        if (status != c.DBUS_DISPATCH_DATA_REMAINS) return;
        const app = u.app orelse return;
        const one: u64 = 1;
        _ = c.write(app.wake_fd, &one, 8);
    }

    fn pump(u: *Udisks) void {
        const conn = u.conn orelse return;
        while (c.dbus_connection_dispatch(conn) == c.DBUS_DISPATCH_DATA_REMAINS) {}
        c.dbus_connection_flush(conn);
    }

    // ---- the objects ----

    pub fn find(u: *Udisks, path: []const u8) ?*Object {
        for (u.objects.items) |*o| if (eql(u8, o.path, path)) return o;
        return null;
    }

    fn add(u: *Udisks, path: []const u8) ?*Object {
        if (u.find(path)) |o| return o;
        const p = gpa.dupeSentinel(u8, path, 0) catch return null;
        u.objects.append(gpa, .{ .path = p }) catch {
            gpa.free(p);
            return null;
        };
        return &u.objects.items[u.objects.items.len - 1];
    }

    fn remove(u: *Udisks, path: []const u8) void {
        for (u.objects.items, 0..) |*o, i| if (eql(u8, o.path, path)) {
            o.free();
            _ = u.objects.orderedRemove(i);
            return;
        };
    }

    fn clear(u: *Udisks) void {
        for (u.objects.items) |*o| o.free();
        u.objects.clearRetainingCapacity();
        u.dirty = true;
    }

    fn start(u: *Udisks) void {
        const m = c.dbus_message_new_method_call(service, "/org/freedesktop/UDisks2", om_iface, "GetManagedObjects") orelse return;
        defer c.dbus_message_unref(m);
        const conn = u.conn orelse return;
        var pending: ?*c.DBusPendingCall = null;
        if (c.dbus_connection_send_with_reply(conn, m, &pending, c.DBUS_TIMEOUT_USE_DEFAULT) == 0) return;
        const p = pending orelse return;
        defer c.dbus_pending_call_unref(p);
        _ = c.dbus_pending_call_set_notify(p, onObjects, u, null);
    }

    fn onObjects(pending: ?*c.DBusPendingCall, data: ?*anyopaque) callconv(.c) void {
        const u: *Udisks = @ptrCast(@alignCast(data));
        const m = c.dbus_pending_call_steal_reply(pending) orelse return;
        defer c.dbus_message_unref(m);
        u.clear();
        if (c.dbus_message_get_type(m) == c.DBUS_MESSAGE_TYPE_ERROR) return;
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(m, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return;
        var objs: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &objs);
        while (c.dbus_message_iter_get_arg_type(&objs) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&objs)) {
            var e: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&objs, &e);
            const path = dbus.string(&e);
            _ = c.dbus_message_iter_next(&e);
            u.readInterfaces(path, &e);
        }
    }

    /// An a{sa{sv}} of interfaces and their properties, for `path`.
    fn readInterfaces(u: *Udisks, path: []const u8, it: *c.DBusMessageIter) void {
        if (c.dbus_message_iter_get_arg_type(it) != c.DBUS_TYPE_ARRAY) return;
        var ifaces: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(it, &ifaces);
        while (c.dbus_message_iter_get_arg_type(&ifaces) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&ifaces)) {
            var e: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&ifaces, &e);
            const iface = dbus.string(&e);
            _ = c.dbus_message_iter_next(&e);
            const known = eql(u8, iface, block_iface) or eql(u8, iface, fs_iface) or eql(u8, iface, crypto_iface) or eql(u8, iface, drive_iface);
            if (!known) continue;
            const o = u.add(path) orelse return;
            if (eql(u8, iface, block_iface)) o.block = true else if (eql(u8, iface, fs_iface)) o.filesystem = true else if (eql(u8, iface, crypto_iface)) o.encrypted = true else o.is_drive = true;
            readProps(o, iface, &e);
        }
        u.dirty = true;
    }

    fn readProps(o: *Object, iface: []const u8, it: *c.DBusMessageIter) void {
        var props = dbus.Props.init(it) orelse return;
        var key: []const u8 = undefined;
        var v: c.DBusMessageIter = undefined;
        while (props.next(&key, &v)) o.set(iface, key, &v);
    }

    fn onSignal(_: ?*c.DBusConnection, m: ?*c.DBusMessage, data: ?*anyopaque) callconv(.c) c.DBusHandlerResult {
        const u: *Udisks = @ptrCast(@alignCast(data));
        const msg = m orelse return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
        var it: c.DBusMessageIter = undefined;
        const has_args = c.dbus_message_iter_init(msg, &it) != 0;
        if (c.dbus_message_is_signal(msg, om_iface, "InterfacesAdded") != 0 and has_args) {
            const path = dbus.string(&it);
            _ = c.dbus_message_iter_next(&it);
            u.readInterfaces(path, &it);
        } else if (c.dbus_message_is_signal(msg, om_iface, "InterfacesRemoved") != 0 and has_args) {
            u.interfacesRemoved(&it);
        } else if (c.dbus_message_is_signal(msg, "org.freedesktop.DBus.Properties", "PropertiesChanged") != 0 and has_args) {
            const path = std.mem.span(c.dbus_message_get_path(msg) orelse return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED);
            const iface = dbus.string(&it);
            _ = c.dbus_message_iter_next(&it);
            if (u.find(path)) |o| {
                readProps(o, iface, &it);
                u.dirty = true;
            }
        } else if (c.dbus_message_is_signal(msg, "org.freedesktop.DBus", "NameOwnerChanged") != 0) {
            // UDisks started or stopped: what it had is gone.
            u.clear();
            u.start();
        }
        return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
    }

    fn interfacesRemoved(u: *Udisks, it: *c.DBusMessageIter) void {
        const path = dbus.string(it);
        _ = c.dbus_message_iter_next(it);
        const o = u.find(path) orelse return;
        if (c.dbus_message_iter_get_arg_type(it) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(it, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_STRING) : (_ = c.dbus_message_iter_next(&arr)) {
            const iface = dbus.string(&arr);
            if (eql(u8, iface, block_iface)) o.block = false else if (eql(u8, iface, fs_iface)) {
                o.filesystem = false;
                gpa.free(o.mount_points);
                o.mount_points = &.{};
            } else if (eql(u8, iface, crypto_iface)) o.encrypted = false else if (eql(u8, iface, drive_iface)) o.is_drive = false;
        }
        if (!o.block and !o.is_drive) u.remove(path);
        u.dirty = true;
    }

    // ---- what the Disks window shows ----

    /// Whether the Disks window shows `o`, by GNOME's volume monitor's
    /// rules: not what UDisks says to ignore, not swap or a partition
    /// table, not a volume mounted outside the places people's volumes go
    /// (the system's own, at /, /boot and the like), and an encrypted
    /// volume as its unlocked contents once it is unlocked. A system
    /// volume (HintSystem: an internal disk's, such as another system's
    /// partitions) shows only while it is mounted in one of those places,
    /// so it can be unmounted.
    pub fn shown(u: *Udisks, o: *const Object, home: []const u8) bool {
        if (!o.block or o.hint_ignore) return false;
        if (eql(u8, o.usage, "crypto")) return o.encrypted and o.locked() and !o.hint_system;
        var system = o.hint_system;
        if (isPath(o.backing)) {
            // Unlocked contents: shown when its encrypted block would be.
            const b = u.find(o.backing) orelse return false;
            if (b.hint_ignore) return false;
            system = system or b.hint_system;
        }
        if (!eql(u8, o.usage, "filesystem") or !o.filesystem) return false;
        if (o.mount_points.len == 0) return !system;
        var points = std.mem.splitScalar(u8, o.mount_points, 0);
        while (points.next()) |p| {
            if (p.len == 0) continue;
            if (!userMount(p, home)) return false;
        }
        return true;
    }

    /// The drive `o` is on, through its encrypted block when it is the
    /// unlocked contents of one.
    pub fn driveOf(u: *Udisks, o: *const Object) ?*Object {
        var b = o;
        if (isPath(o.backing)) b = u.find(o.backing) orelse return null;
        const d = u.find(b.drive) orelse return null;
        return if (d.is_drive) d else null;
    }

    /// The name the Disks window gives `o`: its label, else its size, as
    /// GNOME names them ("16.0 GB Volume").
    pub fn name(u: *Udisks, o: *const Object, buf: []u8) []const u8 {
        _ = u;
        if (o.hint_name.len > 0) return o.hint_name;
        if (o.label.len > 0) return o.label;
        var sb: [32]u8 = undefined;
        const kind = if (o.locked()) "Encrypted" else "Volume";
        return std.fmt.bufPrint(buf, "{s} {s}", .{ sizeText(&sb, o.size), kind }) catch kind;
    }

    pub fn icon(u: *Udisks, o: *const Object) []const u8 {
        if (o.hint_icon.len > 0) return o.hint_icon;
        const d = u.driveOf(o) orelse return "drive-harddisk";
        return if (d.removable) "drive-removable-media" else "drive-harddisk";
    }

    pub fn canEject(u: *Udisks, path: []const u8) bool {
        const d = u.driveOf(u.find(path) orelse return false) orelse return false;
        return d.ejectable;
    }

    pub fn canPowerOff(u: *Udisks, path: []const u8) bool {
        const d = u.driveOf(u.find(path) orelse return false) orelse return false;
        return d.can_power_off and d.removable;
    }

    pub fn isLocked(u: *Udisks, path: []const u8) bool {
        const o = u.find(path) orelse return false;
        return o.locked();
    }

    // ---- what the Disks window asks for ----

    /// Opens the volume: its folder when it is mounted; else mounts it,
    /// then opens its folder; an encrypted one asks for its passphrase
    /// first.
    pub fn open(u: *Udisks, path: []const u8, label: []const u8) void {
        const o = u.find(path) orelse return;
        const app = u.app orelse return;
        if (o.locked()) return panels.unlock(app, o.path, label);
        if (o.mountPoint()) |p| {
            _ = app.openFolder(p);
            return;
        }
        u.mount(path, label, true);
    }

    pub fn mount(u: *Udisks, path: []const u8, label: []const u8, then_open: bool) void {
        const o = u.find(path) orelse return;
        if (o.locked()) return panels.unlock(u.app orelse return, o.path, label);
        const j = u.job(.mount, label) orelse return;
        j.open = then_open;
        j.add(.mount, path);
        _ = u.run(j);
    }

    /// Unlocks an encrypted volume with `passphrase`, then mounts it and
    /// opens its folder; `panel` hears whether the passphrase was right.
    /// False when the call could not be made.
    pub fn unlock(u: *Udisks, path: []const u8, passphrase: []const u8, label: []const u8, panel: *anyopaque) bool {
        if (u.conn == null) return false;
        const j = u.job(.unlock, label) orelse return false;
        j.panel = panel;
        j.open = true;
        j.secret = gpa.dupeSentinel(u8, passphrase, 0) catch {
            j.destroy();
            return false;
        };
        j.add(.unlock, path);
        j.add(.mount, null);
        return u.run(j);
    }

    /// Unmounts the volume, and locks it again when it is encrypted.
    pub fn unmount(u: *Udisks, path: []const u8, label: []const u8) void {
        const o = u.find(path) orelse return;
        const j = u.job(.unmount, label) orelse return;
        j.add(.unmount, path);
        if (isPath(o.backing)) j.add(.lock, o.backing);
        _ = u.run(j);
    }

    /// Ejects or powers off the volume's drive, unmounting and locking
    /// its volumes first, as Nautilus does.
    pub fn eject(u: *Udisks, path: []const u8, label: []const u8, power_off: bool) void {
        const d = u.driveOf(u.find(path) orelse return) orelse return;
        const j = u.job(if (power_off) .power_off else .eject, label) orelse return;
        for (u.objects.items) |*o| {
            if (!o.block or !eql(u8, o.drive, d.path)) continue;
            if (o.encrypted and isPath(o.cleartext)) {
                if (u.find(o.cleartext)) |clear_obj| if (clear_obj.mountPoint() != null) j.add(.unmount, clear_obj.path);
                j.add(.lock, o.path);
            }
            if (o.filesystem and o.mountPoint() != null) j.add(.unmount, o.path);
        }
        j.add(if (power_off) .power_off else .eject, d.path);
        _ = u.run(j);
    }

    fn job(u: *Udisks, op: Op, label: []const u8) ?*Job {
        if (u.conn == null) {
            if (u.app) |app| app.alert(op.title(), "The disk service, UDisks, cannot be reached.");
            return null;
        }
        const j = gpa.create(Job) catch return null;
        j.* = .{ .u = u, .op = op, .name = gpa.dupe(u8, label) catch {
            gpa.destroy(j);
            return null;
        } };
        return j;
    }

    /// Sends the job's next step, or ends it. False when a step could
    /// not be sent, which ends the job too.
    fn run(u: *Udisks, j: *Job) bool {
        if (j.at >= j.steps.items.len) {
            j.destroy();
            return true;
        }
        if (!u.send(j)) {
            j.destroy();
            return false;
        }
        return true;
    }

    fn send(u: *Udisks, j: *Job) bool {
        const step = j.steps.items[j.at];
        const path = step.path orelse j.result orelse return false;
        const im = step.op.method();
        const m = c.dbus_message_new_method_call(service, path.ptr, im[0], im[1]) orelse return false;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        if (step.op == .unlock) dbus.appendBasic(&it, c.DBUS_TYPE_STRING, (j.secret orelse return false).ptr);
        appendOptions(&it);
        // polkit may ask for a password first, through the session's agent.
        c.dbus_message_set_allow_interactive_authorization(m, 1);
        const conn = u.conn orelse return false;
        var pending: ?*c.DBusPendingCall = null;
        if (c.dbus_connection_send_with_reply(conn, m, &pending, c.DBUS_TIMEOUT_INFINITE) == 0) return false;
        const p = pending orelse return false;
        defer c.dbus_pending_call_unref(p);
        _ = c.dbus_pending_call_set_notify(p, onStep, j, null);
        c.dbus_connection_flush(conn);
        return true;
    }

    fn onStep(pending: ?*c.DBusPendingCall, data: ?*anyopaque) callconv(.c) void {
        const j: *Job = @ptrCast(@alignCast(data));
        const u = j.u;
        const app = u.app orelse return j.destroy();
        const m = c.dbus_pending_call_steal_reply(pending) orelse return j.destroy();
        defer c.dbus_message_unref(m);
        const step = j.steps.items[j.at];
        var it: c.DBusMessageIter = undefined;
        const has_args = c.dbus_message_iter_init(m, &it) != 0;
        const answer = if (has_args) dbus.string(&it) else "";
        if (c.dbus_message_get_type(m) == c.DBUS_MESSAGE_TYPE_ERROR) {
            const en = c.dbus_message_get_error_name(m);
            const err_name: []const u8 = if (en != null) std.mem.span(en) else "";
            var buf: [600]u8 = undefined;
            // Ejecting fails as a whole; mounting after unlocking on its own.
            const op = if (step.op == .mount) Op.mount else j.op;
            const words = explain(&buf, op, step.op, j.name, err_name, answer);
            const told = step.op == .unlock and j.panel != null and panels.unlockDone(app, j.panel.?, words orelse "");
            if (!told) if (words) |w| app.alert(op.title(), w);
            return j.destroy();
        }
        if (step.op == .unlock) if (j.panel) |p| {
            _ = panels.unlockDone(app, p, null);
        };
        if (j.result) |r| gpa.free(r);
        j.result = gpa.dupeSentinel(u8, answer, 0) catch null;
        j.at += 1;
        if (step.op == .mount and j.open) if (j.result) |r| {
            if (r.len > 0) _ = app.openFolder(r);
        };
        _ = u.run(j);
    }
};

/// The a{sv} of options every call takes: polkit may ask the person.
fn appendOptions(it: *c.DBusMessageIter) void {
    var opts: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(it, c.DBUS_TYPE_ARRAY, "{sv}", &opts);
    var e: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&opts, c.DBUS_TYPE_DICT_ENTRY, null, &e);
    dbus.appendBasic(&e, c.DBUS_TYPE_STRING, "auth.no_user_interaction");
    var v: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&e, c.DBUS_TYPE_VARIANT, "b", &v);
    var no: c.dbus_bool_t = 0;
    _ = c.dbus_message_iter_append_basic(&v, c.DBUS_TYPE_BOOLEAN, @ptrCast(&no));
    _ = c.dbus_message_iter_close_container(&e, &v);
    _ = c.dbus_message_iter_close_container(&opts, &e);
    _ = c.dbus_message_iter_close_container(it, &opts);
}

/// Whether a volume mounted at `dir` is one of the person's, as GNOME
/// decides: under /media, /run/media or /mnt, or in their home, and not
/// in a hidden folder.
pub fn userMount(dir: []const u8, home: []const u8) bool {
    if (home.len > 1 and std.mem.startsWith(u8, dir, home) and dir.len > home.len and dir[home.len] == '/')
        return std.mem.indexOf(u8, dir[home.len..], "/.") == null;
    return std.mem.indexOf(u8, dir, "/.") == null and folder_mod.shownMount("/dev/", dir, "");
}

/// A size as GNOME gives it in a volume's name: in powers of 1000, with
/// one decimal.
pub fn sizeText(buf: []u8, n: u64) []const u8 {
    if (n < 1000) return std.fmt.bufPrint(buf, "{d} bytes", .{n}) catch "";
    const units = [_][]const u8{ "kB", "MB", "GB", "TB", "PB" };
    var v: f64 = @as(f64, @floatFromInt(n)) / 1000;
    var i: usize = 0;
    while (v >= 1000 and i + 1 < units.len) : (i += 1) v /= 1000;
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ v, units[i] }) catch "";
}

test "errors are worded for people" {
    var buf: [600]u8 = undefined;
    const busy = explain(&buf, .unmount, .unmount, "USB", service ++ ".Error.DeviceBusy", "Error unmounting /dev/sdb1: target is busy").?;
    try std.testing.expect(std.mem.indexOf(u8, busy, "\u{201c}USB\u{201d} is in use") != null);
    // A dismissed password prompt is not an error.
    try std.testing.expect(explain(&buf, .mount, .mount, "USB", service ++ ".Error.NotAuthorizedDismissed", "dismissed") == null);
    try std.testing.expectEqualStrings("The passphrase is not right. Check it and try again.", explain(&buf, .unlock, .unlock, "Secret", service ++ ".Error.Failed", "Error unlocking /dev/sdb2: Failed to activate device: Operation not permitted").?);
    try std.testing.expectEqualStrings("\u{201c}Old\u{201d} could not be mounted. Wrong fs type, bad superblock.", explain(&buf, .mount, .mount, "Old", service ++ ".Error.Failed", "Error mounting /dev/sdb3 at /media/x: wrong fs type, bad superblock").?);
    try std.testing.expect(std.mem.indexOf(u8, explain(&buf, .eject, .unmount, "USB", service ++ ".Error.NotAuthorized", "").?, "not allowed to eject") != null);
}

test "the volumes shown are the person's" {
    var u: Udisks = .{};
    defer {
        u.clear();
        u.objects.deinit(gpa);
    }
    const add = struct {
        fn f(x: *Udisks, path: []const u8, usage: []const u8, mount_points: []const u8) *Object {
            const o = x.add(path).?;
            o.block = true;
            o.filesystem = eql(u8, usage, "filesystem");
            o.encrypted = eql(u8, usage, "crypto");
            setString(&o.usage, usage);
            setString(&o.mount_points, mount_points);
            setString(&o.backing, "/");
            setString(&o.cleartext, "/");
            setString(&o.drive, "/d");
            return o;
        }
    }.f;
    const d = u.add("/d").?;
    d.is_drive = true;
    d.removable = true;
    add(&u, "/usb", "filesystem", "").size = 16_000_000_000;
    _ = add(&u, "/root", "filesystem", "/\x00");
    _ = add(&u, "/media", "filesystem", "/run/media/me/USB\x00");
    _ = add(&u, "/swap", "other", "");
    add(&u, "/esp", "filesystem", "").hint_ignore = true;
    add(&u, "/macos", "filesystem", "").hint_system = true;
    add(&u, "/mnt-data", "filesystem", "/mnt/data\x00").hint_system = true;
    add(&u, "/sys-luks", "crypto", "").hint_system = true;
    _ = add(&u, "/luks", "crypto", "");
    const home = "/home/me";
    try std.testing.expect(u.shown(u.find("/usb").?, home));
    try std.testing.expect(!u.shown(u.find("/root").?, home));
    try std.testing.expect(u.shown(u.find("/media").?, home));
    try std.testing.expect(!u.shown(u.find("/swap").?, home));
    try std.testing.expect(!u.shown(u.find("/esp").?, home));
    // A system volume shows only while it is mounted where people's go.
    try std.testing.expect(!u.shown(u.find("/macos").?, home));
    try std.testing.expect(u.shown(u.find("/mnt-data").?, home));
    try std.testing.expect(!u.shown(u.find("/sys-luks").?, home));
    try std.testing.expect(u.shown(u.find("/luks").?, home));
    var nb: [64]u8 = undefined;
    try std.testing.expectEqualStrings("16.0 GB Volume", u.name(u.find("/usb").?, &nb));
    try std.testing.expectEqualStrings("drive-removable-media", u.icon(u.find("/usb").?));
    // Unlocked: the contents show instead.
    setString(&u.find("/luks").?.cleartext, "/clear");
    setString(&add(&u, "/clear", "filesystem", "").backing, "/luks");
    try std.testing.expect(!u.shown(u.find("/luks").?, "/home/me"));
    try std.testing.expect(u.shown(u.find("/clear").?, "/home/me"));
    try std.testing.expect(u.driveOf(u.find("/clear").?) != null);
}

test "volumes mounted in the home folder are the person's, unless hidden" {
    try std.testing.expect(userMount("/home/me/Volumes/USB", "/home/me"));
    try std.testing.expect(!userMount("/home/me/.cache/x", "/home/me"));
    try std.testing.expect(userMount("/run/media/me/USB", "/home/me"));
    try std.testing.expect(!userMount("/boot", "/home/me"));
    try std.testing.expect(!userMount("/home/me", "/home/me"));
}
