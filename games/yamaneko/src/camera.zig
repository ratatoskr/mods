//! The scene's camera, as it's built each frame: the free camera moves it, then it's Wraith's view.
//! Following the player, it keeps its own pace while the world's slowed or paused; cutscenes' and
//! events' go at the world's, as in fdk.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;
const math = sdk.math;

/// Z up and right-handed, with yaw 0 facing +Y.
const entity = 0;
const space: sdk.scene.Space = .{ .up = .pos_z, .look = .pos_y, .left_handed = false, .metre = 1 };
const up: math.Vec3 = .init(0, 0, 1);

pub fn Camera(comptime G: type, comptime Speed: type) type {
    return struct {
        const Self = @This();
        const GameCamera = G.Camera;
        const LookAt = GameCamera.Fns.lookAt;
        const LookAtHook = sdk.hooks.FnHook(LookAt);
        /// Following the player at its own pace needs the game's speed and the scene's times
        const own_pace = Speed != void and G.has(.Camera, .scene);
        const UpdateHook = if (own_pace) sdk.hooks.FnHook(GameCamera.Fns.update) else void;
        const has_shake = G.has(.Camera, .shake);
        /// Nayuta's own moves of the eye and target, which steered it goes without
        const has_settle = G.has(.Camera, .settle);
        const SettleHook = if (has_settle) sdk.hooks.FnHook(GameCamera.Fns.settle) else void;
        const FitHook = if (has_settle) sdk.hooks.FnHook(GameCamera.Fns.fit) else void;

        tools: ?W.FreeCamera = null,
        speed: if (own_pace) ?*const Speed else void = if (own_pace) null else {},
        look_at: LookAtHook = undefined,
        update: UpdateHook = undefined,
        settle: SettleHook = undefined,
        fit: FitHook = undefined,
        /// While the steered eye and target go through `lookAt`. Game thread.
        steering: bool = false,
        /// The game's FoV option: the FoV it built over the one it was given. Game thread.
        fov_scale: f32 = 1,

        pub fn start(self: *Self) !void {
            self.tools = if (sdk.wraith.root()) |w| w.camera() else null;
            self.look_at = try sdk.hooks.createFnWith(LookAt, try GameCamera.addresses.lookAt(), onLookAt, self, .{ .enabled = true });
            if (own_pace) self.update = try sdk.hooks.createFnWith(GameCamera.Fns.update, try GameCamera.addresses.update(), onUpdate, self, .{ .enabled = true });
            if (has_settle) {
                self.settle = try sdk.hooks.createFnWith(GameCamera.Fns.settle, try GameCamera.addresses.settle(), onSettle, self, .{ .enabled = true });
                self.fit = try sdk.hooks.createFnWith(GameCamera.Fns.fit, try GameCamera.addresses.fit(), onFit, self, .{ .enabled = true });
            }
        }

        pub fn stop(_: *Self) void {}

        /// Following the player, it gets the scene's times at the game's own pace, then theirs back.
        fn onUpdate(self: *Self, hook: UpdateHook, camera: *GameCamera, event: i32, mode: i32) void {
            const pace = if (self.speed) |s| s.ownPace() else 1;
            const scene = camera.scene orelse return hook.original()(camera, event, mode);
            if (pace == 1 or event != 0 or camera.keyframes > 0) return hook.original()(camera, event, mode);
            const time = scene.time;
            const slowed = scene.slowed_time;
            scene.time = time * pace;
            scene.slowed_time = slowed * pace;
            defer {
                scene.time = time;
                scene.slowed_time = slowed;
            }
            hook.original()(camera, event, mode);
        }

        /// Steered copies go in, so the caller's own eye and target stay the game's.
        fn onLookAt(self: *Self, hook: LookAtHook, camera: *GameCamera, eye_in: ?*math.Vec4, target_in: ?*math.Vec4, fov: f32, snap: i32) void {
            const eye = eye_in orelse return hook.original()(camera, eye_in, target_in, fov, snap);
            const target = target_in orelse return hook.original()(camera, eye_in, target_in, fov, snap);
            var e = eye.*;
            var t = target.*;
            var f = fov;
            const roll = camera.roll;
            const steered = if (self.tools) |tools| self.steer(tools, camera, &e, &t, &f) else false;
            self.steering = steered or if (self.tools) |tools| tools.active() else false;
            defer self.steering = false;
            hook.original()(camera, &e, &t, f, snap);
            // Its roll's the game's again, for when the free camera lets go
            if (steered) camera.roll = roll;
            const built = fovOf(camera.proj) orelse return;
            if (f > 0) self.fov_scale = built / f;
            sdk.scene.setSpace(entity, space);
            sdk.scene.setCamera(entity, camera.view, camera.proj, .{ .fov = built, .near = camera.near, .far = camera.far });
        }

        /// While the game's steps don't run, the free camera still moves the view: from where it last
        /// looked, through `lookAt`. Game thread.
        pub fn refresh(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (comptime !G.has(.Field, null)) return;
            const tools = self.tools orelse return;
            if (!tools.active()) return;
            const field = (G.Field.instance() catch return) orelse return;
            const camera = &field.camera;
            var eye = camera.looked_eye;
            var target = camera.looked_target;
            const fov = (fovOf(camera.proj) orelse return) / self.fov_scale;
            self.onLookAt(self.look_at, camera, &eye, &target, fov, 1);
        }

        /// Steered, the target's left where it is, and kept as settled for when the free camera lets go.
        fn onSettle(self: *Self, hook: SettleHook, camera: *GameCamera, eye: ?*math.Vec4, target: ?*math.Vec4) void {
            if (!self.steering) return hook.original()(camera, eye, target);
            if (target) |t| camera.settled = t.*;
        }

        /// Steered, the map's fixed cameras don't move it.
        fn onFit(self: *Self, hook: FitHook, camera: *GameCamera, eye: ?*math.Vec4, target: ?*math.Vec4) void {
            if (!self.steering) hook.original()(camera, eye, target);
        }

        /// Whether it moved the camera. Steered, there's no shake.
        fn steer(self: *const Self, tools: W.FreeCamera, camera: *GameCamera, eye: *math.Vec4, target: *math.Vec4, fov: *f32) bool {
            var view: W.FreeCamera.State = .{
                .position = eye.xyz(),
                .aim = .target,
                .target = target.xyz(),
                .up = up,
                .roll = camera.roll,
                .fov = fov.* * self.fov_scale,
            };
            const before = view;
            tools.steer(entity, &view);
            if (std.meta.eql(view, before)) return false;
            eye.* = view.position.withW(eye.w);
            target.* = view.target.withW(target.w);
            fov.* = view.fov / self.fov_scale;
            camera.roll = view.roll;
            if (has_shake) camera.shake = .init(0, 0, 0, 0);
            return true;
        }
    };
}

/// The vertical FoV a perspective projection was built with.
fn fovOf(proj: math.Mat4) ?f32 {
    const y = proj.at(1, 1);
    if (!(y > 0)) return null;
    return 2 * std.math.atan(1 / y);
}

test "the FoV comes back out of the projection" {
    const proj: math.Mat4 = .perspective(0.75, 16.0 / 9.0, 0.1, 1000, .left);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), fovOf(proj).?, 1e-5);
}
