//! Clean shot: hides the HUD and menus while it's on, by skipping the UI's layers in each frame's 2D
//! pass. What draws into textures, like portraits, still does. For any game's types, `G`, and the
//! layers it draws the HUD and menus on.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;
const ui = sdk.ui;

pub fn Clean(comptime G: type, comptime screen_layers: []const i32) type {
    if (!@hasDecl(G, "UiLayers")) return struct {
        pub fn start(_: *@This()) !void {
            return error.NotKnownForThisGame;
        }
        pub fn stop(_: *@This()) void {}
    };
    return struct {
        const Self = @This();
        const UiLayers = G.UiLayers;
        const DrawHook = sdk.hooks.FnHook(UiLayers.Fns.drawLayer);

        /// Any thread: the toolbar sets it, the game's drawing reads it
        on: std.atomic.Value(bool) = .init(false),
        draw: DrawHook = undefined,
        part: sdk.slots.ScenePart = .{ .info = .{ .id = "clean_shot", .order = 450 } },
        button: ?W.Contribution = null,

        pub fn start(self: *Self) !void {
            self.draw = try sdk.hooks.createFnWith(UiLayers.Fns.drawLayer, try UiLayers.addresses.drawLayer(), drawLayer, self, .{ .enabled = true });
            // An older Wraith has no slots, so there's just no button
            self.button = sdk.slots.addScenePart("scene.toolbar", &self.part, self, drawButton) catch null;
        }

        /// Takes its button out of the scene window, and shows the UI again.
        pub fn stop(self: *Self) void {
            if (self.button) |b| b.remove();
            self.button = null;
            self.on.store(false, .release);
        }

        fn drawLayer(self: *Self, hook: DrawHook, layers: *UiLayers, commands: usize, layer: i32) void {
            if (self.on.load(.acquire) and std.mem.indexOfScalar(i32, screen_layers, layer) != null) return;
            hook.original()(layers, commands, layer);
        }

        fn drawButton(self: *Self, _: W.Slot.Target) void {
            const on = self.on.load(.acquire);
            const lit: ui.StyleColors = if (on) ui.withStyleColor(.button, .button_active) else ui.withColor(.button, @as(u32, 0));
            defer lit.end();
            // Lucide's eye-off and eye, from Wraith's icon font
            if (ui.iconButton(if (on) "\u{e0bb}##clean_shot" else "\u{e0ba}##clean_shot", "")) self.on.store(!on, .release);
            ui.tooltip("{s} the game's HUD and menus, for a clean shot", .{if (on) "Show" else "Hide"});
        }
    };
}
