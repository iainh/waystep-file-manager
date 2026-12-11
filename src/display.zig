//! The Wayland connection the file manager's windows share: the globals,
//! the seat's pointer and keyboard, the clipboard and drag and drop, and
//! the event loop. A `Surface` is one window (an xdg toplevel with
//! WayStep's own frame) or one pop-up menu (an xdg popup).
//!
//! Contents are painted in logical pixels and shown at the output's scale
//! the way the WayStep Control Centre shows its window (and WayStep its
//! panels): each logical pixel becomes the device pixels it covers, then
//! text, lines and images are drawn again at device pixels.
//!
//! Drags between windows use the data device when the compositor takes
//! them. WayStep does not yet, and keeps no implicit grab, so while a
//! button is held the pointer's events go to whichever surface it is over:
//! a drag the compositor ignores is followed across the file manager's own
//! windows from those events instead.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const font = toolkit.font;
const raster = toolkit.raster;

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.display);

pub const Mods = toolkit.widgets.Mods;

pub const Input = union(enum) {
    motion: struct { x: i32, y: i32 },
    leave,
    press: struct { x: i32, y: i32, button: u32, time: u32 },
    release: struct { x: i32, y: i32, button: u32 },
    /// Wheel notches, positive downwards (or rightwards for `horizontal`).
    scroll: struct { x: i32, y: i32, steps: i32, horizontal: bool = false },
    key: struct { sym: u32, mods: Mods, utf8: []const u8 },
    /// The surface gained or lost the keyboard.
    focus: bool,
};

pub const Action = enum { none, copy, move, link };

/// A drag over a surface, from the data device or followed by hand.
pub const Dnd = union(enum) {
    enter: struct { x: i32, y: i32 },
    motion: struct { x: i32, y: i32 },
    leave,
    /// Dropped: `uris` is a text/uri-list (null when the drag is the file
    /// manager's own, whose files the drag source knows).
    drop: struct { x: i32, y: i32, uris: ?[]const u8, action: Action },
};

/// What a surface answers to a drag position: the action a drop would
/// take there, `none` to refuse it.
pub const DndReply = Action;

pub const Handler = struct {
    ctx: *anyopaque,
    /// Paint the whole surface into `frame`, `frame.width` x
    /// `frame.height` logical pixels.
    paint: *const fn (ctx: *anyopaque, frame: *Frame) void,
    input: *const fn (ctx: *anyopaque, ev: Input) void,
    /// The window was closed (its close button) or the pop-up dismissed.
    close: *const fn (ctx: *anyopaque) void,
    /// The compositor gave the window a new size.
    resized: ?*const fn (ctx: *anyopaque, w: i32, h: i32) void = null,
    dnd: ?*const fn (ctx: *anyopaque, ev: Dnd) DndReply = null,
};

/// An image drawn at device pixels into a logical rectangle after the
/// canvas is scaled, clipped to a logical rectangle.
const Picture = struct { image: *raster.Image, x: i32, y: i32, w: i32, h: i32, clip: ?font.Canvas.Clip };

/// What a paint draws into: the logical canvas, and images to draw at
/// device pixels.
pub const Frame = struct {
    cv: font.Canvas,
    scale: f32,
    width: i32,
    height: i32,
    pictures: std.ArrayList(Picture) = .empty,

    /// Draws `img` scaled to the logical rectangle, clipped to `cv`'s clip
    /// (a canvas from `cv.clipped`), sharp on scaled outputs. Takes a
    /// reference to `img`.
    pub fn image(f: *Frame, cv: font.Canvas, img: *raster.Image, x: i32, y: i32, w: i32, h: i32) void {
        if (w <= 0 or h <= 0) return;
        if (f.scale == 1) {
            blit(f.cv, img, x, y, w, h, cv.clip);
            return;
        }
        f.pictures.append(gpa, .{ .image = img.retain(), .x = x, .y = y, .w = w, .h = h, .clip = cv.clip }) catch {};
    }
};

/// `img` scaled to w x h at (x, y) on `cv` (device pixels), alpha
/// blended, inside `clip` (logical) when given.
fn blit(cv: font.Canvas, img: *raster.Image, x: i32, y: i32, w: i32, h: i32, clip: ?font.Canvas.Clip) void {
    const scaled = scaledImage(img, w, h) orelse return;
    var x0: i32 = @max(x, 0);
    var y0: i32 = @max(y, 0);
    var x1: i32 = @min(x + w, @as(i32, @intCast(cv.width)));
    var y1: i32 = @min(y + h, @as(i32, @intCast(cv.height)));
    if (clip) |k| {
        x0 = @max(x0, cv.dev(k.x0));
        y0 = @max(y0, cv.dev(k.y0));
        x1 = @min(x1, cv.dev(k.x1));
        y1 = @min(y1, cv.dev(k.y1));
    }
    if (x0 >= x1 or y0 >= y1) return;
    const ch = scaled.channels();
    const src = scaled.pixels();
    const sw: usize = scaled.width;
    var py = y0;
    while (py < y1) : (py += 1) {
        const sy: usize = @intCast(py - y);
        var px = x0;
        var o = (@as(usize, @intCast(py)) * cv.width + @as(usize, @intCast(px))) * 4;
        while (px < x1) : (px += 1) {
            const so = (sy * sw + @as(usize, @intCast(px - x))) * ch;
            const a: u32 = if (ch == 4) src[so + 3] else 255;
            if (a == 255) {
                cv.pixels[o] = src[so];
                cv.pixels[o + 1] = src[so + 1];
                cv.pixels[o + 2] = src[so + 2];
            } else if (a != 0) {
                inline for (0..3) |k| {
                    const d: u32 = cv.pixels[o + k];
                    cv.pixels[o + k] = @intCast((src[so + k] * a + d * (255 - a) + 127) / 255);
                }
            }
            o += 4;
        }
    }
}

/// Images scaled to a size other than their own, kept while frames draw
/// them, so an icon is not scaled again on every repaint. Each entry holds
/// a reference to its source, so a source's address cannot be reused while
/// it is a key. Main thread only.
const Scaled = struct { src: *raster.Image, w: i32, h: i32, img: *raster.Image, used: bool };
var scaled_cache: std.ArrayList(Scaled) = .empty;

fn scaledImage(img: *raster.Image, w: i32, h: i32) ?*raster.Image {
    if (img.width == w and img.height == h) return img;
    for (scaled_cache.items) |*e| if (e.src == img and e.w == w and e.h == h) {
        e.used = true;
        return e.img;
    };
    const scaled = @import("icons.zig").scale(img, @intCast(w), @intCast(h)) orelse return null;
    scaled_cache.append(gpa, .{ .src = img.retain(), .w = w, .h = h, .img = scaled, .used = true }) catch {
        img.release();
        scaled.release();
        return null;
    };
    return scaled;
}

/// Drops the scaled images no frame drew since the last sweep.
fn sweepScaled() void {
    var i: usize = 0;
    while (i < scaled_cache.items.len) {
        const e = &scaled_cache.items[i];
        if (e.used) {
            e.used = false;
            i += 1;
            continue;
        }
        e.src.release();
        e.img.release();
        _ = scaled_cache.swapRemove(i);
    }
}

/// A file descriptor polled with the connection: `ready(ctx)` runs when it
/// is readable (or closed).
pub const Watch = struct { fd: i32, ctx: *anyopaque, ready: *const fn (ctx: *anyopaque, fd: i32) void, events: i16 = c.POLLIN, dead: bool = false };

/// A data offer: the clipboard's contents or a drag's, with its types.
const Offer = struct {
    proxy: *c.struct_wl_data_offer,
    mimes: std.ArrayList([]u8) = .empty,
    source_actions: u32 = 0,
    action: u32 = 0,

    fn has(o: *const Offer, mime: []const u8) bool {
        for (o.mimes.items) |m| if (std.mem.eql(u8, m, mime)) return true;
        return false;
    }

    fn destroy(o: *Offer) void {
        for (o.mimes.items) |m| gpa.free(m);
        o.mimes.deinit(gpa);
        c.wl_data_offer_destroy(o.proxy);
        gpa.destroy(o);
    }
};

/// Data read from an offer through a pipe, as it arrives.
const Receive = struct {
    disp: *Display,
    fd: i32,
    data: std.ArrayList(u8) = .empty,
    done: *const fn (ctx: ?*anyopaque, data: []const u8) void,
    ctx: ?*anyopaque,
};

/// What the file manager offers on the clipboard or in a drag: the bytes
/// of each type.
pub const PayloadItem = struct { mime: [:0]const u8, data: []const u8 };
pub const Payload = struct { items: []const PayloadItem };

const Source = struct {
    proxy: *c.struct_wl_data_source,
    disp: *Display,
    mimes: std.ArrayList([:0]u8) = .empty,
    datas: std.ArrayList([]u8) = .empty,
    drag: bool,

    fn create(disp: *Display, p: Payload, drag: bool) !*Source {
        const proxy = c.wl_data_device_manager_create_data_source(disp.ddm.?) orelse return error.NoSource;
        const s = try gpa.create(Source);
        s.* = .{ .proxy = proxy, .disp = disp, .drag = drag };
        for (p.items) |it| {
            try s.mimes.append(gpa, try gpa.dupeSentinel(u8, it.mime, 0));
            try s.datas.append(gpa, try gpa.dupe(u8, it.data));
            c.wl_data_source_offer(proxy, it.mime.ptr);
        }
        _ = c.wl_data_source_add_listener(proxy, &source_listener, s);
        return s;
    }

    fn destroy(s: *Source) void {
        if (s.disp.selection_source == s) s.disp.selection_source = null;
        if (s.disp.drag_source == s) s.disp.drag_source = null;
        for (s.mimes.items) |m| gpa.free(m);
        for (s.datas.items) |d| gpa.free(d);
        s.mimes.deinit(gpa);
        s.datas.deinit(gpa);
        c.wl_data_source_destroy(s.proxy);
        gpa.destroy(s);
    }

    const source_listener: c.struct_wl_data_source_listener = .{
        .target = onTarget,
        .send = onSend,
        .cancelled = onCancelled,
        .dnd_drop_performed = onDropPerformed,
        .dnd_finished = onFinished,
        .action = onAction,
    };

    fn onTarget(_: ?*anyopaque, _: ?*c.struct_wl_data_source, _: [*c]const u8) callconv(.c) void {}

    fn onSend(data: ?*anyopaque, _: ?*c.struct_wl_data_source, mime: [*c]const u8, fd: i32) callconv(.c) void {
        const s: *Source = @ptrCast(@alignCast(data));
        defer _ = c.close(fd);
        const m = std.mem.span(mime);
        for (s.mimes.items, s.datas.items) |have, d| if (std.mem.eql(u8, have, m)) {
            var off: usize = 0;
            while (off < d.len) {
                const n = c.write(fd, d.ptr + off, d.len - off);
                if (n <= 0) break;
                off += @intCast(n);
            }
            return;
        };
    }

    fn onCancelled(data: ?*anyopaque, _: ?*c.struct_wl_data_source) callconv(.c) void {
        const s: *Source = @ptrCast(@alignCast(data));
        const disp = s.disp;
        const was_drag = s.drag;
        s.destroy();
        if (was_drag) disp.dragEnded();
    }

    fn onDropPerformed(_: ?*anyopaque, _: ?*c.struct_wl_data_source) callconv(.c) void {}

    fn onFinished(data: ?*anyopaque, _: ?*c.struct_wl_data_source) callconv(.c) void {
        const s: *Source = @ptrCast(@alignCast(data));
        const disp = s.disp;
        s.destroy();
        disp.dragEnded();
    }

    fn onAction(_: ?*anyopaque, _: ?*c.struct_wl_data_source, _: u32) callconv(.c) void {}
};

pub const Surface = struct {
    disp: *Display,
    handler: Handler,
    wl: *c.struct_wl_surface,
    xdg_surface: *c.struct_xdg_surface,
    toplevel: ?*c.struct_xdg_toplevel = null,
    popup: ?*c.struct_xdg_popup = null,
    parent: ?*Surface = null,
    decoration: ?*c.struct_zxdg_toplevel_decoration_v1 = null,
    viewport: ?*c.struct_wp_viewport = null,
    fractional: ?*c.struct_wp_fractional_scale_v1 = null,

    /// The size laid out, before the zoom.
    width: i32,
    height: i32,
    /// The smallest size, laid out, the window may be resized to.
    min_w: i32 = 0,
    min_h: i32 = 0,
    scale120: u32 = 120,
    configured: bool = false,
    dirty: bool = true,
    frame_pending: bool = false,
    buffers: [2]Buffer = .{ .{}, .{} },
    /// The window is active (has the keyboard).
    focused: bool = false,

    const Buffer = struct {
        wl: ?*c.struct_wl_buffer = null,
        data: []u8 = &.{},
        width: i32 = 0,
        height: i32 = 0,
        busy: bool = false,
    };

    /// The scale the layout is drawn at: the output's, times the zoom.
    pub fn scale(s: *const Surface) f32 {
        // Without a viewport only whole scales can be shown.
        if (s.viewport == null) return @floatFromInt(@max(1, (s.scale120 + 119) / 120));
        return @as(f32, @floatFromInt(s.scale120)) / 120 * s.zoom();
    }

    /// How much the layout is enlarged on screen: the display's zoom for
    /// windows; menus, drawn in WayStep's menu fonts as WayStep's own
    /// are, are not zoomed.
    pub fn zoom(s: *const Surface) f32 {
        if (s.viewport == null or s.popup != null) return 1;
        return s.disp.zoom;
    }

    /// A length laid out, on screen.
    fn onScreen(s: *const Surface, v: i32) i32 {
        return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * s.zoom()));
    }

    /// A length on screen, laid out.
    fn laidOut(s: *const Surface, v: i32) i32 {
        return @intFromFloat(@round(@as(f32, @floatFromInt(v)) / s.zoom()));
    }

    pub fn redraw(s: *Surface) void {
        s.dirty = true;
    }

    pub fn setTitle(s: *Surface, title: []const u8) void {
        const t = s.toplevel orelse return;
        const z = gpa.dupeSentinel(u8, title, 0) catch return;
        defer gpa.free(z);
        c.xdg_toplevel_set_title(t, z.ptr);
    }

    /// Asks for a new size (the compositor is not told; the next frame has
    /// it, as a client-chosen size).
    pub fn resize(s: *Surface, w: i32, h: i32) void {
        if (w == s.width and h == s.height) return;
        s.width = w;
        s.height = h;
        s.dirty = true;
    }

    pub fn setMinSize(s: *Surface, w: i32, h: i32) void {
        s.min_w = w;
        s.min_h = h;
        if (s.toplevel) |t| c.xdg_toplevel_set_min_size(t, s.onScreen(w), s.onScreen(h));
    }

    /// Sets the pointer's look while it is over this surface.
    pub fn setCursor(s: *Surface, shape: u32) void {
        const d = s.disp;
        if (d.pointer_focus != s) return;
        if (d.cursor_device) |dev| if (shape != d.cursor_shape) {
            c.wp_cursor_shape_device_v1_set_shape(dev, d.enter_serial, shape);
            d.cursor_shape = shape;
        };
    }

    pub fn destroy(s: *Surface) void {
        const d = s.disp;
        if (d.pointer_focus == s) d.pointer_focus = null;
        if (d.keyboard_focus == s) d.keyboard_focus = null;
        if (d.dnd_focus == s) d.dnd_focus = null;
        for (d.surfaces.items, 0..) |x, i| if (x == s) {
            _ = d.surfaces.swapRemove(i);
            break;
        };
        // Children first: a pop-up's own pop-ups.
        var i: usize = 0;
        while (i < d.surfaces.items.len) {
            const x = d.surfaces.items[i];
            if (x.parent == s) {
                x.destroy();
                i = 0;
            } else i += 1;
        }
        for (&s.buffers) |*b| if (b.wl) |w| {
            c.wl_buffer_destroy(w);
            _ = c.munmap(b.data.ptr, b.data.len);
        };
        if (s.fractional) |f| c.wp_fractional_scale_v1_destroy(f);
        if (s.viewport) |v| c.wp_viewport_destroy(v);
        if (s.decoration) |dd| c.zxdg_toplevel_decoration_v1_destroy(dd);
        if (s.popup) |p| c.xdg_popup_destroy(p);
        if (s.toplevel) |t| c.xdg_toplevel_destroy(t);
        c.xdg_surface_destroy(s.xdg_surface);
        c.wl_surface_destroy(s.wl);
        gpa.destroy(s);
    }

    fn present(s: *Surface) void {
        s.dirty = false;
        defer sweepScaled();
        const sc = s.scale();
        const lw: u32 = @intCast(@max(s.width, 1));
        const lh: u32 = @intCast(@max(s.height, 1));
        const pixels = gpa.alloc(u8, @as(usize, lw) * lh * 4) catch return;
        defer gpa.free(pixels);
        @memset(pixels, 0xff);
        var dlog: font.DeviceLog = .{ .gpa = gpa };
        defer dlog.deinit();
        var frame: Frame = .{
            .cv = .{ .width = lw, .height = lh, .pixels = pixels, .log = if (sc != 1) &dlog else null },
            .scale = sc,
            .width = @intCast(lw),
            .height = @intCast(lh),
        };
        defer {
            for (frame.pictures.items) |p| p.image.release();
            frame.pictures.deinit(gpa);
        }
        s.handler.paint(s.handler.ctx, &frame);

        const dw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(lw)) * sc));
        const dh: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(lh)) * sc));
        const buf = s.buffer(dw, dh) orelse return;
        if (sc == 1) {
            toXrgb(buf.data, pixels);
        } else {
            const dev = gpa.alloc(u8, buf.data.len) catch return;
            defer gpa.free(dev);
            const cv: font.Canvas = .{ .width = @intCast(dw), .height = @intCast(dh), .pixels = dev, .scale = sc };
            upscale(pixels, lw, lh, dev, @intCast(dw), sc);
            for (frame.pictures.items) |p| blit(cv, p.image, cv.dev(p.x), cv.dev(p.y), cv.dev(p.x + p.w) - cv.dev(p.x), cv.dev(p.y + p.h) - cv.dev(p.y), p.clip);
            dlog.replay(cv, 0, 0);
            toXrgb(buf.data, dev);
        }
        c.wl_surface_attach(s.wl, buf.wl, 0, 0);
        if (s.viewport) |v| {
            c.wp_viewport_set_destination(v, s.onScreen(@intCast(lw)), s.onScreen(@intCast(lh)));
        } else {
            c.wl_surface_set_buffer_scale(s.wl, @intFromFloat(sc));
        }
        c.wl_surface_damage_buffer(s.wl, 0, 0, dw, dh);
        const cb = c.wl_surface_frame(s.wl);
        _ = c.wl_callback_add_listener(cb, &frame_listener, s);
        s.frame_pending = true;
        buf.busy = true;
        c.wl_surface_commit(s.wl);
    }

    /// A free buffer of the size, made when needed.
    fn buffer(s: *Surface, width: i32, height: i32) ?*Buffer {
        for (&s.buffers) |*b| {
            if (b.busy) continue;
            if (b.wl != null and (b.width != width or b.height != height)) {
                c.wl_buffer_destroy(b.wl);
                _ = c.munmap(b.data.ptr, b.data.len);
                b.* = .{};
            }
            if (b.wl == null) {
                b.* = makeBuffer(s.disp, width, height) orelse return null;
            }
            return b;
        }
        return null;
    }

    const frame_listener: c.struct_wl_callback_listener = .{ .done = onFrameDone };

    fn onFrameDone(data: ?*anyopaque, cb: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        c.wl_callback_destroy(cb);
        s.frame_pending = false;
    }

    const xdg_surface_listener: c.struct_xdg_surface_listener = .{ .configure = onSurfaceConfigure };

    fn onSurfaceConfigure(data: ?*anyopaque, xs: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        c.xdg_surface_ack_configure(xs, serial);
        s.configured = true;
        s.dirty = true;
    }

    const toplevel_listener: c.struct_xdg_toplevel_listener = .{
        .configure = onToplevelConfigure,
        .close = onClose,
        .configure_bounds = null,
        .wm_capabilities = null,
    };

    fn onToplevelConfigure(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, w: i32, h: i32, _: ?*c.struct_wl_array) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        if (w <= 0 or h <= 0) return;
        const lw = s.laidOut(w);
        const lh = s.laidOut(h);
        if (lw == s.width and lh == s.height) return;
        s.width = lw;
        s.height = lh;
        s.dirty = true;
        if (s.handler.resized) |f| f(s.handler.ctx, lw, lh);
    }

    fn onClose(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        s.disp.later(s, .close);
    }

    const popup_listener: c.struct_xdg_popup_listener = .{
        .configure = onPopupConfigure,
        .popup_done = onPopupDone,
        .repositioned = null,
    };

    fn onPopupConfigure(_: ?*anyopaque, _: ?*c.struct_xdg_popup, _: i32, _: i32, _: i32, _: i32) callconv(.c) void {}

    fn onPopupDone(data: ?*anyopaque, _: ?*c.struct_xdg_popup) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        s.disp.later(s, .close);
    }

    const surface_listener: c.struct_wl_surface_listener = .{
        .enter = onEnter,
        .leave = onLeave,
        .preferred_buffer_scale = onPreferredScale,
        .preferred_buffer_transform = null,
    };

    fn onEnter(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}
    fn onLeave(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}

    fn onPreferredScale(data: ?*anyopaque, _: ?*c.struct_wl_surface, factor: i32) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        if (s.fractional != null) return;
        s.scale120 = @intCast(@max(1, factor) * 120);
        s.dirty = true;
    }

    const fractional_listener: c.struct_wp_fractional_scale_v1_listener = .{ .preferred_scale = onFractionalScale };

    fn onFractionalScale(data: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, sv: u32) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        if (sv == s.scale120) return;
        s.scale120 = sv;
        s.dirty = true;
    }
};

fn makeBuffer(d: *Display, width: i32, height: i32) ?Surface.Buffer {
    const size: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4;
    const fd = c.memfd_create("waystep-file-manager", c.MFD_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    if (c.ftruncate(fd, @intCast(size)) != 0) return null;
    const p = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
    if (p == c.MAP_FAILED) return null;
    const pool = c.wl_shm_create_pool(d.shm.?, fd, @intCast(size));
    defer c.wl_shm_pool_destroy(pool);
    var b: Surface.Buffer = .{
        .wl = c.wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, c.WL_SHM_FORMAT_ARGB8888),
        .data = @as([*]u8, @ptrCast(p))[0..size],
        .width = width,
        .height = height,
    };
    _ = c.wl_buffer_add_listener(b.wl, &buffer_listener, null);
    _ = &b;
    return b;
}

const buffer_listener: c.struct_wl_buffer_listener = .{ .release = onBufferRelease };

/// Buffers are found again by their wl_buffer: the listener data cannot
/// point into a Surface's array, which moves with nothing.
fn onBufferRelease(_: ?*anyopaque, wb: ?*c.struct_wl_buffer) callconv(.c) void {
    const d = the_display orelse return;
    for (d.surfaces.items) |s| for (&s.buffers) |*b| if (b.wl == wb) {
        b.busy = false;
        return;
    };
}

var the_display: ?*Display = null;

pub const Display = struct {
    display: *c.struct_wl_display,
    registry: *c.struct_wl_registry,
    compositor: ?*c.struct_wl_compositor = null,
    shm: ?*c.struct_wl_shm = null,
    seat: ?*c.struct_wl_seat = null,
    wm_base: ?*c.struct_xdg_wm_base = null,
    deco_manager: ?*c.struct_zxdg_decoration_manager_v1 = null,
    viewporter: ?*c.struct_wp_viewporter = null,
    fractional_manager: ?*c.struct_wp_fractional_scale_manager_v1 = null,
    cursor_shape_manager: ?*c.struct_wp_cursor_shape_manager_v1 = null,
    ddm: ?*c.struct_wl_data_device_manager = null,
    activation: ?*c.struct_xdg_activation_v1 = null,
    data_device: ?*c.struct_wl_data_device = null,

    pointer: ?*c.struct_wl_pointer = null,
    keyboard: ?*c.struct_wl_keyboard = null,
    cursor_device: ?*c.struct_wp_cursor_shape_device_v1 = null,
    cursor_shape: u32 = 0,
    xkb: ?*c.struct_xkb_context = null,
    keymap: ?*c.struct_xkb_keymap = null,
    xkb_state: ?*c.struct_xkb_state = null,
    mods: Mods = .{},
    /// How much windows' layouts are enlarged on screen, for a font larger
    /// than they were laid out for (see `setZoom`).
    zoom: f32 = 1,
    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    scroll_acc: f64 = 0,
    hscroll_acc: f64 = 0,
    pointer_focus: ?*Surface = null,
    keyboard_focus: ?*Surface = null,
    /// The serial of the last pointer enter (for the cursor), and of the
    /// last press or key (for pop-up grabs, drags and the clipboard).
    enter_serial: u32 = 0,
    input_serial: u32 = 0,
    buttons_held: u32 = 0,

    /// Key repeat: the timer, the key held and the rate.
    repeat_fd: i32 = -1,
    repeat_key: u32 = 0,
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,

    surfaces: std.ArrayList(*Surface) = .empty,
    watches: std.ArrayList(Watch) = .empty,
    /// Closes asked for from inside listeners, run between dispatches, so a
    /// handler may destroy its surface.
    pending: std.ArrayList(struct { s: *Surface, what: enum { close } }) = .empty,

    // ---- clipboard and drag and drop ----
    selection: ?*Offer = null,
    /// Offers announced and not yet claimed by a selection or a drag.
    new_offers: std.ArrayList(*Offer) = .empty,
    selection_source: ?*Source = null,
    drag_source: ?*Source = null,
    /// The drag over one of the surfaces, from the data device.
    dnd_offer: ?*Offer = null,
    dnd_focus: ?*Surface = null,
    dnd_serial: u32 = 0,
    dnd_x: i32 = 0,
    dnd_y: i32 = 0,
    /// A drag the file manager started and the compositor ignored,
    /// followed by hand (see the top of the file).
    manual_drag: bool = false,
    /// The file manager's own drag is under way, either way.
    dragging: bool = false,
    /// The compositor showed it took the drag: the pointer left for it,
    /// or a surface was told of it.
    compositor_drag: bool = false,
    /// Told when the file manager's own drag ends, dropped or not.
    drag_done: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque) void } = null,
    drag_icon: ?*c.struct_wl_surface = null,
    drag_icon_buffer: ?Surface.Buffer = null,
    running: bool = true,

    pub fn connect() !*Display {
        const display = c.wl_display_connect(null) orelse return error.NoWaylandDisplay;
        const d = try gpa.create(Display);
        d.* = .{
            .display = display,
            .registry = c.wl_display_get_registry(display) orelse return error.NoRegistry,
        };
        the_display = d;
        _ = c.wl_registry_add_listener(d.registry, &registry_listener, d);
        _ = c.wl_display_roundtrip(display);
        if (d.compositor == null or d.shm == null or d.wm_base == null) return error.MissingGlobals;
        d.xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
        d.repeat_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
        if (d.ddm != null and d.seat != null) {
            d.data_device = c.wl_data_device_manager_get_data_device(d.ddm.?, d.seat.?);
            _ = c.wl_data_device_add_listener(d.data_device.?, &data_device_listener, d);
        }
        _ = c.wl_display_roundtrip(display);
        return d;
    }

    /// A new window, `width` x `height`, with WayStep's frame.
    pub fn window(d: *Display, handler: Handler, title: []const u8, app_id: [:0]const u8, width: i32, height: i32) !*Surface {
        const s = try d.newSurface(handler, width, height);
        s.toplevel = c.xdg_surface_get_toplevel(s.xdg_surface);
        _ = c.xdg_toplevel_add_listener(s.toplevel.?, &Surface.toplevel_listener, s);
        s.setTitle(title);
        c.xdg_toplevel_set_app_id(s.toplevel.?, app_id.ptr);
        if (d.deco_manager) |m| {
            s.decoration = c.zxdg_decoration_manager_v1_get_toplevel_decoration(m, s.toplevel.?);
            c.zxdg_toplevel_decoration_v1_set_mode(s.decoration.?, c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
        }
        c.wl_surface_commit(s.wl);
        return s;
    }

    pub const Placement = struct {
        /// The rectangle on the parent the pop-up opens beside, in its
        /// logical pixels.
        anchor: [4]i32,
        /// true: to the right of the anchor, top edges level (a
        /// submenu); false: below the anchor's top left corner (a menu at
        /// the pointer).
        beside: bool = false,
    };

    /// A pop-up over `parent`, `width` x `height`. With `grab`, it takes
    /// the pointer and keyboard until dismissed, as menus do.
    pub fn popup(d: *Display, parent: *Surface, handler: Handler, width: i32, height: i32, place: Placement, grab: bool) !*Surface {
        const s = try d.newSurface(handler, width, height);
        s.parent = parent;
        const pos = c.xdg_wm_base_create_positioner(d.wm_base.?) orelse return error.NoPositioner;
        defer c.xdg_positioner_destroy(pos);
        c.xdg_positioner_set_size(pos, width, height);
        // The anchor is in the parent's layout, which may be zoomed.
        var a = place.anchor;
        for (&a) |*v| v.* = parent.onScreen(v.*);
        c.xdg_positioner_set_anchor_rect(pos, a[0], a[1], @max(a[2], 1), @max(a[3], 1));
        if (place.beside) {
            c.xdg_positioner_set_anchor(pos, c.XDG_POSITIONER_ANCHOR_TOP_RIGHT);
            c.xdg_positioner_set_gravity(pos, c.XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
        } else {
            c.xdg_positioner_set_anchor(pos, c.XDG_POSITIONER_ANCHOR_TOP_LEFT);
            c.xdg_positioner_set_gravity(pos, c.XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
        }
        c.xdg_positioner_set_constraint_adjustment(pos, c.XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X | c.XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_Y | c.XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_X | c.XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_Y);
        s.popup = c.xdg_surface_get_popup(s.xdg_surface, parent.xdg_surface, pos);
        _ = c.xdg_popup_add_listener(s.popup.?, &Surface.popup_listener, s);
        if (grab) if (d.seat) |seat| c.xdg_popup_grab(s.popup.?, seat, d.input_serial);
        c.wl_surface_commit(s.wl);
        return s;
    }

    fn newSurface(d: *Display, handler: Handler, width: i32, height: i32) !*Surface {
        const wls = c.wl_compositor_create_surface(d.compositor.?) orelse return error.NoSurface;
        const s = try gpa.create(Surface);
        s.* = .{
            .disp = d,
            .handler = handler,
            .wl = wls,
            .xdg_surface = c.xdg_wm_base_get_xdg_surface(d.wm_base.?, wls) orelse return error.NoSurface,
            .width = width,
            .height = height,
        };
        _ = c.wl_surface_add_listener(wls, &Surface.surface_listener, s);
        _ = c.xdg_surface_add_listener(s.xdg_surface, &Surface.xdg_surface_listener, s);
        if (d.viewporter) |v| s.viewport = c.wp_viewporter_get_viewport(v, wls);
        if (d.fractional_manager) |m| if (s.viewport != null) {
            s.fractional = c.wp_fractional_scale_manager_v1_get_fractional_scale(m, wls);
            _ = c.wp_fractional_scale_v1_add_listener(s.fractional.?, &Surface.fractional_listener, s);
        };
        try d.surfaces.append(gpa, s);
        return s;
    }

    /// Enlarges every window's layout by `z` on screen, as a larger font
    /// needs; the windows grow to keep their layouts. Menus open close,
    /// as they were placed for the old zoom.
    pub fn setZoom(d: *Display, z: f32) void {
        if (d.viewporter == null or z == d.zoom) return;
        d.zoom = z;
        for (d.surfaces.items) |s| {
            if (s.popup != null) {
                d.later(s, .close);
                continue;
            }
            if (s.min_w > 0 or s.min_h > 0) s.setMinSize(s.min_w, s.min_h);
            s.dirty = true;
        }
    }

    /// Redraws every surface, as for a new font.
    pub fn redrawAll(d: *Display) void {
        for (d.surfaces.items) |s| s.dirty = true;
    }

    fn later(d: *Display, s: *Surface, what: @TypeOf(d.pending.items[0].what)) void {
        d.pending.append(gpa, .{ .s = s, .what = what }) catch {};
    }

    /// Runs `s`'s close handler once the event being handled is done, so
    /// a button in a window may close it.
    pub fn closeLater(d: *Display, s: *Surface) void {
        d.later(s, .close);
    }

    fn surfaceOf(d: *Display, wl: ?*c.struct_wl_surface) ?*Surface {
        const w = wl orelse return null;
        for (d.surfaces.items) |s| if (s.wl == w) return s;
        return null;
    }

    pub fn alive(d: *Display, s: *const Surface) bool {
        for (d.surfaces.items) |x| if (x == s) return true;
        return false;
    }

    // ---- the event loop ----

    /// Polls `fd` with the connection until `unwatch`.
    pub fn watch(d: *Display, fd: i32, ctx: *anyopaque, ready: *const fn (ctx: *anyopaque, fd: i32) void) void {
        d.watches.append(gpa, .{ .fd = fd, .ctx = ctx, .ready = ready }) catch {};
    }

    /// Polls `fd` for `events`, such as POLLPRI for the mount table.
    pub fn watchEvents(d: *Display, fd: i32, events: i16, ctx: *anyopaque, ready: *const fn (ctx: *anyopaque, fd: i32) void) void {
        d.watches.append(gpa, .{ .fd = fd, .ctx = ctx, .ready = ready, .events = events }) catch {};
    }

    pub fn unwatch(d: *Display, fd: i32) void {
        for (d.watches.items) |*w| if (w.fd == fd) {
            w.dead = true;
        };
    }

    pub fn quit(d: *Display) void {
        d.running = false;
    }

    /// Runs until `quit`.
    pub fn run(d: *Display) void {
        var fds: std.ArrayList(c.struct_pollfd) = .empty;
        defer fds.deinit(gpa);
        while (d.running) {
            d.runPending();
            if (!d.running) break;
            for (d.surfaces.items) |s| if (s.dirty and s.configured and !s.frame_pending) s.present();
            while (c.wl_display_prepare_read(d.display) != 0) _ = c.wl_display_dispatch_pending(d.display);
            _ = c.wl_display_flush(d.display);
            // Drop the watches removed since the last poll.
            var i: usize = 0;
            while (i < d.watches.items.len) {
                if (d.watches.items[i].dead) _ = d.watches.orderedRemove(i) else i += 1;
            }
            fds.clearRetainingCapacity();
            fds.append(gpa, .{ .fd = c.wl_display_get_fd(d.display), .events = c.POLLIN, .revents = 0 }) catch {};
            fds.append(gpa, .{ .fd = d.repeat_fd, .events = c.POLLIN, .revents = 0 }) catch {};
            const n_watches = d.watches.items.len;
            for (d.watches.items) |w| fds.append(gpa, .{ .fd = w.fd, .events = w.events, .revents = 0 }) catch {};
            const n = c.poll(fds.items.ptr, @intCast(fds.items.len), -1);
            if (n < 0) {
                c.wl_display_cancel_read(d.display);
                if (std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
                return;
            }
            const items = fds.items;
            if (items[0].revents & c.POLLIN != 0) {
                if (c.wl_display_read_events(d.display) != 0) return;
            } else c.wl_display_cancel_read(d.display);
            if (items[0].revents & (c.POLLERR | c.POLLHUP) != 0) return;
            if (c.wl_display_dispatch_pending(d.display) < 0) return;
            if (items[1].revents & c.POLLIN != 0) d.repeatFired();
            // Watches added while handling these start next time round.
            for (0..n_watches) |k| {
                if (items[2 + k].revents == 0) continue;
                if (k >= d.watches.items.len) break;
                const w = d.watches.items[k];
                if (w.dead or w.fd != items[2 + k].fd) continue;
                w.ready(w.ctx, w.fd);
            }
        }
    }

    fn runPending(d: *Display) void {
        while (d.pending.items.len > 0) {
            const p = d.pending.orderedRemove(0);
            if (!d.alive(p.s)) continue;
            switch (p.what) {
                .close => p.s.handler.close(p.s.handler.ctx),
            }
        }
    }

    // ---- activation ----

    /// Asks the compositor to bring `s` forward and give it the keyboard,
    /// as for a window opened again: an xdg-activation token for the last
    /// input, then activation with it.
    pub fn activate(d: *Display, s: *Surface) void {
        const act = d.activation orelse return;
        const tok = c.xdg_activation_v1_get_activation_token(act) orelse return;
        if (d.seat) |seat| c.xdg_activation_token_v1_set_serial(tok, d.input_serial, seat);
        if (d.keyboard_focus) |f| c.xdg_activation_token_v1_set_surface(tok, f.wl);
        const ctx = gpa.create(ActivateCtx) catch return;
        ctx.* = .{ .disp = d, .surface = s };
        _ = c.xdg_activation_token_v1_add_listener(tok, &token_listener, ctx);
        c.xdg_activation_token_v1_commit(tok);
    }

    const ActivateCtx = struct { disp: *Display, surface: *Surface };
    const token_listener: c.struct_xdg_activation_token_v1_listener = .{ .done = onTokenDone };

    fn onTokenDone(data: ?*anyopaque, tok: ?*c.struct_xdg_activation_token_v1, token: [*c]const u8) callconv(.c) void {
        const ctx: *ActivateCtx = @ptrCast(@alignCast(data));
        defer gpa.destroy(ctx);
        defer c.xdg_activation_token_v1_destroy(tok);
        if (!ctx.disp.alive(ctx.surface)) return;
        c.xdg_activation_v1_activate(ctx.disp.activation.?, token, ctx.surface.wl);
    }

    // ---- the clipboard ----

    /// Puts `p` on the clipboard.
    pub fn setSelection(d: *Display, p: Payload) void {
        const dev = d.data_device orelse return;
        const s = Source.create(d, p, false) catch return;
        if (d.selection_source) |old| old.destroy();
        d.selection_source = s;
        c.wl_data_device_set_selection(dev, s.proxy, d.input_serial);
    }

    /// The clipboard holds the file manager's own data.
    pub fn ownsSelection(d: *const Display) bool {
        return d.selection_source != null;
    }

    /// The types on the clipboard.
    pub fn selectionHas(d: *const Display, mime: []const u8) bool {
        const o = d.selection orelse return false;
        return o.has(mime);
    }

    /// The clipboard's data of type `mime`, read as it arrives: `done(ctx,
    /// data)` gets all of it, or nothing when there is none. The data of
    /// the file manager's own clipboard is given at once.
    pub fn readSelection(d: *Display, mime: [:0]const u8, ctx: ?*anyopaque, done: *const fn (ctx: ?*anyopaque, data: []const u8) void) void {
        if (d.selection_source) |s| {
            for (s.mimes.items, s.datas.items) |m, data| if (std.mem.eql(u8, m, mime)) return done(ctx, data);
            return done(ctx, "");
        }
        const o = d.selection orelse return done(ctx, "");
        if (!o.has(mime)) return done(ctx, "");
        d.receive(o, mime, ctx, done);
    }

    fn receive(d: *Display, o: *Offer, mime: [:0]const u8, ctx: ?*anyopaque, done: *const fn (ctx: ?*anyopaque, data: []const u8) void) void {
        var p: [2]i32 = undefined;
        if (c.pipe2(&p, c.O_CLOEXEC) != 0) return done(ctx, "");
        c.wl_data_offer_receive(o.proxy, mime.ptr, p[1]);
        _ = c.close(p[1]);
        _ = c.wl_display_flush(d.display);
        const r = gpa.create(Receive) catch {
            _ = c.close(p[0]);
            return done(ctx, "");
        };
        r.* = .{ .disp = d, .fd = p[0], .done = done, .ctx = ctx };
        d.watch(p[0], r, onReceive);
    }

    fn onReceive(ctx: *anyopaque, fd: i32) void {
        const r: *Receive = @ptrCast(@alignCast(ctx));
        var buf: [16384]u8 = undefined;
        const n = c.read(fd, &buf, buf.len);
        if (n > 0) {
            r.data.appendSlice(gpa, buf[0..@intCast(n)]) catch {};
            return;
        }
        if (n < 0 and std.c._errno().* == @backingInt(std.c.E.INTR)) return;
        r.disp.unwatch(fd);
        _ = c.close(fd);
        r.done(r.ctx, r.data.items);
        r.data.deinit(gpa);
        gpa.destroy(r);
    }

    // ---- dragging out ----

    /// Starts dragging `p` out of `origin` with the button pressed now,
    /// showing `icon` under the pointer with its hot spot at (hx, hy).
    /// `done` is told when the drag ends.
    pub fn startDrag(d: *Display, origin: *Surface, p: Payload, icon: ?*raster.Image, hx: i32, hy: i32, done: @TypeOf(d.drag_done)) void {
        d.dragging = true;
        d.manual_drag = false;
        d.drag_done = done;
        const dev = d.data_device orelse {
            d.manual_drag = true;
            return;
        };
        const s = Source.create(d, p, true) catch {
            d.manual_drag = true;
            return;
        };
        if (d.drag_source) |old| old.destroy();
        d.drag_source = s;
        c.wl_data_source_set_actions(s.proxy, c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY | c.WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE);
        if (icon) |img| d.makeDragIcon(img, hx, hy);
        c.wl_data_device_start_drag(dev, s.proxy, origin.wl, d.drag_icon, d.input_serial);
        // The compositor answers start_drag before this sync: when it has
        // not taken the drag by then, it ignored it.
        d.compositor_drag = false;
        const cb = c.wl_display_sync(d.display);
        _ = c.wl_callback_add_listener(cb, &drag_sync_listener, d);
    }

    const drag_sync_listener: c.struct_wl_callback_listener = .{ .done = onDragSync };

    fn onDragSync(data: ?*anyopaque, cb: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        c.wl_callback_destroy(cb);
        if (d.dragging and !d.compositor_drag) d.manualDrag();
    }

    fn makeDragIcon(d: *Display, img: *raster.Image, hx: i32, hy: i32) void {
        const w: i32 = @intCast(img.width);
        const h: i32 = @intCast(img.height);
        const surf = c.wl_compositor_create_surface(d.compositor.?) orelse return;
        var b = makeBuffer(d, w, h) orelse {
            c.wl_surface_destroy(surf);
            return;
        };
        // Premultiplied ARGB, half transparent, as a drag shows the files.
        const ch = img.channels();
        const px = img.pixels();
        for (0..@as(usize, @intCast(w * h))) |i| {
            const a: u32 = (if (ch == 4) @as(u32, px[i * ch + 3]) else 255) * 180 / 255;
            const r: u32 = px[i * ch] * a / 255;
            const g: u32 = px[i * ch + 1] * a / 255;
            const bl: u32 = px[i * ch + 2] * a / 255;
            std.mem.writeInt(u32, b.data[i * 4 ..][0..4], (a << 24) | (r << 16) | (g << 8) | bl, .little);
        }
        // Since version 5 the hot spot is set apart from attaching.
        if (c.wl_proxy_get_version(@ptrCast(surf)) >= 5) {
            c.wl_surface_attach(surf, b.wl, 0, 0);
            c.wl_surface_offset(surf, -hx, -hy);
        } else c.wl_surface_attach(surf, b.wl, -hx, -hy);
        c.wl_surface_damage_buffer(surf, 0, 0, w, h);
        c.wl_surface_commit(surf);
        b.busy = true;
        d.drag_icon = surf;
        d.drag_icon_buffer = b;
    }

    fn dragEnded(d: *Display) void {
        if (!d.dragging) return;
        d.dragging = false;
        d.manual_drag = false;
        if (d.drag_icon) |s| c.wl_surface_destroy(s);
        d.drag_icon = null;
        if (d.drag_icon_buffer) |b| {
            if (b.wl) |w| c.wl_buffer_destroy(w);
            _ = c.munmap(b.data.ptr, b.data.len);
        }
        d.drag_icon_buffer = null;
        if (d.drag_done) |done| done.f(done.ctx);
        d.drag_done = null;
    }

    /// The compositor did not take the drag: follow it by hand.
    fn manualDrag(d: *Display) void {
        if (d.manual_drag or !d.dragging) return;
        d.manual_drag = true;
        if (d.drag_source) |s| s.destroy();
        if (d.drag_icon) |s| c.wl_surface_destroy(s);
        d.drag_icon = null;
        if (d.pointer_focus) |s| d.dndTo(s, .{ .enter = .{ .x = d.pointer_x, .y = d.pointer_y } });
    }

    /// Sends a drag event to `s` and shows its answer with the cursor.
    fn dndTo(d: *Display, s: *Surface, ev: Dnd) void {
        const f = s.handler.dnd orelse return;
        // The file manager's own drags take their action from the keys.
        const reply = d.keysAction(f(s.handler.ctx, ev));
        if (d.manual_drag) s.setCursor(switch (reply) {
            .none => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_NO_DROP,
            .copy => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_COPY,
            .move => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_MOVE,
            .link => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_ALIAS,
        });
        if (d.dnd_offer) |o| if (d.dnd_focus == s) {
            const mime: ?[*:0]const u8 = if (reply != .none) "text/uri-list" else null;
            c.wl_data_offer_accept(o.proxy, d.dnd_serial, mime);
            const act = toWlAction(reply);
            c.wl_data_offer_set_actions(o.proxy, if (reply == .none) 0 else o.source_actions & (c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY | c.WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE), act);
        };
    }

    /// Cancels the file manager's own drag (Escape, or a press that shows
    /// the button was let go outside its windows).
    pub fn cancelDrag(d: *Display) void {
        if (!d.dragging) return;
        if (d.manual_drag) {
            if (d.pointer_focus) |s| {
                d.dndTo(s, .leave);
                s.setCursor(c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
            }
        }
        if (d.drag_source) |s| s.destroy();
        d.dragEnded();
    }

    // ---- input ----

    fn send(_: *Display, s: ?*Surface, ev: Input) void {
        const t = s orelse return;
        t.handler.input(t.handler.ctx, ev);
    }

    fn keyEvent(d: *Display, key: u32) void {
        const st = d.xkb_state orelse return;
        const code = key + 8;
        const sym = c.xkb_state_key_get_one_sym(st, code);
        var utf8: [16]u8 = undefined;
        const n = c.xkb_state_key_get_utf8(st, code, &utf8, utf8.len);
        const len: usize = if (n > 0 and n < utf8.len) @intCast(n) else 0;
        if (sym == c.XKB_KEY_Escape and d.dragging) return d.cancelDrag();
        d.send(d.keyboard_focus, .{ .key = .{ .sym = sym, .mods = d.mods, .utf8 = utf8[0..len] } });
    }

    fn repeatFired(d: *Display) void {
        var expirations: u64 = 0;
        if (c.read(d.repeat_fd, &expirations, 8) != 8) return;
        if (d.repeat_key == 0) return;
        d.keyEvent(d.repeat_key);
    }

    fn setRepeat(d: *Display, key: u32) void {
        d.repeat_key = key;
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (key != 0 and d.repeat_rate > 0) {
            spec.it_value.tv_sec = @divTrunc(d.repeat_delay, 1000);
            spec.it_value.tv_nsec = @as(c_long, @rem(d.repeat_delay, 1000)) * 1_000_000;
            const interval_ns: i64 = @divTrunc(1_000_000_000, d.repeat_rate);
            spec.it_interval.tv_sec = @intCast(@divTrunc(interval_ns, 1_000_000_000));
            spec.it_interval.tv_nsec = @intCast(@rem(interval_ns, 1_000_000_000));
        }
        _ = c.timerfd_settime(d.repeat_fd, 0, &spec, null);
    }

    // ---- listeners ----

    const registry_listener: c.struct_wl_registry_listener = .{ .global = onGlobal, .global_remove = onGlobalRemove };

    fn bind(reg: ?*c.struct_wl_registry, name: u32, iface: *const c.struct_wl_interface, version: u32) ?*anyopaque {
        return c.wl_registry_bind(reg, name, iface, version);
    }

    fn onGlobal(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface_c: [*c]const u8, version: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const iface = std.mem.span(iface_c);
        const eql = std.mem.eql;
        if (eql(u8, iface, "wl_compositor")) {
            d.compositor = @ptrCast(bind(reg, name, &c.wl_compositor_interface, @min(version, 6)));
        } else if (eql(u8, iface, "wl_shm")) {
            d.shm = @ptrCast(bind(reg, name, &c.wl_shm_interface, 1));
        } else if (eql(u8, iface, "wl_seat") and d.seat == null) {
            d.seat = @ptrCast(bind(reg, name, &c.wl_seat_interface, @min(version, 5)));
            _ = c.wl_seat_add_listener(d.seat.?, &seat_listener, d);
        } else if (eql(u8, iface, "xdg_wm_base")) {
            d.wm_base = @ptrCast(bind(reg, name, &c.xdg_wm_base_interface, @min(version, 2)));
            _ = c.xdg_wm_base_add_listener(d.wm_base.?, &wm_base_listener, d);
        } else if (eql(u8, iface, "zxdg_decoration_manager_v1")) {
            d.deco_manager = @ptrCast(bind(reg, name, &c.zxdg_decoration_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_viewporter")) {
            d.viewporter = @ptrCast(bind(reg, name, &c.wp_viewporter_interface, 1));
        } else if (eql(u8, iface, "wp_fractional_scale_manager_v1")) {
            d.fractional_manager = @ptrCast(bind(reg, name, &c.wp_fractional_scale_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_cursor_shape_manager_v1")) {
            d.cursor_shape_manager = @ptrCast(bind(reg, name, &c.wp_cursor_shape_manager_v1_interface, 1));
        } else if (eql(u8, iface, "xdg_activation_v1")) {
            d.activation = @ptrCast(bind(reg, name, &c.xdg_activation_v1_interface, 1));
        } else if (eql(u8, iface, "wl_data_device_manager")) {
            d.ddm = @ptrCast(bind(reg, name, &c.wl_data_device_manager_interface, @min(version, 3)));
        }
    }

    fn onGlobalRemove(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}

    const wm_base_listener: c.struct_xdg_wm_base_listener = .{ .ping = onPing };

    fn onPing(_: ?*anyopaque, base: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
        c.xdg_wm_base_pong(base, serial);
    }

    const seat_listener: c.struct_wl_seat_listener = .{ .capabilities = onCapabilities, .name = onSeatName };

    fn onSeatName(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: [*c]const u8) callconv(.c) void {}

    fn onCapabilities(data: ?*anyopaque, seat: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0 and d.pointer == null) {
            d.pointer = c.wl_seat_get_pointer(seat);
            _ = c.wl_pointer_add_listener(d.pointer.?, &pointer_listener, d);
            if (d.cursor_shape_manager) |m| d.cursor_device = c.wp_cursor_shape_manager_v1_get_pointer(m, d.pointer.?);
        }
        if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and d.keyboard == null) {
            d.keyboard = c.wl_seat_get_keyboard(seat);
            _ = c.wl_keyboard_add_listener(d.keyboard.?, &keyboard_listener, d);
        }
    }

    const pointer_listener: c.struct_wl_pointer_listener = .{
        .enter = onPointerEnter,
        .leave = onPointerLeave,
        .motion = onPointerMotion,
        .button = onPointerButton,
        .axis = onPointerAxis,
        .frame = onPointerFrame,
        .axis_source = onAxisSource,
        .axis_stop = onAxisStop,
        .axis_discrete = onAxisDiscrete,
        .axis_value120 = null,
        .axis_relative_direction = null,
    };

    /// A coordinate on surface `s`, in its layout before the zoom.
    fn fixed(s: ?*const Surface, v: c.wl_fixed_t) i32 {
        const z: f64 = if (s) |x| x.zoom() else 1;
        return @intFromFloat(@floor(c.wl_fixed_to_double(v) / z));
    }

    fn onPointerEnter(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, wls: ?*c.struct_wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.enter_serial = serial;
        d.cursor_shape = 0;
        d.pointer_focus = d.surfaceOf(wls);
        d.pointer_x = fixed(d.pointer_focus, x);
        d.pointer_y = fixed(d.pointer_focus, y);
        const s = d.pointer_focus orelse return;
        s.setCursor(c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
        if (d.manual_drag) return d.dndTo(s, .{ .enter = .{ .x = d.pointer_x, .y = d.pointer_y } });
        d.send(s, .{ .motion = .{ .x = d.pointer_x, .y = d.pointer_y } });
    }

    fn onPointerLeave(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const s = d.pointer_focus;
        d.pointer_focus = null;
        if (d.dragging and !d.manual_drag) d.compositor_drag = true;
        if (d.manual_drag) {
            if (s) |t| d.dndTo(t, .leave);
            return;
        }
        d.send(s, .leave);
    }

    fn onPointerMotion(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.pointer_x = fixed(d.pointer_focus, x);
        d.pointer_y = fixed(d.pointer_focus, y);
        if (d.manual_drag) {
            if (d.pointer_focus) |s| d.dndTo(s, .{ .motion = .{ .x = d.pointer_x, .y = d.pointer_y } });
            return;
        }
        d.send(d.pointer_focus, .{ .motion = .{ .x = d.pointer_x, .y = d.pointer_y } });
    }

    fn onPointerButton(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, time: u32, button: u32, state: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const pressed = state == c.WL_POINTER_BUTTON_STATE_PRESSED;
        if (pressed) d.input_serial = serial;
        if (d.dragging) {
            d.manualDrag();
            if (pressed) {
                // The button that dragged was let go outside the windows.
                d.cancelDrag();
            } else {
                if (d.pointer_focus) |s| {
                    d.dndTo(s, .{ .drop = .{ .x = d.pointer_x, .y = d.pointer_y, .uris = null, .action = d.dropAction() } });
                    s.setCursor(c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
                }
                d.dragEnded();
                return;
            }
        }
        if (pressed) {
            d.send(d.pointer_focus, .{ .press = .{ .x = d.pointer_x, .y = d.pointer_y, .button = button, .time = time } });
        } else {
            d.send(d.pointer_focus, .{ .release = .{ .x = d.pointer_x, .y = d.pointer_y, .button = button } });
        }
    }

    /// What the modifiers make of `a`, a drop the target takes, during the
    /// file manager's own drag.
    fn keysAction(d: *const Display, a: Action) Action {
        if (a == .none or !d.dragging) return a;
        if (d.mods.alt or (d.mods.ctrl and d.mods.shift)) return .link;
        if (d.mods.ctrl) return .copy;
        return a;
    }

    /// The action a manual drop takes from the modifiers: Ctrl copies,
    /// Alt (or Ctrl+Shift) links, else the target decides (`move`).
    fn dropAction(d: *const Display) Action {
        if (d.mods.alt or (d.mods.ctrl and d.mods.shift)) return .link;
        if (d.mods.ctrl) return .copy;
        return .move;
    }

    fn onPointerAxis(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        // A wheel notch is 10 units by convention.
        if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL) {
            d.scroll_acc += c.wl_fixed_to_double(value) / 10;
        } else d.hscroll_acc += c.wl_fixed_to_double(value) / 10;
    }

    fn onPointerFrame(data: ?*anyopaque, _: ?*c.struct_wl_pointer) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        inline for (.{ .{ "scroll_acc", false }, .{ "hscroll_acc", true } }) |a| {
            const steps: i32 = @intFromFloat(std.math.trunc(@field(d, a[0])));
            if (steps != 0) {
                @field(d, a[0]) -= @floatFromInt(steps);
                d.send(d.pointer_focus, .{ .scroll = .{ .x = d.pointer_x, .y = d.pointer_y, .steps = steps, .horizontal = a[1] } });
            }
        }
    }

    fn onAxisSource(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32) callconv(.c) void {}
    fn onAxisStop(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.scroll_acc = 0;
        d.hscroll_acc = 0;
    }
    fn onAxisDiscrete(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: i32) callconv(.c) void {}

    const keyboard_listener: c.struct_wl_keyboard_listener = .{
        .keymap = onKeymap,
        .enter = onKeyboardEnter,
        .leave = onKeyboardLeave,
        .key = onKey,
        .modifiers = onModifiers,
        .repeat_info = onRepeatInfo,
    };

    fn onKeymap(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        defer _ = c.close(fd);
        if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
        const map = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
        if (map == c.MAP_FAILED) return;
        defer _ = c.munmap(map, size);
        const keymap = c.xkb_keymap_new_from_string(d.xkb, @ptrCast(map), c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
        if (d.xkb_state) |s| c.xkb_state_unref(s);
        if (d.keymap) |k| c.xkb_keymap_unref(k);
        d.keymap = keymap;
        d.xkb_state = c.xkb_state_new(keymap);
    }

    fn onKeyboardEnter(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, serial: u32, wls: ?*c.struct_wl_surface, _: ?*c.struct_wl_array) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.input_serial = serial;
        d.keyboard_focus = d.surfaceOf(wls);
        if (d.keyboard_focus) |s| {
            s.focused = true;
            d.send(s, .{ .focus = true });
        }
    }

    fn onKeyboardLeave(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.setRepeat(0);
        if (d.keyboard_focus) |s| {
            s.focused = false;
            d.send(s, .{ .focus = false });
        }
        d.keyboard_focus = null;
    }

    fn onKey(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, serial: u32, _: u32, key: u32, state: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
            d.input_serial = serial;
            d.keyEvent(key);
            const repeats = if (d.keymap) |k| c.xkb_keymap_key_repeats(k, key + 8) != 0 else false;
            d.setRepeat(if (repeats) key else 0);
        } else if (key == d.repeat_key) {
            d.setRepeat(0);
        }
    }

    fn onModifiers(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const st = d.xkb_state orelse return;
        _ = c.xkb_state_update_mask(st, depressed, latched, locked, 0, 0, group);
        const active = struct {
            fn f(s: *c.struct_xkb_state, name: [*c]const u8) bool {
                return c.xkb_state_mod_name_is_active(s, name, c.XKB_STATE_MODS_EFFECTIVE) > 0;
            }
        }.f;
        d.mods = .{ .shift = active(st, c.XKB_MOD_NAME_SHIFT), .ctrl = active(st, c.XKB_MOD_NAME_CTRL), .alt = active(st, c.XKB_MOD_NAME_ALT) };
    }

    fn onRepeatInfo(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.repeat_rate = rate;
        d.repeat_delay = delay;
    }

    // ---- the data device ----

    const data_device_listener: c.struct_wl_data_device_listener = .{
        .data_offer = onDataOffer,
        .enter = onDndEnter,
        .leave = onDndLeave,
        .motion = onDndMotion,
        .drop = onDndDrop,
        .selection = onSelection,
    };

    const offer_listener: c.struct_wl_data_offer_listener = .{
        .offer = onOfferMime,
        .source_actions = onOfferSourceActions,
        .action = onOfferAction,
    };

    fn onDataOffer(data: ?*anyopaque, _: ?*c.struct_wl_data_device, proxy: ?*c.struct_wl_data_offer) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const o = gpa.create(Offer) catch return;
        o.* = .{ .proxy = proxy.? };
        _ = c.wl_data_offer_add_listener(proxy, &offer_listener, o);
        d.new_offers.append(gpa, o) catch {};
    }

    /// The announced offer for `proxy`, taken off the new list.
    fn claim(d: *Display, proxy: ?*c.struct_wl_data_offer) ?*Offer {
        const p = proxy orelse return null;
        for (d.new_offers.items, 0..) |o, i| if (o.proxy == p) {
            _ = d.new_offers.swapRemove(i);
            return o;
        };
        return null;
    }

    fn onOfferMime(data: ?*anyopaque, _: ?*c.struct_wl_data_offer, mime: [*c]const u8) callconv(.c) void {
        const o: *Offer = @ptrCast(@alignCast(data));
        o.mimes.append(gpa, gpa.dupe(u8, std.mem.span(mime)) catch return) catch {};
    }

    fn onOfferSourceActions(data: ?*anyopaque, _: ?*c.struct_wl_data_offer, actions: u32) callconv(.c) void {
        const o: *Offer = @ptrCast(@alignCast(data));
        o.source_actions = actions;
    }

    fn onOfferAction(data: ?*anyopaque, _: ?*c.struct_wl_data_offer, action: u32) callconv(.c) void {
        const o: *Offer = @ptrCast(@alignCast(data));
        o.action = action;
    }

    fn onDndEnter(data: ?*anyopaque, _: ?*c.struct_wl_data_device, serial: u32, wls: ?*c.struct_wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t, proxy: ?*c.struct_wl_data_offer) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (d.dragging and !d.manual_drag) d.compositor_drag = true;
        if (d.dnd_offer) |o| o.destroy();
        d.dnd_offer = d.claim(proxy);
        d.dnd_serial = serial;
        d.dnd_focus = d.surfaceOf(wls);
        d.dnd_x = fixed(d.dnd_focus, x);
        d.dnd_y = fixed(d.dnd_focus, y);
        const s = d.dnd_focus orelse return;
        if (d.dnd_offer) |o| if (!o.has("text/uri-list")) {
            c.wl_data_offer_accept(o.proxy, serial, null);
            return;
        };
        d.dndTo(s, .{ .enter = .{ .x = d.dnd_x, .y = d.dnd_y } });
    }

    fn onDndLeave(data: ?*anyopaque, _: ?*c.struct_wl_data_device) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (d.dnd_focus) |s| d.dndTo(s, .leave);
        d.dnd_focus = null;
        if (d.dnd_offer) |o| o.destroy();
        d.dnd_offer = null;
    }

    fn onDndMotion(data: ?*anyopaque, _: ?*c.struct_wl_data_device, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.dnd_x = fixed(d.dnd_focus, x);
        d.dnd_y = fixed(d.dnd_focus, y);
        const s = d.dnd_focus orelse return;
        const o = d.dnd_offer orelse return;
        if (!o.has("text/uri-list")) return;
        d.dndTo(s, .{ .motion = .{ .x = d.dnd_x, .y = d.dnd_y } });
    }

    const DropCtx = struct { disp: *Display, surface: *Surface, offer: *Offer, x: i32, y: i32, action: Action };

    fn onDndDrop(data: ?*anyopaque, _: ?*c.struct_wl_data_device) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const s = d.dnd_focus orelse return;
        const o = d.dnd_offer orelse return;
        d.dnd_offer = null;
        d.dnd_focus = null;
        const action = fromWlAction(o.action);
        if (action == .none or !o.has("text/uri-list")) {
            d.dndTo(s, .leave);
            o.destroy();
            return;
        }
        if (d.drag_source != null) {
            // The file manager's own drag: its source knows the files.
            // Reading them through the pipe would wait on this very loop.
            if (s.handler.dnd) |f| _ = f(s.handler.ctx, .{ .drop = .{ .x = d.dnd_x, .y = d.dnd_y, .uris = null, .action = d.keysAction(action) } });
            c.wl_data_offer_finish(o.proxy);
            o.destroy();
            return;
        }
        const ctx = gpa.create(DropCtx) catch return;
        ctx.* = .{ .disp = d, .surface = s, .offer = o, .x = d.dnd_x, .y = d.dnd_y, .action = action };
        d.receive(o, "text/uri-list", ctx, onDropData);
    }

    fn onDropData(ctx_: ?*anyopaque, bytes: []const u8) void {
        const ctx: *DropCtx = @ptrCast(@alignCast(ctx_));
        defer gpa.destroy(ctx);
        const d = ctx.disp;
        if (d.alive(ctx.surface)) if (ctx.surface.handler.dnd) |f| {
            _ = f(ctx.surface.handler.ctx, .{ .drop = .{ .x = ctx.x, .y = ctx.y, .uris = bytes, .action = ctx.action } });
        };
        c.wl_data_offer_finish(ctx.offer.proxy);
        ctx.offer.destroy();
    }

    fn onSelection(data: ?*anyopaque, _: ?*c.struct_wl_data_device, proxy: ?*c.struct_wl_data_offer) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (d.selection) |o| o.destroy();
        d.selection = d.claim(proxy);
    }
};

fn toWlAction(a: Action) u32 {
    return switch (a) {
        .none => 0,
        .copy => c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY,
        .move => c.WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE,
        // Wayland has no link action: a link is offered as a copy.
        .link => c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY,
    };
}

fn fromWlAction(a: u32) Action {
    if (a & c.WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE != 0) return .move;
    if (a & c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY != 0) return .copy;
    return .none;
}

/// RGBA bytes to XRGB8888 (B, G, R, X in memory), opaque.
fn toXrgb(dst: []u8, src: []const u8) void {
    const n = @min(src.len, dst.len) / 4;
    for (0..n) |i| {
        const v = std.mem.readInt(u32, src[i * 4 ..][0..4], .little);
        const out = 0xff000000 | (v & 0x00ff00) | ((v >> 16) & 0xff) | ((v & 0xff) << 16);
        std.mem.writeInt(u32, dst[i * 4 ..][0..4], out, .little);
    }
}

/// Each device pixel takes the logical pixel it falls in. The source
/// column of each device column is worked out once, and a device row from
/// the same logical row as the one above is a copy of it.
fn upscale(src: []const u8, sw: u32, sh: u32, dst: []u8, dw: u32, s: f32) void {
    const dh: u32 = @intCast(dst.len / 4 / dw);
    const cols = gpa.alloc(u32, dw) catch return;
    defer gpa.free(cols);
    for (cols, 0..) |*col, x| col.* = @min(sw - 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(x)) / s)));
    const src32: [*]const u32 = @ptrCast(@alignCast(src.ptr));
    const dst32: [*]u32 = @ptrCast(@alignCast(dst.ptr));
    var prev: ?struct { sy: u32, y: u32 } = null;
    var y: u32 = 0;
    while (y < dh) : (y += 1) {
        const sy = @min(sh - 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(y)) / s)));
        const row = dst32[@as(usize, y) * dw ..][0..dw];
        if (prev) |p| if (p.sy == sy) {
            @memcpy(row, dst32[@as(usize, p.y) * dw ..][0..dw]);
            continue;
        };
        const srow = src32[@as(usize, sy) * sw ..];
        for (row, cols) |*d, col| d.* = srow[col];
        prev = .{ .sy = sy, .y = y };
    }
}
