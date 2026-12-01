//! Game speed for a world locked to frames, like Nayuta's: each of the game's steps runs as many
//! times as ours has built up, so none while paused and more than once when fast. The steps run the
//! menus and camera too, so while none do, `while_paused` keeps the free camera going. The draw only
//! has what a step placed, so the objects are placed again as they are.

const std = @import("std");
const sdk = @import("wraith_sdk");

/// The most steps one of the game's runs, however fast ours is, so a frame can't stall.
const max_steps = 8;

/// What runs in place of the game's step while none is owed. Game thread.
pub const Paused = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque) void,
};

pub fn Steps(comptime G: type) type {
    return struct {
        const Self = @This();
        const Game = G.Game;
        const TickHook = sdk.hooks.FnHook(Game.Fns.tick);

        /// On the game's speed. Gets 1 as it's lost or let go.
        lease: ?sdk.Lease = null,
        /// Ours, as f32 bits, from Wraith on any thread.
        ours: sdk.atomic.Value(u32) = .init(@bitCast(@as(f32, 1))),
        tick: TickHook = undefined,
        /// Wraith's ticks, which the game's frames drive so plugins' `onTick` runs on its thread.
        ticks: ?sdk.Lease = null,
        while_paused: ?Paused = null,
        /// Steps ours owes the game, short of a whole one. Game thread.
        owed: f32 = 0,
        /// Whether a step's run yet this frame. Game thread.
        ran: bool = false,

        pub fn start(self: *Self, game: sdk.api.wraith.Game) !void {
            _ = try G.Field.addresses.placeObjects();
            self.tick = try sdk.hooks.createFnWith(Game.Fns.tick, try Game.addresses.tick(), onTick, self, .{ .enabled = true });
            self.lease = .{ .object = try game.claimSpeed(.init(self, changed), null) };
        }

        pub fn stop(self: *Self) void {
            if (self.ticks) |t| t.release();
        }

        fn changed(self: *Self, speed: f64) bool {
            self.ours.store(@bitCast(@as(f32, @floatCast(speed))), .release);
            return true;
        }

        /// One of the frame's steps, at ours: none, it or more.
        fn onTick(self: *Self, hook: TickHook, game: *Game, last: i32, first: i32) bool {
            if (first != 0) {
                if (self.ticks != null) sdk.threads.tick();
                self.ran = false;
            }
            const ours: f32 = @bitCast(self.ours.load(.acquire));
            self.owed += @max(ours, 0);
            const whole = @floor(self.owed);
            self.owed -= whole;
            const steps: u32 = @intFromFloat(@min(whole, max_steps));
            if (steps == 0) {
                // The frame counted it, but it's not taken
                game.steps -%= 1;
                if (self.while_paused) |p| p.run(p.ctx);
                if (G.Field.instance() catch null) |field| _ = field.placeObjects();
                return true;
            }
            var i: u32 = 0;
            while (i < steps) : (i += 1) {
                // The frame counted the first, as it would each of its own
                if (i > 0) game.steps +%= 1;
                const on = hook.original()(game, if (i + 1 == steps) last else 0, if (self.ran) 0 else 1);
                self.ran = true;
                if (!on) return false;
            }
            return true;
        }
    };
}
