//! Names under large icons, wrapped onto lines as Dolphin's icon view
//! wraps them: each line takes as many words as fit, breaking after
//! spaces and at the extra places KDE's preProcessWrap allows (after
//! punctuation, before an opening bracket, and between the words of a
//! camelCase name), and anywhere in a word too long for a line. An
//! extension stays with the word before it when both fit a line. When the
//! name needs more lines than are shown, the rest of it is elided in the
//! middle on the last, which keeps the extension in sight.
//!
//! `m` measures text: anything with `width(m, text) i32`.

const std = @import("std");

/// The most lines a name is ever given.
pub const max_lines = 8;

pub const Label = struct {
    lines: [max_lines][]const u8 = undefined,
    n: usize = 0,
    /// The last line, elided, when it does not show the rest of the name.
    tail: [256]u8 = undefined,
    tail_len: usize = 0,

    pub fn line(l: *const Label, i: usize) []const u8 {
        if (i + 1 == l.n and l.tail_len > 0) return l.tail[0..l.tail_len];
        return l.lines[i];
    }

    /// The widest line.
    pub fn width(l: *const Label, m: anytype) i32 {
        var w: i32 = 0;
        for (0..l.n) |i| w = @max(w, m.width(l.line(i)));
        return w;
    }
};

/// Wraps `text` onto at most `lines` lines (up to `max_lines`) of `max_w`.
pub fn wrap(m: anytype, text: []const u8, max_w: i32, lines: usize) Label {
    var l: Label = .{};
    const limit = @min(@max(lines, 1), max_lines);
    const ext = extensionStart(text);
    var pos: usize = 0;
    while (pos < text.len and l.n < limit) {
        const rest = text[pos..];
        if (m.width(trimEnd(rest)) <= max_w) {
            l.lines[l.n] = trimEnd(rest);
            l.n += 1;
            break;
        }
        if (l.n + 1 == limit) {
            l.lines[l.n] = rest;
            l.n += 1;
            const e = elideMiddle(m, trimEnd(rest), max_w, &l.tail);
            l.tail_len = e.len;
            break;
        }
        // The most words that fit, else as much of the word as fits.
        var end: usize = 0;
        var before: usize = 0;
        var i = pos + 1;
        while (i < text.len) : (i += 1) {
            if (!breaksBefore(text, i)) continue;
            if (m.width(trimEnd(text[pos..i])) > max_w) break;
            before = end;
            end = i;
        }
        // Not between a name and its extension, when the last word goes
        // on the next line with it.
        if (end == ext and before > pos and before + 1 < ext and m.width(text[before..]) <= max_w) end = before;
        if (end == 0) {
            end = nextChar(text, pos);
            var j = nextChar(text, end);
            while (j <= text.len and m.width(text[pos..j]) <= max_w) : (j = nextChar(text, j)) {
                end = j;
                if (j == text.len) break;
            }
        }
        l.lines[l.n] = trimEnd(text[pos..end]);
        l.n += 1;
        pos = end;
    }
    if (l.n == 0) {
        l.lines[0] = "";
        l.n = 1;
    }
    return l;
}

/// Where a name's extension starts, after its dot; 0 when it has none.
fn extensionStart(text: []const u8) usize {
    const dot = std.mem.lastIndexOfScalar(u8, text, '.') orelse return 0;
    return if (dot > 0 and text.len - dot - 1 <= 5) dot + 1 else 0;
}

/// A line may start at byte `i`.
fn breaksBefore(text: []const u8, i: usize) bool {
    const ch = text[i];
    const prev = text[i - 1];
    if (ch & 0xc0 == 0x80 or ch == ' ') return false;
    if (prev == ' ') return true;
    // Non-ASCII letters break only after spaces.
    if (prev >= 0x80 or ch >= 0x80) return false;
    if (ch == '\'') return false;
    if (ch == '(' or ch == '[' or ch == '{') return true;
    const punct = !std.ascii.isAlphanumeric(prev) and prev > ' ' and prev < 0x7f;
    if (punct and prev != '(' and prev != '[' and prev != '{' and prev != '\'') return true;
    return std.ascii.isLower(prev) and std.ascii.isUpper(ch) and std.mem.indexOfScalar(u8, text, ' ') == null;
}

fn nextChar(text: []const u8, i: usize) usize {
    var j = i + 1;
    while (j < text.len and text[j] & 0xc0 == 0x80) j += 1;
    return j;
}

fn trimEnd(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, " ");
}

/// `s` with characters taken from its middle for "…" until it fits.
pub fn elideMiddle(m: anytype, s: []const u8, max_w: i32, buf: *[256]u8) []const u8 {
    const dots = "\u{2026}";
    // Where each character starts.
    var starts: [256]usize = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < starts.len) : (i = nextChar(s, i)) {
        starts[n] = i;
        n += 1;
    }
    var keep = n;
    while (keep > 0) {
        keep -= 1;
        const head = s[0..starts[(keep + 1) / 2]];
        const tail = s[if (keep / 2 == 0) s.len else starts[n - keep / 2]..];
        if (head.len + dots.len + tail.len > buf.len) continue;
        @memcpy(buf[0..head.len], head);
        @memcpy(buf[head.len..][0..dots.len], dots);
        @memcpy(buf[head.len + dots.len ..][0..tail.len], tail);
        const out = buf[0 .. head.len + dots.len + tail.len];
        if (m.width(out) <= max_w) return out;
    }
    @memcpy(buf[0..dots.len], dots);
    return buf[0..dots.len];
}

/// Every byte is 1 wide, "…" too.
const Mono = struct {
    pub fn width(_: Mono, s: []const u8) i32 {
        return @intCast(std.unicode.utf8CountCodepoints(s) catch s.len);
    }
};

fn expectLines(l: Label, want: []const []const u8) !void {
    try std.testing.expectEqual(want.len, l.n);
    for (want, 0..) |w, i| try std.testing.expectEqualStrings(w, l.line(i));
}

test "names wrap at words, punctuation and camelCase, and elide in the middle" {
    const m: Mono = .{};
    try expectLines(wrap(m, "short.txt", 10, 2), &.{"short.txt"});
    // Words, the spaces between lines dropped.
    try expectLines(wrap(m, "my holiday photos", 10, 3), &.{ "my holiday", "photos" });
    // After punctuation, not at a space-less name's every letter.
    try expectLines(wrap(m, "report-final_v2.pdf", 10, 3), &.{ "report-", "final_", "v2.pdf" });
    // Before an opening bracket.
    try expectLines(wrap(m, "song(live).ogg", 8, 3), &.{ "song", "(live).", "ogg" });
    // camelCase only when the name has no spaces.
    try expectLines(wrap(m, "MyLongClassName.zig", 10, 3), &.{ "MyLong", "Class", "Name.zig" });
    // The extension goes with the last word, unless they do not fit.
    try expectLines(wrap(m, "aurora-peaks.jpg", 13, 2), &.{ "aurora-", "peaks.jpg" });
    try expectLines(wrap(m, "a-longpeaks.jpg", 12, 2), &.{ "a-longpeaks.", "jpg" });
    try expectLines(wrap(m, "interviews.pdf", 12, 2), &.{ "interviews.", "pdf" });
    try expectLines(wrap(m, "aB cDefGhijk", 7, 3), &.{ "aB", "cDefGhi", "jk" });
    // A word too long for a line breaks anywhere, by whole characters.
    try expectLines(wrap(m, "ééééééééééé", 4, 3), &.{ "éééé", "éééé", "ééé" });
    // Out of lines: the rest is elided in the middle, keeping its end.
    try expectLines(wrap(m, "a very long name of a document.txt", 12, 2), &.{ "a very long", "name o…t.txt" });
}
