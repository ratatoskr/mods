//! Lens's "Don't fade characters", on to start with: a mid hook tells each frame's fade job it's off,
//! without touching the game's own setting.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;
const ui = sdk.ui;
const schema = @import("schema").GranblueRelink;

const log = sdk.log.scoped(.granblue_relink);

pub const NearFade = struct {
    /// Keeps characters from fading near the camera. Any thread.
    never: std.atomic.Value(bool) = .init(true),
    hook: ?sdk.hooks.MidHook = null,
    part: sdk.slots.ScenePart = .{ .info = .{ .id = "lens", .kind = "camera", .title = "Lens", .presentation = .foldout, .open = true, .order = 300 } },
    section: ?W.Contribution = null,

    pub fn start(self: *NearFade) void {
        const at = schema.NearCameraFade.addresses.readOn() catch |err| {
            log.warn("No keeping characters near the camera from fading: {t}", .{err});
            return;
        };
        self.hook = sdk.hooks.createMidWith(at, onRead, self, .{ .enabled = true }) catch |err| {
            log.warn("No keeping characters near the camera from fading: {t}", .{err});
            return;
        };
        // An older Wraith has no slots, so there's just no Lens
        self.section = sdk.slots.addScenePart("scene.inspector", &self.part, self, draw) catch null;
    }

    /// Lens goes, and the game fades characters again.
    pub fn stop(self: *NearFade) void {
        if (self.section) |c| c.remove();
        self.section = null;
        self.never.store(false, .release);
    }

    /// Whether the fade's on has just been read into al. Off, while it's on.
    fn onRead(cpu: *sdk.hooks.CpuContext, self: *NearFade) void {
        if (self.never.load(.acquire)) cpu.rax &= ~@as(u64, 0xff);
    }

    fn draw(self: *NearFade, _: W.Slot.Target) void {
        var never = self.never.load(.acquire);
        if (ui.checkbox("Don't fade characters", &never)) self.never.store(never, .release);
        ui.tooltip("Characters the camera gets close to, or that are in its way, stay solid.", .{});
    }
};
