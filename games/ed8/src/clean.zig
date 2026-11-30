//! Clean shot: skips the HUD's sprites and the minimap's draw.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;
const ui = sdk.ui;

pub fn Clean(comptime G: type) type {
    return struct {
        const Self = @This();
        const Sprites = G.SpriteRenderer;
        const DrawHook = sdk.hooks.FnHook(Sprites.Fns.draw);
        /// The games whose minimap's drawn by a function of its own
        const has_minimap = @hasDecl(G, "Minimap") and @hasDecl(G.Minimap, "Fns") and @hasDecl(G.Minimap.Fns, "draw");
        const MinimapHook = if (has_minimap) sdk.hooks.FnHook(G.Minimap.Fns.draw) else void;
        /// Reverie draws it in several ways from the field's own drawing
        const has_field = @hasDecl(G, "Field");
        const FieldHook = if (has_field) sdk.hooks.FnHook(G.Field.Fns.render) else void;

        /// Any thread: the toolbar sets it, the game's drawing reads it
        on: std.atomic.Value(bool) = .init(false),
        draw: DrawHook = undefined,
        minimap: MinimapHook = if (has_minimap) undefined else {},
        field: FieldHook = if (has_field) undefined else {},
        part: sdk.slots.ScenePart = .{ .info = .{ .id = "clean_shot", .order = 450 } },
        button: ?W.Contribution = null,

        pub fn start(self: *Self) !void {
            self.draw = try sdk.hooks.createFnWith(Sprites.Fns.draw, try Sprites.addresses.draw(), onDraw, self, .{ .enabled = true });
            if (has_minimap) self.minimap = try sdk.hooks.createFnWith(G.Minimap.Fns.draw, try G.Minimap.addresses.draw(), onMinimap, self, .{ .enabled = true });
            if (has_field) self.field = try sdk.hooks.createFnWith(G.Field.Fns.render, try G.Field.addresses.render(), onField, self, .{ .enabled = true });
            // An older Wraith has no slots, so there's just no button
            self.button = sdk.slots.addScenePart("scene.toolbar", &self.part, self, drawButton) catch null;
        }

        /// Takes its button out of the scene window, and shows the UI again.
        pub fn stop(self: *Self) void {
            if (self.button) |b| b.remove();
            self.button = null;
            self.on.store(false, .release);
        }

        fn onDraw(self: *Self, hook: DrawHook, sprites: *Sprites, texture: usize, width: f32, height: f32, x: f32, y: f32, color: usize, uv: ?*f32, transform: usize, flags: u32) u64 {
            if (self.on.load(.acquire)) return 0;
            return hook.original()(sprites, texture, width, height, x, y, color, uv, transform, flags);
        }

        fn onMinimap(self: *Self, hook: MinimapHook, minimap: *G.Minimap) u64 {
            if (self.on.load(.acquire)) return 0;
            return hook.original()(minimap);
        }

        /// The minimap said to be hidden while the field draws, then back as it was.
        fn onField(self: *Self, hook: FieldHook, field: *G.Field) u64 {
            const minimap = field.minimap orelse return hook.original()(field);
            if (!self.on.load(.acquire)) return hook.original()(field);
            const state = minimap.state;
            minimap.state = 0;
            defer minimap.state = state;
            return hook.original()(field);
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
