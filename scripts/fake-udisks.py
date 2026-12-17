#!/usr/bin/python3 -I
# A stand-in for udisksd on a private bus, for scripts/disks-test.sh. It
# serves a removable USB drive with a plain partition (STICK), a LUKS
# partition (passphrase "secret", label "Secret" inside), a partition
# whose file system cannot be mounted (BROKEN), swap and an ignored
# partition; and an internal disk with the system's root, mounted at /,
# another system's partition (MACOS, HintSystem, which the Disks window
# hides), and a data partition (Data, which udev marks as not the
# system's) whose polkit prompt is dismissed. Nothing
# is mounted: a mount is a directory made under MEDIA, removed again
# when it is unmounted.
#
# Each call goes to the log as
#   call METHOD OBJECT interactive=0|1 no_user_interaction=True|False|- [passphrase=…]
# and each answer as "reply METHOD OBJECT ok|ERROR".
# The first Unmount of STICK fails as busy, as when a file on it is open.
#
# Usage: fake-udisks.py BUS_ADDRESS LOG MEDIA
import os
import shutil
import sys

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib  # noqa: E402

ADDRESS, LOG, MEDIA = sys.argv[1], sys.argv[2], sys.argv[3]
ROOT = "/org/freedesktop/UDisks2"
BLOCK = "org.freedesktop.UDisks2.Block"
FS = "org.freedesktop.UDisks2.Filesystem"
CRYPTO = "org.freedesktop.UDisks2.Encrypted"
DRIVE = "org.freedesktop.UDisks2.Drive"
ERR = "org.freedesktop.UDisks2.Error."

XML = """
<node>
  <interface name="org.freedesktop.DBus.ObjectManager">
    <method name="GetManagedObjects"><arg type="a{oa{sa{sv}}}" direction="out"/></method>
    <signal name="InterfacesAdded"><arg type="o"/><arg type="a{sa{sv}}"/></signal>
    <signal name="InterfacesRemoved"><arg type="o"/><arg type="as"/></signal>
  </interface>
  <interface name="org.freedesktop.UDisks2.Block"/>
  <interface name="org.freedesktop.UDisks2.Filesystem">
    <method name="Mount"><arg type="a{sv}" direction="in"/><arg type="s" direction="out"/></method>
    <method name="Unmount"><arg type="a{sv}" direction="in"/></method>
  </interface>
  <interface name="org.freedesktop.UDisks2.Encrypted">
    <method name="Unlock"><arg type="s" direction="in"/><arg type="a{sv}" direction="in"/><arg type="o" direction="out"/></method>
    <method name="Lock"><arg type="a{sv}" direction="in"/></method>
  </interface>
  <interface name="org.freedesktop.UDisks2.Drive">
    <method name="Eject"><arg type="a{sv}" direction="in"/></method>
    <method name="PowerOff"><arg type="a{sv}" direction="in"/></method>
  </interface>
</node>
"""
NODE = Gio.DBusNodeInfo.new_for_xml(XML)
IFACES = {i.name: i for i in NODE.interfaces}

# path -> {interface -> {property -> GLib.Variant}}
objects = {}
# path -> [registration ids]
registered = {}
busy_once = {"sdb1"}
conn = None


def log(*words):
    with open(LOG, "a") as f:
        f.write(" ".join(words) + "\n")


def ay(s):
    return GLib.Variant("ay", s.encode() + b"\0")


def o(path):
    return GLib.Variant("o", path)


def block(name, drive, size, usage="", label="", system=False, ignore=False, backing="/", idtype=""):
    return {
        "Device": ay("/dev/" + name), "PreferredDevice": ay("/dev/" + name),
        "Drive": o(drive), "Size": GLib.Variant("t", size),
        "IdUsage": GLib.Variant("s", usage), "IdType": GLib.Variant("s", idtype),
        "IdLabel": GLib.Variant("s", label), "HintName": GLib.Variant("s", ""),
        "HintIconName": GLib.Variant("s", ""), "HintIgnore": GLib.Variant("b", ignore),
        "HintSystem": GLib.Variant("b", system), "CryptoBackingDevice": o(backing),
    }


def mounts(*points):
    return {"MountPoints": GLib.Variant("aay", [p.encode() + b"\0" for p in points])}


def drive(removable):
    return {"Removable": GLib.Variant("b", removable), "Ejectable": GLib.Variant("b", removable),
            "CanPowerOff": GLib.Variant("b", removable), "MediaRemovable": GLib.Variant("b", removable),
            "Vendor": GLib.Variant("s", "Fake"), "Model": GLib.Variant("s", "USB" if removable else "SSD")}


def bd(name):
    return ROOT + "/block_devices/" + name


USB = ROOT + "/drives/Fake_USB"
SSD = ROOT + "/drives/Fake_SSD"
GB = 1000 ** 3


def populate():
    objects[USB] = {DRIVE: drive(True)}
    objects[SSD] = {DRIVE: drive(False)}
    objects[bd("sdb")] = {BLOCK: block("sdb", USB, 32 * GB)}
    objects[bd("sdb1")] = {BLOCK: block("sdb1", USB, 8 * GB, "filesystem", "STICK", idtype="vfat"), FS: mounts()}
    objects[bd("sdb2")] = {BLOCK: block("sdb2", USB, 8 * GB, "crypto", idtype="crypto_LUKS"),
                           CRYPTO: {"CleartextDevice": o("/")}}
    objects[bd("sdb3")] = {BLOCK: block("sdb3", USB, 4 * GB, "filesystem", "BROKEN", idtype="ext4"), FS: mounts()}
    objects[bd("sdb4")] = {BLOCK: block("sdb4", USB, 2 * GB, "other", idtype="swap")}
    objects[bd("sdb5")] = {BLOCK: block("sdb5", USB, 1 * GB, "filesystem", "HIDDEN", ignore=True), FS: mounts()}
    objects[bd("nvme0n1p1")] = {BLOCK: block("nvme0n1p1", SSD, 500 * GB, "filesystem", "ROOT", system=True), FS: mounts("/")}
    objects[bd("nvme0n1p2")] = {BLOCK: block("nvme0n1p2", SSD, 250 * GB, "filesystem", "Data"), FS: mounts()}
    objects[bd("nvme0n1p3")] = {BLOCK: block("nvme0n1p3", SSD, 250 * GB, "filesystem", "MACOS", system=True), FS: mounts()}


def register(path):
    ids = []
    for name in objects[path]:
        if name in IFACES:
            ids.append(conn.register_object(path, IFACES[name], on_call, None, None))
    registered[path] = ids


def unregister(path):
    for i in registered.pop(path, []):
        conn.unregister_object(i)


def changed(path, iface, props):
    objects[path][iface].update(props)
    conn.emit_signal(None, path, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                     GLib.Variant("(sa{sv}as)", (iface, props, [])))


def add(path, ifaces):
    objects[path] = ifaces
    register(path)
    conn.emit_signal(None, ROOT, "org.freedesktop.DBus.ObjectManager", "InterfacesAdded",
                     GLib.Variant("(oa{sa{sv}})", (path, ifaces)))


def remove(path):
    ifaces = list(objects.pop(path))
    unregister(path)
    conn.emit_signal(None, ROOT, "org.freedesktop.DBus.ObjectManager", "InterfacesRemoved",
                     GLib.Variant("(oas)", (path, ifaces)))


def label_of(path):
    return objects[path][BLOCK]["IdLabel"].unpack() or os.path.basename(path)


def on_call(c, sender, path, iface, method, params, inv):
    name = os.path.basename(path)
    if method == "GetManagedObjects":
        inv.return_value(GLib.Variant("(a{oa{sa{sv}}})", (objects,)))
        return
    flags = inv.get_message().get_flags()
    interactive = 1 if flags & Gio.DBusMessageFlags.ALLOW_INTERACTIVE_AUTHORIZATION else 0
    args = params.unpack()
    opts = args[-1]
    words = ["call", method, name, "interactive=%d" % interactive,
             "no_user_interaction=%s" % opts.get("auth.no_user_interaction", "-")]
    if method == "Unlock":
        words.append("passphrase=" + args[0])
    log(*words)

    def ok(value=None):
        log("reply", method, name, "ok")
        inv.return_value(value)

    def fail(err, message):
        log("reply", method, name, ERR + err)
        inv.return_dbus_error(ERR + err, message)

    if method == "Mount":
        points = objects[path][FS]["MountPoints"].unpack()
        if points:
            return fail("AlreadyMounted", "Device /dev/%s is already mounted" % name)
        if name == "sdb3":
            return fail("Failed", "Error mounting /dev/sdb3 at %s/BROKEN: wrong fs type, bad option, "
                        "bad superblock on /dev/sdb3, missing codepage or helper program, or other error" % MEDIA)
        if name == "nvme0n1p2":
            # polkit asks for an administrator's password; the person
            # dismisses the prompt after a while.
            GLib.timeout_add(2500, lambda: fail("NotAuthorizedDismissed", "The authentication dialog was dismissed") and False)
            return
        point = os.path.join(MEDIA, label_of(path))
        os.makedirs(point, exist_ok=True)
        with open(os.path.join(point, "on-" + name + ".txt"), "w") as f:
            f.write("a file on " + name + "\n")
        changed(path, FS, mounts(point))
        ok(GLib.Variant("(s)", (point,)))
    elif method == "Unmount":
        points = objects[path][FS]["MountPoints"].unpack()
        if not points:
            return fail("NotMounted", "Device /dev/%s is not mounted" % name)
        if name in busy_once:
            busy_once.discard(name)
            return fail("DeviceBusy", "Error unmounting /dev/%s: target is busy" % name)
        # UDisks removes the mount point it made, as the fake does here.
        point = points[0].rstrip("\0") if isinstance(points[0], str) else bytes(points[0]).rstrip(b"\0").decode()
        if os.path.dirname(point) == MEDIA:
            shutil.rmtree(point)
        changed(path, FS, mounts())
        ok()
    elif method == "Unlock":
        if args[0] != "secret":
            return fail("Failed", "Error unlocking /dev/%s: Failed to activate device: Operation not permitted" % name)
        clear = bd("dm_2d0")
        add(clear, {BLOCK: block("dm-0", "/", 8 * GB, "filesystem", "Secret", backing=path, idtype="ext4"),
                    FS: mounts()})
        changed(path, CRYPTO, {"CleartextDevice": o(clear)})
        ok(GLib.Variant("(o)", (clear,)))
    elif method == "Lock":
        clear = objects[path][CRYPTO]["CleartextDevice"].unpack()
        if clear in objects:
            if objects[clear][FS]["MountPoints"].unpack():
                return fail("DeviceBusy", "Error locking /dev/%s: still mounted" % name)
            remove(clear)
        changed(path, CRYPTO, {"CleartextDevice": o("/")})
        ok()
    elif method in ("Eject", "PowerOff"):
        for p, ifaces in list(objects.items()):
            if BLOCK in ifaces and ifaces[BLOCK]["Drive"].unpack() == path:
                if FS in ifaces and ifaces[FS]["MountPoints"].unpack():
                    return fail("DeviceBusy", "Error %s %s: a volume is mounted" % (method, name))
        if method == "PowerOff":
            # The drive goes away, as when it is unplugged.
            for p, ifaces in list(objects.items()):
                if BLOCK in ifaces and ifaces[BLOCK]["Drive"].unpack() == path:
                    remove(p)
            remove(path)
        ok()
    else:
        inv.return_dbus_error("org.freedesktop.DBus.Error.UnknownMethod", method)


conn = Gio.DBusConnection.new_for_address_sync(
    ADDRESS, Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
    None, None)
populate()
conn.register_object(ROOT, IFACES["org.freedesktop.DBus.ObjectManager"], on_call, None, None)
for p in list(objects):
    register(p)
Gio.bus_own_name_on_connection(conn, "org.freedesktop.UDisks2", Gio.BusNameOwnerFlags.NONE,
                               lambda *_: log("ready"), None)
GLib.MainLoop().run()
