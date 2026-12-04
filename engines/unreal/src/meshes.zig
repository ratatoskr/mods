//! Every skeletal mesh the game's animating, where it is, and which are nearest the camera. An
//! animated mesh's main anim instance gets `BlueprintPostEvaluateAnimation` through `ProcessEvent`
//! each time it's animated, so that's where meshes are noted, and where others, like posing, hear
//! about them. Unreals before that event, like 4.18, hook the native `PostEvaluateAnimation` it
//! comes from instead. Also learns where meshes keep their bones as drawn, from the nearest.

const std = @import("std");
const sdk = @import("wraith_sdk");

const Unreal = @import("ue/Unreal.zig");
const post_evaluate = @import("ue/post_evaluate.zig");
const PostEvaluateFn = post_evaluate.PostEvaluateFn;
const Bones = @import("ue/Bones.zig").Bones;
const Loop = @import("loop.zig").Loop;
const Camera = @import("camera.zig").Camera;

const W = sdk.api.wraith;
const Mat4 = sdk.math.Mat4;
const gpa = std.heap.smp_allocator;
const log = sdk.log.scoped(.unreal);

/// Meshes posed at once, the nearest, till the player sets their own. Each costs some every frame.
pub const default_nearest = 32;
/// Frames the game animated anything in, after a mesh was last animated, before it's forgotten. A
/// paused world animates nothing, so its meshes stay.
const forget_after = 120;
/// Frames between finding where a mesh is, unless something wants it every frame.
const locate_every = 30;

pub const Mesh = struct {
    seen: u64 = 0,
    /// Its slot in the object array, to tell it's still there without reading it.
    slot: u32 = 0,
    /// Not a skeletal mesh.
    skip: bool = false,
    /// When it was last found, and where.
    located: ?u64 = null,
    to_world: Mat4 = .identity,
    distance: f32 = std.math.inf(f32),
};

pub const Offsets = struct {
    /// `BlueprintPostEvaluateAnimation`, through `ProcessEvent`.
    post_evaluate: ?usize,
    /// `UAnimInstance::PostEvaluateAnimation`, hooked where there's no Blueprint event.
    native: ?usize = null,
    /// `SkeletalMeshComponent.AnimScriptInstance`, its main one.
    anim_instance: usize,
    num_bones: Unreal.Call,
    to_world: Unreal.Call,
    /// `SkeletalMeshComponent`, the kind it poses.
    skeletal: usize,
    /// `LeaderPoseComponent`, `MasterPoseComponent` before 5.1: a weak pointer, its object index first.
    leader: ?usize = null,
};

/// Told about each mesh as it's animated, on the game thread.
pub const Listener = struct {
    context: *anyopaque,
    func: *const fn (*anyopaque, component: usize) void,
};

pub const Meshes = struct {
    ue: *const Unreal,
    loop: *Loop,
    camera: *const Camera,
    off: Offsets,
    bones: Bones,
    // Game thread only from here down
    map: std.AutoHashMapUnmanaged(usize, Mesh) = .empty,
    /// Counts frames the game animated anything in, which is what meshes are aged by.
    frame: u64 = 1,
    any_animated: bool = false,
    /// How many of the nearest are posed, from the player's setting. Any thread
    limit: std.atomic.Value(u32) = .init(default_nearest),
    limit_setting: ?W.Setting = null,
    nearest_list: std.ArrayList(usize) = .empty,
    /// `tick`'s and `lateCallback`'s, kept so they don't allocate every tick
    candidates: std.ArrayList(Candidate) = .empty,
    live: std.ArrayList(usize) = .empty,
    /// Where the nearest are every frame, rather than now and then, while something needs it.
    precise: bool = false,
    listener: ?Listener = null,
    /// Hidden meshes playing the Studio's clips: never picked or posed, just handed to their own listener.
    puppets: std.AutoHashMapUnmanaged(usize, void) = .empty,
    puppet_listener: ?Listener = null,
    native_hook: ?sdk.hooks.FnHook(PostEvaluateFn) = null,

    pub fn find(ue: *const Unreal, loop: *Loop, camera: *const Camera, missing: *[]const u8) !Meshes {
        const names = [_][]const u8{ "AnimInstance", "MeshComponent", "SkinnedMeshComponent", "SceneComponent", "SkeletalMeshComponent" };
        var found: [names.len]usize = undefined;
        ue.findIn("/Script/Engine", &names, &found);
        for (names, found) |n, f| if (f == 0) {
            missing.* = n;
            return error.MissingClass;
        };
        const anim, const mesh, const skinned, const scene, const skeletal = found;
        const anim_at = ue.offsetOf(skeletal, "AnimScriptInstance") orelse {
            missing.* = "AnimScriptInstance";
            return error.MissingProperty;
        };
        const blueprint = ue.functionNamed(anim, "BlueprintPostEvaluateAnimation");
        const native = if (blueprint == null) nativePostEvaluate(ue, skeletal, anim_at) else null;
        if (blueprint == null and native == null) {
            missing.* = "BlueprintPostEvaluateAnimation";
            return error.MissingFunction;
        }
        return .{
            .ue = ue,
            .loop = loop,
            .camera = camera,
            .off = .{
                .post_evaluate = blueprint,
                .native = native,
                .anim_instance = anim_at,
                .num_bones = try ue.callOf(skinned, "GetNumBones", &.{"ReturnValue"}, missing),
                .to_world = try ue.callOf(scene, "K2_GetComponentToWorld", &.{"ReturnValue"}, missing),
                .skeletal = skeletal,
                .leader = ue.offsetOf(skinned, "LeaderPoseComponent") orelse ue.offsetOf(skinned, "MasterPoseComponent"),
            },
            .bones = .{
                .ue = ue,
                .layout = .{ .doubles = ue.layout.doubles },
                .from = @intCast(ue.structSize(mesh) orelse return error.MissingClass),
                .to = @intCast(ue.structSize(skinned) orelse return error.MissingClass),
                .skeletal_from = @intCast(ue.structSize(skinned) orelse return error.MissingClass),
                .skeletal_to = @intCast(ue.structSize(skeletal) orelse return error.MissingClass),
            },
        };
    }

    /// From `SkeletalMeshComponent`'s class default, whose vtable is the class's own.
    fn nativePostEvaluate(ue: *const Unreal, skeletal: usize, anim_at: usize) ?usize {
        for (0..ue.objects.count()) |i| {
            const obj = ue.objects.get(i) orelse continue;
            if (ue.flagsOf(obj) & Unreal.class_default == 0 or ue.classOf(obj) != skeletal) continue;
            const f = post_evaluate.find(ue, obj, anim_at) orelse break;
            log.info("No BlueprintPostEvaluateAnimation, so posing hooks PostEvaluateAnimation", .{});
            return f;
        }
        return null;
    }

    /// Hooks the native post-evaluate, when that's what there is. Game thread or not, it's before
    /// the game animates anything with it.
    pub fn startNative(self: *Meshes) !void {
        const f = self.off.native orelse return;
        self.native_hook = try sdk.hooks.createFnWith(PostEvaluateFn, f, onNative, self, .{ .enabled = true });
    }

    fn onNative(self: *Meshes, hook: sdk.hooks.FnHook(PostEvaluateFn), anim_instance: usize) void {
        hook.original()(anim_instance);
        onPostEvaluate(self, anim_instance, null);
    }

    pub fn deinit(self: *Meshes) void {
        if (self.native_hook) |h| h.destroy();
        self.native_hook = null;
        if (self.limit_setting) |s| s.remove();
        self.map.deinit(gpa);
        self.nearest_list.deinit(gpa);
        self.candidates.deinit(gpa);
        self.live.deinit(gpa);
        self.puppets.deinit(gpa);
    }

    /// Takes `limit` from the player's setting, now and as it changes. Once it's where it stays.
    pub fn watchLimit(self: *Meshes) void {
        const w = sdk.wraith.root() orelse return;
        const setting = w.settings().add(.{
            .id = "posed_meshes",
            .name = "Characters posed at once",
            .help = "The nearest to the camera. More lets you pose a crowd, but each costs a little every frame.",
            .section = "Posing",
            .scope = .game,
            .kind = .number,
            .has_default = true,
            .default_value = .{ .number = default_nearest },
            .min = 1,
            .max = 512,
            .step = 1,
        }, .init(self, limitChanged)) catch |err| return log.warn("No setting for how many are posed, so it's {d}: {t}", .{ default_nearest, err });
        self.limit_setting = setting;
        self.limitChanged(setting);
    }

    fn limitChanged(self: *Meshes, setting: W.Setting) void {
        const v = setting.get() catch return;
        self.limit.store(@intFromFloat(@max(1, v.number)), .monotonic);
    }

    pub fn nearest(self: *const Meshes) []const usize {
        return self.nearest_list.items;
    }

    pub fn get(self: *const Meshes, component: usize) ?*const Mesh {
        return self.map.getPtr(component);
    }

    pub fn isNearest(self: *const Meshes, component: usize) bool {
        return std.mem.indexOfScalar(usize, self.nearest(), component) != null;
    }

    /// Game thread, at an anim instance's post-evaluate.
    pub fn onPostEvaluate(raw: *anyopaque, anim_instance: usize, _: ?*anyopaque) void {
        const self: *Meshes = @ptrCast(@alignCast(raw));
        // The engine's animating it right now, so plain reads are fine
        const mem = self.ue.mem;
        const component = mem.live(usize, anim_instance + self.ue.outerAt());
        if (component == 0) return;
        if (self.puppets.contains(component)) {
            if (self.puppet_listener) |l| if (mem.live(usize, component + self.off.anim_instance) == anim_instance) l.func(l.context, component);
            return;
        }
        const entry = self.map.getOrPut(gpa, component) catch return;
        if (!entry.found_existing) entry.value_ptr.* = .{ .skip = !self.ue.isLive(component, self.off.skeletal) };
        const mesh = entry.value_ptr;
        mesh.slot = self.ue.objects.slotOf(component);
        if (mesh.skip) return;
        // Linked and post-process anim instances get this too, but the main one's once a frame
        if (mem.live(usize, component + self.off.anim_instance) != anim_instance) return;
        // Draws another mesh's bones and leaves its own stale, so it's that one that's posed
        if (self.off.leader) |at| if (mem.live(i32, component + at) >= 0 and mem.live(i32, component + at + 4) != 0) return;
        mesh.seen = self.frame;
        self.any_animated = true;
        if (mesh.located == null or self.frame - mesh.located.? >= locate_every or (self.precise and self.isNearest(component))) {
            if (self.toWorld(component)) |m| {
                mesh.to_world = m;
                mesh.located = self.frame;
            }
        }
        self.bones.animated(component);
        if (self.listener) |l| l.func(l.context, component);
    }

    /// Game thread, once a tick. Ages meshes, forgets the ones the game's stopped animating, and
    /// picks the nearest.
    pub fn tick(self: *Meshes) void {
        if (self.any_animated) {
            self.frame += 1;
            self.any_animated = false;
        }
        var gone: std.ArrayList(usize) = .empty;
        defer gone.deinit(gpa);
        self.candidates.clearRetainingCapacity();
        var it = self.map.iterator();
        while (it.next()) |kv| {
            const m = kv.value_ptr;
            if (self.frame - m.seen > forget_after) {
                gone.append(gpa, kv.key_ptr.*) catch {};
                continue;
            }
            if (m.skip or m.located == null) continue;
            // The camera can move while the world's still
            if (self.camera.shown) |c| m.distance = m.to_world.getTranslation().distance(c.position);
            self.candidates.append(gpa, .{ .mesh = kv.key_ptr.*, .distance = m.distance }) catch break;
        }
        for (gone.items) |k| _ = self.map.remove(k);
        std.mem.sort(Candidate, self.candidates.items, {}, Candidate.nearer);
        const n = @min(self.candidates.items.len, self.limit.load(.monotonic));
        self.nearest_list.clearRetainingCapacity();
        self.nearest_list.ensureTotalCapacity(gpa, n) catch return;
        for (self.candidates.items[0..n]) |c| self.nearest_list.appendAssumeCapacity(c.mesh);
    }

    const Candidate = struct {
        mesh: usize,
        distance: f32,

        fn nearer(_: void, a: Candidate, b: Candidate) bool {
            return a.distance < b.distance;
        }
    };

    pub fn lateCallback(raw: *anyopaque) void {
        const self: *Meshes = @ptrCast(@alignCast(raw));
        if (self.bones.ready() and !self.bones.learningRequired()) return;
        // Only the ones still there, which it reads plainly. The nearest were picked a while back
        self.live.clearRetainingCapacity();
        for (self.nearest()) |c| {
            const m = self.map.getPtr(c) orelse continue;
            if (!self.ue.objects.isAt(c, m.slot)) continue;
            self.live.append(gpa, c) catch break;
        }
        const near = self.live.items;
        self.bones.learn(near, if (near.len > 0 and self.bones.arrays == null) self.numBones(near[0]) else null);
    }

    pub fn numBones(self: *Meshes, component: usize) ?u32 {
        var p: [32]u8 align(16) = @splat(0);
        const c = self.off.num_bones;
        if (c.size > p.len) return null;
        self.loop.call(component, c.function, p[0..c.size]);
        const n = std.mem.readInt(i32, p[c.params[0]..][0..4], .little);
        return if (n > 0 and n <= @import("ue/Bones.zig").max_total) @intCast(n) else null;
    }

    fn toWorld(self: *Meshes, component: usize) ?Mat4 {
        var p: [0x80]u8 align(16) = @splat(0);
        const c = self.off.to_world;
        if (c.size > p.len) return null;
        self.loop.call(component, c.function, p[0..c.size]);
        return self.bones.layout.read(@intFromPtr(&p) + c.params[0]);
    }
};
