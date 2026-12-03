//! Clean shot: leaves out the UI pass, so none of the game's UI is drawn while it's on.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;
const UIPass = @import("schema").GranblueRelink.UIPass;

const DrawHook = sdk.hooks.FnHook(UIPass.Fns.draw);

pub const Clean = struct {
    /// Any thread: Wraith's clean shot sets it, the render thread reads it
    on: std.atomic.Value(bool) = .init(false),
    clean_shot: ?W.Display.CleanShot = null,
    draw: DrawHook = undefined,

    pub fn start(self: *Clean) !void {
        self.draw = try sdk.hooks.createFnWith(UIPass.Fns.draw, try UIPass.addresses.draw(), onDraw, self, .{ .enabled = true });
        self.clean_shot = try sdk.display.addCleanShot(self, onClean);
    }

    pub fn stop(self: *Clean) void {
        if (self.clean_shot) |c| c.remove();
        self.clean_shot = null;
        self.on.store(false, .release);
    }

    fn onDraw(self: *Clean, hook: DrawHook, callback: ?*anyopaque, builder: ?*anyopaque, resources: ?*anyopaque) void {
        if (self.on.load(.acquire)) return;
        hook.original()(callback, builder, resources);
    }

    /// Wraith's clean shot went on or off. Render thread.
    fn onClean(self: *Clean, on: bool) void {
        self.on.store(on, .release);
    }
};
