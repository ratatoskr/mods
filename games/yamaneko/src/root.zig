//! Falcom's Yamaneko games, Ys VIII and IX and Nayuta: the same code over each game's types, from the
//! `Yamaneko` family. What a game's schema doesn't have, it goes without.

const std = @import("std");
const sdk = @import("wraith_sdk");
const schema = @import("schema");
const Camera = @import("camera.zig").Camera;
const Speed = @import("speed.zig").Speed;
const Steps = @import("steps.zig").Steps;
const Clean = @import("clean.zig").Clean;
const Posing = @import("posing.zig").Posing;
const Fade = @import("fade.zig").Fade;

pub const std_options: std.Options = .{ .logFn = sdk.logFn };
pub const panic = sdk.panic;

const log = sdk.log.scoped(.yamaneko);

/// What it does in a game, for that game's types `G`.
fn Parts(comptime G: type) type {
    return struct {
        const Self = @This();
        const has_speed = G.has(.Scene, .step);
        /// A world locked to frames gets its speed by steps instead, like Nayuta's
        const has_steps = G.has(.Game, .tick);
        const has_clean = G.has(.Scene, .hud_fade) or G.has(.Game, .drawHud);
        const has_posing = G.has(.Object, .model);
        const has_fade = G.has(.Object, .fadeForCamera);

        camera: Camera(G, if (has_speed) Speed(G) else void) = .{},
        speed: if (has_speed) Speed(G) else void = if (has_speed) .{} else {},
        steps: if (has_steps) Steps(G) else void = if (has_steps) .{} else {},
        clean: if (has_clean) Clean(G) else void = if (has_clean) .{} else {},
        posing: if (has_posing) Posing(G) else void = if (has_posing) .{} else {},
        fade: if (has_fade) Fade(G) else void = if (has_fade) .{} else {},
        camera_lease: ?sdk.Lease = null,
        view_lease: ?sdk.Lease = null,
        posing_lease: ?sdk.Lease = null,

        /// Each on its own, so what's missing only takes itself.
        pub fn start(self: *Self, ctx: *sdk.Context) !void {
            // Taken first, so nobody's ticks run on the render thread before the game's update has them.
            // The time step drives them, so without one they stay there.
            const ticks = if (has_speed or has_steps) sdk.threads.claimTicks(.none) catch |err| blk: {
                log.warn("Wraith won't let the game's thread tick ({t}), so plugins' ticks stay on the render thread", .{err});
                break :blk null;
            } else null;
            self.camera_lease = sdk.Lease.claimCamera(.none) catch null;
            self.view_lease = sdk.display.claimView(.none) catch null;
            if (has_posing) self.posing_lease = sdk.Lease.claimPosing(.none) catch null;
            if (has_speed) {
                self.speed.ticks = ticks;
                self.camera.speed = &self.speed;
                if (has_clean) self.speed.after_step = .{ .ctx = &self.clean, .run = Clean(G).afterStep };
                self.speed.start(ctx.wraith.game()) catch |err| log.err("Can't find the scene's time step, so Wraith can't change its speed: {t}", .{err});
            }
            if (has_steps) {
                self.steps.ticks = ticks;
                self.steps.while_paused = .{ .ctx = &self.camera, .run = @TypeOf(self.camera).refresh };
                self.steps.start(ctx.wraith.game()) catch |err| log.err("Can't find the game's step, so Wraith can't change its speed: {t}", .{err});
            }
            self.camera.start() catch |err| log.err("Can't hook the camera, so there's no free camera or view of the game: {t}", .{err});
            if (has_clean) self.clean.start() catch |err| log.err("No clean shot: {t}", .{err});
            if (has_posing) self.posing.start() catch |err| log.err("No posing: {t}", .{err});
            if (has_fade) self.fade.start() catch |err| log.err("Party members still fade in front of the free camera: {t}", .{err});
        }

        pub fn stop(self: *Self) void {
            if (has_posing) self.posing.stop();
            if (has_clean) self.clean.stop();
            self.camera.stop();
            if (has_speed) self.speed.stop();
            if (has_steps) self.steps.stop();
        }
    };
}

pub const Plugin = sdk.MultiGame(schema.Yamaneko, Parts);

comptime {
    sdk.exportPlugin(Plugin);
}

test {
    _ = @import("camera.zig");
    _ = @import("speed.zig");
    _ = @import("clean.zig");
    _ = @import("posing.zig");
}
