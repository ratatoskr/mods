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
    pub const misc = "Misc";
};

/// Item ids past the real items, for Sepith, all of it at once, and G-Tokens.
const first_sepith = 0x136;
const last_special = 0x13F;

pub fn isItem(id: u32) bool {
    return id < first_sepith or id > last_special;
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
            const manager = (G.DataTableManager.instance() catch return null) orelse return null;
            const holder = manager.names orelse return null;
            const table = holder.table orelse return null;
            if (table.data != names_data or names.items.len == 0) loadNames(table);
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

        var names_lock: sdk.sync.RwLock = .{};
        var names: std.ArrayList(Name) = .empty;
        /// The table data the copy's of.
        var names_data: usize = 0;

        /// The first named row for each id.
        fn loadNames(table: *const G.NameTable) void {
            const gpa = std.heap.smp_allocator;
            names.clearRetainingCapacity();
            names_data = table.data;
            const all: [*]const G.TableSection = @ptrCast(table.sections orelse return);
            const s = &all[table.section];
            for (0..s.count) |i| {
                const row: *const G.NameRow = @ptrFromInt(table.data + s.offset + i * s.stride);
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

        /// t_item's rows, its section's stride apart.
        pub const Items = struct {
            first: usize,
            stride: usize,
            count: usize,

            pub fn at(self: Items, i: usize) *const G.Item {
                return @ptrFromInt(self.first + i * self.stride);
            }

            pub fn find(self: Items, id: u32) ?*const G.Item {
                for (0..self.count) |i| if (self.at(i).id == id) return self.at(i);
                return null;
            }
        };

        /// Every item there is, once the tables are loaded.
        pub fn items() ?Items {
            const manager = G.DataTableManager.instance() catch return null;
            const table = sdk.salamander.follow(manager, "items.table") orelse return null;
            const all: [*]const G.TableSection = @ptrCast(table.sections orelse return null);
            const s = &all[table.section];
            if (table.data == 0 or s.stride == 0) return null;
            return .{ .first = table.data + s.offset, .stride = s.stride, .count = s.count };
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
    at: sdk.Address,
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
        const at = try s.at.unwrap();
        self.list[self.count] = try code.patchBytes(at, s.bytes, .{ .size = 0, .expect = s.expect, .disabled = true, .names = &.{} });
        self.count += 1;
    }
    try sdk.tweaks.hook(ctx, definition, self);
}
