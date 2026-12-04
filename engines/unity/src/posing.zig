//! Hands posing each character's skeleton, once Unity's animated it and the game's LateUpdate
//! scripts have run, but before it's skinned and drawn. Characters are what's skinned: the scene's
//! SkinnedMeshRenderers, from its cached answers, with each mesh's bones in one ask. Meshes that
//! share a skeleton, like a body, its hair and clothes, are one character, named after what the
//! skeleton's under. A mesh whose object is under another's bone, like a sword in a hand, is held:
//! an object of its own attached to that bone, plain MeshRenderers too, as one bone. The nearest to
//! the camera get posing's slots. A frame's a matrix per bone, relative to what's over the skeleton.
//! Edits go back as each transform's locals and come off once the frame's drawn, so the game never
//! sees them.

const std = @import("std");
const sdk = @import("wraith_sdk");
const schema = @import("schema").Unity;

const engine_ = @import("engine.zig");
const Engine = engine_.Engine;
const Handle = engine_.Handle;
const scene_ = @import("scene.zig");
const Scene = scene_.Scene;
const Name = scene_.Name;
const Animation = @import("animation.zig").Animation;

const W = sdk.api.wraith;
const Vec3 = sdk.math.Vec3;
const Quat = sdk.math.Quat;
const Mat4 = sdk.math.Mat4;
const gpa = std.heap.smp_allocator;
const log = sdk.log.scoped(.unity);

/// Characters posed at once, the nearest, till the player sets their own. Each is read and written
/// through Unity every frame
const default_actors = 32;
/// Meshes looked at a pick, nearest first, likewise
const default_meshes = 128;
/// How far up from a bone it looks for the rest of its skeleton
const max_climb = 64;
/// Unity's weights go to 100, posing's to 1
const unity_weight = 100;

/// Unity's engine calls for it, found like `Engine`'s.
const Calls = struct {
    parent: *const fn (Handle) callconv(.c) Handle,
    /// A SkinnedMeshRenderer's bones, its Transforms
    bones: *const fn (Handle) callconv(.c) engine_.List,
    get_local_position: *const fn (Handle, *Vec3) callconv(.c) void,
    set_local_position: *const fn (Handle, *const Vec3) callconv(.c) void,
    get_local_rotation: *const fn (Handle, *Quat) callconv(.c) void,
    set_local_rotation: *const fn (Handle, *const Quat) callconv(.c) void,
    get_local_scale: *const fn (Handle, *Vec3) callconv(.c) void,
    set_local_scale: *const fn (Handle, *const Vec3) callconv(.c) void,
    local_to_world: *const fn (Handle, *Mat4) callconv(.c) void,

    pub const names = .{
        .parent = .{ "UnityEngine.Transform", "GetParent", "get_parentInternal" },
        .bones = .{ "UnityEngine.SkinnedMeshRenderer", "get_bones" },
        .get_local_position = .{ "UnityEngine.Transform", "get_localPosition_Injected", "INTERNAL_get_localPosition", "GetLocalPositionInternal_Injected" },
        .set_local_position = .{ "UnityEngine.Transform", "set_localPosition_Injected", "INTERNAL_set_localPosition", "SetLocalPositionInternal_Injected" },
        .get_local_rotation = .{ "UnityEngine.Transform", "get_localRotation_Injected", "INTERNAL_get_localRotation", "GetLocalRotationInternal_Injected" },
        .set_local_rotation = .{ "UnityEngine.Transform", "set_localRotation_Injected", "INTERNAL_set_localRotation", "SetLocalRotationInternal_Injected" },
        .get_local_scale = .{ "UnityEngine.Transform", "get_localScale_Injected", "INTERNAL_get_localScale", "GetLocalScaleInternal_Injected" },
        .set_local_scale = .{ "UnityEngine.Transform", "set_localScale_Injected", "INTERNAL_set_localScale", "SetLocalScaleInternal_Injected" },
        .local_to_world = .{ "UnityEngine.Transform", "get_localToWorldMatrix_Injected", "INTERNAL_get_localToWorldMatrix" },
    };
    /// IL2CPP's, for when it's stripped their metadata
    pub const lists = .{ .bones = engine_.Back.ref };
};

/// Where transforms' own position, rotation and scale are, for the explorer too.
pub const local_names = Calls.names;

/// Unity's calls for blend shapes. Posing goes on without them if they aren't there.
const ShapeCalls = struct {
    shared_mesh: *const fn (Handle) callconv(.c) Handle,
    count: *const fn (Handle) callconv(.c) i32,
    name: *const fn (Handle, i32) callconv(.c) engine_.Text,
    get_weight: *const fn (Handle, i32) callconv(.c) f32,
    set_weight: *const fn (Handle, i32, f32) callconv(.c) void,

    const names = .{
        .shared_mesh = .{ "UnityEngine.SkinnedMeshRenderer", "get_sharedMesh" },
        .count = .{ "UnityEngine.Mesh", "get_blendShapeCount" },
        .name = .{ "UnityEngine.Mesh", "GetBlendShapeName" },
        .get_weight = .{ "UnityEngine.SkinnedMeshRenderer", "GetBlendShapeWeight" },
        .set_weight = .{ "UnityEngine.SkinnedMeshRenderer", "SetBlendShapeWeight" },
    };
};

/// A transform's own position, rotation and scale, relative to its parent.
pub const Local = struct {
    position: Vec3,
    rotation: Quat,
    scale: Vec3,

    fn read(c: *const Calls, t: Handle) Local {
        var l: Local = .{ .position = .{}, .rotation = .identity, .scale = .{} };
        c.get_local_position(t, &l.position);
        c.get_local_rotation(t, &l.rotation);
        c.get_local_scale(t, &l.scale);
        return l;
    }

    fn write(l: Local, c: *const Calls, t: Handle) void {
        c.set_local_position(t, &l.position);
        c.set_local_rotation(t, &l.rotation);
        c.set_local_scale(t, &l.scale);
    }

    /// Row-vector style, like Unity's own matrices read as tuft's.
    pub fn matrix(l: Local) Mat4 {
        return .transform(l.position, l.rotation, l.scale);
    }

    /// Back out of a matrix with no shear, which is all posing makes.
    pub fn of(m: Mat4) Local {
        return .{
            .position = m.getTranslation(),
            .rotation = m.rotation(),
            .scale = .{ .x = m.row(0).xyz().length(), .y = m.row(1).xyz().length(), .z = m.row(2).xyz().length() },
        };
    }

    fn near(a: Local, b: Local) bool {
        // q and -q are the same turn
        return a.position.approxEql(b.position, 1e-4) and a.scale.approxEql(b.scale, 1e-5) and
            (a.rotation.approxEql(b.rotation, 1e-5) or a.rotation.approxEql(.{ .x = -b.rotation.x, .y = -b.rotation.y, .z = -b.rotation.z, .w = -b.rotation.w }, 1e-5));
    }
};

/// A transform posed this frame, and the game's own, put back once the frame's drawn.
const Written = struct { node: Handle, game: Local };

/// Likewise a blend shape, in Unity's weights.
const WrittenShape = struct { renderer: Handle, index: i32, game: f32 };

/// One of a character's SkinnedMeshRenderers, held like its bones, and where its shapes are in the
/// character's list.
const Renderer = struct {
    object: Handle,
    hold: u32,
    name: Name,
    /// What the shapes were read from, so a new mesh gets them read again. -1 till they're read.
    mesh: Handle = .none,
    mesh_count: i32 = -1,
    first: u32 = 0,
    count: u32 = 0,
};

/// A character in one of posing's slots. Its transforms are checked before use; before Unity 7 they're held.
const Actor = struct {
    used: bool = false,
    /// It's kept by its skeleton's root, the first node
    key: Handle = .none,
    name: Name = .{},
    count: u32 = 0,
    /// Parents before children, the root first. Each grows to fit, and keeps its room when the slot's reused
    nodes: []Handle = &.{},
    parents: []i32 = &.{},
    names: []Name = &.{},
    node_holds: []u32 = &.{},
    /// Each bone at rest, relative to its parent, once it's been read
    rest: []sdk.scene.Transform = &.{},
    rested: bool = false,
    /// What holds it, by its root, and the bone it's under
    parent: Handle = .none,
    on: Handle = .none,
    /// Like a body, its face and its lashes
    renderers: []Renderer = &.{},
    renderer_count: u32 = 0,
    /// Over all its renderers, each one's in a row
    shape_names: []Name = &.{},
    shape_count: u32 = 0,

    /// Room for another bone. False out of memory.
    fn roomForBone(a: *Actor) bool {
        if (a.count < boneRoom(a)) return true;
        const n = @max(64, a.count * 2);
        return grow(Handle, &a.nodes, n) and grow(i32, &a.parents, n) and grow(Name, &a.names, n) and
            grow(u32, &a.node_holds, n) and grow(sdk.scene.Transform, &a.rest, n);
    }

    fn boneRoom(a: *const Actor) usize {
        return @min(a.nodes.len, a.parents.len, a.names.len, a.node_holds.len, a.rest.len);
    }

    fn roomForRenderer(a: *Actor) bool {
        return a.renderer_count < a.renderers.len or grow(Renderer, &a.renderers, @max(4, a.renderer_count * 2));
    }

    fn roomForShape(a: *Actor) bool {
        return a.shape_count < a.shape_names.len or grow(Name, &a.shape_names, @max(64, a.shape_count * 2));
    }

    /// Out of its slot, keeping its room for the next.
    fn clear(a: *Actor) void {
        a.* = .{
            .nodes = a.nodes,
            .parents = a.parents,
            .names = a.names,
            .node_holds = a.node_holds,
            .rest = a.rest,
            .renderers = a.renderers,
            .shape_names = a.shape_names,
        };
    }

    fn free(a: *Actor) void {
        gpa.free(a.nodes);
        gpa.free(a.parents);
        gpa.free(a.names);
        gpa.free(a.node_holds);
        gpa.free(a.rest);
        gpa.free(a.renderers);
        gpa.free(a.shape_names);
        a.* = .{};
    }

    fn root(a: *const Actor) Handle {
        return a.nodes[0];
    }

    fn find(a: *const Actor, node: Handle) ?u32 {
        for (a.nodes[0..a.count], 0..) |n, i| if (n == node) return @intCast(i);
        return null;
    }
};

/// One mesh's bones, while picking.
const Mesh = struct {
    /// On its bones array and its root, which keep them till they're held themselves
    holds: [2]u32,
    /// The SkinnedMeshRenderer, held by the scene's answer
    renderer: Handle,
    /// Its GameObject's
    name: Name,
    /// The mesh's own transform, which sits beside the skeleton under the model
    transform: Handle,
    bones: []Handle,
    /// What's above all its bones, the bone at the top or what's over the ones at the top
    root: Handle,
    distance: f32,
    /// A MeshRenderer: one bone, its own object, no blend shapes
    plain: bool = false,
};
/// For the Timings window
var zone_read: sdk.timing.Zone = .init("Posing: reading bones");
var zone_hand: sdk.timing.Zone = .init("Posing: handing over");
var zone_write: sdk.timing.Zone = .init("Posing: writing back");
var zone_pick: sdk.timing.Zone = .init("Posing: finding characters");

/// `list` at least `n` long, keeping what's in it. False out of memory, leaving it as it was.
fn grow(comptime T: type, list: *[]T, n: usize) bool {
    if (list.len >= n) return true;
    list.* = gpa.realloc(list.*, n) catch return false;
    return true;
}

/// What a frame works on, kept off Unity's main thread's stack, as big as the biggest character so far.
const Scratch = struct {
    bones: []sdk.scene.Bone = &.{},
    matrices: []Mat4 = &.{},
    /// In the world, as the game had them
    input: []Mat4 = &.{},
    /// As handed over, relative to the character
    handed: []Mat4 = &.{},
    /// Where each bone goes as dead ones come out
    to: []i32 = &.{},
    shapes: []sdk.scene.Shape = &.{},
    weights: []f32 = &.{},
    weights_in: []f32 = &.{},

    fn fitBones(sc: *Scratch, n: usize) bool {
        return grow(sdk.scene.Bone, &sc.bones, n) and grow(Mat4, &sc.matrices, n) and grow(Mat4, &sc.input, n) and grow(Mat4, &sc.handed, n);
    }

    fn fitShapes(sc: *Scratch, n: usize) bool {
        return grow(sdk.scene.Shape, &sc.shapes, n) and grow(f32, &sc.weights, n) and grow(f32, &sc.weights_in, n);
    }

    fn deinit(sc: *Scratch) void {
        gpa.free(sc.bones);
        gpa.free(sc.matrices);
        gpa.free(sc.input);
        gpa.free(sc.handed);
        gpa.free(sc.to);
        gpa.free(sc.shapes);
        gpa.free(sc.weights);
        gpa.free(sc.weights_in);
    }
};

pub const Posing = struct {
    service: W.Posing,
    calls: Calls,
    /// Null when this Unity hasn't got them
    shape_calls: ?ShapeCalls,
    engine: *const Engine,
    scene: *Scene,
    managed: W.Managed,
    scratch: *Scratch,
    /// As many as the player's setting, resized as it picks
    actors: []Actor,
    /// From the player's settings. Any thread
    actor_limit: std.atomic.Value(u32) = .init(default_actors),
    mesh_limit: std.atomic.Value(u32) = .init(default_meshes),
    limit_settings: [2]?W.Setting = .{ null, null },
    /// The Studio playing the game's clips. Null when this Unity hasn't the calls
    animation: ?Animation = null,
    /// Reads bones' rest poses as characters are found. Set by `find`, as it asks the game's runtime
    reads_rest: bool = false,
    /// The camera on screen, which nearest is measured from. The main camera without one
    eye_camera: ?*const @import("camera.zig").Camera = null,
    // Main thread only from here down
    /// The scene's answers they were picked from
    picked: u32 = 0,
    picked_plain: u32 = 0,
    /// Posed this frame, put back once it's drawn
    written: std.ArrayList(Written) = .empty,
    written_shapes: std.ArrayList(WrittenShape) = .empty,

    /// Null without posing. Blocks while the game's runtime looks, so not on the render thread.
    pub fn find(engine: *const Engine, scene: *Scene, managed: W.Managed, missing: *[]const u8) !?Posing {
        const service = (sdk.wraith.root() orelse return null).posing();
        for ([_]*sdk.timing.Zone{ &zone_read, &zone_hand, &zone_write, &zone_pick }) |z| sdk.timing.list(z);
        const calls = try engine_.findCalls(Calls, Calls.names, managed, missing);
        var shape_missing: []const u8 = "";
        const shape_calls = engine_.findCalls(ShapeCalls, ShapeCalls.names, managed, &shape_missing) catch null;
        if (shape_calls == null) log.info("No posing blend shapes, since this Unity's missing {s}", .{shape_missing});
        const scratch = try gpa.create(Scratch);
        errdefer gpa.destroy(scratch);
        scratch.* = .{};
        var animation_missing: []const u8 = "";
        const animation = Animation.find(managed, &animation_missing) catch |err| blk: {
            log.info("No playing the game's clips in the Studio, since this Unity's missing {s}: {t}", .{ animation_missing, err });
            break :blk null;
        };
        return .{
            .animation = animation,
            .reads_rest = true,
            .service = service,
            .calls = calls,
            .shape_calls = shape_calls,
            .engine = engine,
            .scene = scene,
            .managed = managed,
            .scratch = scratch,
            .actors = blk: {
                const actors = try gpa.alloc(Actor, default_actors);
                for (actors) |*a| a.* = .{};
                break :blk actors;
            },
        };
    }

    pub fn deinit(self: *Posing) void {
        for (self.actors) |*a| {
            if (a.used) self.drop(a);
            a.free();
        }
        self.restore();
        self.written.deinit(gpa);
        self.written_shapes.deinit(gpa);
        if (self.animation) |*an| an.deinit();
        self.scratch.deinit();
        gpa.destroy(self.scratch);
        for (self.limit_settings) |s| if (s) |setting| setting.remove();
        gpa.free(self.actors);
    }

    /// Main thread, once everything's animated and before it's drawn.
    pub fn run(self: *Posing) void {
        const active = self.service.active();
        if (!active) return;
        // Only the nearest are looked at, so Unity's asked only for those
        const eye = self.eyeAt();
        const limit = self.mesh_limit.load(.monotonic);
        var found: std.ArrayList(scene_.Found) = .empty;
        defer found.deinit(gpa);
        const answer = self.scene.nearestOfType(gpa, "UnityEngine.SkinnedMeshRenderer", limit, eye, &found) catch 0;
        var plain: std.ArrayList(scene_.Found) = .empty;
        defer plain.deinit(gpa);
        const plain_answer = self.scene.nearestOfType(gpa, "UnityEngine.MeshRenderer", limit, eye, &plain) catch 0;
        if (answer != self.picked or plain_answer != self.picked_plain) {
            self.picked = answer;
            self.picked_plain = plain_answer;
            const z = zone_pick.begin();
            defer z.end();
            self.pick(found.items, plain.items);
        }
        if (self.animation) |*an| self.animate(an);
        // Holders first, so what they hold is read where it's posed
        for (self.actors) |*a| if (a.used and a.parent == .none) self.pose(a, active);
        for (self.actors) |*a| if (a.used and a.parent != .none) self.pose(a, active);
    }

    /// The Studio's clips on the characters, before their bones are read.
    fn animate(self: *Posing, an: *Animation) void {
        var roots: std.ArrayList(Handle) = .empty;
        defer roots.deinit(gpa);
        for (self.actors) |*a| if (a.used and a.parent == .none and engine_.alive(a.key)) roots.append(gpa, a.key) catch break;
        an.run(roots.items);
    }

    /// Main thread, once the frame's drawn: every pose and shape back as the game had them.
    pub fn restore(self: *Posing) void {
        const c = &self.calls;
        for (self.written.items) |w| if (engine_.alive(w.node)) w.game.write(c, w.node);
        self.written.clearRetainingCapacity();
        if (self.shape_calls) |*sc| for (self.written_shapes.items) |w| {
            if (engine_.alive(w.renderer)) sc.set_weight(w.renderer, w.index, w.game);
        };
        self.written_shapes.clearRetainingCapacity();
    }

    /// Where the camera that's looking is.
    fn eyeAt(self: *Posing) Vec3 {
        const e = self.engine;
        var at: Vec3 = .{};
        const seen = if (self.eye_camera) |c| c.target() else engine_.some(e.main_camera());
        // Can be destroyed since, like as a scene loads; Unity throws on it
        const cam = seen orelse return at;
        if (!engine_.alive(cam)) return at;
        if (engine_.some(e.transform(cam))) |t| e.get_position(t, &at);
        return at;
    }

    /// The characters nearest the camera and what they hold. Ones in a slot keep it.
    fn pick(self: *Posing, found: []scene_.Found, plain: []scene_.Found) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const e = self.engine;
        const eye = self.eyeAt();
        const ByDistance = struct {
            fn lessThan(at: Vec3, x: scene_.Found, y: scene_.Found) bool {
                return x.position.distance(at) < y.position.distance(at);
            }
        };
        std.mem.sort(scene_.Found, found, eye, ByDistance.lessThan);
        std.mem.sort(scene_.Found, plain, eye, ByDistance.lessThan);

        // Each mesh's bones, and what's at the top of them
        var meshes: std.ArrayList(Mesh) = .empty;
        defer for (meshes.items) |m| for (m.holds) |h| self.release(h);
        for (found[0..@min(found.len, self.mesh_limit.load(.monotonic))]) |f| {
            var m = (self.meshOf(a, f) catch continue) orelse continue;
            m.distance = f.position.distance(eye);
            meshes.append(a, m) catch {
                for (m.holds) |h| self.release(h);
                break;
            };
        }
        for (plain[0..@min(plain.len, self.mesh_limit.load(.monotonic))]) |f| {
            var m = (self.plainMesh(a, f) catch continue) orelse continue;
            m.distance = f.position.distance(eye);
            meshes.append(a, m) catch {
                for (m.holds) |h| self.release(h);
                break;
            };
        }
        const groups = groupMeshes(a, self, meshes.items) catch return;
        std.mem.sort(Group, groups, {}, struct {
            fn nearer(_: void, x: Group, y: Group) bool {
                return x.distance < y.distance;
            }
        }.nearer);
        self.fitActors();
        const chosen = groups[0..@min(groups.len, self.actors.len)];

        // Let go of the ones that aren't near any more, but keep one the game's only hidden, like faded out
        const farthest = if (chosen.len == self.actors.len and chosen.len > 0) chosen[chosen.len - 1].distance else std.math.floatMax(f32);
        for (self.actors) |*actor| {
            if (!actor.used) continue;
            const still = for (chosen) |g| {
                if (g.root.root == actor.key) break true;
            } else false;
            if (still) continue;
            if (engine_.alive(actor.key)) {
                var at: Vec3 = .{};
                e.get_position(actor.root(), &at);
                if (at.distance(eye) <= farthest) continue;
            }
            self.drop(actor);
        }
        for (chosen) |g| {
            const slot = for (self.actors) |*actor| {
                if (actor.used and actor.key == g.root.root) break actor;
            } else for (self.actors) |*actor| {
                if (!actor.used) {
                    self.build(actor, g.root.root, g.meshes);
                    break actor;
                }
            } else break;
            slot.parent = g.parent;
            slot.on = g.on;
        }
    }

    /// Takes the limits from the player's settings, now and as they change. Once it's where it stays.
    pub fn watchLimits(self: *Posing) void {
        const w = sdk.wraith.root() orelse return;
        const defs = [_]struct { []const u8, []const u8, []const u8, u32, f64 }{
            .{ "posed_characters", "Characters posed at once", "The nearest to the camera. More lets you pose a crowd, but each is read and written through Unity every frame.", default_actors, 256 },
            .{ "posing_meshes", "Meshes looked at for characters", "The nearest, when looking for who to pose. More finds characters further away in a busy scene, but takes longer each time.", default_meshes, 4096 },
        };
        for (defs, &self.limit_settings, 0..) |d, *slot, i| {
            const changed: W.Setting.Changed = if (i == 0) .init(self, actorsChanged) else .init(self, meshesChanged);
            const setting = w.settings().add(.{
                .id = d[0],
                .name = d[1],
                .help = d[2],
                .section = "Posing",
                .scope = .game,
                .kind = .number,
                .has_default = true,
                .default_value = .{ .number = @floatFromInt(d[3]) },
                .min = 1,
                .max = d[4],
                .step = 1,
            }, changed) catch |err| {
                log.warn("No setting for {s}, so it's {d}: {t}", .{ d[1], d[3], err });
                continue;
            };
            slot.* = setting;
            if (i == 0) self.actorsChanged(setting) else self.meshesChanged(setting);
        }
    }

    fn actorsChanged(self: *Posing, setting: W.Setting) void {
        const v = setting.get() catch return;
        self.actor_limit.store(@intFromFloat(@max(1, v.number)), .monotonic);
    }

    fn meshesChanged(self: *Posing, setting: W.Setting) void {
        const v = setting.get() catch return;
        self.mesh_limit.store(@intFromFloat(@max(1, v.number)), .monotonic);
    }

    /// As many slots as the setting says. Fewer lets go of the ones past it. Main thread.
    fn fitActors(self: *Posing) void {
        const want = self.actor_limit.load(.monotonic);
        if (want == self.actors.len) return;
        for (self.actors[@min(want, self.actors.len)..]) |*a| {
            if (a.used) self.drop(a);
            a.free();
        }
        const old = self.actors.len;
        self.actors = gpa.realloc(self.actors, want) catch {
            // Out of memory: keeps what it has, with the dropped ones empty
            return;
        };
        if (want > old) for (self.actors[old..]) |*a| {
            a.* = .{};
        };
    }

    /// A transform and what's above it, for telling what's under what.
    fn above(self: *Posing, a: std.mem.Allocator, node: Handle) ![]Handle {
        var out: std.ArrayList(Handle) = .empty;
        try out.append(a, node);
        var at = node;
        while (out.items.len < max_climb) {
            at = engine_.some(self.calls.parent(at)) orelse break;
            try out.append(a, at);
        }
        return out.items;
    }

    /// A plain MeshRenderer as one bone. Only kept if it's held.
    fn plainMesh(self: *Posing, a: std.mem.Allocator, f: scene_.Found) !?Mesh {
        if (!engine_.alive(f.object)) return null;
        const bones = try a.alloc(Handle, 1);
        bones[0] = f.transform;
        const hold = engine_.hold(self.managed, f.transform);
        return .{ .holds = .{ hold, 0 }, .renderer = f.object, .name = f.name, .transform = f.transform, .bones = bones, .root = f.transform, .distance = 0, .plain = true };
    }

    /// A SkinnedMeshRenderer's bones, in one ask. Null if it hasn't any.
    fn meshOf(self: *Posing, a: std.mem.Allocator, f: scene_.Found) !?Mesh {
        if (!engine_.alive(f.object)) return null;
        // On the stack, where the garbage collector sees it, till they're held
        const list = self.calls.bones(f.object);
        defer list.deinit();
        var all: std.ArrayList(Handle) = .empty;
        try list.read(a, &all, std.math.maxInt(usize));
        if (all.items.len == 0) return null;
        // Other asks can set the collector off, so it's held till the bones are
        const hold = list.hold(self.managed);
        errdefer self.release(hold);
        const bones = all.items;
        var count: usize = 0;
        for (all.items) |b| {
            if (!engine_.alive(b)) continue;
            bones[count] = b;
            count += 1;
        }
        if (count == 0) {
            self.release(hold);
            return null;
        }
        // What's above all of them: the one whose parent isn't another of its bones, or what's over
        // all of those when there's more than one, like a rig's root that isn't a bone itself
        var top: ?Handle = null;
        for (bones[0..count]) |b| {
            const parent = engine_.some(self.calls.parent(b)) orelse {
                top = if (top) |t| self.commonAbove(t, b) orelse t else b;
                continue;
            };
            if (std.mem.indexOfScalar(Handle, bones[0..count], parent) != null) continue;
            top = if (top) |t| self.commonAbove(t, b) orelse t else b;
        }
        const root = top orelse bones[0];
        // It may not be one of the bones, so it's held too
        const root_hold = engine_.hold(self.managed, root);
        return .{ .holds = .{ hold, root_hold }, .renderer = f.object, .name = f.name, .transform = f.transform, .bones = bones[0..count], .root = root, .distance = 0 };
    }

    /// The nearest transform both are, or are under. Null if they're in different trees.
    fn commonAbove(self: *Posing, x: Handle, y: Handle) ?Handle {
        var xs: [max_climb]Handle = undefined;
        var n: usize = 0;
        var at: ?Handle = x;
        while (at) |t| : (at = engine_.some(self.calls.parent(t))) {
            if (n == xs.len) break;
            xs[n] = t;
            n += 1;
        }
        at = y;
        var climbed: usize = 0;
        while (at) |t| : (at = engine_.some(self.calls.parent(t))) {
            if (std.mem.indexOfScalar(Handle, xs[0..n], t)) |i| return xs[i];
            climbed += 1;
            if (climbed == max_climb) break;
        }
        return null;
    }
    /// The skeleton under `root`, from all its meshes' bones and what's between them, parents first.
    fn build(self: *Posing, slot: *Actor, root: Handle, meshes: []const *const Mesh) void {
        slot.clear();
        slot.used = true;
        slot.key = root;
        _ = self.add(slot, root, -1);
        if (meshes[0].plain) slot.name = meshes[0].name else slot.name = self.scene.nameOf(self.modelOf(root, meshes[0].transform));
        for (meshes) |m| for (m.bones) |b| {
            _ = self.join(slot, b);
        };
        if (self.reads_rest) self.readRest(slot, meshes);
        if (self.shape_calls == null) return;
        for (meshes) |m| {
            if (m.plain) continue;
            if (!slot.roomForRenderer()) break;
            slot.renderers[slot.renderer_count] = .{
                .object = m.renderer,
                .hold = engine_.hold(self.managed, m.renderer),
                .name = m.name,
            };
            slot.renderer_count += 1;
        }
    }

    /// Each bone at rest, from its meshes' bind poses: a skinned one relative to the nearest skinned
    /// one above it, with what's between as it is now. One that isn't skinned, as it is now.
    fn readRest(self: *Posing, slot: *Actor, meshes: []const *const Mesh) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var bound: std.ArrayList(Bound) = .empty;
        for (meshes) |m| {
            if (m.plain) continue;
            const b = self.boundOf(a, m.renderer) catch |err| {
                log.debug("No rest pose from a mesh: {t}", .{err});
                continue;
            };
            bound.append(a, b) catch break;
        }
        const n = slot.count;
        const now = a.alloc(Mat4, n) catch return;
        for (slot.nodes[0..n], now) |t, *m| m.* = Local.read(&self.calls, t).matrix();
        for (0..n) |i| {
            const l: Local = .of(restAt(slot, bound.items, now, i) orelse now[i]);
            slot.rest[i] = .{ .position = l.position, .rotation = l.rotation, .scale = l.scale };
        }
        slot.rested = true;
    }

    /// Each of a mesh's bones where it was bound, in the mesh's space.
    const Bound = std.AutoHashMapUnmanaged(Handle, Mat4);

    fn boundOf(self: *Posing, a: std.mem.Allocator, renderer: Handle) !Bound {
        const m = self.managed;
        // Its own list, nulls and all, as the bind poses line up with it
        const bones = try engine_.invoke(m, "UnityEngine.SkinnedMeshRenderer", "get_bones", renderer, &.{});
        if (bones.kind != .object or bones.object == 0) return error.NoBones;
        const held = try m.hold(bones.object);
        defer m.release(held);
        const mesh = try engine_.invoke(m, "UnityEngine.SkinnedMeshRenderer", "get_sharedMesh", renderer, &.{});
        if (mesh.kind != .object or mesh.object == 0) return error.NoMesh;
        const poses = try engine_.invoke(m, "UnityEngine.Mesh", "get_bindposes", engine_.handleOf(mesh.object), &.{});
        if (poses.kind != .object or poses.object == 0) return error.NoBindPoses;
        // Read straight away, before anything can move them
        const binds = engine_.arrayOf(Mat4, poses.object);
        const items = engine_.arrayItems(try m.heldAt(held));
        var out: Bound = .empty;
        for (items[0..@min(items.len, binds.len)], binds[0..@min(items.len, binds.len)]) |item, bind| {
            if (item == 0) continue;
            try out.put(a, engine_.handleOf(item), bind.inverse() orelse continue);
        }
        return out;
    }

    /// Node `i` at rest relative to its parent, if a mesh has it and something skinned above it.
    fn restAt(slot: *const Actor, bound: []const Bound, now: []const Mat4, i: usize) ?Mat4 {
        for (bound) |b| {
            const own = b.get(slot.nodes[i]) orelse continue;
            // What's between it and the skinned one above, as it is now
            var between: Mat4 = .identity;
            var k = slot.parents[i];
            while (k >= 0) : (k = slot.parents[@intCast(k)]) {
                const at: usize = @intCast(k);
                if (b.get(slot.nodes[at])) |up| return own.mul(between.mul(up).inverse() orelse break);
                between = between.mul(now[at]);
            }
        }
        return null;
    }

    /// Reads each renderer's shape names again if its mesh isn't the one they came from, or one's
    /// gone, which comes out.
    fn readShapes(self: *Posing, a: *Actor) void {
        const sc = &(self.shape_calls orelse return);
        var stale = false;
        var kept: u32 = 0;
        for (a.renderers[0..a.renderer_count]) |r| {
            if (!engine_.alive(r.object)) {
                self.release(r.hold);
                stale = true;
                continue;
            }
            const mesh = sc.shared_mesh(r.object);
            const n = if (mesh != .none) sc.count(mesh) else 0;
            if (mesh != r.mesh or n != r.mesh_count) stale = true;
            a.renderers[kept] = r;
            kept += 1;
        }
        a.renderer_count = kept;
        if (!stale) return;

        a.shape_count = 0;
        var buf: [48 * 3]u8 = undefined;
        for (a.renderers[0..a.renderer_count]) |*r| {
            const mesh = sc.shared_mesh(r.object);
            r.mesh = mesh;
            r.mesh_count = if (mesh != .none) sc.count(mesh) else 0;
            r.first = a.shape_count;
            r.count = 0;
            if (mesh == .none) continue;
            const n: u32 = @intCast(@max(r.mesh_count, 0));
            while (r.count < n and a.roomForShape()) : (r.count += 1) {
                const text = sc.name(mesh, @intCast(r.count));
                defer text.deinit();
                a.shape_names[a.shape_count] = .init(text.read(&buf));
                a.shape_count += 1;
            }
        }
    }

    /// Hands over the actor's blend shapes after its bones, and writes back what posing changed.
    fn poseShapes(self: *Posing, a: *Actor, active: bool) void {
        const sc = &(self.shape_calls orelse return);
        const s = self.scratch;
        if (a.renderer_count == 0) return;
        self.readShapes(a);

        if (!active or a.shape_count == 0 or !s.fitShapes(a.shape_count)) return;

        for (a.renderers[0..a.renderer_count]) |r| for (0..r.count) |j| {
            const i = r.first + j;
            s.weights[i] = sc.get_weight(r.object, @intCast(j)) / unity_weight;
            s.weights_in[i] = s.weights[i];
            s.shapes[i] = .{ .name = a.shape_names[i].get(), .mesh = r.name.get() };
        };
        const count = a.shape_count;
        sdk.scene.set(idOf(a), .{ .shapes = s.shapes[0..count] });
        self.service.shapes(idOf(a), &s.weights[0]);

        for (a.renderers[0..a.renderer_count]) |r| for (0..r.count) |j| {
            const i = r.first + j;
            if (s.weights[i] == s.weights_in[i]) continue;
            const index: i32 = @intCast(j);
            const game = s.weights_in[i] * unity_weight;
            sc.set_weight(r.object, index, s.weights[i] * unity_weight);
            self.written_shapes.append(gpa, .{ .renderer = r.object, .index = index, .game = game }) catch {};
        };
    }

    /// What both the skeleton and its mesh are under, like `mdlCommando`, to name it after. Else
    /// what the skeleton's under, or its root.
    fn modelOf(self: *Posing, root: Handle, mesh: Handle) Handle {
        var mesh_up: [max_climb]Handle = undefined;
        var n: usize = 0;
        var at: ?Handle = mesh;
        while (at) |t| : (at = engine_.some(self.calls.parent(t))) {
            if (n == mesh_up.len) break;
            mesh_up[n] = t;
            n += 1;
        }
        at = engine_.some(self.calls.parent(root));
        var climbed: usize = 0;
        while (at) |t| : (at = engine_.some(self.calls.parent(t))) {
            if (std.mem.indexOfScalar(Handle, mesh_up[0..n], t) != null) return t;
            climbed += 1;
            if (climbed == max_climb) break;
        }
        return engine_.some(self.calls.parent(root)) orelse root;
    }

    /// Adds a bone, and anything between it and what's in already, so each is under its real parent.
    /// Null if it isn't under the root, or there's no room.
    fn join(self: *Posing, slot: *Actor, bone: Handle) ?u32 {
        if (slot.find(bone)) |i| return i;
        var chain: [max_climb]Handle = undefined;
        var len: usize = 0;
        var at = bone;
        const parent_index = while (len < max_climb) {
            chain[len] = at;
            len += 1;
            at = engine_.some(self.calls.parent(at)) orelse return null;
            if (slot.find(at)) |i| break i;
        } else return null;
        // From the top down, so parents come first
        var parent: u32 = parent_index;
        while (len > 0) {
            len -= 1;
            parent = self.add(slot, chain[len], @intCast(parent)) orelse return null;
        }
        return parent;
    }

    fn add(self: *Posing, slot: *Actor, node: Handle, parent: i32) ?u32 {
        if (!slot.roomForBone()) return null;
        const i = slot.count;
        slot.nodes[i] = node;
        slot.parents[i] = parent;
        slot.names[i] = self.scene.nameOf(node);
        slot.node_holds[i] = engine_.hold(self.managed, node);
        slot.count += 1;
        return i;
    }
    /// Bones the game's destroyed, like effects on a hand, come out, along with what was under them.
    fn dropDead(self: *Posing, a: *Actor) void {
        if (!grow(i32, &self.scratch.to, a.count)) return;
        const to = self.scratch.to;
        var n: u32 = 0;
        for (0..a.count) |i| {
            const p = a.parents[i];
            const kept = engine_.alive(a.nodes[i]) and (p < 0 or to[@intCast(p)] >= 0);
            if (!kept) {
                to[i] = -1;
                self.release(a.node_holds[i]);
                continue;
            }
            to[i] = @intCast(n);
            a.nodes[n] = a.nodes[i];
            a.node_holds[n] = a.node_holds[i];
            a.names[n] = a.names[i];
            a.rest[n] = a.rest[i];
            a.parents[n] = if (p < 0) -1 else to[@intCast(p)];
            n += 1;
        }
        a.count = n;
    }

    /// A character, or an object if it's held.
    fn idOf(a: *const Actor) sdk.scene.Id {
        const id: u64 = @backingInt(a.key);
        return if (a.parent != .none) sdk.scene.object(id) else sdk.scene.character(id);
    }

    /// What holds `a`, and the bone's name.
    fn holder(self: *Posing, a: *const Actor) ?struct { *Actor, []const u8 } {
        for (self.actors) |*other| if (other.used and other.key == a.parent) {
            const b = other.find(a.on) orelse return null;
            return .{ other, other.names[b].get() };
        };
        return null;
    }

    fn pose(self: *Posing, a: *Actor, active: bool) void {
        self.poseBones(a, active);
        // It may have gone
        if (a.used) self.poseShapes(a, active);
    }

    fn poseBones(self: *Posing, a: *Actor, active: bool) void {
        const c = &self.calls;
        const s = self.scratch;
        if (!engine_.alive(a.root())) {
            return self.drop(a);
        }
        for (a.nodes[0..a.count]) |t| if (!engine_.alive(t)) {
            self.dropDead(a);
            break;
        };
        const count = a.count;
        if (count == 0) {
            return self.drop(a);
        }

        if (!active or !s.fitBones(count)) return;

        var to_world = self.frameOf(a);
        const from_world = to_world.inverse() orelse blk: {
            to_world = .identity;
            break :blk Mat4.identity;
        };
        {
            const z = zone_read.begin();
            defer z.end();
            for (a.nodes[0..count], a.parents[0..count], a.names[0..count], 0..) |t, parent, *name, i| {
                c.local_to_world(t, &s.input[i]);
                s.matrices[i] = s.input[i].mul(from_world);
                s.handed[i] = s.matrices[i];
                s.bones[i] = .{ .name = name.get(), .parent = parent };
            }
        }
        const hand = zone_hand.begin();
        const id = idOf(a);
        // Where the player's moved it; what it holds follows
        var placed = to_world;
        const moved = a.parent == .none and self.service.place(id, &placed);
        sdk.scene.setSkeleton(id, a.name.get(), placed, s.bones[0..count]);
        if (a.rested) sdk.scene.setRest(id, a.rest[0..count]);
        if (a.parent != .none) if (self.holder(a)) |h| sdk.scene.setAttached(id, idOf(h[0]), h[1]);
        self.service.pose(id, &s.matrices[0]);
        hand.end();
        const write = zone_write.begin();
        defer write.end();
        // Back into the world, the game's own exactly where unchanged
        for (s.matrices[0..count], s.handed[0..count], s.input[0..count]) |*m, handed, input| {
            m.* = if (!moved and std.meta.eql(m.*, handed)) input else m.mul(placed);
        }

        // The root's parent is outside the skeleton, so it's worked out from how the root was
        var root_parent: ?Mat4 = null;
        for (a.nodes[0..count], a.parents[0..count], 0..) |t, p, i| {
            if (std.meta.eql(s.matrices[i], s.input[i])) continue;
            const parent = if (p >= 0) s.matrices[@intCast(p)] else root_parent orelse blk: {
                const root: Local = .read(c, a.nodes[0]);
                root_parent = (root.matrix().inverse() orelse return).mul(s.input[0]);
                break :blk root_parent.?;
            };
            const want: Local = .of(s.matrices[i].mul(parent.inverse() orelse continue));
            const game: Local = .read(c, t);
            // Under a posed bone but not posed itself
            if (want.near(game)) continue;
            want.write(c, t);
            self.written.append(gpa, .{ .node = t, .game = game }) catch {};
        }
    }

    /// What its bones are relative to: what's over its skeleton, or its root at the top.
    fn frameOf(self: *Posing, a: *const Actor) Mat4 {
        var m: Mat4 = .identity;
        self.calls.local_to_world(engine_.some(self.calls.parent(a.root())) orelse a.root(), &m);
        return m;
    }

    /// Out of its slot, letting go of what it held.
    fn drop(self: *Posing, a: *Actor) void {
        for (a.node_holds[0..a.count]) |h| self.release(h);
        for (a.renderers[0..a.renderer_count]) |r| self.release(r.hold);
        a.clear();
    }

    fn release(self: *Posing, hold: u32) void {
        engine_.release(self.managed, hold);
    }
};

/// Meshes that are one character, with the one whose root's the skeleton's.
const Group = struct {
    root: *const Mesh,
    distance: f32,
    meshes: []const *const Mesh,
    /// What holds it, by its root, and the bone it's under
    parent: Handle = .none,
    on: Handle = .none,
};

/// The mesh holding another, and the bone it's under.
const Held = struct { mesh: usize, bone: Handle };

/// Meshes go together when one's root is on, or under, another's bones or root, like hair on a head,
/// or a glow skinned to the same bones as the body. The skeleton's root is the root that isn't under
/// a different one, the biggest mesh's if they're the same. Whatever order they came in. A held one
/// only goes with what shares its root.
fn groupMeshes(a: std.mem.Allocator, p: *Posing, meshes: []const Mesh) ![]Group {
    const n = meshes.len;
    // Which meshes have each bone, and each root, in order, so what's below is lookups, not scans
    var bone_owners: Owners = .empty;
    var root_owners: Owners = .empty;
    for (meshes, 0..) |*m, i| {
        for (m.bones) |b| try addOwner(a, &bone_owners, b, i);
        try addOwner(a, &root_owners, m.root, i);
    }
    const held = try a.alloc(?Held, n);
    for (meshes, held, 0..) |*m, *h, j| {
        h.* = null;
        const up = try p.above(a, m.transform);
        // A bone of another's, like a rigid part, is part of that
        const own_bone = for (ownersOf(&bone_owners, up[0])) |i| {
            if (i != j and !meshes[i].plain) break true;
        } else false;
        if (own_bone) continue;
        find: for (up[1..]) |node| for (ownersOf(&bone_owners, node)) |i| {
            if (i == j or meshes[i].root == m.root) continue;
            h.* = .{ .mesh = i, .bone = node };
            break :find;
        };
    }
    const ups = try a.alloc([]Handle, n);
    for (meshes, ups) |*m, *up| up.* = try p.above(a, m.root);
    const group_of = try a.alloc(usize, n);
    for (group_of, 0..) |*g, i| g.* = i;
    // Which meshes' bones or root each one's root is on or under
    const under_of = try a.alloc(bool, n);
    for (0..n) |j| {
        @memset(under_of, false);
        for (ups[j]) |node| {
            for (ownersOf(&bone_owners, node)) |i| under_of[i] = true;
            for (ownersOf(&root_owners, node)) |i| under_of[i] = true;
        }
        for (0..n) |i| {
            if (i == j or !under_of[i]) continue;
            if (held[j] != null and meshes[i].root != meshes[j].root) continue;
            if ((meshes[j].plain and held[j] == null) or (meshes[i].plain and held[i] == null)) continue;
            unite(group_of, i, j);
        }
    }

    const Building = struct { root: ?*const Mesh = null, biggest: ?*const Mesh = null, distance: f32 = std.math.floatMax(f32), meshes: std.ArrayList(*const Mesh) = .empty, held: ?Held = null };
    const building = try a.alloc(Building, n);
    @memset(building, .{});
    for (meshes, 0..) |*m, j| {
        const g = &building[groupOf(group_of, j)];
        g.distance = @min(g.distance, m.distance);
        if (g.held == null) g.held = held[j];
        try g.meshes.append(a, m);
        if (g.biggest == null or m.bones.len > g.biggest.?.bones.len) g.biggest = m;
        // Under a different root, like hair's under the body's
        const under = find: {
            for (ups[j][1..]) |node| for (ownersOf(&root_owners, node)) |i| {
                if (i == j or groupOf(group_of, i) != groupOf(group_of, j) or meshes[i].root == m.root) continue;
                break :find true;
            };
            break :find false;
        };
        if (!under and (g.root == null or m.bones.len > g.root.?.bones.len)) g.root = m;
    }
    var out: std.ArrayList(Group) = .empty;
    for (building) |g| {
        // Never left out, but a plain mesh only counts held, or every wall would be one
        const root = g.root orelse g.biggest orelse continue;
        if (g.held == null and root.plain) continue;
        var group: Group = .{ .root = root, .distance = g.distance, .meshes = g.meshes.items };
        if (g.held) |h| {
            const by = &building[groupOf(group_of, h.mesh)];
            if (by.root orelse by.biggest) |r| {
                group.parent = r.root;
                group.on = h.bone;
            }
        }
        try out.append(a, group);
    }
    return out.items;
}
/// Meshes by a node of theirs, in order.
const Owners = std.AutoHashMapUnmanaged(Handle, std.ArrayList(usize));

fn addOwner(a: std.mem.Allocator, owners: *Owners, node: Handle, mesh: usize) !void {
    const got = try owners.getOrPut(a, node);
    if (!got.found_existing) got.value_ptr.* = .empty;
    // A bone listed twice in one mesh counts once
    if (got.value_ptr.getLastOrNull() == mesh) return;
    try got.value_ptr.append(a, mesh);
}

fn ownersOf(owners: *const Owners, node: Handle) []const usize {
    return if (owners.getPtr(node)) |l| l.items else &.{};
}

/// Union-find over meshes, which group they're in.
fn groupOf(group_of: []usize, i: usize) usize {
    var at = i;
    while (group_of[at] != at) at = group_of[at];
    return at;
}

fn unite(group_of: []usize, i: usize, j: usize) void {
    const x = groupOf(group_of, i);
    const y = groupOf(group_of, j);
    if (x != y) group_of[y] = x;
}

const testing = std.testing;

test "a posed matrix goes back to the same local transform" {
    const l: Local = .{
        .position = .{ .x = 1, .y = 2, .z = 3 },
        .rotation = Quat.fromAxisAngle(.{ .y = 1 }, 0.7),
        .scale = .{ .x = 2, .y = 2, .z = 2 },
    };
    const back: Local = .of(l.matrix());
    try testing.expect(back.near(l));
    // Under a parent, the local part's what's left once the parent's taken off
    const parent: Local = .{ .position = .{ .x = 5 }, .rotation = Quat.fromAxisAngle(.{ .x = 1 }, 0.3), .scale = .{ .x = 1, .y = 1, .z = 1 } };
    const world = l.matrix().mul(parent.matrix());
    const again: Local = .of(world.mul(parent.matrix().inverse().?));
    try testing.expect(again.near(l));
}

test "a skinned bone's rest is relative to the skinned one above, through what's between as it is" {
    var nodes = [_]Handle{ @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(2)), @fromBackingInt(@intCast(3)) };
    var parents = [_]i32{ -1, 0, 1 };
    const slot: Actor = .{ .count = 3, .nodes = &nodes, .parents = &parents };
    const root: Local = .{ .position = .{ .y = 1 }, .rotation = .identity, .scale = .{ .x = 1, .y = 1, .z = 1 } };
    const mid: Local = .{ .position = .{ .x = 0.5 }, .rotation = Quat.fromAxisAngle(.{ .z = 1 }, 0.4), .scale = .{ .x = 1, .y = 1, .z = 1 } };
    const hand: Local = .{ .position = .{ .y = 2 }, .rotation = Quat.fromAxisAngle(.{ .x = 1 }, 0.9), .scale = .{ .x = 1, .y = 1, .z = 1 } };
    // Only the root and hand are skinned, bound where they are
    var bound: Posing.Bound = .empty;
    defer bound.deinit(testing.allocator);
    try bound.put(testing.allocator, nodes[0], root.matrix());
    try bound.put(testing.allocator, nodes[2], hand.matrix().mul(mid.matrix()).mul(root.matrix()));
    const now = [_]Mat4{ root.matrix(), mid.matrix(), .identity };
    const got: Local = .of(Posing.restAt(&slot, &.{bound}, &now, 2).?);
    try testing.expect(got.near(hand));
    try testing.expectEqual(null, Posing.restAt(&slot, &.{bound}, &now, 1));
}

/// Pretend Unity objects for picking: each has its native at `m_CachedPtr`, a name as a C# string,
/// a parent, and maybe bones.
const FakeUnity = struct {
    const cached_ptr = 2 * @sizeOf(usize);

    const Str = extern struct {
        header: [2]usize = .{ 0, 0 },
        len: i32 = 0,
        chars: [24]u16 = @splat(0),
    };

    const Thing = extern struct {
        header: [2]usize = .{ 0, 0 },
        native: usize = 0,
        name: Str = .{},
        parent: ?*Thing = null,
        /// A `Transform[]`, for a mesh
        bones: extern struct { header: [2]usize = .{ 0, 0 }, bounds: usize = 0, len: usize = 0, items: [8]?*Thing = @splat(null) } = .{},

        fn init(self: *Thing, native: usize, label: []const u8, up: ?*Thing) void {
            self.* = .{ .native = native, .parent = up };
            self.name.len = @intCast(label.len);
            for (label, 0..) |ch, i| self.name.chars[i] = ch;
        }

        fn setBones(self: *Thing, list: []const *Thing) void {
            self.bones.len = list.len;
            for (list, 0..) |b, i| self.bones.items[i] = b;
        }

        fn obj(self: *Thing) Handle {
            return @fromBackingInt(@intCast(@intFromPtr(self)));
        }
    };

    fn of(o: Handle) *Thing {
        return @ptrFromInt(@as(usize, @intCast(@backingInt(o))));
    }

    fn name(o: Handle) callconv(.c) engine_.Text {
        return .ofString(@intFromPtr(&of(o).name));
    }

    fn parent(o: Handle) callconv(.c) Handle {
        return if (of(o).parent) |p| p.obj() else .none;
    }

    fn bones(o: Handle) callconv(.c) engine_.List {
        return .{ .kind = .objects, .at = @intFromPtr(&of(o).bones) };
    }

    fn noCamera() callconv(.c) Handle {
        return .none;
    }
};

test "characters are found from their meshes' bones, a body and its hair as one" {
    const T = FakeUnity.Thing;
    var world: T = undefined;
    var model: T = undefined;
    var body_mesh: T = undefined;
    var hair_mesh: T = undefined;
    var armature: T = undefined;
    var hips: T = undefined;
    var spine: T = undefined;
    var head: T = undefined;
    var hair_root: T = undefined;
    var hair_tip: T = undefined;
    var prop: T = undefined;
    var prop_bone: T = undefined;
    world.init(1, "World", null);
    model.init(2, "Model", &world);
    body_mesh.init(3, "Body", &model);
    hair_mesh.init(4, "Hair", &model);
    armature.init(5, "Armature", &model);
    hips.init(6, "Hips", &armature);
    spine.init(7, "Spine", &hips);
    head.init(8, "Head", &spine);
    hair_root.init(9, "HairRoot", &head);
    hair_tip.init(10, "HairTip", &hair_root);
    prop.init(11, "Lamp", &world);
    prop_bone.init(12, "Shade", &prop);
    body_mesh.setBones(&.{ &hips, &spine, &head });
    // The hair's own bones start below the body's, so it's found by what's above it, and what's
    // between comes from climbing. Nearer, and as big as the body, so order can't decide it
    hair_mesh.setBones(&.{ &hair_tip, &hair_root, &hair_tip });
    // Small, but a character of its own
    prop.setBones(&.{ &prop_bone, &prop });

    const engine: Engine = .{
        .main_camera = FakeUnity.noCamera,
        .transform = undefined,
        .get_position = undefined,
        .set_position = undefined,
        .get_rotation = undefined,
        .set_rotation = undefined,
        .get_fov = undefined,
        .set_fov = undefined,
        .frame_count = undefined,
        .world_to_camera = undefined,
        .projection = undefined,
        .local_to_world = undefined,
    };
    engine_.testClassic(FakeUnity.cached_ptr);
    var scene: Scene = .{ .managed = .{}, .engine = &engine, .calls = .{ .name = FakeUnity.name }, .finder = .{} };
    defer scene.deinit();
    var calls: Calls = undefined;
    calls.parent = FakeUnity.parent;
    calls.bones = FakeUnity.bones;
    var actors: [default_actors]Actor = @splat(.{});
    var posing: Posing = .{ .service = undefined, .calls = calls, .shape_calls = null, .engine = &engine, .scene = &scene, .managed = .{}, .scratch = undefined, .actors = &actors };

    var found = [_]scene_.Found{
        .{ .object = hair_mesh.obj(), .transform = hair_mesh.obj(), .name = .init("Hair"), .position = .{ .x = 1 } },
        .{ .object = prop.obj(), .transform = prop.obj(), .name = .init("Lamp"), .position = .{ .x = 2 } },
        .{ .object = body_mesh.obj(), .transform = body_mesh.obj(), .name = .init("Body"), .position = .{ .x = 3 } },
    };
    posing.pick(&found, &.{});

    var used: usize = 0;
    for (actors) |a| used += @intFromBool(a.used);
    try testing.expectEqual(2, used);
    const a = &actors[0];
    try testing.expectEqualStrings("Model", a.name.get());
    try testing.expectEqual(hips.obj(), a.key);
    const want = [_]struct { []const u8, i32 }{ .{ "Hips", -1 }, .{ "Spine", 0 }, .{ "Head", 1 }, .{ "HairRoot", 2 }, .{ "HairTip", 3 } };
    try testing.expectEqual(want.len, a.count);
    for (want, 0..) |w, i| {
        try testing.expectEqualStrings(w[0], a.names[i].get());
        try testing.expectEqual(w[1], a.parents[i]);
    }

    // Picked again, it keeps its slot and skeleton
    posing.pick(&found, &.{});
    try testing.expect(actors[0].used and actors[0].count == want.len);
}

test "a sword in a hand is its own, held by the hand's character on that bone" {
    const T = FakeUnity.Thing;
    var model: T = undefined;
    var body_mesh: T = undefined;
    var armature: T = undefined;
    var hips: T = undefined;
    var arm: T = undefined;
    var hand: T = undefined;
    var sword: T = undefined;
    var sword_mesh: T = undefined;
    var blade: T = undefined;
    var guard: T = undefined;
    var tip: T = undefined;
    model.init(1, "Hero", null);
    body_mesh.init(2, "Body", &model);
    armature.init(3, "Armature", &model);
    hips.init(4, "Hips", &armature);
    arm.init(5, "Arm", &hips);
    hand.init(6, "Hand", &arm);
    sword.init(7, "Sword", &hand);
    sword_mesh.init(8, "SwordMesh", &sword);
    blade.init(9, "Blade", &sword);
    guard.init(10, "Guard", &blade);
    tip.init(11, "Tip", &blade);
    body_mesh.setBones(&.{ &hips, &arm, &hand });
    sword_mesh.setBones(&.{ &blade, &guard, &tip });

    const engine: Engine = .{
        .main_camera = FakeUnity.noCamera,
        .transform = undefined,
        .get_position = undefined,
        .set_position = undefined,
        .get_rotation = undefined,
        .set_rotation = undefined,
        .get_fov = undefined,
        .set_fov = undefined,
        .frame_count = undefined,
        .world_to_camera = undefined,
        .projection = undefined,
        .local_to_world = undefined,
    };
    engine_.testClassic(FakeUnity.cached_ptr);
    var scene: Scene = .{ .managed = .{}, .engine = &engine, .calls = .{ .name = FakeUnity.name }, .finder = .{} };
    defer scene.deinit();
    var calls: Calls = undefined;
    calls.parent = FakeUnity.parent;
    calls.bones = FakeUnity.bones;
    var actors: [default_actors]Actor = @splat(.{});
    var posing: Posing = .{ .service = undefined, .calls = calls, .shape_calls = null, .engine = &engine, .scene = &scene, .managed = .{}, .scratch = undefined, .actors = &actors };

    var found = [_]scene_.Found{
        .{ .object = sword_mesh.obj(), .transform = sword_mesh.obj(), .name = .init("SwordMesh"), .position = .{ .x = 1 } },
        .{ .object = body_mesh.obj(), .transform = body_mesh.obj(), .name = .init("Body"), .position = .{ .x = 2 } },
    };
    posing.pick(&found, &.{});

    var body: ?*Actor = null;
    var held: ?*Actor = null;
    for (&actors) |*a| if (a.used) {
        if (a.key == hips.obj()) body = a else if (a.key == blade.obj()) held = a;
    };
    try testing.expectEqual(3, body.?.count);
    try testing.expectEqual(Handle.none, body.?.parent);
    try testing.expectEqual(3, held.?.count);
    try testing.expectEqual(hips.obj(), held.?.parent);
    try testing.expectEqual(hand.obj(), held.?.on);
}

test "a plain sword in a hand is its own, as one bone, and a plain lamp nobody holds isn't" {
    const T = FakeUnity.Thing;
    var model: T = undefined;
    var body_mesh: T = undefined;
    var armature: T = undefined;
    var hips: T = undefined;
    var arm: T = undefined;
    var hand: T = undefined;
    var sword: T = undefined;
    var lamp: T = undefined;
    model.init(1, "Hero", null);
    body_mesh.init(2, "Body", &model);
    armature.init(3, "Armature", &model);
    hips.init(4, "Hips", &armature);
    arm.init(5, "Arm", &hips);
    hand.init(6, "Hand", &arm);
    sword.init(7, "Sword", &hand);
    lamp.init(8, "Lamp", null);
    body_mesh.setBones(&.{ &hips, &arm, &hand });

    const engine: Engine = .{
        .main_camera = FakeUnity.noCamera,
        .transform = undefined,
        .get_position = undefined,
        .set_position = undefined,
        .get_rotation = undefined,
        .set_rotation = undefined,
        .get_fov = undefined,
        .set_fov = undefined,
        .frame_count = undefined,
        .world_to_camera = undefined,
        .projection = undefined,
        .local_to_world = undefined,
    };
    engine_.testClassic(FakeUnity.cached_ptr);
    var scene: Scene = .{ .managed = .{}, .engine = &engine, .calls = .{ .name = FakeUnity.name }, .finder = .{} };
    defer scene.deinit();
    var calls: Calls = undefined;
    calls.parent = FakeUnity.parent;
    calls.bones = FakeUnity.bones;
    var actors: [default_actors]Actor = @splat(.{});
    var posing: Posing = .{ .service = undefined, .calls = calls, .shape_calls = null, .engine = &engine, .scene = &scene, .managed = .{}, .scratch = undefined, .actors = &actors };

    var found = [_]scene_.Found{
        .{ .object = body_mesh.obj(), .transform = body_mesh.obj(), .name = .init("Body"), .position = .{ .x = 2 } },
    };
    var plain = [_]scene_.Found{
        .{ .object = sword.obj(), .transform = sword.obj(), .name = .init("Sword"), .position = .{ .x = 1 } },
        .{ .object = lamp.obj(), .transform = lamp.obj(), .name = .init("Lamp"), .position = .{ .x = 1 } },
    };
    posing.pick(&found, &plain);

    var used: usize = 0;
    var held: ?*Actor = null;
    for (&actors) |*a| if (a.used) {
        used += 1;
        if (a.key == sword.obj()) held = a;
    };
    try testing.expectEqual(2, used);
    try testing.expectEqual(1, held.?.count);
    try testing.expectEqualStrings("Sword", held.?.name.get());
    try testing.expectEqual(hips.obj(), held.?.parent);
    try testing.expectEqual(hand.obj(), held.?.on);
}

test "a body and a glow on the same bones, with two tops under a root that isn't a bone, are one" {
    const T = FakeUnity.Thing;
    var model: T = undefined;
    var body_mesh: T = undefined;
    var glow_mesh: T = undefined;
    var armature: T = undefined;
    var root: T = undefined;
    var base: T = undefined;
    var pelvis: T = undefined;
    var spine: T = undefined;
    var center: T = undefined;
    var eye: T = undefined;
    model.init(1, "mdlDroneTech", null);
    body_mesh.init(2, "Body", &model);
    glow_mesh.init(3, "Glow", &model);
    armature.init(4, "Armature", &model);
    root.init(5, "ROOT", &armature);
    base.init(6, "base", &root);
    pelvis.init(7, "pelvis", &base);
    spine.init(8, "spine", &pelvis);
    center.init(9, "drone_center_M", &root);
    eye.init(10, "drone_eye", &center);
    // The center's first, so taking the first top would leave out the body
    body_mesh.setBones(&.{ &center, &eye, &base, &pelvis, &spine });
    glow_mesh.setBones(&.{ &center, &eye, &base, &pelvis, &spine });

    const engine: Engine = .{
        .main_camera = FakeUnity.noCamera,
        .transform = undefined,
        .get_position = undefined,
        .set_position = undefined,
        .get_rotation = undefined,
        .set_rotation = undefined,
        .get_fov = undefined,
        .set_fov = undefined,
        .frame_count = undefined,
        .world_to_camera = undefined,
        .projection = undefined,
        .local_to_world = undefined,
    };
    engine_.testClassic(FakeUnity.cached_ptr);
    var scene: Scene = .{ .managed = .{}, .engine = &engine, .calls = .{ .name = FakeUnity.name }, .finder = .{} };
    defer scene.deinit();
    var calls: Calls = undefined;
    calls.parent = FakeUnity.parent;
    calls.bones = FakeUnity.bones;
    var actors: [default_actors]Actor = @splat(.{});
    var posing: Posing = .{ .service = undefined, .calls = calls, .shape_calls = null, .engine = &engine, .scene = &scene, .managed = .{}, .scratch = undefined, .actors = &actors };

    var found = [_]scene_.Found{
        .{ .object = glow_mesh.obj(), .transform = glow_mesh.obj(), .name = .init("Glow"), .position = .{ .x = 1 } },
        .{ .object = body_mesh.obj(), .transform = body_mesh.obj(), .name = .init("Body"), .position = .{ .x = 2 } },
    };
    posing.pick(&found, &.{});

    var used: usize = 0;
    for (actors) |a| used += @intFromBool(a.used);
    try testing.expectEqual(1, used);
    const a = &actors[0];
    try testing.expectEqualStrings("mdlDroneTech", a.name.get());
    try testing.expectEqualStrings("ROOT", a.names[0].get());
    try testing.expectEqual(6, a.count);
    // Every bone's under its real parent
    for (1..a.count) |i| try testing.expect(a.parents[i] >= 0 and a.parents[i] < i);
}
