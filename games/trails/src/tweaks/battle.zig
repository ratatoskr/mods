//! Combat tweaks: one-hit kills, no damage, can't die and restoring the party.

const std = @import("std");
const sdk = @import("wraith_sdk");
const common = @import("common.zig");

const Atomic = sdk.atomic.Value;
const sections = common.sections;

/// For game `G`'s types. Restoring needs the save's roster or stats, so it's only where they're found.
pub fn Battle(comptime G: type) type {
    return struct {
        const Self = @This();
        /// The Ed8 games take HP off their fighters themselves, the FDK ones through their Status's change
        const fighters = G.has(.Fighter, .damage);
        const Status = if (fighters) G.Fighter else G.Status;
        const ChangeHook = if (fighters) sdk.hooks.Hook(Status, .damage) else sdk.hooks.Hook(Status, .change);
        const has_roster = G.has(.GameStateManager, .roster);
        /// The Ed8 games', by id
        const has_stats = G.has(.GameStateManager, .stats);

        change: ChangeHook = undefined,
        one_hit: Atomic(bool) = .init(false),
        no_damage: Atomic(bool) = .init(false),
        no_dying: Atomic(bool) = .init(false),

        pub fn start(self: *Self, ctx: *sdk.Context) !void {
            self.change = if (fighters) try sdk.hooks.hook(Status, .damage, damageDetour, self) else try sdk.hooks.hook(Status, .change, changeDetour, self);
            try sdk.tweaks.toggle(ctx, .{ .id = "one_hit_kills", .title = "One-hit kills", .section = sections.combat }, struct {}, self, Flag("one_hit"));
            try sdk.tweaks.toggle(ctx, .{ .id = "no_damage", .title = "Party takes no damage", .section = sections.combat }, struct {}, self, Flag("no_damage"));
            try sdk.tweaks.toggle(ctx, .{ .id = "cant_die", .title = "Party can't die", .section = sections.combat }, struct {}, self, Flag("no_dying"));
            if (has_roster or has_stats) try sdk.tweaks.action(ctx, .{ .id = "restore", .title = "Restore HP, EP and CP", .section = sections.combat }, struct {}, self, restore);
        }

        fn Flag(comptime name: []const u8) type {
            return struct {
                pub fn on(b: *Self, _: anytype) !void {
                    @field(b, name).store(true, .release);
                    try b.syncChange();
                }
                pub fn off(b: *Self) void {
                    @field(b, name).store(false, .release);
                    b.syncChange() catch {};
                }
            };
        }

        fn syncChange(self: *Self) !void {
            try common.sync(&self.change, self.one_hit.load(.acquire) or self.no_damage.load(.acquire) or self.no_dying.load(.acquire));
        }

        fn changeDetour(self: *Self, hook: ChangeHook, status: *Status, kind: u32, value: i32) void {
            var v = value;
            if (kind == Status.add_hp and v < 0) {
                if (isParty(status)) {
                    if (self.no_damage.load(.acquire)) v = 0;
                    // Down to 1, but no further
                    if (self.no_dying.load(.acquire) and @as(i64, status.hp) + v < 1) v = @min(0, 1 - status.hp);
                } else if (self.one_hit.load(.acquire)) v = -9_999_999;
            } else if (comptime G.has(.Status, .set_hp)) if (kind == Status.set_hp and v < status.hp) {
                // The same, as the HP it's left with
                if (isParty(status)) {
                    if (self.no_damage.load(.acquire)) v = status.hp;
                    if (self.no_dying.load(.acquire) and v < 1) v = @min(1, status.hp);
                } else if (self.one_hit.load(.acquire)) v = 0;
            };
            hook.original()(status, kind, v);
        }

        fn damageDetour(self: *Self, hook: ChangeHook, fighter: *Status, amount: i32) u64 {
            var v = amount;
            if (v > 0) {
                if (fighter.flags & Status.enemy == 0) {
                    if (self.no_damage.load(.acquire)) v = 0;
                    // Down to 1, but no further
                    if (self.no_dying.load(.acquire) and @as(i64, fighter.hp) - v < 1) v = @max(0, fighter.hp - 1);
                } else if (self.one_hit.load(.acquire)) v = 9_999_999;
            }
            return hook.original()(fighter, v);
        }

        /// By its side, or where there's none, like Sky 2nd's, which fights on the save's own records,
        /// by being one of those.
        fn isParty(status: *const Status) bool {
            if (comptime G.has(.Status, .side)) return status.side == Status.party;
            const manager = (G.GameStateManager.instance() catch return false) orelse return false;
            const at = @intFromPtr(status);
            const first = @intFromPtr(&manager.roster);
            return at >= first and at < first + @sizeOf(@TypeOf(manager.roster));
        }

        fn restore(_: *Self, _: anytype) !void {
            const manager = try G.GameStateManager.instanceOrFail();
            if (comptime has_stats) {
                const all: [*]G.CharStats = @ptrCast(&manager.stats);
                for (all[0..G.GameStateManager.stat_count]) |*s| {
                    if (s.max_hp == 0) continue;
                    s.hp = s.max_hp;
                    s.ep = s.max_ep;
                    s.cp = s.max_cp;
                }
                return;
            }
            for (&manager.roster) |*s| {
                if (s.max_hp <= 0) continue;
                s.hp = s.max_hp;
                s.ep = s.max_ep;
                s.cp = s.max_cp;
            }
        }
    };
}
