//! The grid icons are laid out on and snap to, and which of its cells
//! icons take. Cells are `cell_w` by `cell_h`, starting `margin` in from
//! the top left. As in Nautilus's keep-aligned desktop and Plasma's folder
//! view, a dropped icon goes to the cell nearest where it was let go, and
//! when that cell is taken, to the next free one in reading order: along
//! its row, then from the left of the rows below.

const std = @import("std");

pub const Cell = struct { col: i32, row: i32 };

pub const Grid = struct {
    cell_w: i32,
    cell_h: i32,
    margin: i32,
    /// Cells across the window: where the search for a free cell wraps.
    cols: i32,
    taken: std.AutoHashMapUnmanaged(Cell, void) = .empty,
    gpa: std.mem.Allocator,

    pub fn deinit(g: *Grid) void {
        g.taken.deinit(g.gpa);
    }

    /// The top left of a cell.
    pub fn at(g: *const Grid, cell: Cell) [2]i32 {
        return .{ g.margin + cell.col * g.cell_w, g.margin + cell.row * g.cell_h };
    }

    /// The cell nearest to an item whose top left is at (x, y): the one
    /// holding the item's centre. Nothing snaps above or left of the first.
    pub fn nearest(g: *const Grid, x: i32, y: i32) Cell {
        return .{
            .col = @max(0, @divFloor(x - g.margin + @divTrunc(g.cell_w, 2), g.cell_w)),
            .row = @max(0, @divFloor(y - g.margin + @divTrunc(g.cell_h, 2), g.cell_h)),
        };
    }

    pub fn take(g: *Grid, cell: Cell) void {
        g.taken.put(g.gpa, cell, {}) catch {};
    }

    /// Takes every cell an item at (x, y) overlaps; one placed off the grid
    /// covers up to four.
    pub fn takeItem(g: *Grid, x: i32, y: i32) void {
        const c0 = @max(0, @divFloor(x - g.margin, g.cell_w));
        const c1 = @divFloor(x - g.margin + g.cell_w - 1, g.cell_w);
        const r0 = @max(0, @divFloor(y - g.margin, g.cell_h));
        const r1 = @divFloor(y - g.margin + g.cell_h - 1, g.cell_h);
        var r = r0;
        while (r <= r1) : (r += 1) {
            var col = c0;
            while (col <= c1) : (col += 1) g.take(.{ .col = col, .row = r });
        }
    }

    /// The first free cell from `from` in reading order. A taken cell
    /// beyond the window's width goes on to the next row.
    pub fn firstFree(g: *const Grid, from: Cell) Cell {
        var width = @max(g.cols, from.col + 1);
        var cell = from;
        while (g.taken.contains(cell)) {
            cell.col += 1;
            if (cell.col >= width) {
                cell.col = 0;
                cell.row += 1;
                width = @max(g.cols, 1);
            }
        }
        return cell;
    }
};

test "snapping rounds to the nearest cell and resolves collisions in reading order" {
    var g: Grid = .{ .cell_w = 100, .cell_h = 80, .margin = 6, .cols = 3, .gpa = std.testing.allocator };
    defer g.deinit();
    // Just short of halfway across rounds back; halfway rounds on.
    try std.testing.expectEqual(Cell{ .col = 1, .row = 0 }, g.nearest(6 + 149, 6 + 39));
    try std.testing.expectEqual(Cell{ .col = 2, .row = 1 }, g.nearest(6 + 150, 6 + 40));
    try std.testing.expectEqual(Cell{ .col = 0, .row = 0 }, g.nearest(-300, -90));
    try std.testing.expectEqual([2]i32{ 206, 86 }, g.at(.{ .col = 2, .row = 1 }));

    // An item off the grid at (56, 46) covers four cells.
    g.takeItem(56, 46);
    for ([_]Cell{ .{ .col = 0, .row = 0 }, .{ .col = 1, .row = 0 }, .{ .col = 0, .row = 1 }, .{ .col = 1, .row = 1 } }) |cell|
        try std.testing.expect(g.taken.contains(cell));
    try std.testing.expectEqual(@as(usize, 4), g.taken.count());
    try std.testing.expectEqual(Cell{ .col = 2, .row = 0 }, g.firstFree(.{ .col = 0, .row = 0 }));
    // A taken last column wraps to the next row's first free cell.
    g.take(.{ .col = 2, .row = 0 });
    g.take(.{ .col = 2, .row = 1 });
    try std.testing.expectEqual(Cell{ .col = 0, .row = 2 }, g.firstFree(.{ .col = 1, .row = 1 }));
    // A taken cell beyond the window's width wraps to the next row, which
    // then wraps at the window's width.
    g.take(.{ .col = 5, .row = 0 });
    try std.testing.expectEqual(Cell{ .col = 0, .row = 2 }, g.firstFree(.{ .col = 5, .row = 0 }));
    try std.testing.expectEqual(Cell{ .col = 4, .row = 3 }, g.firstFree(.{ .col = 4, .row = 3 }));
}
