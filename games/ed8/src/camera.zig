//! The game's camera, as its manager applies it: the free camera moves it, then it's Wraith's view.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;
const math = sdk.math;

/// Y is up, and it's right-handed, looking down -Z.
const entity = 0;
const space: sdk.scene.Space = .{ .up = .pos_y, .look = .neg_z, .left_handed = false, .metre = 1 };

/// Applies in the game's update are the view; others are extra passes. Scripted and battle cameras go at the world's speed.
pub fn Camera(comptime G: type, comptime Speed: type) type {
    return struct {
        const Self = @This();
        const Manager = G.CameraManager;
        const Apply = Manager.Fns.apply;
        const ApplyHook = sdk.hooks.FnHook(Apply);
        const ScriptedHook = sdk.hooks.FnHook(Manager.Fns.scripted);
        const BattleHook = sdk.hooks.FnHook(G.BattleCamera.Fns.update);
        /// III on keeps where it's headed and where it is; I and II have the one
        const two_sets = G.has(.CameraManager, .goal_eye);
        const onApply = if (two_sets) onApplySet else onApplyOne;
        const Set = struct { eye: *math.Vec3, target: *math.Vec3, angles: *math.Vec3, fov: *f32 };

        /// In battle's camera update on this thread, whose time's scaled already.
        threadlocal var in_battle: bool = false;

        tools: ?W.FreeCamera = null,
        speed: ?*const Speed = null,
        apply: ApplyHook = undefined,
        scripted: ScriptedHook = undefined,
        battle: BattleHook = undefined,

        pub fn start(self: *Self) !void {
            self.tools = if (sdk.wraith.root()) |w| w.camera() else null;
            self.apply = try sdk.hooks.createFnWith(Apply, try Manager.addresses.apply(), onApply, self, .{ .enabled = true });
            self.scripted = try sdk.hooks.createFnWith(Manager.Fns.scripted, try Manager.addresses.scripted(), onScripted, self, .{ .enabled = true });
            self.battle = try sdk.hooks.createFnWith(G.BattleCamera.Fns.update, try G.BattleCamera.addresses.update(), onBattle, self, .{ .enabled = true });
        }

        pub fn stop(_: *Self) void {}

        fn onApplySet(self: *Self, hook: ApplyHook, manager: *Manager, smoothed: bool, shake: bool) void {
            hook.original()(manager, smoothed, shake);
            if (!self.isView(smoothed)) return;
            sdk.scene.setSpace(entity, space);
            // Steered, it's applied again without the game's sway and shake
            if (self.tools) |t| if (steer(t, manager, smoothed)) {
                const roll = manager.shake_roll;
                manager.shake_roll = 0;
                hook.original()(manager, smoothed, false);
                manager.shake_roll = roll;
            };
            const view = viewOf(manager.basis, manager.placed_eye) orelse return;
            sdk.scene.setCamera(entity, view, manager.proj, .{ .fov = manager.applied_fov, .near = manager.near, .far = manager.far });
        }

        fn onApplyOne(self: *Self, hook: ApplyHook, manager: *Manager) void {
            hook.original()(manager);
            if (!self.isView(true)) return;
            sdk.scene.setSpace(entity, space);
            // Applied again from where we put it, without the shake
            const steered = if (self.tools) |t| steer(t, manager, true) else false;
            if (steered) {
                const shaking = manager.shaking;
                manager.shaking = 0;
                hook.original()(manager);
                manager.shaking = shaking;
            }
            const eye = if (!steered and manager.shaking != 0) manager.eye.add(manager.shake) else manager.eye;
            const view = viewOf(manager.basis, eye) orelse return;
            sdk.scene.setCamera(entity, view, manager.proj, .{ .fov = manager.applied_fov, .near = manager.near, .far = manager.far });
        }

        fn onScripted(self: *Self, hook: ScriptedHook, manager: *Manager, dt: f32) void {
            hook.original()(manager, if (in_battle) dt else dt * self.factor());
        }

        /// Battle's camera isn't the player's, so all of it goes at the world's speed.
        fn onBattle(self: *Self, hook: BattleHook, camera: *G.BattleCamera, dt: f32) void {
            in_battle = true;
            defer in_battle = false;
            hook.original()(camera, dt * self.factor());
        }

        fn factor(self: *const Self) f32 {
            return if (self.speed) |s| s.factor() else 1;
        }

        /// Whether this apply's the view. Without the update hooked, just the smoothed set's.
        fn isView(self: *const Self, smoothed: bool) bool {
            const s = self.speed orelse return smoothed;
            return if (s.hooked()) s.inUpdate() else smoothed;
        }

        /// Whether it moved the camera, in the set that apply used.
        fn steer(tools: W.FreeCamera, m: *Manager, smoothed: bool) bool {
            const set = setOf(m, smoothed);
            const eye = set.eye;
            const target = set.target;
            const angles = set.angles;
            const fov = set.fov;
            const up = upOf(angles.x);
            var view: W.FreeCamera.State = .{
                .position = eye.*,
                .aim = .target,
                .target = target.*,
                .up = .init(0, up, 0),
                .roll = angles.z,
                .fov = fov.*,
            };
            const before = view;
            tools.steer(entity, &view);
            if (std.meta.eql(view, before)) return false;
            eye.* = view.position;
            target.* = view.target;
            // Its roll's from +Y up, and the game keeps -Y while pitched over, a half turn round
            angles.z = if (up < 0) view.roll - std.math.pi else view.roll;
            fov.* = view.fov;
            return true;
        }

        fn setOf(m: *Manager, smoothed: bool) Set {
            return if (!two_sets or smoothed)
                .{ .eye = &m.eye, .target = &m.target, .angles = &m.angles, .fov = &m.fov }
            else
                .{ .eye = &m.goal_eye, .target = &m.goal_target, .angles = &m.goal_angles, .fov = &m.goal_fov };
        }
    };
}

/// Up's -Y while pitch is past straight up or down, as the game has it.
fn upOf(pitch: f32) f32 {
    return if (pitch >= std.math.pi / 2.0 and pitch <= 3 * std.math.pi / 2.0) -1 else 1;
}

/// The view from the rotation the game built, its rows right, up and back, and the eye.
fn viewOf(basis: math.Mat4, eye: math.Vec3) ?math.Mat4 {
    const world: math.Mat4 = .fromRows(basis.row(0), basis.row(1), basis.row(2), eye.withW(1));
    return world.inverse();
}

test "the view takes the eye to the origin, looking down -Z" {
    const eye: math.Vec3 = .init(1, 2, 3);
    const view = viewOf(math.Mat4.identity, eye).?;
    try std.testing.expectApproxEqAbs(@as(f32, -1), view.row(3).x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -3), view.row(3).z, 1e-6);
}

test "up flips past straight up" {
    try std.testing.expectEqual(@as(f32, 1), upOf(0.3));
    try std.testing.expectEqual(@as(f32, -1), upOf(std.math.pi));
}
