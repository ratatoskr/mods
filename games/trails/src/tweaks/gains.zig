//! Experience and gourmet points, times a number.

const std = @import("std");
const sdk = @import("wraith_sdk");
const common = @import("common.zig");

const Atomic = sdk.atomic.Value;
const sections = common.sections;

/// For game `G`'s types, each only where what it needs is found.
pub fn Gains(comptime G: type) type {
    return struct {
        const Self = @This();
        const GameStateManager = G.GameStateManager;
        const has_exp = G.has(.ResultMenu, null);
        const has_holo = G.has(.ResultMenu, .calcGetHollowCoreExp);
        const has_recipe = G.has(.GameStateManager, .learnRecipe);
        /// Reverie's and Cs4's, given out at a rate
        const has_award = G.has(.BattleExp, .award);
        const BattleExp = if (has_award) G.BattleExp else void;
        const AwardHook = if (has_award) sdk.hooks.Hook(BattleExp, .award) else void;
        /// Cs3's, a character's before bonuses
        const has_exp_for = G.has(.GameStateManager, .expFor) or G.has(.GameStateManager, .expForLevel);
        /// Cs1's has no `base`
        const exp_for_name = if (G.has(.GameStateManager, .expForLevel)) .expForLevel else .expFor;
        const ExpForHook = if (has_exp_for) sdk.hooks.Hook(GameStateManager, exp_for_name) else void;
        const ResultMenu = if (has_exp) G.ResultMenu else void;
        const ExpHook = if (has_exp) sdk.hooks.Hook(ResultMenu, .calcGetExp) else void;
        const HoloHook = if (has_holo) sdk.hooks.Hook(ResultMenu, .calcGetHollowCoreExp) else void;
        const RecipeHook = if (has_recipe) sdk.hooks.Hook(GameStateManager, .learnRecipe) else void;

        const Times = struct {
            times: u32 = 10,
            pub const fields = .{ .times = .{ .min = 1, .max = 1000, .label = "Times" } };
        };
        const Twice = struct {
            times: u32 = 2,
            pub const fields = .{ .times = .{ .min = 1, .max = 1000, .label = "Times" } };
        };

        exp: if (has_award) AwardHook else if (has_exp_for) ExpForHook else ExpHook = undefined,
        holo: HoloHook = undefined,
        recipe: RecipeHook = undefined,
        exp_times: Atomic(u32) = .init(1),
        holo_times: Atomic(u32) = .init(1),
        recipe_times: Atomic(u32) = .init(1),

        pub fn start(self: *Self, ctx: *sdk.Context) !void {
            if (has_exp or has_award or has_exp_for) {
                self.exp = if (has_award)
                    try sdk.hooks.hook(BattleExp, .award, awardDetour, self)
                else if (has_exp_for)
                    try sdk.hooks.hook(GameStateManager, exp_for_name, if (exp_for_name == .expForLevel) expForLevelDetour else expForDetour, self)
                else
                    try sdk.hooks.hook(ResultMenu, .calcGetExp, expDetour, self);
                try sdk.tweaks.toggle(ctx, .{ .id = "exp_times", .title = "More experience", .section = sections.exp }, Times, self, Multiplier("exp", "exp_times"));
            }
            if (has_holo) {
                self.holo = try sdk.hooks.hook(ResultMenu, .calcGetHollowCoreExp, holoDetour, self);
                try sdk.tweaks.toggle(ctx, .{ .id = "holo_exp_times", .title = "More hollow core experience", .section = sections.exp }, Times, self, Multiplier("holo", "holo_times"));
            }
            if (has_recipe) {
                self.recipe = try sdk.hooks.hook(GameStateManager, .learnRecipe, recipeDetour, self);
                try sdk.tweaks.toggle(ctx, .{ .id = "gourmet_times", .title = "More gourmet points", .section = sections.exp }, Twice, self, Multiplier("recipe", "recipe_times"));
            }
        }

        /// Callbacks for a toggle that sets `times` and turns `hook` on.
        fn Multiplier(comptime hook: []const u8, comptime value: []const u8) type {
            return struct {
                pub fn on(g: *Self, args: anytype) !void {
                    @field(g, value).store(args.times, .release);
                    try @field(g, hook).enable();
                }
                pub fn changed(g: *Self, args: anytype) !void {
                    @field(g, value).store(args.times, .release);
                }
                pub fn off(g: *Self) void {
                    @field(g, hook).disable() catch {};
                }
            };
        }

        fn expDetour(self: *Self, hook: ExpHook, menu: *ResultMenu, chara: usize, label: usize) i32 {
            return common.times(hook.original()(menu, chara, label), self.exp_times.load(.acquire));
        }

        fn awardDetour(self: *Self, hook: AwardHook, battle: *BattleExp, rate: f32) void {
            hook.original()(battle, rate * @as(f32, @floatFromInt(self.exp_times.load(.acquire))));
        }

        fn expForDetour(self: *Self, hook: ExpForHook, manager: *GameStateManager, level: u16, enemies: usize, base: u16) i32 {
            return common.times(hook.original()(manager, level, enemies, base), self.exp_times.load(.acquire));
        }

        fn expForLevelDetour(self: *Self, hook: ExpForHook, manager: *GameStateManager, level: u16, enemies: usize) i32 {
            return common.times(hook.original()(manager, level, enemies), self.exp_times.load(.acquire));
        }

        fn holoDetour(self: *Self, hook: HoloHook, menu: *ResultMenu, chara: usize) i32 {
            return common.times(hook.original()(menu, chara), self.holo_times.load(.acquire));
        }

        fn recipeDetour(self: *Self, hook: RecipeHook, manager: *GameStateManager, recipe: u32) bool {
            const before = manager.gourmet_points;
            const learned = hook.original()(manager, recipe);
            if (learned and manager.gourmet_points > before) {
                const got = manager.gourmet_points - before;
                manager.gourmet_points = before +| got *| self.recipe_times.load(.acquire);
            }
            return learned;
        }
    };
}
