//! File types from the freedesktop shared MIME-info database: the globs2,
//! aliases, subclasses and generic-icons files of each mime directory
//! ($XDG_DATA_HOME/mime first, then each of $XDG_DATA_DIRS). A name is
//! typed by its globs, as the specification orders them: a literal name
//! first, then the highest weight, then the longest pattern. Files no glob
//! matches are typed by their contents with libmagic.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;

pub const directory = "inode/directory";
pub const symlink = "inode/symlink";
pub const unknown = "application/octet-stream";
pub const plain = "text/plain";

const Glob = struct {
    weight: u16,
    mime: []const u8,
    /// Lowercased unless `case_sensitive`.
    pattern: []const u8,
    case_sensitive: bool,
};

pub const Db = struct {
    arena: std.heap.ArenaAllocator,
    /// "*.ext" globs by their extension, and the rest.
    by_ext: std.StringHashMapUnmanaged(std.ArrayList(Glob)) = .empty,
    literal: std.StringHashMapUnmanaged(Glob) = .empty,
    others: std.ArrayList(Glob) = .empty,
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    parents: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
    generic_icons: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Every type's comment, as the description shown for it: read lazily
    /// from the type's XML file.
    comments: std.StringHashMapUnmanaged([]const u8) = .empty,
    dirs: std.ArrayList([]const u8) = .empty,
    magic: ?c.magic_t = null,

    pub fn init(gpa: Allocator) Db {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(db: *Db) void {
        if (db.magic) |m| c.magic_close(m);
        db.arena.deinit();
    }

    /// Loads the database from `mime_dirs`, most important first.
    pub fn load(db: *Db, io: std.Io, mime_dirs: []const []const u8) void {
        const a = db.arena.allocator();
        // Read the least important first, so later directories override.
        var i = mime_dirs.len;
        while (i > 0) {
            i -= 1;
            const dir = mime_dirs[i];
            db.dirs.insert(a, 0, a.dupe(u8, dir) catch continue) catch {};
            inline for (.{ "globs2", "aliases", "subclasses", "generic-icons" }) |name| read: {
                const path = std.fs.path.join(a, &.{ dir, name }) catch break :read;
                const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(8 << 20)) catch break :read;
                if (comptime std.mem.eql(u8, name, "globs2")) db.parseGlobs(data) else db.parsePairs(data, name);
            }
        }
    }

    /// The directories of the database: $XDG_DATA_HOME/mime and each
    /// $XDG_DATA_DIRS/mime, in `arena`.
    pub fn standardDirs(arena: Allocator, env: *const std.process.Environ.Map, home: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (env.get("XDG_DATA_HOME")) |d| if (d.len > 0) try out.append(arena, try std.fs.path.join(arena, &.{ d, "mime" }));
        if (out.items.len == 0) try out.append(arena, try std.fs.path.join(arena, &.{ home, ".local/share/mime" }));
        const dd = env.get("XDG_DATA_DIRS") orelse "";
        var it = std.mem.tokenizeScalar(u8, if (dd.len > 0) dd else "/usr/local/share:/usr/share", ':');
        while (it.next()) |d| try out.append(arena, try std.fs.path.join(arena, &.{ d, "mime" }));
        return out.items;
    }

    fn parseGlobs(db: *Db, data: []const u8) void {
        const a = db.arena.allocator();
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var f = std.mem.splitScalar(u8, line, ':');
            const w = std.fmt.parseInt(u16, f.next() orelse continue, 10) catch continue;
            const mime = f.next() orelse continue;
            const pat = f.next() orelse continue;
            const flags = f.next() orelse "";
            if (std.mem.startsWith(u8, mime, "__NOGLOBS__")) continue;
            const cs = std.mem.indexOf(u8, flags, "cs") != null;
            const g: Glob = .{
                .weight = w,
                .mime = intern(db, mime),
                .pattern = if (cs) (a.dupe(u8, pat) catch continue) else (std.ascii.allocLowerString(a, pat) catch continue),
                .case_sensitive = cs,
            };
            if (std.mem.startsWith(u8, g.pattern, "*.") and !hasWild(g.pattern[2..])) {
                const gop = db.by_ext.getOrPut(a, g.pattern[2..]) catch continue;
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                gop.value_ptr.append(a, g) catch {};
            } else if (!hasWild(g.pattern)) {
                db.literal.put(a, g.pattern, g) catch {};
            } else db.others.append(a, g) catch {};
        }
    }

    fn intern(db: *Db, s: []const u8) []const u8 {
        const a = db.arena.allocator();
        if (db.generic_icons.getKey(s)) |k| return k;
        if (db.comments.getKey(s)) |k| return k;
        return a.dupe(u8, s) catch s;
    }

    fn parsePairs(db: *Db, data: []const u8, comptime file: []const u8) void {
        const a = db.arena.allocator();
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            const sep: u8 = if (comptime std.mem.eql(u8, file, "generic-icons")) ':' else ' ';
            const i = std.mem.indexOfScalar(u8, line, sep) orelse continue;
            const k = a.dupe(u8, line[0..i]) catch continue;
            const v = a.dupe(u8, line[i + 1 ..]) catch continue;
            if (comptime std.mem.eql(u8, file, "aliases")) {
                db.aliases.put(a, k, v) catch {};
            } else if (comptime std.mem.eql(u8, file, "subclasses")) {
                const gop = db.parents.getOrPut(a, k) catch continue;
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                gop.value_ptr.append(a, v) catch {};
            } else db.generic_icons.put(a, k, v) catch {};
        }
    }

    pub fn unalias(db: *const Db, mime: []const u8) []const u8 {
        return db.aliases.get(mime) orelse mime;
    }

    /// The type of a file called `name` from its globs, or null.
    pub fn byName(db: *const Db, name: []const u8) ?[]const u8 {
        var lower_buf: [512]u8 = undefined;
        if (name.len > lower_buf.len) return null;
        const lower = std.ascii.lowerString(&lower_buf, name);
        if (db.literal.get(name)) |g| return g.mime;
        if (db.literal.get(lower)) |g| if (!g.case_sensitive) return g.mime;
        var best: ?Glob = null;
        // Every suffix after a dot: "a.tar.gz" tries "tar.gz", then "gz".
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, name, i, '.')) |dot| : (i = dot + 1) {
            const ext = name[dot + 1 ..];
            const ext_l = lower[dot + 1 ..];
            // Case-sensitive globs are keyed by the extension as written.
            for ([_][]const u8{ ext_l, ext }, 0..) |key, k| {
                if (k == 1 and std.mem.eql(u8, ext, ext_l)) break;
                if (db.by_ext.get(key)) |list| for (list.items) |g| {
                    if (g.case_sensitive and !std.mem.eql(u8, g.pattern[2..], ext)) continue;
                    if (better(g, best)) best = g;
                };
            }
        }
        for (db.others.items) |g| {
            const subject = if (g.case_sensitive) name else lower;
            if (!globMatch(g.pattern, subject)) continue;
            if (better(g, best)) best = g;
        }
        return if (best) |b| b.mime else null;
    }

    fn better(g: Glob, best: ?Glob) bool {
        const b = best orelse return true;
        if (g.weight != b.weight) return g.weight > b.weight;
        if (g.pattern.len != b.pattern.len) return g.pattern.len > b.pattern.len;
        return g.case_sensitive and !b.case_sensitive;
    }

    /// The type of the regular file at `path` from its contents: libmagic,
    /// opened on first use. Null when it cannot tell.
    pub fn byContent(db: *Db, path: [:0]const u8) ?[]const u8 {
        if (db.magic == null) {
            const m = c.magic_open(c.MAGIC_MIME_TYPE | c.MAGIC_SYMLINK | c.MAGIC_ERROR) orelse return null;
            if (c.magic_load(m, null) != 0) {
                c.magic_close(m);
                return null;
            }
            db.magic = m;
        }
        const r = c.magic_file(db.magic.?, path.ptr) orelse return null;
        const s = std.mem.span(r);
        if (s.len == 0 or std.mem.eql(u8, s, "application/x-empty")) return plain;
        return db.intern(db.unalias(s));
    }

    /// Whether `mime` is `ancestor` or a subclass of it.
    pub fn isA(db: *const Db, mime: []const u8, ancestor: []const u8) bool {
        return db.isADepth(db.unalias(mime), ancestor, 0);
    }

    fn isADepth(db: *const Db, mime: []const u8, ancestor: []const u8, depth: u32) bool {
        if (std.mem.eql(u8, mime, ancestor)) return true;
        if (depth > 8) return false;
        if (db.parents.get(mime)) |ps| for (ps.items) |p| if (db.isADepth(p, ancestor, depth + 1)) return true;
        // Every text type is plain text and every type is a stream of bytes.
        if (std.mem.eql(u8, ancestor, plain) and std.mem.startsWith(u8, mime, "text/")) return true;
        if (std.mem.eql(u8, ancestor, unknown) and !std.mem.startsWith(u8, mime, "inode/")) return true;
        return false;
    }

    /// The direct parents of `mime`, the implicit ones last.
    pub fn parentsOf(db: *const Db, mime: []const u8, out: *[8][]const u8) [][]const u8 {
        var n: usize = 0;
        if (db.parents.get(db.unalias(mime))) |ps| for (ps.items) |p| if (n < out.len) {
            out[n] = p;
            n += 1;
        };
        if (std.mem.startsWith(u8, mime, "text/") and !std.mem.eql(u8, mime, plain) and n < out.len) {
            out[n] = plain;
            n += 1;
        }
        if (!std.mem.startsWith(u8, mime, "inode/") and !std.mem.eql(u8, mime, unknown) and n < out.len) {
            out[n] = unknown;
            n += 1;
        }
        return out[0..n];
    }

    /// The icon names for `mime`, best first: the type's own name with '/'
    /// as '-', its generic icon, then the media type's generic one.
    pub fn iconNames(db: *const Db, mime: []const u8, buf: *[3][128]u8) [3]?[]const u8 {
        var out: [3]?[]const u8 = .{ null, null, null };
        if (mime.len < 128) {
            @memcpy(buf[0][0..mime.len], mime);
            std.mem.replaceScalar(u8, buf[0][0..mime.len], '/', '-');
            out[0] = buf[0][0..mime.len];
        }
        if (db.generic_icons.get(mime)) |g| out[1] = g;
        if (std.mem.indexOfScalar(u8, mime, '/')) |slash| {
            const g = std.fmt.bufPrint(&buf[2], "{s}-x-generic", .{mime[0..slash]}) catch null;
            out[2] = g;
        }
        return out;
    }

    /// The type's description in English ("PNG image"), from the
    /// database's XML, or null.
    pub fn comment(db: *Db, io: std.Io, mime: []const u8) ?[]const u8 {
        if (db.comments.get(mime)) |s| return s;
        const a = db.arena.allocator();
        const key = a.dupe(u8, mime) catch return null;
        var found: []const u8 = "";
        for (db.dirs.items) |dir| {
            const path = std.fmt.allocPrint(a, "{s}/{s}.xml", .{ dir, mime }) catch continue;
            const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch continue;
            if (xmlComment(data)) |s| {
                found = a.dupe(u8, s) catch "";
                break;
            }
        }
        db.comments.put(a, key, found) catch {};
        return if (found.len > 0) found else null;
    }
};

/// The <comment> with no xml:lang of a type's XML file.
fn xmlComment(data: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, data, i, "<comment")) |start| {
        const close = std.mem.indexOfScalarPos(u8, data, start, '>') orelse return null;
        const end = std.mem.indexOfPos(u8, data, close, "</comment>") orelse return null;
        i = end;
        if (std.mem.indexOf(u8, data[start..close], "xml:lang") != null) continue;
        return data[close + 1 .. end];
    }
    return null;
}

fn hasWild(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?[") != null;
}

/// fnmatch without flags: *, ? and [...] classes (with ! or ^ negation).
pub fn globMatch(pat: []const u8, s: []const u8) bool {
    var p: usize = 0;
    var i: usize = 0;
    var star_p: ?usize = null;
    var star_i: usize = 0;
    while (i < s.len) {
        if (p < pat.len) switch (pat[p]) {
            '*' => {
                star_p = p;
                star_i = i;
                p += 1;
                continue;
            },
            '?' => {
                p += 1;
                i += 1;
                continue;
            },
            '[' => if (classMatch(pat, p, s[i])) |next| {
                p = next;
                i += 1;
                continue;
            },
            else => if (pat[p] == s[i]) {
                p += 1;
                i += 1;
                continue;
            },
        };
        const sp = star_p orelse return false;
        p = sp + 1;
        star_i += 1;
        i = star_i;
    }
    while (p < pat.len and pat[p] == '*') p += 1;
    return p == pat.len;
}

/// The index after the class at `pat[p]` when `ch` is in it, else null.
fn classMatch(pat: []const u8, p: usize, ch: u8) ?usize {
    var j = p + 1;
    var negate = false;
    if (j < pat.len and (pat[j] == '!' or pat[j] == '^')) {
        negate = true;
        j += 1;
    }
    var matched = false;
    var first = true;
    while (j < pat.len and (first or pat[j] != ']')) : (first = false) {
        if (j + 2 < pat.len and pat[j + 1] == '-' and pat[j + 2] != ']') {
            if (ch >= pat[j] and ch <= pat[j + 2]) matched = true;
            j += 3;
        } else {
            if (ch == pat[j]) matched = true;
            j += 1;
        }
    }
    if (j >= pat.len) return null;
    return if (matched != negate) j + 1 else null;
}

test "glob matching" {
    try std.testing.expect(globMatch("*.so.[0-9]*", "libz.so.1.3"));
    try std.testing.expect(!globMatch("*.so.[0-9]*", "libz.so.x"));
    try std.testing.expect(globMatch("readme*", "readme.md"));
    try std.testing.expect(globMatch("[!a]bc", "xbc"));
    try std.testing.expect(!globMatch("[!a]bc", "abc"));
    try std.testing.expect(!globMatch("*.c", "a.cc"));
}

test "glob precedence" {
    var db = Db.init(std.testing.allocator);
    defer db.deinit();
    db.parseGlobs(
        \\50:text/x-csrc:*.c
        \\50:text/x-c++src:*.C:cs
        \\50:application/gzip:*.gz
        \\50:application/x-compressed-tar:*.tar.gz
        \\60:text/x-makefile:makefile
        \\10:text/x-readme:readme*
        \\50:text/x-log:*.log
        \\
    );
    // A case-sensitive glob wins only on its own case.
    try std.testing.expectEqualStrings("text/x-c++src", db.byName("main.C").?);
    try std.testing.expectEqualStrings("text/x-csrc", db.byName("main.c").?);
    // The longer pattern wins at equal weight.
    try std.testing.expectEqualStrings("application/x-compressed-tar", db.byName("a.TAR.GZ").?);
    try std.testing.expectEqualStrings("application/gzip", db.byName("a.gz").?);
    // A literal name beats the extension's glob.
    try std.testing.expectEqualStrings("text/x-makefile", db.byName("Makefile").?);
    // A heavier extension glob beats a lighter wildcard glob.
    try std.testing.expectEqualStrings("text/x-log", db.byName("readme.log").?);
    try std.testing.expectEqualStrings("text/x-readme", db.byName("README").?);
    try std.testing.expect(db.byName("noext") == null);
}

test "comments" {
    try std.testing.expectEqualStrings("PNG image", xmlComment(
        \\<mime-type type="image/png"><comment>PNG image</comment><comment xml:lang="fr">image PNG</comment>
    ).?);
}
