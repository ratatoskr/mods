//! Clean shot: hides the HUD and menus by skipping their layers in the 2D pass. For any game's `G`.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;

pub fn Clean(comptime G: type, comptime screen_layers: []const i32) type {
    if (!G.has(.UiLayers, null)) return struct {
        pub fn start(_: *@This()) !void {
            return error.NotKnownForThisGame;
        }
        pub fn stop(_: *@This()) void {}
    };
    return struct {
        const Self = @This();
        const UiLayers = G.UiLayers;
        const DrawHook = sdk.hooks.FnHook(UiLayers.Fns.drawLayer);

        /// Any thread: Wraith's clean shot sets it, the game's drawing reads it
        on: std.atomic.Value(bool) = .init(false),
        draw: DrawHook = undefined,
        clean_shot: ?W.Display.CleanShot = null,

        pub fn start(self: *Self) !void {
            self.draw = try sdk.hooks.createFnWith(UiLayers.Fns.drawLayer, try UiLayers.addresses.drawLayer(), drawLayer, self, .{ .enabled = true });
            self.clean_shot = try sdk.display.addCleanShot(self, onClean);
        }

        /// Leaves clean shot, and shows the UI again.
        pub fn stop(self: *Self) void {
            if (self.clean_shot) |c| c.remove();
            self.clean_shot = null;
            self.on.store(false, .release);
        }

        fn drawLayer(self: *Self, hook: DrawHook, layers: *UiLayers, commands: usize, layer: i32) void {
            if (self.on.load(.acquire) and std.mem.indexOfScalar(i32, screen_layers, layer) != null) return;
            hook.original()(layers, commands, layer);
        }

        /// Wraith's clean shot went on or off. Render thread.
        fn onClean(self: *Self, on: bool) void {
            self.on.store(on, .release);
        }
    };
}
