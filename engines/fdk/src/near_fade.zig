//! Characters fade near the camera and back in over the world's time, so they get the camera's pace
//! while slowed, and Lens can stop it. Mid hooks, since detours could clobber the game's registers.

const std = @import("std");
const sdk = @import("wraith_sdk");

const log = sdk.log.scoped(.fdk);

/// `Speed` is the game's `speed.Speed`, for Wraith's share of the time.
pub fn NearFade(comptime G: type, comptime Speed: type) type {
    if (!@hasDecl(G, "Chara") or !@hasField(G.Chara, "near_fade")) return struct {
        speed: *const Speed,
        never: std.atomic.Value(bool) = .init(false),
        pub fn start(_: *@This()) void {}
        pub fn canKeep(_: *const @This()) bool {
            return false;
        }
    };
    return struct {
        const Self = @This();
        const Chara = G.Chara;

        speed: *const Speed,
        /// Keeps characters from fading. Any thread.
        never: std.atomic.Value(bool) = .init(false),
        update: ?sdk.hooks.MidHook = null,
        set: ?sdk.hooks.MidHook = null,

        /// The character `updateNearFade` is on, for `nearFadeSet` further in.
        threadlocal var fading: ?*Chara = null;

        pub fn start(self: *Self) void {
            self.update = hook(Chara.addresses.updateNearFade, onUpdate, self) catch |err| blk: {
                log.warn("Characters the camera gets too close to stay faded while paused: {t}", .{err});
                break :blk null;
            };
            if (self.update == null) return;
            self.set = hook(Chara.addresses.nearFadeSet, onSet, self) catch |err| blk: {
                log.warn("No keeping characters from fading near the camera: {t}", .{err});
                break :blk null;
            };
        }

        pub fn canKeep(self: *const Self) bool {
            return self.set != null;
        }

        fn hook(comptime address: anytype, comptime callback: anytype, self: *Self) !sdk.hooks.MidHook {
            return sdk.hooks.createMidWith(try address(), callback, self, .{ .enabled = true });
        }

        /// At its start: the character in rcx, `dt` in xmm1, which always has ours to take out.
        fn onUpdate(cpu: *sdk.hooks.CpuContext, self: *Self) void {
            fading = @ptrFromInt(cpu.rcx);
            cpu.xmm1.setScalarF32(cpu.xmm1.scalarF32() / self.speed.appliedFactor());
        }

        fn onSet(_: *sdk.hooks.CpuContext, self: *Self) void {
            if (!self.never.load(.acquire)) return;
            const chara = fading orelse return;
            chara.near_fade = 1;
        }
    };
}
