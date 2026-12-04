//! Each bone's rest pose, from its mesh's `RefSkeleton`, which isn't reflected. It's found once by
//! its shape: a `TArray<FMeshBoneInfo>` of the bone count, starting with the root, then a
//! `TArray<FTransform>` the same length. Read as skeletons are built, not each frame.

const RefPose = @This();

const std = @import("std");
const sdk = @import("wraith_sdk");

const Unreal = @import("Unreal.zig");
const Layout = @import("Bones.zig").Layout;
const FName = Unreal.FName;
const TArray = Unreal.TArray;

const log = sdk.log.scoped(.unreal);

ue: *const Unreal,
layout: Layout,
/// `SkinnedAsset`, `SkeletalMesh` before 5.1, on the component.
mesh_at: usize,
/// How much of a `USkeletalMesh` to look through.
mesh_size: usize,
/// The bone infos' array in the mesh, the transforms' just after, once found.
found: ?usize = null,
tries: u32 = 0,

const max_tries = 16;
/// Past `UObject`'s own fields.
const object_size = 0x28;
const max_mesh_size = 0x2000;

pub fn find(ue: *const Unreal, layout: Layout, skinned: usize) ?RefPose {
    const mesh_at = ue.offsetOf(skinned, "SkinnedAsset") orelse ue.offsetOf(skinned, "SkeletalMesh") orelse return null;
    var found: [1]usize = undefined;
    ue.findIn("/Script/Engine", &.{"SkeletalMesh"}, &found);
    if (found[0] == 0) return null;
    const size: usize = @intCast(@max(0, ue.structSize(found[0]) orelse return null));
    return .{ .ue = ue, .layout = layout, .mesh_at = mesh_at, .mesh_size = @min(size, max_mesh_size) };
}

/// All `total` bones at rest, each relative to its parent, into `out`. Game thread, on a live mesh
/// whose first bone is `root`. False if they can't be read.
pub fn read(self: *RefPose, component: usize, total: u32, root: FName, out: []sdk.math.Mat4) bool {
    std.debug.assert(out.len == total);
    const mesh = self.ue.mem.live(usize, component + self.mesh_at);
    if (mesh == 0) return false;
    const at = self.found orelse self.learn(mesh, total, root) orelse return false;
    var pair: [2]TArray = undefined;
    if (!self.ue.mem.bytes(mesh + at, std.mem.asBytes(&pair))) return false;
    if (!self.isPair(pair, total, root)) return false;
    const size = self.layout.size();
    var buf: [0x60]u8 = undefined;
    for (out, 0..) |*m, i| {
        if (!self.ue.mem.bytes(pair[1].data + i * size, buf[0..size])) return false;
        m.* = self.layout.read(@intFromPtr(&buf));
    }
    return true;
}

/// Where the arrays are, looked for in a few meshes till it gives up. Only guesses, so read with checks.
fn learn(self: *RefPose, mesh: usize, total: u32, root: FName) ?usize {
    if (self.tries >= max_tries) return null;
    self.tries += 1;
    var obj: [max_mesh_size]u8 align(8) = undefined;
    const size = self.mesh_size;
    if (size <= object_size or !self.ue.mem.bytes(mesh, obj[0..size])) return null;
    var o: usize = object_size;
    while (o + 2 * @sizeOf(TArray) <= size) : (o += @alignOf(TArray)) {
        const pair = std.mem.bytesAsValue([2]TArray, obj[o..][0 .. 2 * @sizeOf(TArray)]).*;
        if (!self.isPair(pair, total, root)) continue;
        self.found = o;
        log.info("Bones' rest poses are at +0x{x} in skeletal meshes", .{o});
        return o;
    }
    if (self.tries == max_tries) log.info("Can't find skeletal meshes' rest poses, so posing goes without", .{});
    return null;
}

/// Bone infos then transforms, `total` each, the first info the root.
fn isPair(self: *const RefPose, pair: [2]TArray, total: u32, root: FName) bool {
    const n: i32 = @intCast(total);
    for (pair) |a| if (a.num != n or a.max < a.num or a.data == 0) return false;
    var info: [16]u8 = undefined;
    const name_size = self.ue.name_size;
    if (!self.ue.mem.bytes(pair[0].data, info[0 .. name_size + 4])) return false;
    const name = self.ue.nameFrom(info[0..name_size]);
    if (name.index != root.index or name.number != root.number) return false;
    if (std.mem.readInt(i32, info[name_size..][0..4], .little) != -1) return false;
    return self.layout.plausible(self.ue.mem, pair[1].data);
}
