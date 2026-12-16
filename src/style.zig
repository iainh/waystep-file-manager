//! The look the file manager shares with WayStep: the desktop's font from
//! GTK's settings (else the WINGs system fonts from WMGLOBAL), and the menus' textures, colours and fonts from the
//! WindowMaker domain, read as WayStep reads them (the user's file over
//! the installed global one), so its menus look like WayStep's own.

const std = @import("std");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const ui = toolkit.ui;

/// What the windows, panels and menus are drawn in: the default palette
/// with the user's accent colour, set at start.
pub var palette: ui.Palette = .default;
const font = toolkit.font;
const raster = toolkit.raster;
const proplist = toolkit.proplist;
const Theme = toolkit.theme.Theme;

const gpa = std.heap.c_allocator;

pub const Rgb = ui.Color;

pub const Style = struct {
    lib: *font.Library,
    fonts: ui.Fonts,
    /// The font configuration the fonts were made from, for the panels'
    /// own themes.
    config: ui.FontConfig,
    small_font: *ui.Font,
    big_font: *ui.Font,
    theme: Theme,
    menu_title_font: *ui.Font,
    menu_font: *ui.Font,
    /// MenuStyle: whether menus show one texture behind all their entries
    /// (flat, single texture) instead of one per entry.
    menu_one_texture: bool,
    /// The highlight colour as a picture, to draw over a menu's texture,
    /// which is a picture too.
    highlight: ?*raster.Image,
    /// Rendered menu textures by size, so menus do not render gradients
    /// on every repaint.
    textures: std.ArrayList(struct { w: u32, h: u32, title: bool, img: *raster.Image }) = .empty,
    /// Fonts replaced by a change to the desktop's font, kept for the
    /// panels and fields still drawing with them.
    retired: std.ArrayList(*ui.Font) = .empty,

    /// The desktop's font as it is now.
    pub fn desktopFont(io: std.Io, env: *const std.process.Environ.Map, home: []const u8) ui.FontConfig {
        return fontConfig(io, env, home, confDir(env));
    }

    /// `cfg` is the font to lay out in: the desktop's at the display's
    /// zoom (`ui.FontConfig.atZoom`).
    pub fn init(io: std.Io, env: *const std.process.Environ.Map, home: []const u8, cfg: ui.FontConfig) !*Style {
        toolkit.proplist.setCaseSensitive(false);
        const s = try gpa.create(Style);
        s.* = undefined;
        s.retired = .empty;
        s.lib = try gpa.create(font.Library);
        s.lib.* = try font.Library.init(gpa, .{});
        const conf = confDir(env);
        try s.makeFonts(cfg);
        const look = loadTheme(io, env, home, conf) catch Look{ .theme = try Theme.initDefaults(gpa), .menu_style = .flat };
        s.theme = look.theme;
        s.menu_one_texture = look.menu_style != .normal;
        s.menu_title_font = (s.lib.createFont(s.theme.menu_title_font) catch null) orelse s.fonts.bold.retain();
        s.menu_font = (s.lib.createFont(s.theme.menu_text_font) catch null) orelse s.fonts.normal.retain();
        s.textures = .empty;
        s.highlight = null;
        return s;
    }

    /// The system fonts, and small and big ones beside them.
    fn makeFonts(s: *Style, cfg: ui.FontConfig) !void {
        s.fonts = try ui.Fonts.init(s.lib, cfg);
        s.config = cfg;
        s.small_font = s.fonts.ofSize(@max(9, cfg.default_font_size - 2)) catch s.fonts.normal.retain();
        s.big_font = s.fonts.boldOfSize(cfg.default_font_size + 4) catch s.fonts.bold.retain();
    }

    /// Changes to `cfg`'s fonts; the old ones stay valid.
    pub fn reloadFonts(s: *Style, cfg: ui.FontConfig) !void {
        try s.retired.ensureUnusedCapacity(gpa, 4);
        const old = .{ s.fonts.normal, s.fonts.bold, s.small_font, s.big_font };
        const old_fonts = s.fonts;
        const old_config = s.config;
        s.makeFonts(cfg) catch |e| {
            s.fonts = old_fonts;
            s.config = old_config;
            return e;
        };
        inline for (old) |f| s.retired.appendAssumeCapacity(f);
    }

    pub fn normal(s: *const Style) *ui.Font {
        return s.fonts.normal;
    }

    pub fn bold(s: *const Style) *ui.Font {
        return s.fonts.bold;
    }

    /// The highlight colour as a 1x1 picture.
    pub fn highlightImage(s: *Style) ?*raster.Image {
        if (s.highlight) |img| return img;
        const img = raster.Image.create(gpa, 1, 1, false) catch return null;
        const col = rgb(s.theme.highlight_color);
        raster.clearImage(img, raster.Color.rgb(col.r, col.g, col.b));
        s.highlight = img;
        return img;
    }

    /// The menu text or title texture rendered at w x h.
    pub fn menuTexture(s: *Style, w: u32, h: u32, title: bool) ?*raster.Image {
        if (w == 0 or h == 0) return null;
        for (s.textures.items) |t| if (t.w == w and t.h == h and t.title == title) return t.img;
        const tex = if (title) &s.theme.menu_title_texture else &s.theme.menu_text_texture;
        const img = tex.render(gpa, w, h, if (title) .raised else .menu_entry) catch return null;
        if (s.textures.items.len > 32) {
            const old = s.textures.orderedRemove(0);
            old.img.release();
        }
        s.textures.append(gpa, .{ .w = w, .h = h, .title = title, .img = img }) catch {
            img.release();
            return null;
        };
        return img;
    }

    pub fn rgb(col: toolkit.theme.Color) Rgb {
        const c8 = col.rgb8();
        return .{ .r = c8.red, .g = c8.green, .b = c8.blue };
    }
};

/// WayStep's global defaults: $WAYSTEP_PKGCONFDIR, the build's, else
/// /etc/waystep.
fn confDir(env: *const std.process.Environ.Map) []const u8 {
    if (env.get("WAYSTEP_PKGCONFDIR")) |d| return d;
    if (toolkit.tools.common.exists(gpa, build_options.pkgconfdir)) return build_options.pkgconfdir;
    return "/etc/waystep";
}

fn dataDir(env: *const std.process.Environ.Map) []const u8 {
    if (env.get("WAYSTEP_PKGDATADIR")) |d| return d;
    if (toolkit.tools.common.exists(gpa, build_options.pkgdatadir)) return build_options.pkgdatadir;
    return "/usr/share/waystep";
}

/// A key of a domain: the user's value, else the global one.
fn readKey(io: std.Io, env: *const std.process.Environ.Map, home: []const u8, conf: []const u8, domain: []const u8, key: []const u8) ?*proplist.PropList {
    const user = toolkit.xdg_paths.userDefaultsPath(gpa, env, home, domain) catch return null;
    defer gpa.free(user);
    const global = toolkit.xdg_paths.globalDefaultsPath(gpa, env, conf, domain) catch return null;
    defer gpa.free(global);
    for ([_][]const u8{ user, global }) |path| {
        const d = proplist.parseFile(gpa, io, .cwd(), path, null) catch continue;
        defer d.release();
        if (!d.isDictionary()) continue;
        if (d.getStr(key)) |v| return v.retain();
    }
    return null;
}

/// The desktop's font from GTK's settings, as GTK and Qt programs draw
/// with; else WINGs' SystemFont, BoldSystemFont and DefaultFontSize from
/// WMGLOBAL.
fn fontConfig(io: std.Io, env: *const std.process.Environ.Map, home: []const u8, conf: []const u8) ui.FontConfig {
    if (toolkit.gtk_settings.fontConfig(gpa, io, env, home)) |g| return g;
    var cfg: ui.FontConfig = .{};
    if (readKey(io, env, home, conf, "WMGLOBAL", "SystemFont")) |v| {
        defer v.release();
        if (v.getString()) |s| cfg.system_font = gpa.dupe(u8, s) catch cfg.system_font;
    }
    if (readKey(io, env, home, conf, "WMGLOBAL", "BoldSystemFont")) |v| {
        defer v.release();
        if (v.getString()) |s| cfg.bold_system_font = gpa.dupe(u8, s) catch cfg.bold_system_font;
    }
    if (readKey(io, env, home, conf, "WMGLOBAL", "DefaultFontSize")) |v| {
        defer v.release();
        if (v.getString()) |s| if (std.fmt.parseInt(i32, s, 10)) |n| {
            if (n > 0) cfg.default_font_size = n;
        } else |_| {};
    }
    return cfg;
}

fn ignoreWarning(_: []const u8) void {}

const Loader = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
    paths: []const u8,

    fn load(ctx: ?*anyopaque, alloc: std.mem.Allocator, file: []const u8) ?*raster.Image {
        const l: *const Loader = @ptrCast(@alignCast(ctx));
        const found = (toolkit.tools.common.findFile(gpa, l.env, l.home, l.paths, file) catch return null) orelse return null;
        defer gpa.free(found);
        const z = gpa.dupeSentinel(u8, found, 0) catch return null;
        defer gpa.free(z);
        return raster.loadImage(alloc, z, .{}) catch null;
    }
};

/// The WindowMaker domain's look.
const Look = struct { theme: Theme, menu_style: toolkit.defaults.MenuStyle };

fn loadTheme(io: std.Io, env: *const std.process.Environ.Map, home: []const u8, conf: []const u8) !Look {
    const user = try toolkit.xdg_paths.userDefaultsPath(gpa, env, home, "WindowMaker");
    defer gpa.free(user);
    const global = try toolkit.xdg_paths.globalDefaultsPath(gpa, env, conf, "WindowMaker");
    defer gpa.free(global);
    var d = try toolkit.defaults.Defaults.load(gpa, io, .{
        .screen_width = 1920,
        .screen_height = 1080,
        .pkgdatadir = dataDir(env),
        .warn = ignoreWarning,
    }, global, user);
    defer d.deinit();
    var discard: std.Io.Writer.Discarding = .init(&.{});
    const ctx: toolkit.tools.common.Ctx = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .prog = "",
        .out = &discard.writer,
        .err = &discard.writer,
        .pkgconfdir = conf,
        .version = "",
    };
    const pp = if (d.dictionary) |dict| dict.getStr("PixmapPath") else null;
    const paths = toolkit.tools.common.pixmapSearchPath(&ctx, pp) catch "";
    var loader: Loader = .{ .io = io, .env = env, .home = home, .paths = paths };
    return .{
        .theme = try Theme.fromDefaults(gpa, &d, .{ .ctx = &loader, .load = Loader.load }),
        .menu_style = d.enumeration("MenuStyle", toolkit.defaults.MenuStyle),
    };
}
