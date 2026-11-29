//! Game speed through the game's own time scale, the one High Speed Mode uses, so Wraith's speed
//! goes on top of it. The world's time changes, while play time, the frame rate, the menus and HUD
//! and the game's camera carry on at their own pace.
//!
//! At 0 the game's update doesn't run at all, so the world stops dead, physics and all, and what
//! keeps going, the camera and posing, runs from `while_paused` instead, unless the camera needs the
//! update, see `two_clocks`. For any game's types, `G`. The camera's pace is `ownPace`, which the
//! camera asks.

const std = @import("std");
const sdk = @import("wraith_sdk");

/// What runs in place of the game's update while ours is 0. Game thread.
pub const Paused = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, dt: f32) void,
};

/// For a game whose time scale isn't known yet: no slowing or pausing, and the camera keeps the
/// game's pace.
pub const Off = struct {
    /// Never counts, since nothing knows when the game updates
    updates: sdk.atomic.Value(u32) = .init(0),
    while_paused: ?Paused = null,
    ticks: ?sdk.Lease = null,

    pub fn start(_: *Off, _: sdk.api.wraith.Game) !void {
        return error.NotKnownForThisGame;
    }

    pub fn stop(self: *Off) void {
        if (self.ticks) |t| t.release();
    }

    pub fn ownPace(_: *const Off, dt: f32) f32 {
        return dt;
    }

    pub fn appliedFactor(_: *const Off) f32 {
        return 1;
    }

    pub fn paused(_: *const Off) bool {
        return false;
    }
};

/// The slowest ours goes short of 0. Some games divide by their scale, like Daybreak II's timers.
const min_factor = 1e-7;

/// `scale_once`: only the update's own call to the scale has ours, for games like Sky that take the
/// scale back out inline for timers that keep their own pace, so those still follow ours. It's
/// changed right after that call, rather than by hooking the scale, since Sky's callers keep values
/// in registers across it that a detour may clobber.
///
/// `two_clocks`: the update hands on the frame's time both as it is and scaled, like Ys X's, and the
/// world takes the scaled one while the camera takes the other. Then pausing only scales the world to
/// next to nothing, as the update still has to run for the camera.
pub fn Speed(comptime G: type, comptime scale_once: bool, comptime two_clocks: bool) type {
    if (!@hasDecl(G, "Application") or !@hasDecl(G, "HighSpeed")) return Off;
    return struct {
        const Self = @This();
        const HighSpeed = G.HighSpeed;
        const Application = G.Application;
        const ScaleHook = if (scale_once) sdk.hooks.MidHook else sdk.hooks.FnHook(HighSpeed.Fns.scale);
        const InGameHook = sdk.hooks.FnHook(Application.Fns.updateInGame);
        /// Some games give the UI the frame's own time already, like Sky
        const has_ui = @hasDecl(G, "UiManager");
        const UiHook = if (has_ui) sdk.hooks.FnHook(G.UiManager.Fns.update) else void;
        /// Some games take their own scale back out for timers that keep their own pace, which ours
        /// isn't part of. Others don't, like Daybreak.
        const has_unscaled = @hasDecl(Application.Fns, "unscaled");
        const UnscaledHook = if (has_unscaled) sdk.hooks.FnHook(Application.Fns.unscaled) else void;

        /// On the game's speed. Gets 1 as it's lost or let go.
        lease: ?sdk.Lease = null,
        /// Ours, as f32 bits, from Wraith on any thread.
        ours: sdk.atomic.Value(u32) = .init(@bitCast(@as(f32, 1))),
        scale: ScaleHook = undefined,
        unscaled: UnscaledHook = undefined,
        in_game: InGameHook = undefined,
        ui: UiHook = undefined,
        /// In the game's update while playing, the only one ours scales. The game thread writes,
        /// its workers read.
        updating: sdk.atomic.Value(bool) = .init(false),
        /// Ours as the game's update last took it, as f32 bits, for taking it back out of the time
        /// the update hands on. Ours can change partway through one.
        applied: sdk.atomic.Value(u32) = .init(@bitCast(@as(f32, 1))),
        /// The game's updates so far, so what it updated last can be told apart. The game thread
        /// writes, its workers read.
        updates: sdk.atomic.Value(u32) = .init(0),
        while_paused: ?Paused = null,
        /// Wraith's ticks, which the game's update drives so plugins' `onTick` runs on its thread.
        ticks: ?sdk.Lease = null,

        pub fn start(self: *Self, game: sdk.api.wraith.Game) !void {
            self.scale = if (scale_once)
                try sdk.hooks.createMidWith(try afterCall(try Application.addresses.updateInGame(), try HighSpeed.addresses.scale()), scaled, self, .{ .enabled = true })
            else
                try sdk.hooks.createFnWith(HighSpeed.Fns.scale, try HighSpeed.addresses.scale(), scaleDetour, self, .{ .enabled = true });
            if (has_unscaled) self.unscaled = try sdk.hooks.createFnWith(Application.Fns.unscaled, try Application.addresses.unscaled(), unscaledDetour, self, .{ .enabled = true });
            self.in_game = try sdk.hooks.createFnWith(Application.Fns.updateInGame, try Application.addresses.updateInGame(), inGameDetour, self, .{ .enabled = true });
            if (has_ui) self.ui = try sdk.hooks.createFnWith(G.UiManager.Fns.update, try G.UiManager.addresses.update(), uiDetour, self, .{ .enabled = true });
            self.lease = .{ .object = try game.claimSpeed(.init(self, changed), null) };
        }

        /// Its ticks do nothing once they're let go, so the game's update can still call it.
        pub fn stop(self: *Self) void {
            if (self.ticks) |t| t.release();
        }

        fn changed(self: *Self, speed: f64) bool {
            self.ours.store(@bitCast(@as(f32, @floatCast(speed))), .release);
            return true;
        }

        /// Whether ours is 0. Any thread.
        pub fn paused(self: *const Self) bool {
            return @as(f32, @bitCast(self.ours.load(.acquire))) <= 0;
        }

        /// Ours as the game's update last took it, never quite 0. Any thread.
        pub fn appliedFactor(self: *const Self) f32 {
            return @bitCast(self.applied.load(.acquire));
        }

        fn factor(self: *const Self) f32 {
            const ours: f32 = @bitCast(self.ours.load(.acquire));
            return @max(ours, min_factor);
        }

        fn inGameDetour(self: *Self, hook: InGameHook, app: *Application, dt: f32) void {
            if (self.ticks != null) sdk.threads.tick();
            if (!two_clocks and self.paused()) if (self.while_paused) |p| {
                p.run(p.ctx, dt);
                return;
            };
            self.applied.store(@bitCast(self.factor()), .release);
            _ = self.updates.fetchAdd(1, .acq_rel);
            self.updating.store(true, .release);
            defer self.updating.store(false, .release);
            hook.original()(app, dt);
        }

        fn scaleDetour(self: *Self, hook: ScaleHook, high_speed: *HighSpeed) f32 {
            const own = hook.original()(high_speed);
            if (!self.updating.load(.acquire)) return own;
            const f = self.factor();
            self.applied.store(@bitCast(f), .release);
            return own * f;
        }

        /// With `scale_once`, right after the update's call to the scale, which left it in xmm0.
        fn scaled(cpu: *sdk.hooks.CpuContext, self: *Self) void {
            if (!self.updating.load(.acquire)) return;
            const f = self.factor();
            self.applied.store(@bitCast(f), .release);
            cpu.xmm0.setScalarF32(cpu.xmm0.scalarF32() * f);
        }

        /// Where `function`'s first call to `callee` returns to.
        fn afterCall(function: usize, callee: usize) !usize {
            const code: [*]const u8 = @ptrFromInt(function);
            for (0..max_search) |i| {
                if (code[i] != 0xE8) continue;
                const rel = std.mem.readInt(i32, code[i + 1 ..][0..4], .little);
                const next = function + i + 5;
                if (next +% @as(usize, @bitCast(@as(isize, rel))) == callee) return next;
            }
            return error.CallNotFound;
        }

        /// How far into the update its call to the scale can be.
        const max_search = 0x100;

        fn unscaledDetour(self: *Self, _: UnscaledHook, app: *Application, t: f32) f32 {
            const high_speed = app.high_speed orelse return t;
            const own = self.scale.original()(high_speed);
            return if (own > 0) t / own else t;
        }

        fn uiDetour(self: *Self, hook: UiHook, ui: *G.UiManager, dt: f32) void {
            hook.original()(ui, self.ownPace(dt));
        }

        /// `dt` without ours, for what keeps going while the world's slowed. The game's own factors
        /// stay, like its pauses for events, which some cameras need to sit out.
        pub fn ownPace(self: *const Self, dt: f32) f32 {
            if (two_clocks) return dt;
            return if (self.updating.load(.acquire)) dt / self.appliedFactor() else dt;
        }
    };
}
