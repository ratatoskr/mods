//! Money tweaks: free shopping and giving Mira.

const std = @import("std");
const sdk = @import("wraith_sdk");
const common = @import("common.zig");

const sections = common.sections;

/// For game `G`'s types. Kuro spends Mira inline, so it has no free shopping.
pub fn Mira(comptime G: type) type {
    return struct {
        const Self = @This();
        const GameStateManager = G.GameStateManager;
        const has_spend = G.has(.GameStateManager, .spendMira);
        const SpendHook = if (has_spend) sdk.hooks.Hook(GameStateManager, .spendMira) else void;

        const GiveMira = struct {
            amount: u32 = 10000,
            pub const fields = .{ .amount = .{ .min = 1 } };
        };

        spend_mira: SpendHook = undefined,

        pub fn start(self: *Self, ctx: *sdk.Context) !void {
            if (has_spend) {
                self.spend_mira = try sdk.hooks.hook(GameStateManager, .spendMira, spendMiraDetour, self);
                try sdk.tweaks.hook(ctx, .{ .id = "free_shopping", .title = "Free shopping", .section = sections.money }, &self.spend_mira);
            }
            try sdk.tweaks.action(ctx, .{ .id = "give_mira", .title = "Give Mira", .section = sections.money }, GiveMira, self, giveMira);
        }

        fn spendMiraDetour(_: *Self, hook: SpendHook, manager: *GameStateManager, _: u32) u32 {
            return hook.original()(manager, 0);
        }

        fn giveMira(_: *Self, args: GiveMira) !void {
            _ = (try GameStateManager.instanceOrFail()).giveMira(args.amount);
        }
    };
}
