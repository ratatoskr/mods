//! Falcom's FDK, under Trails through Daybreak, Horizon, the Sky remakes and Ys X. Each game's types
//! come from the `Fdk` family, and the code's shared.

const std = @import("std");
const sdk = @import("wraith_sdk");
const schema = @import("schema");
const Camera = @import("camera.zig").Camera;
const Posing = @import("posing.zig").Posing;
const Clean = @import("clean.zig").Clean;
const Speed = @import("speed.zig").Speed;
const Look = @import("look.zig").Look;
const NearFade = @import("near_fade.zig").NearFade;

pub const std_options: std.Options = .{ .logFn = sdk.logFn };
pub const panic = sdk.panic;

const log = sdk.log.scoped(.fdk);

/// What differs between games beyond their schemas.
const Options = struct {
    /// The layers the 2D pass draws the HUD and menus on. Horizon's and Daybreak's.
    screen_layers: []const i32 = &.{ 0, 5, 10, 15, 19, 20, 21, 85, 90, 95, 96, 100 },
    /// See `Speed`
    scale_once: bool = false,
    /// See `Speed`
    two_clocks: bool = false,
};

/// What it does in a game, for that game's types `G`.
fn Parts(comptime G: type) type {
    const options = optionsOf(G.game);
    return struct {
        const Self = @This();
        const GameSpeed = Speed(G, options.scale_once, options.two_clocks);
        const GameNearFade = NearFade(G, GameSpeed);
        const GameCamera = Camera(G, GameSpeed, GameNearFade);

        camera: GameCamera = .{},
        posing: Posing(G, GameSpeed) = .{},
        clean: Clean(G, options.screen_layers) = .{},
        speed: GameSpeed = .{},
        near_fade: GameNearFade = undefined,
        look: if (GameCamera.has_look) Look(G) else void = if (GameCamera.has_look) .{} else {},
        /// The parts of the game it handles, see `sdk.Lease`. A game's own plugin can hold them instead.
        camera_lease: ?sdk.Lease = null,
        view_lease: ?sdk.Lease = null,
        posing_lease: ?sdk.Lease = null,

        /// Each on its own, so what's missing only takes itself.
        pub fn start(self: *Self, ctx: *sdk.Context) !void {
            // Taken first, so nobody's ticks run on the render thread before the game's update has them
            const ticks = sdk.threads.claimTicks(.none) catch |err| blk: {
                log.warn("Wraith won't let the game's thread tick ({t}), so plugins' ticks stay on the render thread", .{err});
                break :blk null;
            };
            self.camera_lease = sdk.Lease.claimCamera(.none) catch null;
            self.view_lease = sdk.display.claimView(.none) catch null;
            self.posing_lease = sdk.Lease.claimPosing(.none) catch null;
            self.speed.ticks = ticks;
            self.speed.start(ctx.wraith.game()) catch |err| log.err("Can't find the game's time scale, so Wraith can only speed it up: {t}", .{err});
            self.camera.speed = &self.speed;
            self.speed.while_paused = .{ .ctx = self, .run = whilePaused };
            self.posing.speed = &self.speed;
            self.near_fade = .{ .speed = &self.speed };
            self.near_fade.start();
            self.camera.near_fade = &self.near_fade;
            if (GameCamera.has_look) {
                self.look.start();
                self.camera.look = &self.look;
            }
            self.camera.start() catch |err| log.err("Can't hook the camera, so there's no free camera or view of the game: {t}", .{err});
            self.posing.start() catch |err| log.err("No posing: {t}", .{err});
            self.clean.start() catch |err| log.err("No clean shot: {t}", .{err});
        }

        /// In place of the game's update while paused: the camera, then posing from where it stopped.
        fn whilePaused(ctx: *anyopaque, dt: f32) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            GameCamera.whilePaused(&self.camera, dt);
            self.posing.whilePaused();
        }

        pub fn stop(self: *Self) void {
            if (GameCamera.has_look) self.look.stop();
            self.clean.stop();
            self.camera.stop();
            self.posing.stop();
            self.near_fade.never.store(false, .release);
            self.speed.stop();
        }
    };
}

/// Each game's options.
fn optionsOf(comptime game: schema.Fdk.Game) Options {
    return switch (game) {
        .Kai, .Kuro, .Kuro2 => .{},
        .Sora1, .Sora2 => sky,
        .YsX => ysx,
    };
}

/// Ys X's UI layers, without its fades, 3, 12 and 13.
const ysx: Options = .{ .screen_layers = &.{ 0, 2, 4, 5, 8, 9, 10, 15 }, .two_clocks = true };

/// The Sky remakes draw the same layers, without 10, and take the scale back out inline.
const sky: Options = .{ .screen_layers = &.{ 0, 5, 15, 19, 20, 21, 85, 90, 95, 96, 100 }, .scale_once = true };

pub const Plugin = sdk.MultiGame(schema.Fdk, Parts);

comptime {
    sdk.exportPlugin(Plugin);
}
