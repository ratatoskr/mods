//! The game's camera, right after the camera manager sets it each frame. The free camera gets to move
//! it, Lens sets its near clip and shift, then it's Wraith's view of the game, for posing
//! and anything else drawing over the world. For any game's types, `G`, with a `CameraManager` and
//! `Camera` of its own layout. A manager either holds the camera and applies one of its controllers
//! to it, like Daybreak's, or is the camera, like Ys X's, and just updates.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;
const ui = sdk.ui;
const Look = @import("look.zig").Look;

/// Lens. Zero for the game's own.
const Lens = struct {
    /// Metres
    near: f32 = 0,
    shift_x: f32 = 0,
    shift_y: f32 = 0,

    fn any(l: Lens) bool {
        return l.near > 0 or l.shift_x != 0 or l.shift_y != 0;
    }
};

/// The game's camera in the scene. Y is up, and it's right-handed, looking down -Z.
const entity = 0;
const space: sdk.scene.Space = .{ .up = .pos_y, .look = .neg_z, .left_handed = false, .metre = 1 };

/// `Speed` is the game's `speed.Speed`, which the camera asks for its own pace, and `NearFade` its
/// `near_fade.NearFade`, which Lens can switch.
pub fn Camera(comptime G: type, comptime Speed: type, comptime NearFade: type) type {
    return struct {
        const Self = @This();
        const Manager = G.CameraManager;
        const GameCamera = G.Camera;
        const Apply = Manager.Fns.applyCamera;
        const ApplyHook = sdk.hooks.FnHook(Apply);
        /// It applies one of several controllers, by index
        const indexed = @typeInfo(Apply).@"fn".param_types.len == 3;
        pub const has_look = @hasDecl(G, "Graphics");
        /// Sky's camera has no shift, so Lens is just its near clip there
        const has_shift = @hasField(GameCamera, "shift_x");

        /// The game's own, kept while Lens has its own on, to put back after.
        const Gave = struct { camera: *GameCamera, near: f32, shift_x: f32, shift_y: f32 };

        tools: ?W.FreeCamera = null,
        /// The camera keeps its own pace while the world's slowed or paused
        speed: ?*const Speed = null,
        near_fade: ?*NearFade = null,
        /// Look, set each frame after the camera, so it can focus ahead of it. Only for
        /// games whose graphics are known.
        look: if (has_look) ?*Look(G) else void = if (has_look) null else {},
        apply: ApplyHook = undefined,
        lock: sdk.sync.RwLock = .{},
        /// Under `lock`: what the Lens section asks for
        lens: Lens = .{},
        lens_part: sdk.slots.ScenePart = .{ .info = .{ .id = "lens", .kind = "camera", .title = "Lens", .presentation = .foldout, .open = true, .order = 300 } },
        lens_section: ?W.Contribution = null,
        // Game thread
        gave: ?Gave = null,
        /// The manager and controller the game last applied, for applying it while the world's
        /// stopped. Game thread.
        last: ?struct { manager: *Manager, index: i32 } = null,

        pub fn start(self: *Self) !void {
            self.tools = if (sdk.wraith.root()) |w| w.camera() else null;
            self.apply = try sdk.hooks.createFnWith(Apply, try Manager.addresses.applyCamera(), if (indexed) applyIndexed else applyAlone, self, .{ .enabled = true });
            // An older Wraith has no slots, so there's just no Lens
            self.lens_section = sdk.slots.addScenePart("scene.inspector", &self.lens_part, self, drawLens) catch null;
        }

        /// Takes Lens out of the scene window. The game's own come back next frame.
        pub fn stop(self: *Self) void {
            if (self.lens_section) |c| c.remove();
            self.lens_section = null;
            self.lock.lock();
            defer self.lock.unlock();
            self.lens = .{};
        }

        /// While the world's stopped, the camera's applied by us. Game thread.
        pub fn whilePaused(ctx: *anyopaque, dt: f32) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const last = self.last orelse return;
            self.applyCamera(self.apply, last.manager, dt, last.index);
        }

        fn applyIndexed(self: *Self, hook: ApplyHook, manager: *Manager, dt: f32, index: i32) void {
            self.applyCamera(hook, manager, dt, index);
        }

        fn applyAlone(self: *Self, hook: ApplyHook, manager: *Manager, dt: f32) void {
            self.applyCamera(hook, manager, dt, 0);
        }

        /// The camera a manager sets: the one it holds, or itself.
        fn cameraOf(manager: *Manager) ?*GameCamera {
            if (comptime @hasField(Manager, "camera")) return manager.camera;
            return @ptrCast(@alignCast(manager));
        }

        fn applyCamera(self: *Self, hook: ApplyHook, manager: *Manager, dt: f32, index: i32) void {
            self.last = .{ .manager = manager, .index = index };
            const paced = if (self.speed) |s| s.ownPace(dt) else dt;
            if (indexed) hook.original()(manager, paced, index) else hook.original()(manager, paced);
            const camera = cameraOf(manager) orelse return;
            sdk.scene.setSpace(entity, space);
            if (self.tools) |t| steer(t, camera);
            self.applyLens(camera);
            if (has_look) if (self.look) |l| l.apply(camera);
            sdk.scene.setCamera(entity, camera.view, camera.proj, .{ .fov = camera.fov, .near = camera.near, .far = camera.far });
        }

        /// Lens's near clip and shift, every frame while either's on, else the game's back once.
        fn applyLens(self: *Self, camera: *GameCamera) void {
            const want = blk: {
                self.lock.lockShared();
                defer self.lock.unlockShared();
                break :blk self.lens;
            };
            // Another camera, like after loading, has its own to keep
            if (self.gave) |g| if (g.camera != camera) {
                self.gave = null;
            };
            if (!want.any()) {
                const g = self.gave orelse return;
                camera.near = g.near;
                if (has_shift) {
                    camera.shift_x = g.shift_x;
                    camera.shift_y = g.shift_y;
                }
                camera.updateMatrices();
                self.gave = null;
                return;
            }
            const g = self.gave orelse made: {
                self.gave = .{ .camera = camera, .near = camera.near, .shift_x = if (has_shift) camera.shift_x else 0, .shift_y = if (has_shift) camera.shift_y else 0 };
                break :made self.gave.?;
            };
            camera.near = if (want.near > 0) want.near else g.near;
            if (has_shift) {
                camera.shift_x = g.shift_x + want.shift_x;
                camera.shift_y = g.shift_y + want.shift_y;
            }
            camera.updateMatrices();
        }

        fn drawLens(self: *Self, _: W.Slot.Target) void {
            self.lock.lock();
            defer self.lock.unlock();
            const l = &self.lens;
            ui.setNextItemWidth(200);
            _ = ui.sliderWith("Near clip", &l.near, 0, 1, .{ .format = if (l.near > 0) "%.3f m" else "Game's" });
            ui.tooltip("How close things can be before they're cut away. Lower for close-ups. 0 is the game's.", .{});
            if (has_shift) drawShift(l);
            if (self.near_fade) |f| if (f.canKeep()) {
                var never = f.never.load(.acquire);
                if (ui.checkbox("Don't fade characters", &never)) f.never.store(never, .release);
                ui.tooltip("Characters the camera gets close to stay solid, rather than fading out.", .{});
            };
            ui.textDisabled("For the game's camera.", .{});
        }

        fn drawShift(l: *Lens) void {
            ui.setNextItemWidth(200);
            _ = ui.sliderWith("Shift across", &l.shift_x, -1, 1, .{ .format = "%.2f" });
            ui.tooltip("Slides the picture sideways without turning the camera, like a tilt-shift lens. Right-click for none.", .{});
            if (ui.contextMenu("##shift_x")) |m| {
                defer m.end();
                if (ui.menuItem("None", .{})) l.shift_x = 0;
            }
            ui.setNextItemWidth(200);
            _ = ui.sliderWith("Shift up", &l.shift_y, -1, 1, .{ .format = "%.2f" });
            ui.tooltip("Slides the picture up or down without tilting, so upright lines stay upright. Right-click for none.", .{});
            if (ui.contextMenu("##shift_y")) |m| {
                defer m.end();
                if (ui.menuItem("None", .{})) l.shift_y = 0;
            }
        }

        fn steer(tools: W.FreeCamera, camera: *GameCamera) void {
            var view: W.FreeCamera.State = .{
                .position = camera.eye,
                .aim = .target,
                .target = camera.target,
                .up = camera.up,
                .roll = camera.roll,
                .fov = camera.fov,
            };
            const before = view;
            tools.steer(entity, &view);
            if (std.meta.eql(view, before)) return;
            camera.eye = view.position;
            camera.target = view.target;
            camera.up = view.up;
            camera.roll = view.roll;
            camera.fov = view.fov;
            camera.updateMatrices();
        }
    };
}
