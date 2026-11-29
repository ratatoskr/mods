//! Final Fantasy VII Remake Intergrade. The game sets Unreal's time dilation itself each frame, from
//! `EndGameState.GameSpeed`, so Wraith's speed goes there instead, on the debug channel, which the
//! game multiplies with its own. The Unreal plugin does the rest.

const std = @import("std");
const sdk = @import("wraith_sdk");
const ue = @import("schema").Unreal;

pub const std_options: std.Options = .{ .logFn = sdk.logFn };
pub const panic = sdk.panic;

const log = sdk.log.scoped(.ff7_remake);

/// `EGameSpeed_DEBUG`, a channel the shipped game leaves at 1.
const debug_channel = 11;
/// Ticks between setting it again, for a new game state after loading.
const refresh_every = 60;

/// Photo mode's Look, from the fields Square Enix's renderer goes by, which its post-process
/// controllers show. Empty hides one the renderer ignores.
const look = [_]struct { []const u8, []const u8 }{
    .{ "exposure", "CameraExposureBias" },
    .{ "chromatic_aberration", "ChromaticAberrationIntensity" },
    .{ "saturation", "CompositeCorrectSaturation" },
    // Neither FilmContrast nor ContrastIntensity does anything
    .{ "contrast", "" },
    .{ "motion_blur", "MotionBlurIntensity" },
    .{ "temperature", "" },
    .{ "tint", "" },
    .{ "gamma", "" },
    .{ "gain", "" },
    .{ "sensor_width", "" },
};

/// Fields a Look setting needs set along with it. Depth of field's off till its intensity's up.
const look_needs = [_]struct { []const u8, []const u8, f64 }{
    .{ "focus_distance", "DepthOfFieldIntensity", 1 },
    .{ "aperture", "DepthOfFieldIntensity", 1 },
};

pub const Plugin = struct {
    speed_lease: ?sdk.Lease = null,
    tick_sub: ?sdk.threads.Subscription = null,
    /// Wraith's speed, as f32 bits, from any thread.
    ours: sdk.atomic.Value(u32) = .init(@bitCast(@as(f32, 1))),
    // Game thread from here
    unreal: ?ue.Unreal = null,
    /// What was last set, and on which game state.
    applied: ?f32 = null,
    state: usize = 0,
    ticks: u32 = 0,
    looked: bool = false,
    /// `GameSpeed[debug_channel]`, for putting it back off the game thread.
    channel_at: sdk.atomic.Value(usize) = .init(0),

    pub fn start(self: *Plugin, _: *sdk.Context) !void {
        self.unreal = sdk.salamander.service(ue.Unreal, "unreal") orelse return error.NoUnreal;
        self.speed_lease = try sdk.Lease.claimSpeed(.init(self, changed), .none);
        self.tick_sub = try sdk.threads.onTick(self, tick);
    }

    pub fn stop(self: *Plugin) void {
        if (self.tick_sub) |s| s.unsubscribe();
        self.tick_sub = null;
        // No game thread to call the game's own from now, so straight into its array, while it's there
        const unreal = self.unreal orelse return;
        const at = self.channel_at.load(.acquire);
        if (at != 0 and self.state != 0 and unreal.isObject(self.state)) @as(*align(1) f32, @ptrFromInt(at)).* = 1;
    }

    fn changed(self: *Plugin, speed: f64) bool {
        self.ours.store(@bitCast(@as(f32, @floatCast(@max(speed, 0)))), .release);
        return true;
    }

    fn tick(self: *Plugin) void {
        const unreal = self.unreal orelse return;
        if (!self.looked) self.setLook(unreal);
        const want: f32 = @bitCast(self.ours.load(.acquire));
        self.ticks +%= 1;
        if (self.applied == want and self.ticks % refresh_every != 0) return;
        const state = self.gameState(unreal) orelse return;
        _ = unreal.call(state, "SetGameSpeed", &.{
            .{ .kind = .integer, .integer = debug_channel },
            .{ .kind = .number, .number = want },
        }) catch |err| return log.debug("Couldn't set the game's speed: {t}", .{err});
        self.applied = want;
    }

    /// Once Unreal's ready for it.
    fn setLook(self: *Plugin, unreal: ue.Unreal) void {
        for (look) |l| unreal.setLook(l[0], l[1]) catch |err| switch (err) {
            error.NotReady => return,
            else => log.warn("Photo mode's {s} can't be the game's {s}: {t}", .{ l[0], l[1], err }),
        };
        for (look_needs) |l| unreal.lookNeeds(l[0], l[1], l[2]) catch |err| switch (err) {
            error.NotReady => return,
            else => log.warn("Photo mode's {s} can't set the game's {s} too: {t}", .{ l[0], l[1], err }),
        };
        self.looked = true;
    }

    /// `EndGameState`, found again when it's gone, like after loading. Finding looks through every
    /// object, so only every `refresh_every` ticks while there's none, like at the title.
    fn gameState(self: *Plugin, unreal: ue.Unreal) ?usize {
        if (self.state != 0 and unreal.isObject(self.state)) return self.state;
        self.state = 0;
        if (self.ticks % refresh_every != 0) return null;
        self.state = unreal.findObject("EndGameState") catch return null;
        self.applied = null;
        const speeds = unreal.address(self.state, "GameSpeed") catch 0;
        self.channel_at.store(if (speeds != 0) speeds + debug_channel * @sizeOf(f32) else 0, .release);
        return self.state;
    }
};

comptime {
    sdk.exportPlugin(Plugin);
}
