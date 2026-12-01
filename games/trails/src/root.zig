//! Trails tweaks over the `Trails` family's games, the FDK ones and the Ed8 ones. Each tweak's only
//! where its game has what it needs.

const std = @import("std");
const sdk = @import("wraith_sdk");
const schema = @import("schema");
const Mira = @import("tweaks/money.zig").Mira;
const Items = @import("tweaks/items.zig").Items;
const Gains = @import("tweaks/gains.zig").Gains;
const Battle = @import("tweaks/battle.zig").Battle;
const Field = @import("tweaks/field.zig").Field;
const Party = @import("tweaks/party.zig").Party;
const Minigames = @import("tweaks/minigames.zig").Minigames;
const StandIns = @import("tweaks/standins.zig").StandIns;

pub const std_options: std.Options = .{ .logFn = sdk.logFn };
pub const panic = sdk.panic;

const log = sdk.log.scoped(.trails);

/// The tweaks and party window for game `G`'s types, each only where what it needs is found.
fn Parts(comptime G: type) type {
    return struct {
        const Self = @This();
        const has_battle = (G.has(.Status, .change) and (G.has(.Status, .side) or G.has(.GameStateManager, .roster))) or G.has(.Fighter, .damage);
        const has_field = G.has(.FieldSymbol, .update) or G.has(.FieldSymbol, .updateSenses) or G.has(.FioSneaking, null) or G.has(.Patches, .noticed);
        const has_party = G.has(.Party, null) or G.has(.GameStateManager, .lineup);
        /// The FDK games' inventory by id, or the Ed8 games' list
        const has_items = G.has(.GameStateManager, .inventory) or G.has(.GameStateManager, .owned);
        const has_stand_ins = G.has(.ResourceCache, .texture) and G.has(.DataTableManager, .chr_data) and G.has(.GameHeap, .alloc) and has_party;

        mira: Mira(G) = .{},
        items: if (has_items) Items(G) else void = if (has_items) .{} else {},
        gains: Gains(G) = .{},
        battle: if (has_battle) Battle(G) else void = if (has_battle) .{} else {},
        field: if (has_field) Field(G) else void = if (has_field) .{} else {},
        party: if (has_party) Party(G) else void = if (has_party) .{} else {},
        minigames: Minigames(G) = .{},
        stand_ins: if (has_stand_ins) StandIns(G) else void = if (has_stand_ins) .{} else {},

        pub fn start(self: *Self, ctx: *sdk.Context) !void {
            try self.mira.start(ctx);
            // The rest still works without them
            if (has_items) self.items.start(ctx) catch |err| log.err("No item tweaks: {t}", .{err});
            self.gains.start(ctx) catch |err| log.err("No experience or gourmet tweaks: {t}", .{err});
            if (has_battle) self.battle.start(ctx) catch |err| log.err("No battle tweaks: {t}", .{err});
            if (has_field) self.field.start(ctx) catch |err| log.err("No field tweaks: {t}", .{err});
            self.minigames.start(ctx) catch |err| log.err("No minigame tweaks: {t}", .{err});
            // Party changes need the game's thread, which the FDK and Ed8 plugins tick on
            if (has_party) self.party.start(ctx) catch |err| log.err("No Party window: {t}", .{err});
            if (has_stand_ins) self.stand_ins.start() catch |err| log.err("No stand-ins for characters without data: {t}", .{err});
        }

        pub fn stop(self: *Self) void {
            if (has_party) self.party.stop();
            if (has_stand_ins) self.stand_ins.stop();
        }
    };
}

pub const Plugin = sdk.MultiGame(schema.Trails, Parts);

comptime {
    sdk.exportPlugin(Plugin);
}
