//! Combat tweaks: one-hit kills, no damage, can't die and restoring the party.

const std = @import("std");
const sdk = @import("wraith_sdk");
const common = @import("common.zig");

const Atomic = sdk.atomic.Value;
const sections = common.sections;

/// For game `G`'s types. Restoring needs the save's roster, so it's only where that's found.
pub fn Battle(comptime G: type) type {
    return struct {
        const Self = @This();
        const Status = G.Status;
        const ChangeHook = sdk.hooks.Hook(Status, .change);
        const has_roster = G.has(.GameStateManager, .roster);

        change: ChangeHook = undefined,
        one_hit: Atomic(bool) = .init(false),
        no_damage: Atomic(bool) = .init(false),
        no_dying: Atomic(bool) = .init(false),

        pub fn start(self: *Self, ctx: *sdk.Context) !void {
            self.change = try sdk.hooks.hook(Status, .change, changeDetour, self);
            try sdk.tweaks.toggle(ctx, .{ .id = "one_hit_kills", .title = "One-hit kills", .section = sections.combat }, struct {}, self, Flag("one_hit"));
            try sdk.tweaks.toggle(ctx, .{ .id = "no_damage", .title = "Party takes no damage", .section = sections.combat }, struct {}, self, Flag("no_damage"));
            try sdk.tweaks.toggle(ctx, .{ .id = "cant_die", .title = "Party can't die", .section = sections.combat }, struct {}, self, Flag("no_dying"));
            if (has_roster) try sdk.tweaks.action(ctx, .{ .id = "restore", .title = "Restore HP, EP and CP", .section = sections.combat }, struct {}, self, restore);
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
            for (&manager.roster) |*s| {
                if (s.max_hp <= 0) continue;
                s.hp = s.max_hp;
                s.ep = s.max_ep;
                s.cp = s.max_cp;
            }
        }
    };
}
