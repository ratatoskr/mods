//! Hands posing the nearest characters' skeletons as Unreal animates them. Edits go in at their
//! anim instance's post-evaluate, after IK and before the component places what's held in its
//! bones' sockets, into the bones it's just animated, so held things follow and they're drawn with
//! the edits, as Kai and Brio do it.
//!
//! While posing's open, the meshes being posed are held so the engine animates every bone of them
//! every frame: at their full detail, with no update rate optimizations or tick interval, which
//! games use to animate far or minor characters less. In a paused world they're kept ticking with
//! their animation's rate at 0, along with meshes that copy their bones, like clothes. It all goes
//! back as posing closes. Blend shapes, morph targets in Unreal, go through morphs.zig.
//!
//! A mesh attached to a posed one, like a sword in a hand's socket, is an object attached to the
//! socket's bone. One that isn't animated is one bone: its place on what it hangs off.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;

const Unreal = @import("ue/Unreal.zig");
const FName = Unreal.FName;
const Loop = @import("loop.zig").Loop;
const World = @import("ue/World.zig");
const Meshes = @import("meshes.zig").Meshes;
const morphs_ = @import("morphs.zig");
const Morphs = morphs_.Morphs;
const RefPose = @import("ue/RefPose.zig");

const Mat4 = sdk.math.Mat4;
const gpa = std.heap.smp_allocator;
const log = sdk.log.scoped(.unreal);

/// Frames held meshes keep ticking once posing closes in a paused world, so they're drawn
/// without the edits again.
const release_after = 3;
/// Writes remembered for each bone. Unreal 4.18 passes three arrays around.
const wrote_kept = 4;
/// Components climbed looking for the posed mesh one's attached to.
const max_climb = 8;
/// How deep under a posed mesh it looks for ones that aren't animated.
const max_attached_depth = 3;
/// Ticks a placed one goes unposed before it gets the game's place back.
const placed_stale = 2;

pub const Offsets = struct {
    bone_name: Unreal.Call,
    parent_bone: Unreal.Call,
    /// `ActorComponent.SetTickableWhenPaused`, and `PrimaryComponentTick.bTickEvenWhenPaused` for
    /// what it was.
    tickable: ?Unreal.Call,
    tickable_bit: ?Unreal.Bit,
    /// `SkeletalMeshComponent.GlobalAnimRateScale`.
    rate: ?usize,
    /// `SkinnedMeshComponent.SetForcedLOD`, 1 for the most detailed, and `ForcedLodModel`.
    forced_lod: ?Unreal.Call,
    forced_lod_at: ?usize,
    /// `SkinnedMeshComponent.bEnableUpdateRateOptimizations`.
    uro: ?Unreal.Bit,
    /// `PrimaryComponentTick.TickInterval`.
    interval: ?usize,
    skinned: usize,
    /// `LeaderPoseComponent`, `MasterPoseComponent` before UE5.1, a weak pointer to the mesh a
    /// mesh copies its bones from.
    leader: ?usize,
    /// `SceneComponent.AttachParent` and `AttachSocketName`, what a component hangs off and where.
    attach_parent: ?usize,
    attach_socket: ?usize,
    /// `SkinnedMeshComponent.GetSocketBoneName`, the bone a socket's on.
    socket_bone: ?Unreal.Call,
    /// For held meshes that aren't animated: what's attached, its place, and getting and setting it.
    attach_children: ?usize,
    relative_location: ?usize,
    relative_rotation: ?usize,
    relative_scale: ?usize,
    socket_transform: ?Unreal.Call,
    set_relative: ?Unreal.Call,
};

/// Where an entity's bones are read and written.
const Source = union(enum) {
    /// The bones the game's just animated, in its mesh's space
    animated: usize,
    /// One bone, the component's place on what it hangs off, for a mesh that isn't animated
    placed: usize,
};

/// A character's skeleton, and what it was before posing's edits.
const Skeleton = struct {
    /// All its bones, and how many posing gets, which can be fewer.
    total: u32,
    count: u32,
    /// Each posed bone's index among all of them: the ones the mesh animates.
    map: []u32,
    /// Of the mesh's `RequiredBones` it was built for, 0 for all of them.
    required: u64 = 0,
    name: []const u8,
    /// Its mesh's slot in the object array, to tell it's still there without reading it.
    slot: u32,
    bones: []sdk.scene.Bone,
    /// Each posed bone at rest, relative to its posed parent, or empty if that can't be read
    rest: []sdk.scene.Transform = &.{},
    /// As the game last animated or placed it.
    base: []Mat4,
    /// One bone, its place. Nothing sets it again, so it gets the game's back once it isn't posed.
    placed: bool = false,
    /// `Posing.ticks` when it was last posed
    posed_at: u32 = 0,
    edited: bool = false,
    /// Hashes of what posing last wrote into each bone, the last few times, 0 where it didn't.
    wrote: [][wrote_kept]u64,
    ring: u8 = 0,
    /// Its blend shapes, over it and the meshes that follow it.
    shapes: []morphs_.Shape = &.{},
    shape_list: []sdk.scene.Shape = &.{},
    /// The posed mesh it's attached to, else 0, and the socket and bone there.
    holder: usize = 0,
    socket: FName = .{ .index = 0, .number = 0 },
    /// Its holder's been looked for
    checked: bool = false,
    bone_buf: [64]u8 = undefined,
    bone_len: u8 = 0,
    arena: std.heap.ArenaAllocator,
};

/// A mesh that copies its bones from another, by the other's object index.
const Follower = struct { leader: u32, component: usize, slot: u32 };

/// Writes a mesh's bones from somewhere else, as it's just been animated.
pub const Clips = struct {
    context: *anyopaque,
    func: *const fn (*anyopaque, component: usize, bones: @import("ue/Bones.zig").Array) void,
};

/// A mesh being held, and what to put back.
const Held = struct {
    component: usize,
    /// Its slot in the object array, to tell it's still there without reading it.
    slot: u32,
    /// Copies its bones from a held mesh, so it's only kept ticking through a pause.
    follower: bool = false,
    uro: bool = false,
    interval: f32 = 0,
    lod: i32 = 0,
    /// At full detail, once the player's picked it or edited it, till posing closes.
    detailed: bool = false,
    /// Set while it's kept ticking through a pause.
    frozen: ?struct { rate: f32, tickable: bool } = null,
};

/// What a frame's posing works in, as big as the biggest skeleton and shape list so far.
const Scratch = struct {
    matrices: std.ArrayList(Mat4) = .empty,
    input: std.ArrayList(Mat4) = .empty,
    stale: std.ArrayList(bool) = .empty,
    weights: std.ArrayList(f32) = .empty,
    weights_in: std.ArrayList(f32) = .empty,

    fn make() !*Scratch {
        const s = try gpa.create(Scratch);
        s.* = .{};
        return s;
    }

    fn deinit(s: *Scratch) void {
        s.matrices.deinit(gpa);
        s.input.deinit(gpa);
        s.stale.deinit(gpa);
        s.weights.deinit(gpa);
        s.weights_in.deinit(gpa);
    }

    /// `list` at `n` long, or null out of memory.
    fn room(comptime T: type, list: *std.ArrayList(T), n: usize) ?[]T {
        list.resize(gpa, n) catch return null;
        return list.items;
    }
};

pub const Posing = struct {
    service: W.Posing,
    ue: *const Unreal,
    loop: *Loop,
    meshes: *Meshes,
    world: *const World,
    off: Offsets,
    /// Null if this Unreal's missing what blend shapes need.
    morphs: ?Morphs,
    /// Null if meshes' rest poses can't be found.
    ref_pose: ?RefPose,
    scratch: *Scratch,
    // Game thread only from here down
    skeletons: std.AutoHashMapUnmanaged(usize, Skeleton) = .empty,
    held: std.ArrayList(Held) = .empty,
    /// Every mesh that follows another, found as posing opens and as the world pauses.
    followers: std.ArrayList(Follower) = .empty,
    /// Counts `tick`s, for telling what wasn't posed lately.
    ticks: u32 = 0,
    was_active: bool = false,
    /// Puts the Studio's clip into a mesh's bones before they're read.
    clips: ?Clips = null,
    was_paused: bool = false,
    release_in: u8 = 0,
    active: bool = false,

    /// Null without posing.
    pub fn find(ue: *const Unreal, loop: *Loop, meshes: *Meshes, world: *const World, missing: *[]const u8) !?Posing {
        const service = (sdk.wraith.root() orelse return null).posing();
        const names = [_][]const u8{ "SkinnedMeshComponent", "SkeletalMeshComponent", "ActorComponent", "TickFunction", "SceneComponent" };
        var found: [names.len]usize = undefined;
        ue.findIn("/Script/Engine", &names, &found);
        for (names[0..3], found[0..3]) |n, f| if (f == 0) {
            missing.* = n;
            return error.MissingClass;
        };
        const skinned, const skeletal, const component, const tick_function, const scene = found;
        var ignored: []const u8 = "";
        const tick_at = if (tick_function != 0) ue.offsetOf(component, "PrimaryComponentTick") else null;
        const off: Offsets = .{
            .bone_name = try ue.callOf(skinned, "GetBoneName", &.{ "BoneIndex", "ReturnValue" }, missing),
            .parent_bone = try ue.callOf(skinned, "GetParentBone", &.{ "BoneName", "ReturnValue" }, missing),
            .tickable = ue.callOf(component, "SetTickableWhenPaused", &.{"bTickableWhenPaused"}, &ignored) catch null,
            .tickable_bit = if (tick_at) |t| if (ue.bitOf(tick_function, "bTickEvenWhenPaused")) |b| .{ .offset = t + b.offset, .mask = b.mask } else null else null,
            .rate = ue.offsetOf(skeletal, "GlobalAnimRateScale"),
            .forced_lod = ue.callOf(skinned, "SetForcedLOD", &.{"InNewForcedLOD"}, &ignored) catch null,
            .forced_lod_at = ue.offsetOf(skinned, "ForcedLodModel"),
            .uro = ue.bitOf(skinned, "bEnableUpdateRateOptimizations"),
            .interval = if (tick_at) |t| if (ue.offsetOf(tick_function, "TickInterval")) |i| t + i else null else null,
            .skinned = skinned,
            .leader = ue.offsetOf(skinned, "LeaderPoseComponent") orelse ue.offsetOf(skinned, "MasterPoseComponent"),
            .attach_parent = if (scene != 0) ue.offsetOf(scene, "AttachParent") else null,
            .attach_socket = if (scene != 0) ue.offsetOf(scene, "AttachSocketName") else null,
            .socket_bone = ue.callOf(skinned, "GetSocketBoneName", &.{ "InSocketName", "ReturnValue" }, &ignored) catch null,
            .attach_children = if (scene != 0) ue.offsetOf(scene, "AttachChildren") else null,
            .relative_location = if (scene != 0) ue.offsetOf(scene, "RelativeLocation") else null,
            .relative_rotation = if (scene != 0) ue.offsetOf(scene, "RelativeRotation") else null,
            .relative_scale = if (scene != 0) ue.offsetOf(scene, "RelativeScale3D") else null,
            .socket_transform = if (scene != 0) ue.callOf(scene, "GetSocketTransform", &.{ "InSocketName", "TransformSpace", "ReturnValue" }, &ignored) catch null else null,
            .set_relative = if (scene != 0) ue.callOf(scene, "K2_SetRelativeTransform", &.{ "NewTransform", "bTeleport" }, &ignored) catch null else null,
        };
        if (off.tickable == null or off.rate == null) log.info("Posing while the world's paused won't show, since this Unreal's missing SetTickableWhenPaused or GlobalAnimRateScale", .{});
        var morph_missing: []const u8 = "";
        const morphs = Morphs.find(ue, loop, &morph_missing) catch |err| blk: {
            log.info("No posing blend shapes, since this Unreal's missing {s}: {t}", .{ morph_missing, err });
            break :blk null;
        };
        return .{
            .service = service,
            .ue = ue,
            .loop = loop,
            .meshes = meshes,
            .world = world,
            .off = off,
            .morphs = morphs,
            .ref_pose = RefPose.find(ue, .{ .doubles = ue.layout.doubles }, skinned),
            .scratch = try Scratch.make(),
        };
    }

    pub fn deinit(self: *Posing) void {
        var it = self.skeletons.valueIterator();
        while (it.next()) |s| s.arena.deinit();
        self.skeletons.deinit(gpa);
        self.held.deinit(gpa);
        self.followers.deinit(gpa);
        self.scratch.deinit();
        gpa.destroy(self.scratch);
    }

    /// Game thread, once a tick, after `Meshes.tick`.
    pub fn tick(self: *Posing) void {
        self.active = self.service.active();
        self.meshes.precise = self.active;
        const paused = self.world.paused();
        // What follows what, as posing opens, and again as the world pauses
        if (self.active and (!self.was_active or (paused and !self.was_paused))) self.findFollowers();
        // Closed, nothing's posed, so the blend shapes go back to the game's
        if (self.was_active and !self.active) self.unshapeAll();
        self.ticks +%= 1;
        self.unplace(false);
        self.was_active = self.active;
        self.holdWhileOpen(paused);
        self.was_paused = paused;
        // One gone or no longer posed, one a tick
        var it = self.skeletons.iterator();
        while (it.next()) |kv| {
            const sk = kv.value_ptr;
            const done = if (sk.placed) !sk.edited and self.ticks -% sk.posed_at > placed_stale else self.meshes.get(kv.key_ptr.*) == null;
            if (!done) continue;
            sk.arena.deinit();
            self.skeletons.removeByPtr(kv.key_ptr);
            break;
        }
    }

    /// Game thread, as a mesh's been animated.
    pub fn onAnimated(raw: *anyopaque, component: usize) void {
        const self: *Posing = @ptrCast(@alignCast(raw));
        if (!self.active or !self.meshes.bones.ready() or !self.meshes.isNearest(component)) return;
        self.pose(component);
    }

    /// Hands posing the bones the game's just animated, then what it holds that isn't.
    fn pose(self: *Posing, component: usize) void {
        const mesh = self.meshes.get(component) orelse return;
        const bones = self.meshes.bones.justAnimated(component) orelse return;
        if (self.clips) |c| c.func(c.context, component, bones);
        const sk = self.skeletonOf(component, bones.count) orelse return;
        self.poseFrom(component, sk, .{ .animated = bones.data }, mesh.to_world);
        if (sk.shapes.len > 0 and self.skeletons.getPtr(component) != null) self.poseShapes(component, sk);
        self.poseAttached(component, component, 0);
    }

    /// Hands posing `sk`'s bones from `source`, in `to_world`'s space, and writes back changes.
    fn poseFrom(self: *Posing, component: usize, sk: *Skeleton, source: Source, to_world: Mat4) void {
        const n = sk.count;
        const s = self.scratch;
        const input = Scratch.room(Mat4, &s.input, n) orelse return;
        const matrices = Scratch.room(Mat4, &s.matrices, n) orelse return;
        const stales = Scratch.room(bool, &s.stale, n) orelse return;
        // Bones the game didn't set again still have what posing wrote, like ones nothing's
        // skinned to, which Unreal never animates, or all of them when it calls this without
        // animating. They start from as the game last set them instead.
        for (input, stales, sk.wrote, 0..) |*m, *stale, wrote, i| {
            // Only bones posing's written lately can have its writes in
            const written = std.mem.indexOfNone(u64, &wrote, &.{0}) != null;
            stale.* = written and std.mem.indexOfScalar(u64, &wrote, self.mark(source, sk.map[i])) != null;
            if (stale.*) m.* = sk.base[i] else {
                m.* = self.read(source, sk.map[i]);
                sk.base[i] = m.*;
            }
        }
        @memcpy(matrices, input);
        self.findHolder(component, sk);
        sk.posed_at = self.ticks;
        const id = self.idOf(component);
        // Where the player's moved it; what's held follows its bones
        var placed = to_world;
        const moved = sk.holder == 0 and self.service.place(id, &placed);
        sdk.scene.setSkeleton(id, sk.name, placed, sk.bones);
        if (sk.rest.len > 0) sdk.scene.setRest(id, sk.rest);
        if (sk.holder != 0) sdk.scene.setAttached(id, self.idOf(sk.holder), sk.bone_buf[0..sk.bone_len]);
        self.service.pose(id, &matrices[0]);
        // Back into the component's own space, from where it's moved to
        if (moved) if (to_world.inverse()) |back| {
            const change = placed.mul(back);
            for (matrices) |*m| m.* = m.mul(change);
        };
        sk.edited = false;
        // Unreal passes arrays around, so a bone can have what posing wrote a few frames back
        sk.ring = (sk.ring + 1) % wrote_kept;
        for (matrices, input, stales, sk.wrote, 0..) |m, in, stale, *wrote, i| {
            const changed = !m.approxEql(in, 1e-6);
            // A stale bone has an old edit in, which may be gone now
            if (changed or stale) self.write(source, sk.map[i], m);
            wrote[sk.ring] = if (changed) self.mark(source, sk.map[i]) else 0;
            sk.edited = sk.edited or changed;
        }
    }

    fn read(self: *const Posing, source: Source, i: usize) Mat4 {
        const layout = self.meshes.bones.layout;
        return switch (source) {
            .animated => |data| layout.read(data + i * layout.size()),
            .placed => |component| self.relativeOf(component),
        };
    }

    fn write(self: *Posing, source: Source, i: usize, m: Mat4) void {
        const layout = self.meshes.bones.layout;
        switch (source) {
            .animated => |data| layout.write(data + i * layout.size(), m),
            .placed => |component| self.setRelative(component, m),
        }
    }

    /// Bone `i` now, to tell if it's what posing wrote.
    fn mark(self: *const Posing, source: Source, i: usize) u64 {
        const layout = self.meshes.bones.layout;
        switch (source) {
            .animated => |data| return boneHash(data + i * layout.size(), layout.size()),
            .placed => |component| {
                const size: usize = if (layout.doubles) 3 * @sizeOf(f64) else 3 * @sizeOf(f32);
                var h: std.hash.Wyhash = .init(0);
                for ([_]usize{ self.off.relative_location.?, self.off.relative_rotation.?, self.off.relative_scale.? }) |at| {
                    h.update(@as([*]const u8, @ptrFromInt(component + at))[0..size]);
                }
                return h.final();
            },
        }
    }

    /// The meshes attached under `at` that aren't animated, each as one bone.
    fn poseAttached(self: *Posing, mesh: usize, at: usize, depth: usize) void {
        const o = self.off;
        if (o.attach_children == null or o.relative_location == null or o.relative_rotation == null or o.relative_scale == null or o.socket_transform == null or o.set_relative == null) return;
        const kids: Unreal.TArray = self.ue.mem.live(Unreal.TArray, at + o.attach_children.?);
        if (kids.data == 0 or kids.num <= 0) return;
        const list: [*]const usize = @ptrFromInt(kids.data);
        for (list[0..@intCast(kids.num)]) |kid| {
            if (kid == 0 or self.ue.isA(kid, "SkinnedMeshComponent")) continue;
            if (self.ue.isA(kid, "MeshComponent")) self.posePlaced(kid);
            if (depth + 1 < max_attached_depth) self.poseAttached(mesh, kid, depth + 1);
        }
    }

    /// A mesh that isn't animated, as one bone on what it hangs off.
    fn posePlaced(self: *Posing, component: usize) void {
        const parent = self.ue.mem.live(usize, component + self.off.attach_parent.?);
        if (parent == 0) return;
        const on = self.socketWorld(parent, self.socketOf(component)) orelse return;
        const sk = self.placedSkeleton(component) orelse return;
        self.poseFrom(component, sk, .{ .placed = component }, on);
    }

    fn socketOf(self: *const Posing, component: usize) FName {
        return self.ue.nameFrom(@as([*]const u8, @ptrFromInt(component + self.off.attach_socket.?))[0..self.ue.name_size]);
    }

    /// Placed ones not posed lately, or all with `all` or posing closed, get the game's place back.
    fn unplace(self: *Posing, all: bool) void {
        var it = self.skeletons.iterator();
        while (it.next()) |kv| {
            const sk = kv.value_ptr;
            if (!sk.placed or !sk.edited) continue;
            if (!all and self.active and self.ticks -% sk.posed_at <= placed_stale) continue;
            sk.edited = false;
            const component = kv.key_ptr.*;
            if (!self.ue.objects.isAt(component, sk.slot)) continue;
            const source: Source = .{ .placed = component };
            if (std.mem.indexOfScalar(u64, &sk.wrote[0], self.mark(source, 0)) != null) self.write(source, 0, sk.base[0]);
            sk.wrote[0] = @splat(0);
        }
    }

    /// Its place on what it hangs off, from its location, rotation in degrees, and scale.
    fn relativeOf(self: *const Posing, component: usize) Mat4 {
        const doubles = self.meshes.bones.layout.doubles;
        const loc = self.vector(component + self.off.relative_location.?, doubles);
        const rot = self.vector(component + self.off.relative_rotation.?, doubles);
        const scale = self.vector(component + self.off.relative_scale.?, doubles);
        return .transform(loc, @import("camera.zig").quatOf(.{ rot.x, rot.y, rot.z }), scale);
    }

    /// Three floats, or doubles from UE5 on.
    fn vector(self: *const Posing, at: usize, doubles: bool) sdk.math.Vec3 {
        if (doubles) {
            const v = self.ue.mem.live([3]f64, at);
            return .{ .x = @floatCast(v[0]), .y = @floatCast(v[1]), .z = @floatCast(v[2]) };
        }
        const v = self.ue.mem.live([3]f32, at);
        return .{ .x = v[0], .y = v[1], .z = v[2] };
    }

    /// Where `socket` of `component` is in the world, or the component itself for None.
    fn socketWorld(self: *Posing, component: usize, socket: FName) ?Mat4 {
        const c = self.off.socket_transform.?;
        var p: [256]u8 align(16) = @splat(0);
        if (c.size > p.len) return null;
        self.ue.putName(p[c.params[0]..], socket);
        // RTS_World
        p[c.params[1]] = 0;
        self.loop.call(component, c.function, p[0..c.size]);
        return self.meshes.bones.layout.read(@intFromPtr(&p) + c.params[2]);
    }

    /// Its place on what it hangs off, not swept.
    fn setRelative(self: *Posing, component: usize, place: Mat4) void {
        const c = self.off.set_relative.?;
        var p: [1024]u8 align(16) = @splat(0);
        if (c.size > p.len) return;
        self.meshes.bones.layout.write(@intFromPtr(&p) + c.params[0], place);
        p[c.params[1]] = 1;
        self.loop.call(component, c.function, p[0..c.size]);
    }

    /// Hands posing the blend shapes as the animation has them, and puts posing's over them, or
    /// hands back the ones it's let go of.
    fn poseShapes(self: *Posing, component: usize, sk: *Skeleton) void {
        const m = &(self.morphs orelse return);
        const anim = self.ue.mem.live(usize, component + self.meshes.off.anim_instance);
        if (anim == 0) return;
        const s = self.scratch;
        const n = sk.shapes.len;
        const weights_in = Scratch.room(f32, &s.weights_in, n) orelse return;
        const weights = Scratch.room(f32, &s.weights, n) orelse return;
        for (sk.shapes, weights_in) |sh, *w| w.* = m.weight(anim, sh.name);
        @memcpy(weights, weights_in);
        sdk.scene.set(self.idOf(component), .{ .shapes = sk.shape_list });
        self.service.shapes(self.idOf(component), &weights[0]);
        for (sk.shapes, weights, weights_in) |*sh, w, in| m.set(sh, if (w != in) w else null);
    }

    /// A character, or an object if it's attached to one.
    fn idOf(self: *const Posing, component: usize) sdk.scene.Id {
        const held = if (self.skeletons.getPtr(component)) |sk| sk.holder != 0 else false;
        return if (held) sdk.scene.object(component) else sdk.scene.character(component);
    }

    /// The posed mesh `component` hangs off, and the bone its socket's on.
    fn findHolder(self: *Posing, component: usize, sk: *Skeleton) void {
        const up = self.off.attach_parent orelse return;
        const socket_at = self.off.attach_socket orelse return;
        var at = component;
        const holder, const socket = for (0..max_climb) |_| {
            const parent = self.ue.mem.live(usize, at + up);
            if (parent == 0 or parent == component) break .{ 0, FName{ .index = 0, .number = 0 } };
            if (self.skeletons.getPtr(parent)) |p| if (p.holder != component) {
                break .{ parent, self.ue.nameFrom(@as([*]const u8, @ptrFromInt(at + socket_at))[0..self.ue.name_size]) };
            };
            at = parent;
        } else .{ 0, FName{ .index = 0, .number = 0 } };
        if (sk.checked and holder == sk.holder and socket.index == sk.socket.index and socket.number == sk.socket.number) return;
        sk.checked = true;
        sk.holder = holder;
        sk.socket = socket;
        sk.bone_len = 0;
        if (holder == 0) return;
        const parent = self.skeletons.getPtr(holder).?;
        // None is the mesh itself, so its root bone
        var buf: [256]u8 = undefined;
        const bone = if (socket.index == 0) parent.bones[0].name else self.ue.nameText(self.socketBone(holder, socket), &buf) orelse parent.bones[0].name;
        sk.bone_len = @intCast(@min(bone.len, sk.bone_buf.len));
        @memcpy(sk.bone_buf[0..sk.bone_len], bone[0..sk.bone_len]);
    }

    /// The bone `socket` of `mesh` is on, or the socket if it's a bone.
    fn socketBone(self: *Posing, mesh: usize, socket: FName) FName {
        const c = self.off.socket_bone orelse return socket;
        var p: [32]u8 align(16) = @splat(0);
        if (c.size > p.len) return socket;
        self.ue.putName(p[c.params[0]..], socket);
        self.loop.call(mesh, c.function, p[0..c.size]);
        const bone = self.ue.nameFrom(p[c.params[1]..]);
        return if (bone.index != 0) bone else socket;
    }

    /// Every blend shape back to the game's.
    fn unshapeAll(self: *Posing) void {
        const m = &(self.morphs orelse return);
        var it = self.skeletons.valueIterator();
        while (it.next()) |sk| for (sk.shapes) |*sh| {
            if (sh.set != null and self.ue.objects.isAt(sh.component, sh.slot)) m.set(sh, null);
        };
    }

    fn boneHash(at: usize, stride: usize) u64 {
        return std.hash.Wyhash.hash(0, @as([*]const u8, @ptrFromInt(at))[0..stride]);
    }

    /// Edited meshes back as the game last animated them, and held ones let go, as the plugin
    /// goes. Game thread only.
    pub fn restore(self: *Posing) void {
        const layout = self.meshes.bones.layout;
        var it = self.skeletons.iterator();
        while (it.next()) |kv| {
            const sk = kv.value_ptr;
            if (sk.placed or !sk.edited or !self.ue.objects.isAt(kv.key_ptr.*, sk.slot)) continue;
            sk.edited = false;
            const bones = self.meshes.bones.drawn(kv.key_ptr.*) orelse continue;
            if (bones.count != sk.total) continue;
            for (sk.base[0..sk.count], sk.map) |m, i| layout.write(bones.data + i * layout.size(), m);
        }
        self.unshapeAll();
        self.unplace(true);
        self.release();
    }

    /// Its skeleton, built afresh if its bone count's changed.
    fn skeletonOf(self: *Posing, component: usize, count: u32) ?*Skeleton {
        const required = self.meshes.bones.requiredOf(component, count);
        const hash = if (required) |r| std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(r)) else 0;
        const entry = self.skeletons.getOrPut(gpa, component) catch return null;
        if (entry.found_existing) {
            if (entry.value_ptr.total == count and entry.value_ptr.required == hash) return entry.value_ptr;
            entry.value_ptr.arena.deinit();
        }
        entry.value_ptr.* = self.build(component, required, hash) catch {
            self.skeletons.removeByPtr(entry.key_ptr);
            return null;
        };
        return if (entry.value_ptr.total == count) entry.value_ptr else null;
    }

    /// A placed one's skeleton, one bone named after it.
    fn placedSkeleton(self: *Posing, component: usize) ?*Skeleton {
        const entry = self.skeletons.getOrPut(gpa, component) catch return null;
        if (entry.found_existing) return entry.value_ptr;
        entry.value_ptr.* = self.buildPlaced(component) catch {
            self.skeletons.removeByPtr(entry.key_ptr);
            return null;
        };
        return entry.value_ptr;
    }

    /// Named after its actor, unless that's what it hangs off's too, else itself.
    fn buildPlaced(self: *Posing, component: usize) !Skeleton {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owner = self.ue.mem.live(usize, component + self.ue.outerAt());
        const parent = self.ue.mem.live(usize, component + self.off.attach_parent.?);
        const parent_owner = if (parent != 0) self.ue.mem.live(usize, parent + self.ue.outerAt()) else 0;
        var buf: [256]u8 = undefined;
        const name = try a.dupe(u8, self.ue.nameOfLive(if (owner != 0 and owner != parent_owner) owner else component, &buf) orelse "?");
        const bones = try a.alloc(sdk.scene.Bone, 1);
        bones[0] = .{ .name = name, .parent = -1 };
        const map = try a.alloc(u32, 1);
        map[0] = 0;
        const wrote = try a.alloc([wrote_kept]u64, 1);
        wrote[0] = @splat(0);
        return .{
            .total = 1,
            .count = 1,
            .map = map,
            .name = name,
            .slot = self.ue.objects.slotOf(component),
            .bones = bones,
            .base = try a.alloc(Mat4, 1),
            .placed = true,
            .wrote = wrote,
            .arena = arena,
        };
    }

    /// Bone names and parents, from the component, and what it's called after its actor. Just
    /// `required`'s bones, if it has a list, since the rest keep whatever they last had.
    fn build(self: *Posing, component: usize, required: ?[]const u16, hash: u64) !Skeleton {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const total = self.meshes.numBones(component) orelse return error.NoBones;
        if (total == 0) return error.NoBones;
        const fnames = try a.alloc(FName, total);
        const parents = try a.alloc(i32, total);
        // Parents come before children
        for (0..total) |i| {
            fnames[i] = self.boneName(component, @intCast(i));
            const parent_name = self.parentBone(component, fnames[i]);
            parents[i] = for (fnames[0..i], 0..) |f, j| {
                if (f.index == parent_name.index and f.number == parent_name.number) break @intCast(j);
            } else -1;
        }
        const map = try a.alloc(u32, if (required) |r| r.len else total);
        if (required) |r| {
            for (map, r) |*m, k| m.* = k;
        } else for (map, 0..) |*m, k| m.* = @intCast(k);
        const n: u32 = @intCast(map.len);
        // Where each of all the bones is among the posed ones
        const posed = try a.alloc(i32, total);
        @memset(posed, -1);
        for (map, 0..) |k, i| posed[k] = @intCast(i);
        const bones = try a.alloc(sdk.scene.Bone, n);
        var buf: [256]u8 = undefined;
        for (map, bones) |k, *b| {
            const text = self.ue.nameText(.{ .index = fnames[k].index, .number = 0 }, &buf) orelse "?";
            // The nearest posed one up, in case a parent's left out
            var p = parents[k];
            while (p >= 0 and posed[@intCast(p)] < 0) p = parents[@intCast(p)];
            b.* = .{ .name = try a.dupe(u8, text), .parent = if (p >= 0) posed[@intCast(p)] else -1 };
        }
        const outer = self.ue.mem.live(usize, component + self.ue.outerAt());
        const owner = if (outer != 0) outer else component;
        var shapes: std.ArrayList(morphs_.Shape) = .empty;
        var list: std.ArrayList(sdk.scene.Shape) = .empty;
        if (self.morphs) |*m| {
            // A face is often its own mesh following the body
            var with: [16]usize = undefined;
            with[0] = component;
            var k: usize = 1;
            const index = self.ue.objects.slotOf(component);
            for (self.followers.items) |f| {
                if (f.leader != index or k == with.len) continue;
                // Found as posing opened, so it could be gone
                if (!self.ue.objects.isAt(f.component, f.slot)) continue;
                with[k] = f.component;
                k += 1;
            }
            m.collect(a, with[0..k], &shapes, &list) catch {};
        }
        return .{
            .total = total,
            .count = n,
            .map = map,
            .required = hash,
            .name = try a.dupe(u8, self.ue.nameOfLive(owner, &buf) orelse "?"),
            .slot = self.ue.objects.slotOf(component),
            .bones = bones,
            .rest = try self.restOf(a, component, fnames, parents, map, bones),
            .base = try a.alloc(Mat4, n),
            .wrote = blk: {
                const w = try a.alloc([wrote_kept]u64, n);
                @memset(w, @splat(0));
                break :blk w;
            },
            .shapes = shapes.items,
            .shape_list = list.items,
            .arena = arena,
        };
    }

    /// The posed bones at rest, each relative to its posed parent, or empty if they can't be read.
    fn restOf(self: *Posing, a: std.mem.Allocator, component: usize, fnames: []const FName, parents: []const i32, map: []const u32, bones: []const sdk.scene.Bone) ![]sdk.scene.Transform {
        const ref = if (self.ref_pose) |*r| r else return &.{};
        const total: u32 = @intCast(fnames.len);
        const locals = try a.alloc(Mat4, total);
        if (!ref.read(component, total, fnames[0], locals)) return &.{};
        // In the component's space, for bones whose parent's left out
        const space = try a.alloc(Mat4, total);
        for (locals, parents, 0..) |l, p, i| space[i] = if (p >= 0) l.mul(space[@intCast(p)]) else l;
        const out = try a.alloc(sdk.scene.Transform, map.len);
        for (map, bones, out) |k, b, *t| {
            const p: i32 = if (b.parent >= 0) @intCast(map[@intCast(b.parent)]) else -1;
            const m = if (p == parents[k]) locals[k] else if (p >= 0) space[k].mul(space[@intCast(p)].inverse() orelse return &.{}) else space[k];
            t.* = .{
                .position = m.getTranslation(),
                .rotation = m.rotation(),
                .scale = .{ .x = m.row(0).xyz().length(), .y = m.row(1).xyz().length(), .z = m.row(2).xyz().length() },
            };
        }
        return out;
    }

    fn boneName(self: *Posing, component: usize, index: i32) FName {
        var p: [32]u8 align(16) = @splat(0);
        const c = self.off.bone_name;
        if (c.size > p.len) return .{ .index = 0, .number = 0 };
        std.mem.writeInt(i32, p[c.params[0]..][0..4], index, .little);
        self.loop.call(component, c.function, p[0..c.size]);
        return self.ue.nameFrom(p[c.params[1]..]);
    }

    fn parentBone(self: *Posing, component: usize, name: FName) FName {
        var p: [32]u8 align(16) = @splat(0);
        const c = self.off.parent_bone;
        if (c.size > p.len) return .{ .index = 0, .number = 0 };
        self.ue.putName(p[c.params[0]..], name);
        self.loop.call(component, c.function, p[0..c.size]);
        return self.ue.nameFrom(p[c.params[1]..]);
    }

    /// Holds the meshes being posed while posing's open, and lets them go as it closes, a few
    /// frames later in a paused world.
    fn holdWhileOpen(self: *Posing, paused: bool) void {
        if (self.active) {
            self.release_in = release_after;
            for (self.meshes.nearest()) |c| self.hold(c);
            if (paused) self.holdFollowers();
            for (self.held.items) |*h| {
                if (!self.ue.objects.isAt(h.component, h.slot)) continue;
                if (paused) self.freeze(h) else self.thaw(h);
            }
            return;
        }
        if (self.held.items.len == 0) return;
        if (paused and self.release_in > 0) {
            self.release_in -= 1;
            return;
        }
        self.release();
    }

    /// Every bone, every frame. Games can change these back as they like, so it's every tick. Plain
    /// reads and writes, since it's every tick and the game was animating it a moment ago. Full
    /// detail costs the most, so only once the player's picked it or edited it.
    fn hold(self: *Posing, component: usize) void {
        // From the nearest, which can have gone since it was last animated
        const slot = (self.meshes.get(component) orelse return).slot;
        if (!self.ue.objects.isAt(component, slot)) return;
        const mem = self.ue.mem;
        const o = self.off;
        const h = for (self.held.items) |*h| {
            if (h.component == component) break h;
        } else blk: {
            self.held.append(gpa, .{
                .component = component,
                .slot = slot,
                .uro = if (o.uro) |b| mem.live(u8, component + b.offset) & b.mask != 0 else false,
                .interval = if (o.interval) |i| mem.live(f32, component + i) else 0,
                .lod = if (o.forced_lod_at) |l| mem.live(i32, component + l) else 0,
            }) catch return;
            break :blk &self.held.items[self.held.items.len - 1];
        };
        if (o.uro) |b| {
            const v = mem.live(u8, component + b.offset);
            if (v & b.mask != 0) mem.setLive(u8, component + b.offset, v & ~b.mask);
        }
        if (o.interval) |i| {
            if (mem.live(f32, component + i) != 0) mem.setLive(f32, component + i, 0);
        }
        if (!h.detailed) h.detailed = self.service.wanted(sdk.scene.character(component));
        if (h.detailed) if (o.forced_lod_at) |l| {
            if (mem.live(i32, component + l) != 1) self.setInt(component, o.forced_lod, 1);
        };
    }

    /// Every mesh that copies its bones from another. One look through every object, so only as
    /// posing opens and as the world pauses, since nothing new comes along while it's paused.
    fn findFollowers(self: *Posing) void {
        self.followers.clearRetainingCapacity();
        const leader = self.off.leader orelse return;
        for (0..self.ue.objects.countPlain()) |i| {
            const obj = self.ue.objects.getPlain(i);
            if (!self.ue.isLive(obj, self.off.skinned)) continue;
            // A weak pointer, its object's index then serial number
            const index = self.ue.mem.live(i32, obj + leader);
            if (index < 0) continue;
            self.followers.append(gpa, .{ .leader = @intCast(index), .component = obj, .slot = @intCast(i) }) catch return;
        }
    }

    /// Meshes that copy their bones from a held one. They only take them as they tick, which a
    /// paused world doesn't do.
    fn holdFollowers(self: *Posing) void {
        if (self.followers.items.len == 0) return;
        var leaders: std.ArrayList(u32) = .empty;
        defer leaders.deinit(gpa);
        for (self.held.items) |h| {
            if (h.follower or !self.ue.objects.isAt(h.component, h.slot)) continue;
            leaders.append(gpa, self.ue.mem.live(u32, h.component + Unreal.object.index)) catch return;
        }
        for (self.followers.items) |f| {
            if (std.mem.indexOfScalar(u32, leaders.items, f.leader) == null) continue;
            const known = for (self.held.items) |h| {
                if (h.component == f.component) break true;
            } else false;
            if (!known and self.ue.objects.isAt(f.component, f.slot)) self.held.append(gpa, .{ .component = f.component, .slot = f.slot, .follower = true }) catch return;
        }
    }

    fn freeze(self: *Posing, h: *Held) void {
        if (h.frozen != null) return;
        const rate_at = self.off.rate orelse return;
        const mem = self.ue.mem;
        const rate = if (h.follower) 0 else mem.live(f32, h.component + rate_at);
        const tickable = if (self.off.tickable_bit) |b| mem.live(u8, h.component + b.offset) & b.mask != 0 else false;
        h.frozen = .{ .rate = rate, .tickable = tickable };
        if (!h.follower) mem.setLive(f32, h.component + rate_at, 0);
        if (!tickable) self.setBool(h.component, self.off.tickable, true);
    }

    fn thaw(self: *Posing, h: *Held) void {
        const fr = h.frozen orelse return;
        h.frozen = null;
        if (!h.follower) self.ue.mem.setLive(f32, h.component + self.off.rate.?, fr.rate);
        if (!fr.tickable) self.setBool(h.component, self.off.tickable, false);
    }

    /// Puts held meshes back how they were.
    fn release(self: *Posing) void {
        const mem = self.ue.mem;
        const o = self.off;
        for (self.held.items) |*h| {
            if (!self.ue.objects.isAt(h.component, h.slot)) continue;
            self.thaw(h);
            if (h.follower) continue;
            if (o.uro) |b| {
                const v = mem.live(u8, h.component + b.offset);
                mem.setLive(u8, h.component + b.offset, if (h.uro) v | b.mask else v & ~b.mask);
            }
            if (o.interval) |i| mem.setLive(f32, h.component + i, h.interval);
            if (h.detailed and o.forced_lod_at != null) self.setInt(h.component, o.forced_lod, h.lod);
        }
        self.held.clearRetainingCapacity();
    }

    fn setBool(self: *Posing, component: usize, call: ?Unreal.Call, on: bool) void {
        const c = call orelse return;
        var p: [16]u8 align(16) = @splat(0);
        if (c.size > p.len) return;
        p[c.params[0]] = @intFromBool(on);
        self.loop.call(component, c.function, p[0..c.size]);
    }

    fn setInt(self: *Posing, component: usize, call: ?Unreal.Call, v: i32) void {
        const c = call orelse return;
        var p: [16]u8 align(16) = @splat(0);
        if (c.size > p.len) return;
        std.mem.writeInt(i32, p[c.params[0]..][0..4], v, .little);
        self.loop.call(component, c.function, p[0..c.size]);
    }
};
