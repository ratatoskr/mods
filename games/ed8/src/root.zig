//! Falcom's ed8 games on PhyreEngine: the same code over each game's types, from the `Ed8` family.

const std = @import("std");
const sdk = @import("wraith_sdk");
const schema = @import("schema");
const Camera = @import("camera.zig").Camera;
const Speed = @import("speed.zig").Speed;
const Posing = @import("posing.zig").Posing;
const Clean = @import("clean.zig").Clean;
const NearFade = @import("near_fade.zig").NearFade;

pub const std_options: std.Options = .{ .logFn = sdk.logFn };
pub const panic = sdk.panic;

const log = sdk.log.scoped(.ed8);

/// What it does in a game, for that game's types `G`. Posing and clean shot only where they're found.
fn Parts(comptime G: type) type {
    return struct {
        const Self = @This();
        const has_posing = G.has(.Model, null);
        const has_clean = G.has(.SpriteRenderer, null);

        camera: Camera(G, Speed(G)) = .{},
        speed: Speed(G) = .{},
        posing: if (has_posing) Posing(G, Speed(G)) else void = if (has_posing) .{} else {},
        clean: if (has_clean) Clean(G) else void = if (has_clean) .{} else {},
        near_fade: NearFade(G) = .{},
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
            self.camera.speed = &self.speed;
            if (has_posing) self.posing.speed = &self.speed;
            self.speed.start(ctx.wraith.game()) catch |err| log.err("Can't find the game's update, so Wraith can't change its speed: {t}", .{err});
            self.camera.start() catch |err| log.err("Can't hook the camera, so there's no free camera or view of the game: {t}", .{err});
            if (has_posing) self.posing.start() catch |err| log.err("No posing: {t}", .{err});
            if (has_clean) self.clean.start() catch |err| log.err("No clean shot: {t}", .{err});
            self.near_fade.start();
        }

        pub fn stop(self: *Self) void {
            self.near_fade.stop();
            if (has_clean) self.clean.stop();
            if (has_posing) self.posing.stop();
            self.camera.stop();
            self.speed.stop();
        }
    };
}

pub const Plugin = sdk.MultiGame(schema.Ed8, Parts);

comptime {
    sdk.exportPlugin(Plugin);
}

test {
    _ = @import("camera.zig");
}
