const std = @import("std");
const sdk = @import("wraith_sdk");
const Mira = @import("tweaks/money.zig").Mira;
const Items = @import("tweaks/items.zig").Items;
const Gains = @import("tweaks/gains.zig").Gains;
const Battle = @import("tweaks/battle.zig").Battle;
const Field = @import("tweaks/field.zig").Field;
const Party = @import("tweaks/party.zig").Party;
const minigames = @import("tweaks/minigames.zig");

pub const std_options: std.Options = .{ .logFn = sdk.logFn };
pub const panic = sdk.panic;

const log = sdk.log.scoped(.trails_horizon);

/// The game's tweaks and party window. The FDK plugin does the camera, posing, speed, clean shot,
/// Look and ticks on the game's thread.
pub const Plugin = struct {
    ctx: *sdk.Context = undefined,
    mira_tweaks: Mira = .{},
    items_tweaks: Items = .{},
    gains: Gains = .{},
    battle: Battle = .{},
    field: Field = .{},
    party: Party = .{},

    pub fn start(self: *Plugin, ctx: *sdk.Context) !void {
        self.ctx = ctx;
        try self.mira_tweaks.start(ctx);
        // The rest still works without them
        self.items_tweaks.start(ctx) catch |err| log.err("No item tweaks: {t}", .{err});
        self.gains.start(ctx) catch |err| log.err("No experience or gourmet tweaks: {t}", .{err});
        self.battle.start(ctx) catch |err| log.err("No battle tweaks: {t}", .{err});
        self.field.start(ctx) catch |err| log.err("No field tweaks: {t}", .{err});
        minigames.start(ctx) catch |err| log.err("No minigame tweaks: {t}", .{err});
        // Party changes need the game's thread, which the FDK plugin ticks on
        self.party.start(ctx) catch |err| log.err("No Party window: {t}", .{err});
    }

    pub fn stop(self: *Plugin) void {
        self.party.stop();
    }
};

comptime {
    sdk.exportPlugin(Plugin);
}
