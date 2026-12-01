//! Field tweaks: enemies that don't notice you, tailing without being seen, and Fio not getting hit by lasers.

const std = @import("std");
const sdk = @import("wraith_sdk");
const common = @import("common.zig");

const sections = common.sections;

/// For game `G`'s types, each tweak only where what it needs is found. Tailing is Kai's.
pub fn Field(comptime G: type) type {
    return struct {
        const Self = @This();
        const has_stealth = G.has(.FieldSymbol, .update) or G.has(.FieldSymbol, .updateSenses);
        const has_laser = G.has(.FioSneaking, null);
        /// The Ed8 games' are patches over their field AI and touching enemies
        const ed8 = G.has(.Patches, .noticed);
        /// Kuro2 updates a symbol's senses on their own, given the frame's time
        const senses_only = has_stealth and G.has(.FieldSymbol, .updateSenses);
        const update_name = if (senses_only) .updateSenses else .update;
        const FieldSymbol = if (has_stealth) G.FieldSymbol else void;
        const FioSneaking = if (has_laser) G.FioSneaking else void;
        const UpdateHook = if (has_stealth) sdk.hooks.Hook(FieldSymbol, update_name) else void;
        const LaserHook = if (has_laser) sdk.hooks.Hook(FioSneaking, .laserHit) else void;

        const noticed = G.SymbolSense.noticed;
        const wary = G.SymbolSense.wary;

        update: UpdateHook = undefined,
        laser: LaserHook = undefined,

        pub fn start(self: *Self, ctx: *sdk.Context) !void {
            // The signatures are read at compile time
            @setEvalBranchQuota(10_000);
            if (has_stealth) {
                self.update = try sdk.hooks.hook(FieldSymbol, update_name, if (senses_only) sensesDetour else updateDetour, self);
                try sdk.tweaks.hook(ctx, .{ .id = "stealth", .title = "Enemies don't notice you", .section = sections.field }, &self.update);
            }
            if (has_stealth and !senses_only) {
                const text = try sdk.Module.main().text();
                // The tail's flag for being seen goes up only past the gauge, and the gauge doesn't fill
                try common.patchTweak(ctx, .{ .id = "tailing_stealth", .title = "Tailing without being seen", .section = sections.field }, &.{
                    .{ .at = text.scan("tailing: seen", "76 ?? 48 C7 87 ?? ?? ?? ?? ?? ?? ?? ?? 41 0F 28 F2").unwrap(), .bytes = &.{0xEB}, .expect = "76" },
                    .{ .at = text.scan("tailing: gauge", "F3 0F 5F FE 0F 28 B4 24 ?? ?? ?? ?? F3 0F 11 BF").unwrap(), .bytes = &.{ 0xEB, 0x02 }, .expect = "F3 0F 5F FE" },
                });
            }
            if (ed8) {
                try common.jumpTweak(ctx, .{ .id = "stealth", .title = "Enemies don't notice you", .section = sections.field }, G.Patches.addresses.noticed());
                try common.jumpTweak(ctx, .{ .id = "no_encounters", .title = "Touching enemies doesn't start a battle", .section = sections.field }, G.Patches.addresses.touched());
            }
            if (has_laser) {
                self.laser = try sdk.hooks.hook(FioSneaking, .laserHit, laserDetour, self);
                try sdk.tweaks.hook(ctx, .{ .id = "fio_lasers", .title = "Fio doesn't get hit by lasers", .section = sections.field }, &self.laser);
            }
        }

        /// Takes back noticing the party, which it does at the end.
        fn updateDetour(_: *Self, hook: UpdateHook, symbol: *FieldSymbol) void {
            const was = before(symbol);
            hook.original()(symbol);
            takeBack(symbol, was);
        }

        fn sensesDetour(_: *Self, hook: UpdateHook, symbol: *FieldSymbol, dt: f32) void {
            const was = before(symbol);
            hook.original()(symbol, dt);
            takeBack(symbol, was);
        }

        const Before = struct { sense: ?*G.SymbolSense, state: u32 };

        fn before(symbol: *FieldSymbol) Before {
            const s = senseOf(symbol);
            return .{ .sense = s, .state = if (s) |x| x.state else 0 };
        }

        /// Unless it was already, so turning it on mid-chase doesn't stop it partway.
        fn takeBack(symbol: *FieldSymbol, was: Before) void {
            const after = senseOf(symbol) orelse return;
            if (engaged(after.state) and (after != was.sense or !engaged(was.state))) after.state = wary;
        }

        fn engaged(state: u32) bool {
            if (state == noticed) return true;
            if (comptime G.has(.SymbolSense, .first_chase)) return state >= G.SymbolSense.first_chase and state <= G.SymbolSense.last_chase;
            return false;
        }

        fn senseOf(symbol: *FieldSymbol) ?*G.SymbolSense {
            const i = symbol.sense;
            if (i < 0 or i >= symbol.senses.len) return null;
            return &symbol.senses[@intCast(i)];
        }

        fn laserDetour(_: *Self, _: LaserHook, _: *FioSneaking) void {}
    };
}
