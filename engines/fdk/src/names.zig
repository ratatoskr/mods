//! Characters' names, from the game's name table, t_name.tbl, by chrid. For any game's types, `G`:
//! one whose table the game looks up itself, like Ys X's, or one it's read straight from.

const std = @import("std");

/// Like "Van". Null till the tables are loaded, or for one without a name.
pub fn nameOf(comptime G: type, chrid: u32) ?[]const u8 {
    const text = std.mem.span((if (@hasDecl(G, "Game")) looked(G, chrid) else read(G, chrid)) orelse return null);
    return if (text.len > 0) text else null;
}

fn looked(comptime G: type, chrid: u32) ?[*:0]const u8 {
    const game = (G.Game.instance() catch return null) orelse return null;
    const table: *G.NameTable = @ptrCast(&game.name_table);
    const row = table.find(chrid) orelse return null;
    return row.name;
}

fn read(comptime G: type, chrid: u32) ?[*:0]const u8 {
    const manager = (G.DataTableManager.instance() catch return null) orelse return null;
    const holder = manager.names orelse return null;
    const table = holder.table orelse return null;
    const all: [*]const G.TableSection = @ptrCast(table.sections orelse return null);
    const s = &all[table.section];
    for (0..s.count) |i| {
        const row: *const G.NameRow = @ptrFromInt(table.data + s.offset + i * s.stride);
        if (row.chrid == chrid) return row.name;
    }
    return null;
}
