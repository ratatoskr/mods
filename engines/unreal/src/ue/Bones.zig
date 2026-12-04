//! Where a skinned mesh's bones are as it's drawn. They're its component-space transforms,
//! `ComponentSpaceTransformsArray[2]`, which aren't reflected, so where they are is learned once by
//! watching the nearest animated meshes: the two arrays of the bone count, then which of them is
//! drawn, then whether the game flips them after an anim instance's post-evaluate or before it, as
//! 4.18 does. Some meshes only ever have the one array, even in games that double them.
//! Also where `RequiredBones` is, the bones it animates, since the rest keep whatever they last had.

const std = @import("std");
const sdk = @import("wraith_sdk");

const Unreal = @import("Unreal.zig");

const TArray = Unreal.TArray;
const Vec3 = sdk.math.Vec3;
const Mat4 = sdk.math.Mat4;
const log = sdk.log.scoped(.unreal);

/// Faces bring big skeletons.
pub const max_total = 4096;
/// Frames of animated meshes with no second array among them before it's taken there's only one.
const single_after = 120;
const flip_votes = 16;
/// Frames on one mesh before learning moves to another, since some never swap their buffers, like
/// menu models at the title.
const stall_after = 300;

/// An FTransform, as floats before UE5 and doubles after.
pub const Layout = struct {
    doubles: bool,

    pub fn size(self: Layout) usize {
        return if (self.doubles) 0x60 else 0x30;
    }

    pub fn read(self: Layout, at: usize) Mat4 {
        var v: [12]f32 = undefined;
        if (self.doubles) {
            const d: *align(1) const [12]f64 = @ptrFromInt(at);
            for (&v, d) |*o, x| o.* = @floatCast(x);
        } else v = @as(*align(1) const [12]f32, @ptrFromInt(at)).*;
        return .transform(.{ .x = v[4], .y = v[5], .z = v[6] }, .{ .x = v[0], .y = v[1], .z = v[2], .w = v[3] }, .{ .x = v[8], .y = v[9], .z = v[10] });
    }

    pub fn write(self: Layout, at: usize, m: Mat4) void {
        const t = m.getTranslation();
        const r = m.rotation();
        const s: Vec3 = .{ .x = m.row(0).xyz().length(), .y = m.row(1).xyz().length(), .z = m.row(2).xyz().length() };
        const v = [12]f32{ r.x, r.y, r.z, r.w, t.x, t.y, t.z, 0, s.x, s.y, s.z, 0 };
        if (self.doubles) {
            const d: *align(1) [12]f64 = @ptrFromInt(at);
            for (d, v) |*o, x| o.* = x;
        } else @as(*align(1) [12]f32, @ptrFromInt(at)).* = v;
    }

    /// A rotation of unit length and a scale that isn't flat, like a real transform.
    pub fn plausible(self: Layout, mem: anytype, at: usize) bool {
        var buf: [0x60]u8 = undefined;
        if (!mem.bytes(at, buf[0..self.size()])) return false;
        const m = self.read(@intFromPtr(&buf));
        var q: [4]f32 = undefined;
        if (self.doubles) {
            const d = std.mem.bytesAsValue([4]f64, buf[0..32]);
            for (&q, d) |*o, x| o.* = @floatCast(x);
        } else q = std.mem.bytesAsValue([4]f32, buf[0..16]).*;
        const len = @sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]);
        if (@abs(len - 1) > 0.01) return false;
        const s = m.row(0).xyz().length();
        return s > 0.001 and s < 1000;
    }
};

/// A mesh's bones, read afresh each time, since Unreal swaps whole arrays around.
pub const Array = struct { data: usize, count: u32 };

/// What follows the bone arrays, watched over frames for the buffer indexes: always one 0 and one
/// 1, swapping as it's animated. Where they are moves between versions, and other fields nearby
/// hold 0s and 1s that don't.
const Probe = struct {
    const slots = 116;
    const enough = 30;

    samples: u32 = 0,
    last: [slots]i32 = undefined,
    /// Only ever 0 or 1.
    flag: [slots]bool = @splat(true),
    /// Changed between samples.
    flips: [slots]u32 = @splat(0),
    /// This and the next always differ.
    differs: [slots]bool = @splat(true),

    fn add(p: *Probe, values: [slots]i32) void {
        for (values, 0..) |v, k| {
            if (v != 0 and v != 1) p.flag[k] = false;
            if (p.samples > 0 and v != p.last[k]) p.flips[k] += 1;
            if (k + 1 < slots and v == values[k + 1]) p.differs[k] = false;
        }
        p.last = values;
        p.samples += 1;
    }

    /// The first of the pair, editable then read.
    fn pick(p: *const Probe) ?usize {
        for (0..slots - 1) |k| {
            if (p.flag[k] and p.flag[k + 1] and p.differs[k] and p.flips[k] >= 2) return k;
        }
        return null;
    }
};

pub const Bones = struct {
    ue: *const Unreal,
    layout: Layout,
    /// `USkinnedMeshComponent`'s own fields, between its parent's size and its own.
    from: usize,
    to: usize,
    /// `USkeletalMeshComponent`'s own fields, where `RequiredBones` is.
    skeletal_from: usize = 0,
    skeletal_to: usize = 0,
    /// Where the two arrays are.
    arrays: ?usize = null,
    /// `RequiredBones`, a sorted `TArray<u16>`, once found.
    required: ?usize = null,
    /// Meshes looked through for it, till it gives up.
    required_tries: u32 = 0,
    /// `CurrentReadComponentTransforms`, with the editable index just before it.
    read_index: ?usize = null,
    /// No mesh's had a second array, so there's only the one.
    single: bool = false,
    flips_after: ?bool = null,
    // Learning, from one mesh with both arrays
    probe: Probe = .{},
    watching: usize = 0,
    /// Its slot in the object array, to tell it's still there without reading it.
    watching_slot: u32 = 0,
    watching_animated: bool = false,
    /// Frames spent on the one it's watching, and where in the nearest the next is picked from.
    watched_for: u32 = 0,
    watch_from: usize = 0,
    read_then: i32 = -1,
    votes: [2]u32 = .{ 0, 0 },
    single_frames: u32 = 0,

    pub fn ready(self: *const Bones) bool {
        return self.arrays != null and (self.single or self.flips_after != null);
    }

    /// Game thread, as a mesh's been animated, at its anim instance's post-evaluate.
    pub fn animated(self: *Bones, component: usize) void {
        if (self.ready() or component != self.watching) return;
        self.watching_animated = true;
        if (self.read_index) |r| self.read_then = self.ue.mem.live(i32, component + r);
    }

    /// Game thread, once a frame after every mesh's been animated. Learns a bit more from the
    /// nearest animated meshes, given how many bones the first has. They're all live, so they're
    /// read plainly, and so's the one it's watching once its slot says it's still there.
    pub fn learn(self: *Bones, nearest: []const usize, first_count: ?u32) void {
        if (nearest.len == 0) return;
        if (self.ready()) return self.learnRequired(nearest);
        const arrays = self.arrays orelse {
            self.arrays = self.findArrays(nearest[0], first_count orelse return);
            return;
        };
        self.watched_for += 1;
        if (self.watched_for > stall_after) {
            self.watch_from +%= 1;
            self.watching = 0;
        }
        if (!self.ue.objects.isAt(self.watching, self.watching_slot) or !self.doubled(self.watching)) {
            self.watching = for (0..nearest.len) |k| {
                const c = nearest[(self.watch_from + k) % nearest.len];
                if (self.doubled(c)) break c;
            } else 0;
            if (self.watching != 0) self.watching_slot = self.ue.objects.slotOf(self.watching);
            self.probe = .{};
            self.votes = .{ 0, 0 };
            self.watching_animated = false;
            self.watched_for = 0;
            if (self.watching != 0) return;
            self.single_frames += 1;
            if (self.single_frames < single_after) return;
            self.single = true;
            log.info("Posing reads bones at +0x{x} in skinned meshes, a single buffer", .{arrays});
            return;
        }
        self.single_frames = 0;
        if (!self.watching_animated) return;
        self.watching_animated = false;
        const r = self.read_index orelse {
            const values = self.ue.mem.live([Probe.slots]i32, self.watching + arrays + 2 * @sizeOf(TArray));
            self.probe.add(values);
            if (self.probe.samples < Probe.enough) return;
            // Not animated every frame, maybe, so it's another go
            const k = self.probe.pick() orelse {
                self.probe = .{};
                return;
            };
            self.read_index = arrays + 2 * @sizeOf(TArray) + (k + 1) * 4;
            self.watched_for = 0;
            log.info("Posing reads bones at +0x{x} in skinned meshes, drawn as +0x{x} says", .{ arrays, self.read_index.? });
            return;
        };
        const then = self.read_then;
        self.read_then = -1;
        if (then < 0) return;
        const now = self.ue.mem.live(i32, self.watching + r);
        self.votes[@intFromBool(now != then)] += 1;
        const after, const before = .{ self.votes[1], self.votes[0] };
        if (after + before < flip_votes) return;
        self.flips_after = after > before;
        log.info("Posing edits bones as they're animated, {s} the game flips them", .{if (after > before) "before" else "after"});
    }

    /// What the game's just animated a mesh's bones into, at its post-evaluate, which is what's
    /// drawn once it's flipped them. Game thread, with the mesh live.
    pub fn justAnimated(self: *const Bones, component: usize) ?Array {
        return self.array(component, self.flips_after == true);
    }

    /// What's drawn. Game thread, with the mesh live.
    pub fn drawn(self: *const Bones, component: usize) ?Array {
        return self.array(component, false);
    }

    fn array(self: *const Bones, component: usize, editable: bool) ?Array {
        const mem = self.ue.mem;
        const arrays = self.arrays orelse return null;
        const h = mem.live([2]TArray, component + arrays);
        const which: usize = if (self.read_index) |r| blk: {
            if (!isDoubled(h)) break :blk 0;
            break :blk if (mem.live(i32, component + if (editable) r - 4 else r) == 1) 1 else 0;
        } else 0;
        const count: u32 = @bitCast(h[which].num);
        if (h[which].data == 0 or count == 0 or count > max_total) return null;
        return .{ .data = h[which].data, .count = count };
    }

    /// Looks for `RequiredBones` in a few meshes, once the bones are found.
    fn learnRequired(self: *Bones, nearest: []const usize) void {
        if (self.required != null or self.required_tries >= max_required_tries) return;
        const c = nearest[self.required_tries % nearest.len];
        self.required_tries += 1;
        const bones = self.drawn(c) orelse return;
        var buf: [max_total]u16 = undefined;
        var o = std.mem.alignForward(usize, self.skeletal_from, @alignOf(TArray));
        while (o + @sizeOf(TArray) <= self.skeletal_to) : (o += @alignOf(TArray)) {
            const a = self.ue.mem.live(TArray, c + o);
            // Fewer than all, so it's not just any count of the bones
            if (a.num <= 1 or a.num >= bones.count) continue;
            // Only a guess, so read with checks
            if (a.num > max_total or a.max < a.num or a.data == 0) continue;
            const list = buf[0..@intCast(a.num)];
            if (!self.ue.mem.bytes(a.data, std.mem.sliceAsBytes(list)) or !isRequiredList(list, bones.count)) continue;
            self.required = o;
            log.info("Posing skips bones meshes don't animate, as +0x{x} lists", .{o});
            return;
        }
        if (self.required_tries == max_required_tries) log.info("Can't find which bones meshes animate, so posing shows them all", .{});
    }

    /// Still looking for `RequiredBones`.
    pub fn learningRequired(self: *const Bones) bool {
        return self.required == null and self.required_tries < max_required_tries;
    }

    /// The bones a mesh animates, by index, or null to take them all. Game thread, as it's animated,
    /// when the engine's just used the list, so it's read plainly.
    pub fn requiredOf(self: *const Bones, component: usize, count: u32) ?[]const u16 {
        const at = self.required orelse return null;
        const a = self.ue.mem.live(TArray, component + at);
        if (a.num <= 0 or a.num > count or a.max < a.num or a.data == 0) return null;
        const list = @as([*]const u16, @ptrFromInt(a.data))[0..@intCast(a.num)];
        return if (isRequiredList(list, count)) list else null;
    }

    /// Has a second array as full as its first. On a live mesh.
    fn doubled(self: *const Bones, component: usize) bool {
        const arrays = self.arrays orelse return false;
        return isDoubled(self.ue.mem.live([2]TArray, component + arrays));
    }

    fn isDoubled(h: [2]TArray) bool {
        return h[0].num != 0 and h[1].num == h[0].num and h[1].data != 0;
    }

    /// Two `TArray<FTransform>`s of the bone count, or the second empty. The headers are inside a
    /// live mesh, so they're read plainly, but what they point at is only a guess till it's
    /// plausible, so that's checked.
    fn findArrays(self: *const Bones, component: usize, n: u32) ?usize {
        const mem = self.ue.mem;
        var o = std.mem.alignForward(usize, self.from, @alignOf(TArray));
        while (o + 64 <= self.to) : (o += @alignOf(TArray)) {
            const a = mem.live(TArray, component + o);
            if (!countIs(a, n, false)) continue;
            const b = mem.live(TArray, component + o + @sizeOf(TArray));
            if (!countIs(b, n, true)) continue;
            if (!self.layout.plausible(mem, a.data)) continue;
            return o;
        }
        log.warn("Can't find where skinned meshes keep their bones, so there's no posing", .{});
        return null;
    }
};

/// Meshes looked through for `RequiredBones` before giving up.
const max_required_tries = 64;

fn isRequiredList(list: []const u16, count: u32) bool {
    if (list.len == 0 or list[0] != 0) return false;
    for (list[1..], list[0 .. list.len - 1]) |v, prev| if (v <= prev) return false;
    return list[list.len - 1] < count;
}

fn countIs(a: TArray, n: u32, or_empty: bool) bool {
    if (or_empty and a.num == 0) return true;
    return a.num == @as(i32, @intCast(n)) and a.max >= a.num;
}

const testing = std.testing;
const Quat = sdk.math.Quat;

test "transforms both ways, as floats and doubles" {
    const m: Mat4 = .transform(.{ .x = 1, .y = 2, .z = 3 }, Quat.fromAxisAngle(.{ .z = 1 }, 0.5), .{ .x = 1, .y = 1, .z = 2 });
    inline for (.{ false, true }) |doubles| {
        const layout: Layout = .{ .doubles = doubles };
        var buf: [0x60]u8 align(16) = @splat(0);
        layout.write(@intFromPtr(&buf), m);
        try testing.expect(layout.read(@intFromPtr(&buf)).approxEql(m, 1e-5));
    }
}

test "the buffer indexes are the pair that swaps" {
    var p: Probe = .{};
    for (0..Probe.enough) |f| {
        var v: [Probe.slots]i32 = @splat(0);
        // A pair that's 1 and 0 but never swaps, then the real one, then a field that isn't a flag
        v[2] = 1;
        v[10] = @intCast(f % 2);
        v[11] = @intCast(1 - f % 2);
        v[12] = 248;
        p.add(v);
    }
    try testing.expectEqual(10, p.pick().?);
}

test "a required list is sorted from 0 and under the count" {
    try testing.expect(isRequiredList(&.{ 0, 1, 2, 7 }, 8));
    try testing.expect(!isRequiredList(&.{ 1, 2 }, 8));
    try testing.expect(!isRequiredList(&.{ 0, 2, 2 }, 8));
    try testing.expect(!isRequiredList(&.{ 0, 9 }, 8));
}

test "bone counts in a TArray's header" {
    try testing.expect(countIs(.{ .data = 0, .num = 70, .max = 70 }, 70, false));
    try testing.expect(!countIs(.{ .data = 0, .num = 70, .max = 69 }, 70, false));
    try testing.expect(countIs(.{ .data = 0, .num = 0, .max = 0 }, 70, true));
    try testing.expect(!countIs(.{ .data = 0, .num = 0, .max = 0 }, 70, false));
}
