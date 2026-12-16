//! The look the file manager shares with the desktop: the desktop's font
//! from GTK's settings (else the WINGs system fonts from WMGLOBAL, read as
//! WayStep reads them), and the toolkit's palette with the user's accent.

const std = @import("std");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const ui = toolkit.ui;

/// What the windows, panels and menus are drawn in: the default palette
/// with the user's accent colour, set at start.
pub var palette: ui.Palette = .default;
const font = toolkit.font;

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
    /// The toolkit's look for the menus.
    theme: ui.Theme,
    /// Fonts replaced by a change to the desktop's font, kept for the
    /// panels and fields still drawing with them.
    retired: std.ArrayList(*ui.Font) = .empty,

    /// The desktop's font as it is now.
    pub fn desktopFont(io: std.Io, env: *const std.process.Environ.Map, home: []const u8) ui.FontConfig {
        return fontConfig(io, env, home);
    }

    /// `cfg` is the font to lay out in: the desktop's at the display's
    /// zoom (`ui.FontConfig.atZoom`).
    pub fn init(cfg: ui.FontConfig) !*Style {
        toolkit.proplist.setCaseSensitive(false);
        const s = try gpa.create(Style);
        s.* = undefined;
        s.retired = .empty;
        s.lib = try gpa.create(font.Library);
        s.lib.* = try font.Library.init(gpa, .{});
        try s.makeFonts(cfg);
        s.theme = try ui.Theme.init(s.lib, cfg);
        s.theme.palette = palette;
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
        s.theme.setFonts(s.lib, cfg) catch {};
    }

    pub fn normal(s: *const Style) *ui.Font {
        return s.fonts.normal;
    }

    pub fn bold(s: *const Style) *ui.Font {
        return s.fonts.bold;
    }
};

/// WayStep's settings, read as WayStep reads them, found once.
var settings: ?toolkit.store.Store = null;

fn store(io: std.Io, env: *const std.process.Environ.Map) *toolkit.store.Store {
    if (settings == null) settings = .init(gpa, io, env, .{
        .prog = "waystep-file-manager",
        .version = build_options.version,
        .pkgdatadir = build_options.pkgdatadir,
        .pkgconfdir = build_options.pkgconfdir,
    });
    return &settings.?;
}

/// The desktop's font from GTK's settings, as GTK and Qt programs draw
/// with; else WINGs' SystemFont, BoldSystemFont and DefaultFontSize from
/// WMGLOBAL.
fn fontConfig(io: std.Io, env: *const std.process.Environ.Map, home: []const u8) ui.FontConfig {
    if (toolkit.gtk_settings.fontConfig(gpa, io, env, home)) |g| return g;
    const settings_store = store(io, env);
    var cfg: ui.FontConfig = .{};
    if (settings_store.read("WMGLOBAL", "SystemFont")) |v| {
        defer v.release();
        if (v.getString()) |s| cfg.system_font = gpa.dupe(u8, s) catch cfg.system_font;
    }
    if (settings_store.read("WMGLOBAL", "BoldSystemFont")) |v| {
        defer v.release();
        if (v.getString()) |s| cfg.bold_system_font = gpa.dupe(u8, s) catch cfg.bold_system_font;
    }
    if (settings_store.read("WMGLOBAL", "DefaultFontSize")) |v| {
        defer v.release();
        if (v.getString()) |s| if (std.fmt.parseInt(i32, s, 10)) |n| {
            if (n > 0) cfg.default_font_size = n;
        } else |_| {};
    }
    return cfg;
}
