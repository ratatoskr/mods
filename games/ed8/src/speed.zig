//! Game speed through the script speed the world's updates use, so the camera and menus keep going.

const std = @import("std");
const sdk = @import("wraith_sdk");

/// The slowest ours goes short of 0, in case anything divides by it.
const min_factor = 1e-7;

pub fn Speed(comptime G: type) type {
    return struct {
        const Self = @This();
        const Game = G.Game;
        const UpdateHook = sdk.hooks.FnHook(Game.Fns.update);

        /// On the game's speed. Gets 1 as it's lost or let go.
        lease: ?sdk.Lease = null,
        /// Ours, as f32 bits, from Wraith on any thread.
        ours: sdk.atomic.Value(u32) = .init(@bitCast(@as(f32, 1))),
        update: UpdateHook = undefined,
        /// Wraith's ticks, which the game's update drives so plugins' `onTick` runs on its thread.
        ticks: ?sdk.Lease = null,
        /// In the game's update. Game thread.
        updating: bool = false,
        is_hooked: bool = false,
        /// The game's updates so far. Game thread writes.
        updates: sdk.atomic.Value(u64) = .init(0),

        pub fn start(self: *Self, game: sdk.api.wraith.Game) !void {
            self.update = try sdk.hooks.createFnWith(Game.Fns.update, try Game.addresses.update(), updateDetour, self, .{ .enabled = true });
            self.is_hooked = true;
            self.lease = .{ .object = try game.claimSpeed(.init(self, changed), null) };
        }

        pub fn stop(self: *Self) void {
            if (self.ticks) |t| t.release();
        }

        fn changed(self: *Self, speed: f64) bool {
            self.ours.store(@bitCast(@as(f32, @floatCast(speed))), .release);
            return true;
        }

        /// Whether it knows when the update runs.
        pub fn hooked(self: *const Self) bool {
            return self.is_hooked;
        }

        /// The game's updates so far. Any thread.
        pub fn frames(self: *const Self) u64 {
            return self.updates.load(.acquire);
        }

        /// Whether the game's update is running. Game thread.
        pub fn inUpdate(self: *const Self) bool {
            return self.updating;
        }

        /// Ours, never quite 0. Any thread.
        pub fn factor(self: *const Self) f32 {
            return @max(@as(f32, @bitCast(self.ours.load(.acquire))), min_factor);
        }

        /// Ours on the game's speed for the update, then the game's back, unless a script set its own.
        fn updateDetour(self: *Self, hook: UpdateHook, game: *Game, dt: f32) i32 {
            if (self.ticks != null) sdk.threads.tick();
            const own = game.speed;
            const with = own * self.factor();
            game.speed = with;
            defer if (game.speed == with) {
                game.speed = own;
            };
            _ = self.updates.fetchAdd(1, .acq_rel);
            self.updating = true;
            defer self.updating = false;
            return hook.original()(game, dt);
        }
    };
}
