//! Where a camera's picture lands when it isn't the whole window: its viewport rect, or a uGUI `RawImage`
//! showing its texture. A matrix after the projection, so Wraith's overlay lines up with it.

const std = @import("std");
const sdk = @import("wraith_sdk");
const engine_ = @import("engine.zig");
const Scene = @import("scene.zig").Scene;

const W = sdk.api.wraith;
const Handle = engine_.Handle;
const Mat4 = sdk.math.Mat4;
const Vec3 = sdk.math.Vec3;
const local = sdk.mem.Memory.local;

/// Unity's `Rect`.
const Rect = extern struct { x: f32 = 0, y: f32 = 0, width: f32 = 1, height: f32 = 1 };

const Calls = struct {
    camera_rect: ?*const fn (Handle, *Rect) callconv(.c) void = null,
    target: ?*const fn (Handle) callconv(.c) Handle = null,
    rect: ?*const fn (Handle, *Rect) callconv(.c) void = null,
    local_to_world: ?*const fn (Handle, *Mat4) callconv(.c) void = null,
    root_canvas: ?*const fn (Handle) callconv(.c) Handle = null,
    render_mode: ?*const fn (Handle) callconv(.c) i32 = null,
    world_camera: ?*const fn (Handle) callconv(.c) Handle = null,
    world_to_camera: ?*const fn (Handle, *Mat4) callconv(.c) void = null,
    projection: ?*const fn (Handle, *Mat4) callconv(.c) void = null,
    width: ?*const fn () callconv(.c) i32 = null,
    height: ?*const fn () callconv(.c) i32 = null,
    active: ?*const fn (Handle) callconv(.c) bool = null,

    const names = .{
        .camera_rect = .{ "UnityEngine.Camera", "get_rect_Injected", "INTERNAL_get_rect" },
        .target = .{ "UnityEngine.Camera", "get_targetTexture" },
        .rect = .{ "UnityEngine.RectTransform", "get_rect_Injected", "INTERNAL_get_rect" },
        .local_to_world = .{ "UnityEngine.Transform", "get_localToWorldMatrix_Injected", "INTERNAL_get_localToWorldMatrix" },
        .root_canvas = .{ "UnityEngine.Canvas", "get_rootCanvas" },
        .render_mode = .{ "UnityEngine.Canvas", "get_renderMode" },
        .world_camera = .{ "UnityEngine.Canvas", "get_worldCamera" },
        .world_to_camera = .{ "UnityEngine.Camera", "get_worldToCameraMatrix_Injected", "INTERNAL_get_worldToCameraMatrix" },
        .projection = .{ "UnityEngine.Camera", "get_projectionMatrix_Injected", "INTERNAL_get_projectionMatrix" },
        .width = .{ "UnityEngine.Screen", "get_width" },
        .height = .{ "UnityEngine.Screen", "get_height" },
        .active = .{ "UnityEngine.Behaviour", "get_isActiveAndEnabled" },
    };
};

/// How often it looks again for what shows a texture, in frames.
const search_frames = 60;

pub const Viewport = struct {
    managed: ?W.Managed = null,
    calls: Calls = .{},
    /// `RawImage`'s, from the start of the object
    texture_field: ?usize = null,
    uv_field: ?usize = null,
    /// The last image found showing `shown`
    shown: Handle = .none,
    image: ?struct { object: Handle, transform: Handle } = null,
    searched: u32 = 0,

    /// Blocks while the game's runtime looks.
    pub fn start(self: *Viewport, managed: W.Managed) void {
        self.managed = managed;
        self.calls = engine_.findOptionalCalls(Calls, Calls.names, managed);
        const image = "UnityEngine.UI.RawImage";
        self.texture_field = engine_.lookup.fieldOffset(managed, image, "m_Texture") catch null;
        self.uv_field = engine_.lookup.fieldOffset(managed, image, "m_UVRect") catch null;
    }

    /// Main thread. From `camera`'s clip space to the screen's, or identity for the whole window.
    pub fn of(self: *Viewport, scene: ?*Scene, camera: Handle, frame: u32) Mat4 {
        var m: Mat4 = .identity;
        // Its part of what it renders to
        if (self.calls.camera_rect) |get| {
            var r: Rect = .{};
            get(camera, &r);
            if (valid(r)) m = place(r.x * 2 - 1, r.y * 2 - 1, (r.x + r.width) * 2 - 1, (r.y + r.height) * 2 - 1);
        }
        const texture = if (self.calls.target) |get| get(camera) else .none;
        if (texture == .none) return m;
        const on_screen = self.showing(scene, texture, frame) orelse return m;
        return m.mul(on_screen);
    }

    /// Where the image showing `texture` puts it, from the texture's clip space to the screen's.
    fn showing(self: *Viewport, scene: ?*Scene, texture: Handle, frame: u32) ?Mat4 {
        if (texture != self.shown or self.image == null) {
            if (frame -% self.searched < search_frames and texture == self.shown) return null;
            self.searched = frame;
            self.shown = texture;
            self.image = null;
            const s = scene orelse return null;
            var images: std.ArrayList(@import("scene.zig").Found) = .empty;
            defer images.deinit(std.heap.smp_allocator);
            _ = s.objectsOfType(std.heap.smp_allocator, "UnityEngine.UI.RawImage", &images) catch return null;
            for (images.items) |f| {
                if (self.textureOf(f.object) != texture) continue;
                if (self.calls.active) |active| if (!active(f.object)) continue;
                self.image = .{ .object = f.object, .transform = f.transform };
                break;
            }
        }
        const image = self.image orelse return null;
        // Changed or gone, so look again next time
        if (self.textureOf(image.object) != texture) {
            self.image = null;
            return null;
        }
        return self.placed(image.object, image.transform);
    }

    fn textureOf(self: *const Viewport, image: Handle) Handle {
        const offset = self.texture_field orelse return .none;
        const object = engine_.pin(image);
        defer object.release();
        if (object.at == 0) return .none;
        return engine_.handleOf(local.load(usize, object.at + offset) catch return .none);
    }

    fn uvOf(self: *const Viewport, image: Handle) Rect {
        const offset = self.uv_field orelse return .{};
        const object = engine_.pin(image);
        defer object.release();
        if (object.at == 0) return .{};
        const r = local.load(Rect, object.at + offset) catch return .{};
        return if (valid(r)) r else .{};
    }

    /// The image's corners on screen, in clip space, with only the part of the texture it shows.
    fn placed(self: *const Viewport, image: Handle, transform: Handle) ?Mat4 {
        const c = self.calls;
        const get_rect = c.rect orelse return null;
        const to_world = c.local_to_world orelse return null;
        const managed = self.managed orelse return null;
        var r: Rect = .{};
        get_rect(transform, &r);
        var l2w: Mat4 = .identity;
        to_world(transform, &l2w);
        const lo = l2w.transformPoint(.{ .x = r.x, .y = r.y });
        const hi = l2w.transformPoint(.{ .x = r.x + r.width, .y = r.y + r.height });
        // Through the canvas it's on, which decides what its world is
        const canvas_object = (engine_.invoke(managed, "UnityEngine.UI.Graphic", "get_canvas", image, &.{}) catch return null).object;
        var canvas = engine_.handleOf(canvas_object);
        if (canvas == .none) return null;
        if (c.root_canvas) |root| canvas = engine_.some(root(canvas)) orelse canvas;
        const mode = if (c.render_mode) |get| get(canvas) else 0;
        const camera = if (mode == 1) if (c.world_camera) |get| get(canvas) else .none else .none;
        const a, const b = if (mode == 0 or (mode == 1 and camera == .none)) blk: {
            // Overlay: its world is the screen's pixels
            const w: f32 = @floatFromInt(if (c.width) |get| get() else return null);
            const h: f32 = @floatFromInt(if (c.height) |get| get() else return null);
            if (w <= 0 or h <= 0) return null;
            break :blk .{ Vec3{ .x = lo.x / w * 2 - 1, .y = lo.y / h * 2 - 1 }, Vec3{ .x = hi.x / w * 2 - 1, .y = hi.y / h * 2 - 1 } };
        } else if (mode == 1) blk: {
            const wtc = c.world_to_camera orelse return null;
            const proj = c.projection orelse return null;
            var view: Mat4 = .identity;
            var p: Mat4 = .identity;
            wtc(camera, &view);
            proj(camera, &p);
            const vp = view.mul(p);
            break :blk .{ vp.transformPoint(lo), vp.transformPoint(hi) };
        } else return null;
        // Only the part of the texture its uvRect says
        const uv = self.uvOf(image);
        const x0 = a.x - (b.x - a.x) * uv.x / uv.width;
        const y0 = a.y - (b.y - a.y) * uv.y / uv.height;
        return place(x0, y0, x0 + (b.x - a.x) / uv.width, y0 + (b.y - a.y) / uv.height);
    }
};

fn valid(r: Rect) bool {
    return r.width > 0 and r.height > 0 and std.math.isFinite(r.x + r.y + r.width + r.height);
}

/// From clip space's -1 to 1 to `x0`..`x1` and `y0`..`y1`, row-vector style.
fn place(x0: f32, y0: f32, x1: f32, y1: f32) Mat4 {
    var m: Mat4 = .identity;
    m.m[0] = (x1 - x0) / 2;
    m.m[12] = (x1 + x0) / 2;
    m.m[5] = (y1 - y0) / 2;
    m.m[13] = (y1 + y0) / 2;
    return m;
}

test "a texture's clip space lands where it's shown" {
    const testing = std.testing;
    // The right half of the screen
    const m = place(0, -1, 1, 1);
    const left = m.transformPoint(.{ .x = -1, .y = -1 });
    const right = m.transformPoint(.{ .x = 1, .y = 1 });
    try testing.expectApproxEqAbs(0, left.x, 1e-6);
    try testing.expectApproxEqAbs(-1, left.y, 1e-6);
    try testing.expectApproxEqAbs(1, right.x, 1e-6);
    try testing.expectApproxEqAbs(1, right.y, 1e-6);
}
