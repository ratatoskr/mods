//! Falcom's FDK, the engine under Trails through Daybreak, Trails beyond the Horizon, the Trails in
//! the Sky remakes and Ys X. Its own classes are `fdk::`, with a game layer over them: `ed9::` for
//! Daybreak and Horizon, `sora::` for the Sky remakes, a fork of it, and `ysX::` for Ys X. Their
//! layouts shift from game to game, so each game has its own schemas, in its own namespace, and the
//! code's the same for all of them.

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
    /// The layers each frame's 2D pass draws the HUD and menus on, the 3D UI over people included.
    /// Horizon's, which Daybreak's are taken to be the same as.
    screen_layers: []const i32 = &.{ 0, 5, 10, 15, 19, 20, 21, 85, 90, 95, 96, 100 },
    /// See `Speed`
    scale_once: bool = false,
    /// See `Speed`
    two_clocks: bool = false,
};

/// The games it knows, by exe.
const Game = enum {
    /// Trails beyond the Horizon
    kai,
    /// Trails through Daybreak
    kuro,
    /// Trails through Daybreak II
    kuro2,
    /// Trails in the Sky 1st Chapter
    sora1,
    /// Trails in the Sky 2nd Chapter
    sora2,
    /// Ys X: Proud Nordics
    ysx,

    const exes = [_]struct { []const u8, Game }{
        .{ "kai.exe", .kai },
        .{ "kuro.exe", .kuro },
        .{ "kuro2.exe", .kuro2 },
        .{ "sora_1st.exe", .sora1 },
        .{ "sora_2nd.exe", .sora2 },
        .{ "ysx_pn.exe", .ysx },
    };

    fn of(exe: []const u8) ?Game {
        const name = std.fs.path.basename(exe);
        for (exes) |e| if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
        return null;
    }
};

/// What it does in a game, for that game's types `G`.
fn Parts(comptime G: type, comptime options: Options) type {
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

        /// Each on its own, so what's missing only takes itself.
        fn start(self: *Self, game: sdk.api.wraith.Game, ticks: ?sdk.Lease) void {
            self.speed.ticks = ticks;
            self.speed.start(game) catch |err| log.err("Can't find the game's time scale, so Wraith can only speed it up: {t}", .{err});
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

        fn stop(self: *Self) void {
            if (GameCamera.has_look) self.look.stop();
            self.clean.stop();
            self.camera.stop();
            self.posing.stop();
            self.near_fade.never.store(false, .release);
            self.speed.stop();
        }
    };
}

const Games = union(Game) {
    kai: Parts(schema.Kai, .{}),
    kuro: Parts(schema.Kuro, .{}),
    kuro2: Parts(schema.Kuro2, .{}),
    sora1: Parts(schema.Sora1, sky),
    sora2: Parts(schema.Sora2, sky),
    ysx: Parts(schema.YsX, ysx),
};

/// Ys X's 2D pass names its layers: the UI's default, before the fade, after it, messages, the message
/// log, the main menu, before its effects, and after everything. The fades stay, 3, 12 and 13.
const ysx: Options = .{ .screen_layers = &.{ 0, 2, 4, 5, 8, 9, 10, 15 }, .two_clocks = true };

/// The Sky remakes draw the same layers, without 10, and take the scale back out inline.
const sky: Options = .{ .screen_layers = &.{ 0, 5, 15, 19, 20, 21, 85, 90, 95, 96, 100 }, .scale_once = true };

pub const Plugin = struct {
    parts: ?Games = null,
    /// The parts of the game it handles, see `sdk.Lease`. A game's own plugin can hold them instead.
    camera_lease: ?sdk.Lease = null,
    view_lease: ?sdk.Lease = null,
    posing_lease: ?sdk.Lease = null,

    pub fn start(self: *Plugin, ctx: *sdk.Context) !void {
        const exe = ctx.wraith.game().gameInfo().exe;
        const game = Game.of(exe) orelse return log.warn("{s} is an FDK game this plugin doesn't know yet", .{std.fs.path.basename(exe)});
        // Taken first, so nobody's ticks run on the render thread before the game's update has them
        const ticks = sdk.threads.claimTicks(.none) catch |err| blk: {
            log.warn("Wraith won't let the game's thread tick ({t}), so plugins' ticks stay on the render thread", .{err});
            break :blk null;
        };
        self.camera_lease = sdk.Lease.claimCamera(.none) catch null;
        self.view_lease = sdk.display.claimView(.none) catch null;
        self.posing_lease = sdk.Lease.claimPosing(.none) catch null;
        self.parts = switch (game) {
            inline else => |g| @unionInit(Games, @tagName(g), .{}),
        };
        switch (self.parts.?) {
            inline else => |*p| p.start(ctx.wraith.game(), ticks),
        }
    }

    pub fn stop(self: *Plugin) void {
        if (self.parts) |*parts| switch (parts.*) {
            inline else => |*p| p.stop(),
        };
    }
};

comptime {
    sdk.exportPlugin(Plugin);
}
