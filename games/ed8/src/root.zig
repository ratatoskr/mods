//! Falcom's ed8 games on PhyreEngine: the same code over each game's own schemas.

const std = @import("std");
const builtin = @import("builtin");
const sdk = @import("wraith_sdk");
const schema = @import("schema");
const Camera = @import("camera.zig").Camera;
const Speed = @import("speed.zig").Speed;
const Posing = @import("posing.zig").Posing;
const Clean = @import("clean.zig").Clean;

pub const std_options: std.Options = .{ .logFn = sdk.logFn };
pub const panic = sdk.panic;

const log = sdk.log.scoped(.ed8);
const x86 = builtin.cpu.arch == .x86;

/// The games it knows, by exe.
const Game = enum {
    /// Trails of Cold Steel
    cs1,
    /// Trails of Cold Steel II
    cs2,
    /// Trails of Cold Steel III
    cs3,
    /// Trails of Cold Steel IV
    cs4,
    /// Trails into Reverie
    reverie,

    const exes = [_]struct { []const u8, Game }{
        .{ "ed8.exe", .cs1 },
        .{ "ed8jp.exe", .cs1 },
        .{ "ed8_2_PC_US.exe", .cs2 },
        .{ "ed8_2_PC_JP.exe", .cs2 },
        .{ "ed8_3_PC.exe", .cs3 },
        .{ "ed8_3_PC_JP.exe", .cs3 },
        .{ "ed8_4_PC.exe", .cs4 },
        .{ "ed8_4_PC_JP.exe", .cs4 },
        .{ "hnk.exe", .reverie },
    };

    fn of(exe: []const u8) ?Game {
        const name = std.fs.path.basename(exe);
        for (exes) |e| if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
        return null;
    }
};

/// What it does in a game, for that game's types `G`. Posing and clean shot only where they're found.
fn Parts(comptime G: type) type {
    return struct {
        const Self = @This();
        const has_posing = @hasDecl(G, "Model");
        const has_clean = @hasDecl(G, "SpriteRenderer");

        camera: Camera(G, Speed(G)) = .{},
        speed: Speed(G) = .{},
        posing: if (has_posing) Posing(G, Speed(G)) else void = if (has_posing) .{} else {},
        clean: if (has_clean) Clean(G) else void = if (has_clean) .{} else {},

        /// Each on its own, so what's missing only takes itself.
        fn start(self: *Self, game: sdk.api.wraith.Game, ticks: ?sdk.Lease) void {
            self.speed.ticks = ticks;
            self.camera.speed = &self.speed;
            if (has_posing) self.posing.speed = &self.speed;
            self.speed.start(game) catch |err| log.err("Can't find the game's update, so Wraith can't change its speed: {t}", .{err});
            self.camera.start() catch |err| log.err("Can't hook the camera, so there's no free camera or view of the game: {t}", .{err});
            if (has_posing) self.posing.start() catch |err| log.err("No posing: {t}", .{err});
            if (has_clean) self.clean.start() catch |err| log.err("No clean shot: {t}", .{err});
        }

        fn stop(self: *Self) void {
            if (has_clean) self.clean.stop();
            if (has_posing) self.posing.stop();
            self.camera.stop();
            self.speed.stop();
        }
    };
}

/// The games it handles so far.
const Games = union(enum) {
    /// I and II are 32-bit, so only in the x86 build
    cs1: if (x86) Parts(schema.Cs1) else void,
    cs2: if (x86) Parts(schema.Cs2) else void,
    cs3: Parts(schema.Cs3),
    cs4: Parts(schema.Cs4),
    reverie: Parts(schema.Reverie),
};

pub const Plugin = struct {
    parts: ?Games = null,
    camera_lease: ?sdk.Lease = null,
    view_lease: ?sdk.Lease = null,
    posing_lease: ?sdk.Lease = null,

    pub fn start(self: *Plugin, ctx: *sdk.Context) !void {
        const exe = ctx.wraith.game().gameInfo().exe;
        const game = Game.of(exe) orelse return log.warn("{s} is an ed8 game this plugin doesn't know yet", .{std.fs.path.basename(exe)});
        self.parts = switch (game) {
            .cs1 => if (x86) .{ .cs1 = .{} } else return log.warn("{t} is 32-bit, so it needs the x86 build", .{game}),
            .cs2 => if (x86) .{ .cs2 = .{} } else return log.warn("{t} is 32-bit, so it needs the x86 build", .{game}),
            .cs3 => .{ .cs3 = .{} },
            .cs4 => .{ .cs4 = .{} },
            .reverie => .{ .reverie = .{} },
        };
        // Taken first, so nobody's ticks run on the render thread before the game's update has them
        const ticks = sdk.threads.claimTicks(.none) catch |err| blk: {
            log.warn("Wraith won't let the game's thread tick ({t}), so plugins' ticks stay on the render thread", .{err});
            break :blk null;
        };
        self.camera_lease = sdk.Lease.claimCamera(.none) catch null;
        self.view_lease = sdk.display.claimView(.none) catch null;
        self.posing_lease = sdk.Lease.claimPosing(.none) catch null;
        switch (self.parts.?) {
            inline else => |*p| if (@TypeOf(p.*) != void) p.start(ctx.wraith.game(), ticks),
        }
    }

    pub fn stop(self: *Plugin) void {
        if (self.parts) |*parts| switch (parts.*) {
            inline else => |*p| if (@TypeOf(p.*) != void) p.stop(),
        };
    }
};

comptime {
    sdk.exportPlugin(Plugin);
}

test {
    _ = @import("camera.zig");
}

test "each game by its exe, any case, either language" {
    try std.testing.expectEqual(Game.cs1, Game.of("C:\\Games\\Trails of Cold Steel\\ed8.exe").?);
    try std.testing.expectEqual(Game.cs2, Game.of("ED8_2_PC_JP.EXE").?);
    try std.testing.expectEqual(Game.reverie, Game.of("hnk.exe").?);
    try std.testing.expectEqual(null, Game.of("kai.exe"));
}
