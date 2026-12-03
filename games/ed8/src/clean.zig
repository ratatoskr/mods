//! Clean shot: skips the HUD's sprites and the minimap's draw.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;

pub fn Clean(comptime G: type) type {
    return struct {
        const Self = @This();
        const Sprites = G.SpriteRenderer;
        const DrawHook = sdk.hooks.FnHook(Sprites.Fns.draw);
        /// The games whose minimap's drawn by a function of its own
        const has_minimap = G.has(.Minimap, .draw);
        const MinimapHook = if (has_minimap) sdk.hooks.FnHook(G.Minimap.Fns.draw) else void;
        /// Reverie draws it in several ways from the field's own drawing
        const has_field = G.has(.Field, null);
        const FieldHook = if (has_field) sdk.hooks.FnHook(G.Field.Fns.render) else void;

        /// Any thread: Wraith's clean shot sets it, the game's drawing reads it
        on: std.atomic.Value(bool) = .init(false),
        draw: DrawHook = undefined,
        minimap: MinimapHook = if (has_minimap) undefined else {},
        field: FieldHook = if (has_field) undefined else {},
        clean_shot: ?W.Display.CleanShot = null,

        pub fn start(self: *Self) !void {
            self.draw = try sdk.hooks.createFnWith(Sprites.Fns.draw, try Sprites.addresses.draw(), onDraw, self, .{ .enabled = true });
            if (has_minimap) self.minimap = try sdk.hooks.createFnWith(G.Minimap.Fns.draw, try G.Minimap.addresses.draw(), onMinimap, self, .{ .enabled = true });
            if (has_field) self.field = try sdk.hooks.createFnWith(G.Field.Fns.render, try G.Field.addresses.render(), onField, self, .{ .enabled = true });
            self.clean_shot = try sdk.display.addCleanShot(self, onClean);
        }

        /// Leaves clean shot, and shows the UI again.
        pub fn stop(self: *Self) void {
            if (self.clean_shot) |c| c.remove();
            self.clean_shot = null;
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

        /// Wraith's clean shot went on or off. Render thread.
        fn onClean(self: *Self, on: bool) void {
            self.on.store(on, .release);
        }
    };
}
