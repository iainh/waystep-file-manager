//! Reading and writing D-Bus messages with libdbus, as WayStep's control
//! centre does, for UDisks on the system bus.

const std = @import("std");
const c = @import("c");

/// The entries of an a{sv} at `it`.
pub const Props = struct {
    arr: c.DBusMessageIter,

    pub fn init(it: *c.DBusMessageIter) ?Props {
        if (c.dbus_message_iter_get_arg_type(it) != c.DBUS_TYPE_ARRAY) return null;
        var p: Props = undefined;
        c.dbus_message_iter_recurse(it, &p.arr);
        return p;
    }

    pub fn next(p: *Props, key: *[]const u8, value: *c.DBusMessageIter) bool {
        while (c.dbus_message_iter_get_arg_type(&p.arr) == c.DBUS_TYPE_DICT_ENTRY) {
            var e: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&p.arr, &e);
            _ = c.dbus_message_iter_next(&p.arr);
            key.* = string(&e);
            _ = c.dbus_message_iter_next(&e);
            if (c.dbus_message_iter_get_arg_type(&e) != c.DBUS_TYPE_VARIANT) continue;
            c.dbus_message_iter_recurse(&e, value);
            return true;
        }
        return false;
    }
};

pub fn boolean(v: *c.DBusMessageIter, old: bool) bool {
    return (basic(u32, v, c.DBUS_TYPE_BOOLEAN) orelse return old) != 0;
}

/// The string or object path at `it`, else "".
pub fn string(it: *c.DBusMessageIter) []const u8 {
    const t = c.dbus_message_iter_get_arg_type(it);
    if (t != c.DBUS_TYPE_STRING and t != c.DBUS_TYPE_OBJECT_PATH) return "";
    var p: [*c]const u8 = null;
    c.dbus_message_iter_get_basic(it, @ptrCast(&p));
    return if (p != null) std.mem.span(p) else "";
}

/// The byte string (ay, ending in a NUL) at `it`, without the NUL, else "".
pub fn byteString(it: *c.DBusMessageIter) []const u8 {
    if (c.dbus_message_iter_get_arg_type(it) != c.DBUS_TYPE_ARRAY or c.dbus_message_iter_get_element_type(it) != c.DBUS_TYPE_BYTE) return "";
    var sub: c.DBusMessageIter = undefined;
    c.dbus_message_iter_recurse(it, &sub);
    var p: [*c]const u8 = null;
    var n: c_int = 0;
    c.dbus_message_iter_get_fixed_array(&sub, @ptrCast(&p), &n);
    if (p == null or n <= 0) return "";
    const s = p[0..@intCast(n)];
    return s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len];
}

pub fn basic(comptime T: type, it: *c.DBusMessageIter, t: c_int) ?T {
    if (c.dbus_message_iter_get_arg_type(it) != t) return null;
    var v: T = undefined;
    c.dbus_message_iter_get_basic(it, @ptrCast(&v));
    return v;
}

/// Appends a string or object path.
pub fn appendBasic(it: *c.DBusMessageIter, t: c_int, s: [*:0]const u8) void {
    var p = s;
    _ = c.dbus_message_iter_append_basic(it, t, @ptrCast(&p));
}
