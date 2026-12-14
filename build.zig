const std = @import("std");

/// Libraries the file manager and WayStep's toolkit link (pkg-config).
const system_libs = [_][]const u8{
    "wayland-client",
    "xkbcommon",
    "freetype2",
    "fontconfig",
    "libpng",
    "libjpeg",
    "libmagic",
    // WayStep's image decoders (src/render/raster/codec.c).
    "libtiff-4",
    "libwebp",
    // Icons and thumbnails, through src/image.c.
    "librsvg-2.0",
    "gdk-pixbuf-2.0",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const waystep = b.dependency("waystep", .{ .target = target, .optimize = optimize });

    // WayStep's data and global defaults, read for the theme and fonts:
    // the same options as WayStep's build, so installing both with the
    // same prefix and options finds them.
    const datadir = b.option([]const u8, "datadir", "Data directory, relative to the prefix (default: share)") orelse "share";
    const sysconfdir = b.option([]const u8, "sysconfdir", "Configuration directory, relative to the prefix (default: etc)") orelse "etc";
    const pkgdatadir = b.pathJoin(&.{ datadir, "waystep" });
    const pkgconfdir = b.pathJoin(&.{ sysconfdir, "waystep" });

    // Client protocol headers and glue code.
    const protocols_dir = b.run(&.{ "pkg-config", "--variable=pkgdatadir", "wayland-protocols" });
    const wp = std.mem.trimEnd(u8, protocols_dir, "\n");
    const proto_dir = b.addWriteFiles();
    const protocols = [_]struct { []const u8, []const u8 }{
        .{ "stable/xdg-shell/xdg-shell.xml", "xdg-shell" },
        .{ "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml", "xdg-decoration-unstable-v1" },
        .{ "stable/viewporter/viewporter.xml", "viewporter" },
        .{ "staging/fractional-scale/fractional-scale-v1.xml", "fractional-scale-v1" },
        .{ "staging/cursor-shape/cursor-shape-v1.xml", "cursor-shape-v1" },
        .{ "staging/xdg-activation/xdg-activation-v1.xml", "xdg-activation-v1" },
        // cursor-shape's glue code refers to the tablet tool interface.
        .{ "stable/tablet/tablet-v2.xml", "tablet-v2" },
    };
    var glue: [protocols.len]std.Build.LazyPath = undefined;
    for (protocols, 0..) |p, i| {
        const xml: std.Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{ wp, p[0] }) };
        const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        header.addFileArg(xml);
        const h = b.fmt("{s}-client-protocol.h", .{p[1]});
        _ = proto_dir.addCopyFile(header.addOutputFileArg(h), h);
        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(xml);
        glue[i] = code.addOutputFileArg(b.fmt("{s}-protocol.c", .{p[1]}));
    }

    // One "c" module for the file manager and the toolkit, so both see
    // the same C types.
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    tc.addIncludePath(proto_dir.getDirectory());
    tc.addIncludePath(waystep.path("src"));
    tc.addIncludePath(b.path("src"));
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
    const c_mod = tc.createModule();

    const build_options = subst(b, b.path("src/build_options.zig.in"), "build_options.zig", &.{
        .{ "@version@", .{ .text = zon.version } },
        .{ "@pkgdatadir@", deployed(b, pkgdatadir) },
        .{ "@pkgconfdir@", deployed(b, pkgconfdir) },
    });
    const build_options_mod = b.createModule(.{ .root_source_file = build_options });

    const toolkit = b.createModule(.{
        .root_source_file = waystep.path("src/toolkit.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    for (system_libs) |lib| toolkit.linkSystemLibrary(lib, .{});
    toolkit.addCSourceFile(.{ .file = waystep.path("src/render/raster/codec.c") });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "toolkit", .module = toolkit },
        },
    });
    for (system_libs) |lib| mod.linkSystemLibrary(lib, .{});
    for (glue) |g| mod.addCSourceFile(.{ .file = g });
    mod.addCSourceFile(.{ .file = b.path("src/image.c") });
    const exe = b.addExecutable(.{ .name = "waystep-file-manager", .root_module = mod });
    b.installArtifact(exe);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/waystep-file-manager.desktop"), .{ .custom = datadir }, "applications/waystep-file-manager.desktop").step);
    for ([_][]const u8{ "128x128", "256x256" }) |size| {
        const icon = b.fmt("icons/hicolor/{s}/apps/waystep-file-manager.png", .{size});
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path(b.fmt("data/{s}", .{icon})), .{ .custom = datadir }, icon).step);
    }

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run the file manager").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}

const zon = @import("build.zig.zon");

/// A replacement for `subst`: fixed text, or a path under the deployed
/// prefix.
const Value = union(enum) { text: []const u8, path: std.Build.LazyPath };
const Replacement = struct { []const u8, Value };

fn deployed(b: *std.Build, sub_path: []const u8) Value {
    return .{ .path = b.graph.path(.deployed_prefix, sub_path) };
}

/// `sed -e s:PLACEHOLDER:VALUE:` over `source`, as WayStep's build fills
/// in its build options: a path has its "DIR/../" parts removed, so
/// -Dsysconfdir=../etc gives /etc rather than /usr/../etc.
fn subst(b: *std.Build, source: std.Build.LazyPath, basename: []const u8, replacements: []const Replacement) std.Build.LazyPath {
    const sed = b.addSystemCommand(&.{"sed"});
    for (replacements, 0..) |r, i| switch (r[1]) {
        .text => |text| sed.addArgs(&.{ "-e", b.fmt("s|{s}|{s}|", .{ r[0], text }) }),
        .path => |path| {
            sed.addArg("-e");
            sed.addDirectoryArg2(path, .{
                .prefix = b.fmt("/{s}/{{s|{s}|", .{ r[0], r[0] }),
                .suffix = b.fmt("|;:p{d};s|/[^/][^/]*/\\.\\./|/|;tp{d};}}", .{ i, i }),
                .make_absolute = true,
            });
        },
    };
    sed.addFileArg(source);
    return sed.captureStdOut(.{ .basename = basename });
}
