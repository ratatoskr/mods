//! Game speed through Unity's `Time.timeScale`, which Wraith asks for ahead of hooking the clocks.
//! Only gameplay changes: UI, audio and anything on unscaled time carry on as they are, and 0 is a
//! clean pause. Games set the time scale themselves too, for pause menus, slow motion and hit-stop,
//! so what the game asks for is kept and ours goes on top. Reading it back gives the game its own,
//! so scripts that save and restore it don't stack ours up.

const std = @import("std");
const sdk = @import("wraith_sdk");
const engine_ = @import("engine.zig");

const W = sdk.api.wraith;
const log = sdk.log.scoped(.unity);

/// Unity's getter and setter, which take the pending-exception flag from Unity 7.
fn Calls(comptime injected: bool) type {
    return struct {
        const Set = if (injected) fn (f32, *u8) callconv(.c) void else fn (f32) callconv(.c) void;
        const Get = if (injected) fn (*u8) callconv(.c) f32 else fn () callconv(.c) f32;
        const SetHook = sdk.hooks.FnHook(Set);
        const GetHook = sdk.hooks.FnHook(Get);

        set: SetHook,
        get: GetHook,

        fn callSet(f: *const Set, value: f32) void {
            var pending: u8 = 0;
            if (injected) f(value, &pending) else f(value);
        }

        fn callGet(f: *const Get) f32 {
            var pending: u8 = 0;
            return if (injected) f(&pending) else f();
        }

        fn hook(self: *Speed, set_at: usize, get_at: usize) !@This() {
            const s = try sdk.hooks.createFnWith(Set, set_at, if (injected) onSetInjected else onSet, self, .{ .enabled = false });
            errdefer s.destroy();
            return .{ .set = s, .get = try sdk.hooks.createFnWith(Get, get_at, if (injected) onGetInjected else onGet, self, .{ .enabled = false }) };
        }

        fn onSet(self: *Speed, h: SetHook, value: f32) void {
            self.game.store(@bitCast(value), .release);
            h.original()(scaled(value, self.ourSpeed()));
        }

        fn onSetInjected(self: *Speed, h: SetHook, value: f32, pending: *u8) void {
            self.game.store(@bitCast(value), .release);
            h.original()(scaled(value, self.ourSpeed()), pending);
        }

        /// The game reading it gets its own.
        fn onGet(self: *Speed, h: GetHook) f32 {
            const g = self.game.load(.acquire);
            return if (g == unknown) h.original()() else @bitCast(g);
        }

        fn onGetInjected(self: *Speed, h: GetHook, pending: *u8) f32 {
            const g = self.game.load(.acquire);
            return if (g == unknown) h.original()(pending) else @bitCast(g);
        }
    };
}

const Hooks = union(enum) { classic: Calls(false), injected: Calls(true) };

/// Unity won't go past it.
const max_scale = 100;
/// For `game`, before the main thread's read what the game has.
const unknown = std.math.maxInt(u32);

pub const Speed = struct {
    /// On the game's speed. Gets 1 as it's lost or let go.
    lease: ?sdk.Lease = null,
    hooks: ?Hooks = null,
    /// Unity's setter itself, for putting the game's back
    set_at: usize = 0,
    /// Ours, as f64 bits, from Wraith on any thread
    ours: sdk.atomic.Value(u64) = .init(@bitCast(@as(f64, 1))),
    /// Ours changed since the main thread last put it on
    dirty: sdk.atomic.Value(bool) = .init(false),
    /// What the game last asked for, as f32 bits, or `unknown`
    game: sdk.atomic.Value(u32) = .init(unknown),

    /// Blocks while the game's runtime looks, so not on the render thread. Fails if this Unity's
    /// missing the calls, and then the clocks do it.
    pub fn start(self: *Speed, managed: W.Managed, game: W.Game) !void {
        const time = "UnityEngine.Time";
        // On once it holds the speed, which may be straight away
        if (engine_.lookup.icall(managed, time, "set_timeScale_Injected")) |set_at| {
            self.set_at = set_at;
            self.hooks = .{ .injected = try .hook(self, set_at, try engine_.lookup.icall(managed, time, "get_timeScale_Injected")) };
        } else |_| {
            self.set_at = try engine_.lookup.icall(managed, time, "set_timeScale");
            self.hooks = .{ .classic = try .hook(self, self.set_at, try engine_.lookup.icall(managed, time, "get_timeScale")) };
        }
        errdefer self.destroyHooks();
        self.lease = .{ .object = try game.claimSpeed(.init(self, changed), .init(self, leaseChanged)) };
    }

    /// Puts the game's own time scale back. Unity's main thread can't, as Wraith skips the plugin's
    /// hooks while it's going, so it's set from here. It's a plain value, so that's fine. Through
    /// Unity's own setter, not the hook's copy of it, which Wraith may have taken out already. If the
    /// hook's still in, ours is 1 by then, so it passes the game's straight through.
    pub fn stop(self: *Speed) void {
        if (self.hooks == null) return;
        self.putBack();
        self.destroyHooks();
    }

    /// From Wraith on any thread, as the lease on the game's speed comes or goes. Without it, the
    /// game's own time scale goes back and its hooks come out, so another plugin's is the only one.
    fn leaseChanged(self: *Speed, held: bool) void {
        if (held) {
            // The game may have set it while we weren't looking
            self.game.store(unknown, .release);
            if (self.hooks) |hs| switch (hs) {
                inline else => |h| {
                    h.set.enable() catch |err| log.warn("Can't hook Unity's time scale again: {t}", .{err});
                    h.get.enable() catch {};
                },
            };
            self.dirty.store(true, .release);
            return;
        }
        self.putBack();
        if (self.hooks) |hs| switch (hs) {
            inline else => |h| {
                h.set.disable() catch {};
                h.get.disable() catch {};
            },
        };
    }

    /// The game's own time scale, through Unity's setter. A plain value, so any thread.
    fn putBack(self: *Speed) void {
        const was = self.ourSpeed();
        self.ours.store(@bitCast(@as(f64, 1)), .release);
        self.dirty.store(false, .release);
        const g = self.game.load(.acquire);
        if (g != unknown and was != 1) if (self.hooks) |hs| switch (hs) {
            inline else => |h| @TypeOf(h).callSet(@ptrFromInt(self.set_at), @bitCast(g)),
        };
    }

    fn destroyHooks(self: *Speed) void {
        if (self.hooks) |hs| switch (hs) {
            inline else => |h| {
                h.set.destroy();
                h.get.destroy();
            },
        };
        self.hooks = null;
    }

    /// From Wraith, any thread. The main thread puts it on.
    fn changed(self: *Speed, speed: f64) bool {
        self.ours.store(@bitCast(speed), .release);
        self.dirty.store(true, .release);
        return true;
    }

    fn ourSpeed(self: *const Speed) f64 {
        return @bitCast(self.ours.load(.acquire));
    }

    /// Main thread, once a frame.
    pub fn apply(self: *Speed) void {
        switch (self.hooks orelse return) {
            inline else => |h| {
                const C = @TypeOf(h);
                // Before we've set it, what's there is the game's
                if (self.game.load(.acquire) == unknown) self.game.store(@bitCast(C.callGet(h.get.original())), .release);
                if (!self.dirty.swap(false, .acq_rel)) return;
                C.callSet(h.set.original(), scaled(@bitCast(self.game.load(.acquire)), self.ourSpeed()));
            },
        }
    }
};

fn scaled(game: f32, ours: f64) f32 {
    if (std.math.isNan(game)) return game;
    return @floatCast(std.math.clamp(@as(f64, game) * ours, 0, max_scale));
}

test "ours goes on top of the game's, within what Unity takes" {
    const testing = std.testing;
    try testing.expectEqual(2, scaled(1, 2));
    // The game's own pause stays a pause
    try testing.expectEqual(0, scaled(0, 3));
    // And ours pauses whatever the game's at
    try testing.expectEqual(0, scaled(0.5, 0));
    try testing.expectEqual(max_scale, scaled(4, 50));
}
