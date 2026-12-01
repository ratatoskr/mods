//! Game speed through the world's speed, which the scene's time step eases into its times, so the
//! UI's time keeps going.

const std = @import("std");
const sdk = @import("wraith_sdk");

/// The slowest ours goes short of 0, in case anything divides by it.
const min_factor = 1e-7;

pub fn Speed(comptime G: type) type {
    return struct {
        const Self = @This();
        const Scene = G.Scene;
        const StepHook = sdk.hooks.FnHook(Scene.Fns.step);
        /// Ys IX's says whether the game's paused, Ys VIII's doesn't
        const told_paused = @typeInfo(Scene.Fns.step).@"fn".param_types.len == 2;

        /// On the game's speed. Gets 1 as it's lost or let go.
        lease: ?sdk.Lease = null,
        /// Ours, as f32 bits, from Wraith on any thread.
        ours: sdk.atomic.Value(u32) = .init(@bitCast(@as(f32, 1))),
        step: StepHook = undefined,
        /// Wraith's ticks, which the time step drives so plugins' `onTick` runs on the game's thread.
        ticks: ?sdk.Lease = null,
        /// What takes the scene's times back to the game's own pace, without ours. Game thread.
        own_pace: f32 = 1,
        /// Runs after each step, on the game's thread.
        after_step: ?AfterStep = null,

        pub const AfterStep = struct {
            ctx: *anyopaque,
            run: *const fn (ctx: *anyopaque, scene: *Scene) void,
        };

        pub fn start(self: *Self, game: sdk.api.wraith.Game) !void {
            self.step = try sdk.hooks.createFnWith(Scene.Fns.step, try Scene.addresses.step(), if (told_paused) stepPaused else stepAlone, self, .{ .enabled = true });
            self.lease = .{ .object = try game.claimSpeed(.init(self, changed), null) };
        }

        pub fn stop(self: *Self) void {
            if (self.ticks) |t| t.release();
        }

        fn changed(self: *Self, speed: f64) bool {
            self.ours.store(@bitCast(@as(f32, @floatCast(speed))), .release);
            return true;
        }

        /// Ours, never quite 0. Any thread.
        pub fn factor(self: *const Self) f32 {
            return @max(@as(f32, @bitCast(self.ours.load(.acquire))), min_factor);
        }

        /// For what keeps going while the world's slowed, like the player's camera: its times times
        /// this. Game thread.
        pub fn ownPace(self: *const Self) f32 {
            return self.own_pace;
        }

        fn stepPaused(self: *Self, hook: StepHook, scene: *Scene, paused: bool) void {
            self.stepWith(hook, scene, .{paused});
        }

        fn stepAlone(self: *Self, hook: StepHook, scene: *Scene) void {
            self.stepWith(hook, scene, .{});
        }

        /// Ours on the world's speed for the step, then the game's back, unless it set its own.
        fn stepWith(self: *Self, hook: StepHook, scene: *Scene, args: anytype) void {
            if (self.ticks != null) sdk.threads.tick();
            const own = scene.speed;
            const f = self.factor();
            const with = own * f;
            scene.speed = with;
            defer if (scene.speed == with) {
                scene.speed = own;
            };
            @call(.auto, hook.original(), .{scene} ++ args);
            self.own_pace = ownPaceOf(scene.real_time, scene.time, own, f);
            if (self.after_step) |a| a.run(a.ctx, scene);
        }
    };
}

/// Its time is its real time at its own speed, eased the same way, so the ratio holds even nearly
/// stopped, where taking ours back out wouldn't.
fn ownPaceOf(real_time: f32, time: f32, own: f32, factor: f32) f32 {
    if (factor == 1 or !(time > 0)) return 1;
    return real_time * own / time;
}

test "own pace undoes ours, even nearly stopped" {
    try std.testing.expectApproxEqRel(@as(f32, 4), ownPaceOf(0.2, 0.05, 1, 0.25), 1e-6);
    try std.testing.expectApproxEqRel(@as(f32, 1e7), ownPaceOf(0.2, 0.2e-7, 1, 1e-7), 1e-5);
    try std.testing.expectEqual(@as(f32, 1), ownPaceOf(0.2, 0.2, 1, 1));
}
