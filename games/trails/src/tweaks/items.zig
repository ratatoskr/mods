//! Item tweaks: spawning them, keeping them and full stacks.

const std = @import("std");
const sdk = @import("wraith_sdk");
const common = @import("common.zig");

const W = sdk.api.wraith;
const sections = common.sections;

/// For game `G`'s types.
pub fn Items(comptime G: type) type {
    return struct {
        const Self = @This();
        const GameStateManager = G.GameStateManager;
        const tables = common.Tables(G);
        /// The Ed8 games keep a list, and their add and take name which
        const listed = G.has(.GameStateManager, .owned);
        /// Cs2's and Cs1's add has no `check_only`
        const tidy_add = G.has(.GameStateManager, .addItemTidy);
        const add_name = if (tidy_add) .addItemTidy else if (listed) .addItemTo else .spawnItem;
        const sub_name = if (listed) .takeItemFrom else .subItem;
        const AddHook = sdk.hooks.Hook(GameStateManager, add_name);
        const SubHook = sdk.hooks.Hook(GameStateManager, sub_name);
        /// Cs4 and Cs3 also take from the save's own list without naming it
        const has_take_owned = G.has(.GameStateManager, .takeItem);
        const TakeOwnedHook = if (has_take_owned) sdk.hooks.Hook(GameStateManager, .takeItem) else void;

        ctx: *sdk.Context = undefined,
        item: u32 = 0,
        sub_item: SubHook = undefined,
        take_owned: TakeOwnedHook = undefined,
        add_item: AddHook = undefined,

        pub fn start(self: *Self, ctx: *sdk.Context) !void {
            self.ctx = ctx;
            try self.add(&.{});
            try ctx.spawn(listItems, .{ self, ctx.io });
            self.sub_item = try sdk.hooks.hook(GameStateManager, sub_name, if (listed) takeDetour else subItemDetour, self);
            const keep: sdk.tweaks.Definition = .{ .id = "keep_items", .title = "Items aren't used up", .section = sections.items };
            if (comptime has_take_owned) {
                self.take_owned = try sdk.hooks.hook(GameStateManager, .takeItem, takeOwnedDetour, self);
                try sdk.tweaks.toggle(ctx, keep, struct {}, self, KeepBoth);
            } else try sdk.tweaks.hook(ctx, keep, &self.sub_item);
            self.add_item = try sdk.hooks.hook(GameStateManager, add_name, if (tidy_add) addTidyDetour else if (listed) addToDetour else addItemDetour, self);
            try sdk.tweaks.hook(ctx, .{ .id = "full_stacks", .title = "Full stacks", .section = sections.items }, &self.add_item);
        }

        fn subItemDetour(_: *Self, hook: SubHook, manager: *GameStateManager, id: u32, quantity: u32) bool {
            // Sepith still gets spent
            if (common.isItem(G, id)) return true;
            return hook.original()(manager, id, quantity);
        }

        fn addItemDetour(_: *Self, hook: AddHook, manager: *GameStateManager, id: u32, quantity: u32) bool {
            const added = hook.original()(manager, id, quantity);
            if (added and common.isItem(G, id)) fillUp(manager, id);
            return added;
        }

        // The Ed8 games', for their lists. Only the save's own, since battles keep lists too. The first
        // argument isn't the save, so it's checked against the save itself
        fn takeDetour(_: *Self, hook: SubHook, this: *GameStateManager, id: u16, count: i32, list: ?*G.ItemList, tidy: bool) void {
            if (ownedList(list) != null and common.isItem(G, id)) return;
            hook.original()(this, id, count, list, tidy);
        }

        fn takeOwnedDetour(_: *Self, hook: TakeOwnedHook, this: *GameStateManager, id: u16, count: u16, tidy: bool) void {
            if (common.isItem(G, id)) return;
            hook.original()(this, id, count, tidy);
        }

        /// Both of Cs4's and Cs3's takes at once.
        const KeepBoth = struct {
            pub fn on(self: *Self, _: anytype) !void {
                try self.sub_item.enable();
                try self.take_owned.enable();
            }
            pub fn off(self: *Self) void {
                self.sub_item.disable() catch {};
                self.take_owned.disable() catch {};
            }
        };

        fn addTidyDetour(_: *Self, hook: AddHook, this: *GameStateManager, id: u16, count: u32, list: ?*G.ItemList, tidy: bool, refresh: bool) void {
            hook.original()(this, id, count, list, tidy, refresh);
            if (common.isItem(G, id)) if (ownedList(list)) |manager| fillUp(manager, id);
        }

        fn addToDetour(_: *Self, hook: AddHook, this: *GameStateManager, id: u16, count: u32, list: ?*G.ItemList, check_only: bool, refresh: bool, unknown: bool) u32 {
            const added = hook.original()(this, id, count, list, check_only, refresh, unknown);
            if (!check_only and common.isItem(G, id)) if (ownedList(list)) |manager| fillUp(manager, id);
            return added;
        }

        /// The save, when `list` is its own inventory rather than a battle's or a shop's.
        fn ownedList(list: anytype) ?*GameStateManager {
            const manager = (GameStateManager.instance() catch return null) orelse return null;
            return if (@intFromPtr(list) == @intFromPtr(&manager.owned)) manager else null;
        }

        /// Back to near the most you can carry, leaving room so more can still be picked up.
        fn fillUp(manager: *GameStateManager, id: u32) void {
            const max = tables.maxOf((tables.items() orelse return).find(id) orelse return);
            const room: u32 = if (max > 101) 21 else if (max > 20) 10 else 0;
            const want = @min(max - room, std.math.maxInt(u16));
            if (comptime listed) {
                const entries: [*]G.ItemEntry = @ptrCast(manager.owned.entries orelse return);
                for (entries[0..common.lenOf(manager.owned)]) |*e| {
                    if (e.id == id) e.count = @intCast(want);
                }
                return;
            }
            if (id >= manager.inventory.len) return;
            const slot = &manager.inventory[id];
            slot.count = @intCast(want);
        }

        fn listItems(self: *Self, io: std.Io) void {
            const items = while (true) {
                if (tables.items()) |found| if (found.count > 0) break found;
                sdk.threads.delay(io, .fromSeconds(1)) catch return;
            };
            var arena: std.heap.ArenaAllocator = .init(self.ctx.allocator);
            defer arena.deinit();
            const choices = arena.allocator().alloc(W.Tweaks.Choice, items.count) catch return;
            var n: usize = 0;
            for (0..items.count) |i| {
                const item = items.at(i) orelse continue;
                choices[n] = .{
                    .value = @floatFromInt(items.idAt(i)),
                    .label = if (item.name) |name| std.mem.span(name) else "?",
                };
                n += 1;
            }
            self.add(choices[0..n]) catch |err| std.log.warn("Couldn't list the items: {t}", .{err});
        }

        fn add(self: *Self, choices: []const W.Tweaks.Choice) !void {
            try self.ctx.wraith.tweaks().addIn(sections.items, .{
                .id = "spawn_item",
                .title = "Spawn item",
                .mode = .action,
                .fields = &.{.{ .name = "item", .type = .u32, .label = "Item", .choices = choices }},
            }, W.Tweaks.Handler.init(self, spawnItemHandler));
        }

        fn spawnItemHandler(self: *Self, event: W.Tweaks.Event) !void {
            switch (event.kind) {
                .changed => if (std.mem.eql(u8, event.field, "item")) {
                    self.item = @intFromFloat(event.value);
                },
                .on => {
                    std.log.info("Spawning item {d}", .{self.item});
                    const manager = try GameStateManager.instanceOrFail();
                    if (comptime tidy_add) {
                        manager.addItemTidy(@intCast(self.item), 1, &manager.owned, false, true);
                    } else if (comptime listed) {
                        _ = manager.addItemTo(@intCast(self.item), 1, &manager.owned, false, true, true);
                    } else _ = manager.spawnItem(self.item, 1);
                },
                else => {},
            }
        }
    };
}
