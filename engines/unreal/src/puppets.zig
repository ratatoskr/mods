//! Hidden copies of characters' meshes that play the Studio's clips; the character takes their bones. 4.25+. Game thread.

const std = @import("std");
const sdk = @import("wraith_sdk");

const Unreal = @import("ue/Unreal.zig");
const Bones = @import("ue/Bones.zig");
const Loop = @import("loop.zig").Loop;
const Meshes = @import("meshes.zig").Meshes;

const Mat4 = sdk.math.Mat4;
const gpa = std.heap.smp_allocator;
const log = sdk.log.scoped(.unreal);

/// `EAnimationMode::AnimationSingleNode`
const single_node = 1;
/// `EVisibilityBasedAnimTickOption::AlwaysTickPoseAndRefreshBones`
const always_refresh = 0;

/// A UFunction, how big its params are, and where `params` go, null for ones it hasn't.
fn Call(comptime n: usize) type {
    return struct { function: usize, size: usize, params: [n]?usize };
}

fn callOf(ue: *const Unreal, class: usize, comptime name: []const u8, comptime params: []const []const u8, comptime required: usize, missing: *[]const u8) !Call(params.len) {
    const f = ue.functionNamed(class, name) orelse {
        missing.* = name;
        return error.MissingFunction;
    };
    var out: Call(params.len) = .{ .function = f, .size = @intCast(ue.structSize(f) orelse return error.MissingFunction), .params = @splat(null) };
    inline for (params, 0..) |p, i| {
        out.params[i] = ue.offsetOf(f, p);
        if (out.params[i] == null and i < required) {
            missing.* = name ++ "'s " ++ p;
            return error.MissingProperty;
        }
    }
    return out;
}

const Offsets = struct {
    skeletal: usize,
    /// Class, bManualAttachment, RelativeTransform, bDeferredFinish, ReturnValue.
    add_component: Call(5),
    /// NewMesh, bReinitPose. `SetSkeletalMeshAsset` from 5.1 takes just the mesh.
    set_mesh: Call(2),
    /// InAnimationMode, bForceInitAnimScriptInstance.
    set_mode: Call(2),
    /// NewAnimToPlay.
    set_animation: Call(1),
    stop: Call(0),
    /// InPos, bFireNotifies.
    set_position: Call(2),
    /// bNewVisibility, bPropagateToChildren.
    set_visibility: Call(2),
    /// NewType.
    set_collision: Call(1),
    /// bTickableWhenPaused.
    tickable: Call(1),
    /// PrerequisiteComponent.
    add_prerequisite: Call(1),
    remove_prerequisite: Call(1),
    /// Object.
    destroy: Call(1),
    /// InNewForcedLOD, 1 for the most detailed.
    forced_lod: ?Call(1),
    /// `SkinnedMeshComponent.VisibilityBasedAnimTickOption`, so it's animated though it's hidden.
    tick_option: ?usize,
    uro: ?Unreal.Bit,
};

/// A copy playing a clip on a character.
const Puppet = struct {
    component: usize,
    slot: u32,
    character_slot: u32,
    clip: usize,
    /// Its bones as last animated, in the drawn layout.
    bones: std.ArrayList(u8) = .empty,
    count: u32 = 0,
};

pub const Puppets = struct {
    ue: *const Unreal,
    loop: *Loop,
    meshes: *Meshes,
    off: Offsets,
    /// `SkinnedMeshComponent.SkeletalMesh`, the character's, which the copy gets too.
    skeletal_mesh: usize,
    /// By character
    list: std.AutoHashMapUnmanaged(usize, Puppet) = .empty,

    pub fn find(ue: *const Unreal, loop: *Loop, meshes: *Meshes, skeletal_mesh: usize, missing: *[]const u8) !Puppets {
        const names = [_][]const u8{ "Actor", "ActorComponent", "SceneComponent", "PrimitiveComponent", "SkinnedMeshComponent", "SkeletalMeshComponent" };
        var found: [names.len]usize = undefined;
        ue.findIn("/Script/Engine", &names, &found);
        for (names, found) |n, f| if (f == 0) {
            missing.* = n;
            return error.MissingClass;
        };
        const actor, const component, const scene, const primitive, const skinned, const skeletal = found;
        var ignored: []const u8 = "";
        return .{
            .ue = ue,
            .loop = loop,
            .meshes = meshes,
            .skeletal_mesh = skeletal_mesh,
            .off = .{
                .skeletal = skeletal,
                .add_component = try callOf(ue, actor, "AddComponentByClass", &.{ "Class", "bManualAttachment", "RelativeTransform", "bDeferredFinish", "ReturnValue" }, 5, missing),
                .set_mesh = callOf(ue, skeletal, "SetSkeletalMesh", &.{ "NewMesh", "bReinitPose" }, 1, &ignored) catch
                    try callOf(ue, skeletal, "SetSkeletalMeshAsset", &.{ "NewMesh", "bReinitPose" }, 1, missing),
                .set_mode = try callOf(ue, skeletal, "SetAnimationMode", &.{ "InAnimationMode", "bForceInitAnimScriptInstance" }, 1, missing),
                .set_animation = try callOf(ue, skeletal, "SetAnimation", &.{"NewAnimToPlay"}, 1, missing),
                .stop = try callOf(ue, skeletal, "Stop", &.{}, 0, missing),
                .set_position = try callOf(ue, skeletal, "SetPosition", &.{ "InPos", "bFireNotifies" }, 1, missing),
                .set_visibility = try callOf(ue, scene, "SetVisibility", &.{ "bNewVisibility", "bPropagateToChildren" }, 1, missing),
                .set_collision = try callOf(ue, primitive, "SetCollisionEnabled", &.{"NewType"}, 1, missing),
                .tickable = try callOf(ue, component, "SetTickableWhenPaused", &.{"bTickableWhenPaused"}, 1, missing),
                .add_prerequisite = try callOf(ue, component, "AddTickPrerequisiteComponent", &.{"PrerequisiteComponent"}, 1, missing),
                .remove_prerequisite = try callOf(ue, component, "RemoveTickPrerequisiteComponent", &.{"PrerequisiteComponent"}, 1, missing),
                .destroy = try callOf(ue, component, "K2_DestroyComponent", &.{"Object"}, 1, missing),
                .forced_lod = callOf(ue, skinned, "SetForcedLOD", &.{"InNewForcedLOD"}, 1, &ignored) catch null,
                .tick_option = ue.offsetOf(skinned, "VisibilityBasedAnimTickOption"),
                .uro = ue.bitOf(skinned, "bEnableUpdateRateOptimizations"),
            },
        };
    }

    pub fn deinit(self: *Puppets) void {
        var it = self.list.valueIterator();
        while (it.next()) |p| p.bones.deinit(gpa);
        self.list.deinit(gpa);
    }

    /// Puts `clip` at `time` on `character`, making its copy if it hasn't one.
    pub fn play(self: *Puppets, character: usize, character_slot: u32, clip: usize, time: f32) void {
        if (self.list.getPtr(character)) |p| {
            if (!self.ue.objects.isAt(p.component, p.slot)) self.drop(character);
        }
        const p = self.list.getPtr(character) orelse blk: {
            const made = self.make(character, character_slot) orelse return;
            self.list.put(gpa, character, made) catch {
                self.remove(character, made);
                return;
            };
            break :blk self.list.getPtr(character).?;
        };
        if (p.clip != clip) {
            p.clip = clip;
            self.callObject(p.component, self.off.set_animation, clip);
            self.callNone(p.component, self.off.stop);
        }
        self.setPosition(p.component, time);
    }

    /// Takes its copy off, if it has one.
    pub fn stop(self: *Puppets, character: usize) void {
        const kv = self.list.fetchRemove(character) orelse return;
        var p = kv.value;
        self.remove(character, p);
        p.bones.deinit(gpa);
    }

    /// Every copy taken off, as the plugin goes.
    pub fn stopAll(self: *Puppets) void {
        var it = self.list.iterator();
        while (it.next()) |kv| {
            self.remove(kv.key_ptr.*, kv.value_ptr.*);
            kv.value_ptr.bones.deinit(gpa);
        }
        self.list.clearRetainingCapacity();
    }

    /// Forgets one whose copy's gone, like with its actor.
    fn drop(self: *Puppets, character: usize) void {
        const kv = self.list.fetchRemove(character) orelse return;
        _ = self.meshes.puppets.remove(kv.value.component);
        var p = kv.value;
        p.bones.deinit(gpa);
    }

    pub fn has(self: *const Puppets, character: usize) bool {
        return self.list.contains(character);
    }

    /// The characters it's on, for going through.
    pub fn characters(self: *const Puppets) std.AutoHashMapUnmanaged(usize, Puppet).KeyIterator {
        return self.list.keyIterator();
    }

    /// Game thread, as a copy's been animated: keeps its bones for its character.
    pub fn onAnimated(raw: *anyopaque, component: usize) void {
        const self: *Puppets = @ptrCast(@alignCast(raw));
        if (!self.meshes.bones.ready()) return;
        var it = self.list.valueIterator();
        const p = while (it.next()) |p| {
            if (p.component == component) break p;
        } else return;
        const bones = self.meshes.bones.justAnimated(component) orelse return;
        const n = @as(usize, bones.count) * self.meshes.bones.layout.size();
        p.bones.resize(gpa, n) catch return;
        @memcpy(p.bones.items, @as([*]const u8, @ptrFromInt(bones.data))[0..n]);
        p.count = bones.count;
    }

    /// Game thread, as a character's been animated: its copy's bones over its own.
    pub fn apply(raw: *anyopaque, character: usize, bones: Bones.Array) void {
        const self: *Puppets = @ptrCast(@alignCast(raw));
        const p = self.list.getPtr(character) orelse return;
        // Same skeletal mesh, so the same bones, unless the game's changed it since
        if (p.count != bones.count or p.count == 0) return;
        @memcpy(@as([*]u8, @ptrFromInt(bones.data))[0..p.bones.items.len], p.bones.items);
    }

    /// A hidden copy of `character`'s mesh on its actor, or null.
    fn make(self: *Puppets, character: usize, character_slot: u32) ?Puppet {
        const ue = self.ue;
        const mem = ue.mem;
        const actor = mem.live(usize, character + ue.outerAt());
        const asset = mem.live(usize, character + self.skeletal_mesh);
        if (actor == 0 or asset == 0 or !ue.isA(actor, "Actor")) return null;
        const c = self.off.add_component;
        var p: [512]u8 align(16) = @splat(0);
        if (c.size > p.len) return null;
        std.mem.writeInt(usize, p[c.params[0].?..][0..@sizeOf(usize)], self.off.skeletal, .little);
        // Attached to its root, where it's out of the way
        p[c.params[1].?] = 0;
        self.meshes.bones.layout.write(@intFromPtr(&p) + c.params[2].?, Mat4.identity);
        p[c.params[3].?] = 0;
        self.loop.call(actor, c.function, p[0..c.size]);
        const component = std.mem.readInt(usize, p[c.params[4].?..][0..@sizeOf(usize)], .little);
        if (component == 0) {
            log.warn("Couldn't add a mesh to play the Studio's clip on", .{});
            return null;
        }
        const o = self.off;
        // Unseen, untouchable, and animated in full every frame even so, paused world or not
        self.callBools(component, o.set_visibility, false, false);
        self.callByte(component, o.set_collision, 0);
        self.callBools(component, o.tickable, true, false);
        if (o.tick_option) |at| mem.setLive(u8, component + at, always_refresh);
        if (o.uro) |b| mem.setLive(u8, component + b.offset, mem.live(u8, component + b.offset) & ~b.mask);
        if (o.forced_lod) |f| {
            var q: [16]u8 align(16) = @splat(0);
            if (f.size <= q.len) {
                std.mem.writeInt(i32, q[f.params[0].?..][0..4], 1, .little);
                self.loop.call(component, f.function, q[0..f.size]);
            }
        }
        {
            var q: [32]u8 align(16) = @splat(0);
            const m = o.set_mesh;
            if (m.size > q.len) return self.discard(component);
            std.mem.writeInt(usize, q[m.params[0].?..][0..@sizeOf(usize)], asset, .little);
            if (m.params[1]) |at| q[at] = 1;
            self.loop.call(component, m.function, q[0..m.size]);
        }
        {
            var q: [16]u8 align(16) = @splat(0);
            const m = o.set_mode;
            if (m.size <= q.len) {
                q[m.params[0].?] = single_node;
                if (m.params[1]) |at| q[at] = 1;
                self.loop.call(component, m.function, q[0..m.size]);
            }
        }
        self.meshes.puppets.put(gpa, component, {}) catch return self.discard(component);
        // So the copy's animated first, and its bones are this frame's
        self.callObject(character, o.add_prerequisite, component);
        return .{ .component = component, .slot = ue.objects.slotOf(component), .character_slot = character_slot, .clip = 0 };
    }

    fn discard(self: *Puppets, component: usize) ?Puppet {
        self.callObject(component, self.off.destroy, component);
        return null;
    }

    /// Unhooks a copy from its character and destroys it, if they're still there.
    fn remove(self: *Puppets, character: usize, p: Puppet) void {
        _ = self.meshes.puppets.remove(p.component);
        const alive = self.ue.objects.isAt(p.component, p.slot);
        if (self.ue.objects.isAt(character, p.character_slot) and alive) self.callObject(character, self.off.remove_prerequisite, p.component);
        if (alive) self.callObject(p.component, self.off.destroy, p.component);
    }

    fn setPosition(self: *Puppets, component: usize, time: f32) void {
        const c = self.off.set_position;
        var p: [16]u8 align(16) = @splat(0);
        if (c.size > p.len) return;
        std.mem.writeInt(u32, p[c.params[0].?..][0..4], @bitCast(time), .little);
        if (c.params[1]) |at| p[at] = 0;
        self.loop.call(component, c.function, p[0..c.size]);
    }

    fn callObject(self: *Puppets, on: usize, c: Call(1), object: usize) void {
        var p: [16]u8 align(16) = @splat(0);
        if (c.size > p.len) return;
        std.mem.writeInt(usize, p[c.params[0].?..][0..@sizeOf(usize)], object, .little);
        self.loop.call(on, c.function, p[0..c.size]);
    }

    fn callByte(self: *Puppets, on: usize, c: Call(1), v: u8) void {
        var p: [16]u8 align(16) = @splat(0);
        if (c.size > p.len) return;
        p[c.params[0].?] = v;
        self.loop.call(on, c.function, p[0..c.size]);
    }

    fn callBools(self: *Puppets, on: usize, c: anytype, a: bool, b: bool) void {
        var p: [16]u8 align(16) = @splat(0);
        if (c.size > p.len) return;
        p[c.params[0].?] = @intFromBool(a);
        if (c.params.len > 1) if (c.params[1]) |at| {
            p[at] = @intFromBool(b);
        };
        self.loop.call(on, c.function, p[0..c.size]);
    }

    fn callNone(self: *Puppets, on: usize, c: Call(0)) void {
        var p: [16]u8 align(16) = @splat(0);
        if (c.size > p.len) return;
        self.loop.call(on, c.function, p[0..c.size]);
    }
};
