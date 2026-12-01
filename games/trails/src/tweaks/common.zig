//! What the tweaks share: their headings, item ids and a few helpers.

const std = @import("std");
const sdk = @import("wraith_sdk");

const W = sdk.api.wraith;

/// Headings in the Tweaks window
pub const sections = struct {
    pub const money = "Money";
    pub const items = "Items";
    pub const exp = "Experience";
    pub const combat = "Combat";
    pub const party = "Party";
    pub const field = "Field";
    pub const fishing = "Fishing";
    pub const garten = "Grim Garten";
    pub const minigames = "Minigames";
    pub const misc = "Misc";
};

/// Item ids past the real items in the FDK games, for Sepith, all of it at once, and G-Tokens. The Ed8
/// games keep Sepith apart, so all theirs are items.
const first_sepith = 0x136;
const last_special = 0x13F;

pub fn isItem(comptime G: type, id: u32) bool {
    if (comptime G.has(.GameStateManager, .owned)) return true;
    return id < first_sepith or id > last_special;
}

/// How many are in one of the Ed8 games' lists. The top bit of `count` isn't part of it.
pub fn lenOf(list: anytype) u32 {
    return list.count & 0x7fffffff;
}

/// A hook a few tweaks share, on while any of them is.
pub fn sync(hook: anytype, any: bool) !void {
    if (any) try hook.enable() else try hook.disable();
}

pub fn times(value: i32, by: u32) i32 {
    const wide = @as(i64, value) * by;
    return @intCast(std.math.clamp(wide, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// The game's tables, for game `G`'s types.
pub fn Tables(comptime G: type) type {
    return struct {
        /// What t_name calls a character, like "Van". Null if it's not there. From a copy of its ids
        /// and names, made again when the table's data moves, since windows ask for a lot every frame.
        pub fn nameOf(chrid: u32) ?[]const u8 {
            if (chrid > std.math.maxInt(u16)) return null;
            names_lock.lock();
            defer names_lock.unlock();
            if (comptime by_list) {
                const manager = (G.GameStateManager.instance() catch return null) orelse return null;
                const list = manager.name_list orelse return null;
                const rows = @intFromPtr(list.rows orelse return null);
                if (rows != names_data or names.items.len == 0) loadRows(rows, list.count & 0x7fffffff, G.GameStateManager.name_stride);
            } else {
                const manager = (G.DataTableManager.instance() catch return null) orelse return null;
                const holder = manager.names orelse return null;
                const table = holder.table orelse return null;
                if (table.data != names_data or names.items.len == 0) loadNames(table);
            }
            const i = std.sort.binarySearch(Name, names.items, @as(u16, @intCast(chrid)), Name.order) orelse return null;
            return names.items[i].text;
        }

        const Name = struct {
            chrid: u16,
            text: []const u8,

            fn order(key: u16, n: Name) std.math.Order {
                return std.math.order(key, n.chrid);
            }

            fn lessThan(_: void, a: Name, b: Name) bool {
                return a.chrid < b.chrid;
            }
        };

        /// The Ed8 games' t_name is a list in the save
        const by_list = G.has(.GameStateManager, .name_list);

        var names_lock: sdk.sync.RwLock = .{};
        var names: std.ArrayList(Name) = .empty;
        /// The table data the copy's of.
        var names_data: usize = 0;

        fn loadNames(table: *const G.NameTable) void {
            const all: [*]const G.TableSection = @ptrCast(table.sections orelse return);
            const s = &all[table.section];
            loadRows(table.data + s.offset, s.count, s.stride);
            names_data = table.data;
        }

        /// The first named row for each id.
        fn loadRows(first: usize, count: usize, stride: usize) void {
            const gpa = std.heap.smp_allocator;
            names.clearRetainingCapacity();
            names_data = first;
            for (0..count) |i| {
                const row: *const G.NameRow = @ptrFromInt(first + i * stride);
                const text = std.mem.span(row.name orelse continue);
                if (text.len == 0) continue;
                names.append(gpa, .{ .chrid = row.chrid, .text = text }) catch return;
            }
            // Stable, so each id's first named row stays first
            std.sort.block(Name, names.items, {}, Name.lessThan);
            var kept: usize = 0;
            for (names.items) |n| {
                if (kept > 0 and names.items[kept - 1].chrid == n.chrid) continue;
                names.items[kept] = n;
                kept += 1;
            }
            names.shrinkRetainingCapacity(kept);
        }

        /// The Ed8 games' items are rows by id in the save, the FDK ones' a table file's section.
        const by_rows = G.has(.GameStateManager, .item_rows);
        pub const Items = if (by_rows) RowItems else TableItems;

        /// t_item's rows, its section's stride apart.
        pub const TableItems = struct {
            first: usize,
            stride: usize,
            count: usize,

            pub fn at(self: TableItems, i: usize) ?*const G.Item {
                return @ptrFromInt(self.first + i * self.stride);
            }

            pub fn idAt(self: TableItems, i: usize) u32 {
                return self.at(i).?.id;
            }

            pub fn find(self: TableItems, id: u32) ?*const G.Item {
                for (0..self.count) |i| if (self.at(i).?.id == id) return self.at(i);
                return null;
            }
        };

        /// The Ed8 games': a row for each id, null where there's no such item.
        pub const RowItems = struct {
            rows: if (by_rows) *const G.ItemRows else void,
            count: usize,

            pub fn at(self: RowItems, i: usize) ?*const G.Item {
                return if (i < self.count) self.rows.rows[i] else null;
            }

            pub fn idAt(_: RowItems, i: usize) u32 {
                return @intCast(i);
            }

            pub fn find(self: RowItems, id: u32) ?*const G.Item {
                return self.at(id);
            }
        };

        /// Every item there is, once the tables are loaded.
        pub fn items() ?Items {
            if (comptime by_rows) {
                const manager = (G.GameStateManager.instance() catch return null) orelse return null;
                const rows = manager.item_rows orelse return null;
                return .{ .rows = rows, .count = @min(rows.rows.len, G.ItemRows.count) };
            }
            const manager = G.DataTableManager.instance() catch return null;
            const table = sdk.salamander.follow(manager, "items.table") orelse return null;
            const all: [*]const G.TableSection = @ptrCast(table.sections orelse return null);
            const s = &all[table.section];
            if (table.data == 0 or s.stride == 0) return null;
            return .{ .first = table.data + s.offset, .stride = s.stride, .count = s.count };
        }

        /// The most of an item you can carry. Cs3 keeps it in a byte.
        pub fn maxOf(item: *const G.Item) u32 {
            if (comptime G.has(.Item, .max_byte)) return item.max_byte;
            return item.max_count;
        }

        /// An item's name, like "Tear Balm". Null if it's not there or has none.
        pub fn itemName(id: u32) ?[]const u8 {
            const item = (items() orelse return null).find(id) orelse return null;
            const text = std.mem.span(item.name orelse return null);
            return if (text.len > 0) text else null;
        }
    };
}

/// Bytes put over the game's code while a tweak's on, at a place found by its signature.
pub const Spot = struct {
    at: anyerror!usize,
    bytes: []const u8,
    /// What has to be there first
    expect: []const u8,
};

/// A tweak that's on while its spots are patched.
pub const Patches = struct {
    list: [4]W.Patch = undefined,
    count: usize = 0,
    allocator: std.mem.Allocator,

    pub fn enable(self: *Patches) !void {
        for (self.list[0..self.count]) |p| try p.enable();
    }

    pub fn disable(self: *Patches) !void {
        for (self.list[0..self.count]) |p| p.disable() catch {};
    }

    fn free(self: *Patches) void {
        self.allocator.destroy(self);
    }
};

/// A tweak that patches every spot while it's on. Fails if one isn't what it should be.
pub fn patchTweak(ctx: *sdk.Context, definition: sdk.tweaks.Definition, spots: []const Spot) !void {
    const self = try ctx.allocator.create(Patches);
    self.* = .{ .allocator = ctx.allocator };
    ctx.configs.add(self, Patches.free) catch |err| {
        ctx.allocator.destroy(self);
        return err;
    };
    const code = ctx.wraith.code();
    for (spots) |s| {
        const at = try s.at;
        self.list[self.count] = try code.patchBytes(at, s.bytes, .{ .size = 0, .expect = s.expect, .disabled = true, .names = &.{} });
        self.count += 1;
    }
    try sdk.tweaks.hook(ctx, definition, self);
}

/// A tweak that always takes the short conditional jump at `at` while it's on.
pub fn jumpTweak(ctx: *sdk.Context, definition: sdk.tweaks.Definition, at: anyerror!usize) !void {
    const where = try at;
    const op = @as(*const u8, @ptrFromInt(where)).*;
    if (op & 0xF0 != 0x70) return error.NotAJump;
    var expect: [2]u8 = undefined;
    _ = std.fmt.bufPrint(&expect, "{X:0>2}", .{op}) catch unreachable;
    try patchTweak(ctx, definition, &.{.{ .at = where, .bytes = &.{0xEB}, .expect = &expect }});
}
