//! Clean shot: holds the HUD's fade, which the game eases to none for events, at none. Ys IX's Nox
//! gauge fades apart from it, and its sparks are effects of their own, on the HUD's layer. Nayuta's
//! HUD has no fade, so its draw's left out, as events do.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;
const ui = sdk.ui;

pub fn Clean(comptime G: type) type {
    return struct {
        const Self = @This();
        const has_gauge = G.has(.Scene, .gauge_fade);
        const has_effects = G.has(.Effects, null);
        const EffectsHook = if (has_effects) sdk.hooks.FnHook(G.Effects.Fns.draw) else void;
        const has_hud_draw = G.has(.Game, .drawHud);
        const HudHook = if (has_hud_draw) sdk.hooks.FnHook(G.Game.Fns.drawHud) else void;
        /// The HUD's layer of effects
        const hud_layer = 6;

        /// Any thread: the toolbar sets it, the game's thread reads it
        on: std.atomic.Value(bool) = .init(false),
        part: sdk.slots.ScenePart = .{ .info = .{ .id = "clean_shot", .order = 450 } },
        button: ?W.Contribution = null,
        effects: EffectsHook = undefined,
        hud: HudHook = undefined,

        pub fn start(self: *Self) !void {
            if (has_hud_draw) self.hud = try sdk.hooks.createFnWith(G.Game.Fns.drawHud, try G.Game.addresses.drawHud(), onHud, self, .{ .enabled = true });
            if (has_effects) self.effects = try sdk.hooks.createFnWith(G.Effects.Fns.draw, try G.Effects.addresses.draw(), onEffects, self, .{ .enabled = true });
            // An older Wraith has no slots, so there's just no button
            self.button = sdk.slots.addScenePart("scene.toolbar", &self.part, self, drawButton) catch null;
        }

        /// Takes its button out of the scene window. The game eases its HUD back in.
        pub fn stop(self: *Self) void {
            if (self.button) |b| b.remove();
            self.button = null;
            self.on.store(false, .release);
        }

        /// After each time step, which eases the fades: none while on. Game thread.
        pub fn afterStep(ctx: *anyopaque, scene: *G.Scene) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.on.load(.acquire)) return;
            scene.hud_fade = 0;
            if (has_gauge) scene.gauge_fade = 0;
        }

        fn onEffects(self: *Self, hook: EffectsHook, effects: *G.Effects, a: i32, layer: u32, view: ?*anyopaque, proj: ?*anyopaque, b: u32, c: i32, d: i32, e: i32, g: i32, h: i32, i: i32) u64 {
            if (layer == hud_layer and self.on.load(.acquire)) return 0;
            return hook.original()(effects, a, layer, view, proj, b, c, d, e, g, h, i);
        }

        fn onHud(self: *Self, hook: HudHook, game: *G.Game, a: i32, field: ?*anyopaque) u64 {
            if (self.on.load(.acquire)) return 0;
            return hook.original()(game, a, field);
        }

        fn drawButton(self: *Self, _: W.Slot.Target) void {
            const on = self.on.load(.acquire);
            const lit: ui.StyleColors = if (on) ui.withStyleColor(.button, .button_active) else ui.withColor(.button, @as(u32, 0));
            defer lit.end();
            // Lucide's eye-off and eye, from Wraith's icon font
            if (ui.iconButton(if (on) "\u{e0bb}##clean_shot" else "\u{e0ba}##clean_shot", "")) self.on.store(!on, .release);
            ui.tooltip("{s} the game's HUD, for a clean shot", .{if (on) "Show" else "Hide"});
        }
    };
}
