//! Game speed through the world's time dilation, which Wraith asks for ahead of hooking the clocks.
//! Only the world slows down or speeds up, the UI and the camera manager carry on. 0 pauses the
//! world the engine's own way, as the local player, so nothing in it moves however long it's held.
//! A paused world skips the player's camera unless the controller's told to keep going, so it's
//! told to while ours is the pause, which keeps the free camera and posing working. Games set the
//! dilation themselves too, for slow motion, so what the game sets is kept and ours goes on top.

const std = @import("std");
const sdk = @import("wraith_sdk");

const World = @import("ue/World.zig");

const log = sdk.log.scoped(.unreal);

/// Within what `AWorldSettings` takes by default.
const min_dilation = 0.0001;
const max_dilation = 20;

pub const Speed = struct {
    /// On the game's speed. Gets 1 as it's lost or let go.
    lease: ?sdk.Lease = null,
    world: ?*const World = null,
    /// Ours, as f64 bits, from Wraith on any thread.
    ours: sdk.atomic.Value(u64) = .init(@bitCast(@as(f64, 1))),
    /// Game thread only from here.
    settings: usize = 0,
    /// What the game has, under ours.
    game: f32 = 1,
    /// What we last wrote, to tell when the game changes it.
    written: ?f32 = null,
    /// The player state we paused with, if it's ours.
    paused_with: usize = 0,
    /// The controller we kept ticking through our pause, and whether it was already.
    kept: usize = 0,
    /// Its slot in the object array, to tell it's still there without reading it.
    kept_slot: u32 = 0,
    kept_was: bool = false,
    /// Whether it holds the lease on the game's speed, from Wraith on any thread.
    held: sdk.atomic.Value(bool) = .init(false),
    /// Lost or got since the game thread last looked.
    let_go: sdk.atomic.Value(bool) = .init(false),
    regained: sdk.atomic.Value(bool) = .init(false),

    pub fn start(self: *Speed, world: *const World, game: sdk.api.wraith.Game) void {
        self.world = world;
        self.lease = if (game.claimSpeed(.init(self, changed), .init(self, leaseChanged))) |l| .{ .object = l } else |_| null;
    }

    /// Puts the game's own back. Game thread only, where the world's read plainly.
    pub fn leave(self: *Speed) void {
        const world = self.world orelse return;
        self.ours.store(@bitCast(@as(f64, 1)), .release);
        self.unkeep(world);
        defer self.settings = 0;
        if (self.settings == 0) return;
        if (world.settings() != self.settings) return log.debug("The world's changed since the game's speed was set, so there's nothing to put back", .{});
        const mem = world.ue.mem;
        if (self.written != null) mem.setLive(f32, self.settings + world.off.time_dilation, self.game);
        self.unpause();
    }

    /// Takes our pause off, if it's still ours.
    fn unpause(self: *Speed) void {
        const world = self.world orelse return;
        if (self.paused_with == 0 or self.settings == 0) return;
        defer self.paused_with = 0;
        const at = self.settings + world.off.pauser;
        // Read checked, since this can be off the game thread with the world gone
        if (world.ue.mem.read(usize, at) != self.paused_with) return;
        _ = world.ue.mem.write(usize, at, 0);
    }

    /// Once nothing ticks. The game's own is only put back by `leave`, on the game thread.
    pub fn stop(self: *Speed) void {
        self.ours.store(@bitCast(@as(f64, 1)), .release);
        if (self.settings == 0 and self.kept == 0) return;
        // A paused game can't be unpaused from inside, so ours comes off whatever thread this is
        self.unpause();
        log.warn("The game thread didn't come round, so the game's speed is left as it was, though not paused", .{});
    }

    /// From Wraith on any thread, as the lease on the game's speed comes or goes. Without it, the
    /// game's own dilation goes back on the game thread, and it's left be.
    fn leaseChanged(self: *Speed, held: bool) void {
        self.held.store(held, .release);
        if (held) self.regained.store(true, .release) else self.let_go.store(true, .release);
    }

    fn changed(self: *Speed, speed: f64) bool {
        self.ours.store(@bitCast(speed), .release);
        return true;
    }

    /// Game thread, once a tick. Each level load brings new world settings, so it checks.
    pub fn apply(self: *Speed) void {
        if (!self.held.load(.acquire)) {
            if (self.let_go.swap(false, .acq_rel)) self.leave();
            return;
        }
        // What the game has now, which it may have changed meanwhile, goes under ours
        if (self.regained.swap(false, .acq_rel)) self.settings = 0;
        const world = self.world orelse return;
        const mem = world.ue.mem;
        const settings = world.settings() orelse return;
        if (settings != self.settings) {
            self.settings = settings;
            self.written = null;
            self.paused_with = 0;
        }
        const dilation_at = settings + world.off.time_dilation;
        const now = mem.live(f32, dilation_at);
        // Not what we left, so the game's set its own
        if (self.written == null or now != self.written.?) self.game = now;
        const ours: f64 = @bitCast(self.ours.load(.acquire));

        const want = if (ours == 0) self.game else dilated(self.game, ours);
        if (want != now) mem.setLive(f32, dilation_at, want);
        self.written = want;

        const pauser_at = settings + world.off.pauser;
        const pauser = mem.live(usize, pauser_at);
        if (ours == 0) {
            if (pauser == 0) if (world.playerState()) |ps| {
                mem.setLive(usize, pauser_at, ps);
                self.paused_with = ps;
            };
            self.keep(world);
        } else {
            if (self.paused_with != 0) {
                if (pauser == self.paused_with) mem.setLive(usize, pauser_at, 0);
                self.paused_with = 0;
            }
            self.unkeep(world);
        }
    }

    /// Keeps the player's controller, and with it the camera, going through the pause. A new
    /// controller, like after a level load, gets it too.
    fn keep(self: *Speed, world: *const World) void {
        const bit = world.off.full_tick_when_paused orelse return;
        const controller = world.playerController() orelse return;
        if (controller == self.kept) return;
        self.unkeep(world);
        self.kept_was = world.setBit(controller, bit, true);
        self.kept = controller;
        self.kept_slot = world.ue.objects.slotOf(controller);
    }

    fn unkeep(self: *Speed, world: *const World) void {
        if (self.kept == 0) return;
        defer self.kept = 0;
        const bit = world.off.full_tick_when_paused orelse return;
        if (!world.ue.objects.isAt(self.kept, self.kept_slot)) return;
        _ = world.setBit(self.kept, bit, self.kept_was);
    }
};

fn dilated(game: f32, ours: f64) f32 {
    if (std.math.isNan(game)) return game;
    return @floatCast(std.math.clamp(@as(f64, game) * ours, min_dilation, max_dilation));
}

test "ours goes on top of the game's, within what Unreal takes" {
    const testing = std.testing;
    try testing.expectEqual(2, dilated(1, 2));
    try testing.expectEqual(0.25, dilated(0.5, 0.5));
    try testing.expectEqual(max_dilation, dilated(4, 50));
    try testing.expectApproxEqAbs(min_dilation, dilated(1, 0.00001), 1e-9);
}
