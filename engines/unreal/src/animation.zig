//! The Studio playing the game's clips: loaded animations for the skeleton, played through puppets.zig,
//! or a montage before 4.25. Game thread.

const std = @import("std");
const sdk = @import("wraith_sdk");

const Unreal = @import("ue/Unreal.zig");
const FName = Unreal.FName;
const Loop = @import("loop.zig").Loop;
const Meshes = @import("meshes.zig").Meshes;
const Puppets = @import("puppets.zig").Puppets;

const W = sdk.api.wraith;
const gpa = std.heap.smp_allocator;
const log = sdk.log.scoped(.unreal);

/// Most clips listed for one character
const max_clips = 2048;
/// Nanoseconds before a character's clips can be listed again, since it's a look through every object
const relist_after = 2 * std.time.ns_per_s;
/// Kept short of a clip's end, which would finish the montage
const end_margin = 1e-3;
/// The slot nearly every anim blueprint has, for the game's own montages
const slot_name = "DefaultSlot";

/// A UFunction, how big its params are, and where `params` go, 0 for ones it hasn't.
fn Call(comptime n: usize) type {
    return struct { function: usize, size: usize, params: [n]?usize };
}

/// Null for missing params past the first `required`.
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
    /// `SkinnedMeshComponent.SkeletalMesh`, or `SkinnedAsset` from UE5.1.
    skeletal_mesh: usize,
    /// `SkeletalMesh.Skeleton` and `AnimationAsset.Skeleton`.
    mesh_skeleton: usize,
    asset_skeleton: usize,
    /// `AnimSequenceBase.SequenceLength`, else `GetPlayLength`'s ReturnValue, and `bLoop`.
    length: ?usize,
    play_length: ?Call(1),
    loops: ?Unreal.Bit,
    sequence_base: usize,
    montage: usize,
    /// Asset, SlotNodeName, BlendInTime, BlendOutTime, InPlayRate, LoopCount, ReturnValue, BlendOutTriggerTime.
    play: Call(8),
    /// Montage, NewPosition.
    set_position: Call(2),
    /// Montage, NewPlayRate.
    set_rate: Call(2),
    /// Montage, ReturnValue.
    is_playing: Call(2),
    /// InBlendOutTime, Montage.
    stop: Call(2),
    /// `KismetStringLibrary.Conv_StringToName` on its class default: InString, ReturnValue.
    to_name: Call(2),
    strings: usize,
    /// `AnimNode_Slot`, and where its `SlotName` is, for which slots an anim blueprint has.
    slot_node: ?struct { strct: usize, name: usize },
};

/// A clip as listed, owned.
const Clip = struct {
    id: []const u8,
    title: []const u8,
    length: f32,
    loops: bool,
    object: usize,
    slot: u32,
};

/// A character's clips, by its mesh.
const Listing = struct {
    clips: []Clip = &.{},
    at: u64 = 0,

    fn free(l: Listing) void {
        for (l.clips) |c| {
            gpa.free(c.id);
            gpa.free(c.title);
        }
        gpa.free(l.clips);
    }
};

/// A montage the Studio's playing on a character.
/// `needle` in `hay`, case ignored.
fn contains(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    for (0..hay.len - needle.len + 1) |i| if (std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle)) return true;
    return false;
}

const Playing = struct {
    anim: usize,
    clip: usize,
    montage: usize,
    slot: u32,
    mesh_slot: u32,
};

pub const Animation = struct {
    service: W.Animation,
    ue: *const Unreal,
    loop: *Loop,
    meshes: *Meshes,
    off: Offsets,
    /// Null before 4.25, which plays montages instead
    puppets: ?Puppets = null,
    /// Told Wraith it lists clips
    listing: bool = false,
    /// DefaultSlot, once it's been made
    slot: ?FName = null,
    /// The slot montages play in, by anim blueprint class, null for none
    slots: std.AutoHashMapUnmanaged(usize, ?FName) = .empty,
    playing: std.AutoHashMapUnmanaged(usize, Playing) = .empty,
    /// For what follows, which Wraith's render thread reads
    lock: sdk.sync.Mutex = .{},
    listed: std.AutoHashMapUnmanaged(u64, Listing) = .empty,
    /// Asked for since the game thread last looked, to list again
    asked: std.ArrayList(u64) = .empty,
    /// What the last ask gave Wraith, good till the next
    given: std.heap.ArenaAllocator = .init(gpa),

    /// Null without the Studio's animation.
    pub fn find(ue: *const Unreal, loop: *Loop, meshes: *Meshes, missing: *[]const u8) !?Animation {
        const service = (sdk.wraith.root() orelse return null).animation();
        const names = [_][]const u8{ "SkinnedMeshComponent", "SkeletalMesh", "AnimationAsset", "AnimSequenceBase", "AnimMontage", "AnimInstance", "KismetStringLibrary", "Default__KismetStringLibrary" };
        var found: [names.len]usize = undefined;
        ue.findIn("/Script/Engine", &names, &found);
        for (names, found) |n, f| if (f == 0) {
            missing.* = n;
            return error.MissingClass;
        };
        const skinned, const mesh, const asset, const base, const montage, const anim, const strings_class, const strings = found;
        const off: Offsets = .{
            .skeletal_mesh = ue.offsetOf(skinned, "SkeletalMesh") orelse ue.offsetOf(skinned, "SkinnedAsset") orelse {
                missing.* = "SkinnedMeshComponent's SkeletalMesh";
                return error.MissingProperty;
            },
            .mesh_skeleton = ue.offsetOf(mesh, "Skeleton") orelse {
                missing.* = "SkeletalMesh's Skeleton";
                return error.MissingProperty;
            },
            .asset_skeleton = ue.offsetOf(asset, "Skeleton") orelse {
                missing.* = "AnimationAsset's Skeleton";
                return error.MissingProperty;
            },
            .length = ue.offsetOf(base, "SequenceLength"),
            .play_length = callOf(ue, base, "GetPlayLength", &.{"ReturnValue"}, 1, missing) catch null,
            .loops = ue.bitOf(base, "bLoop"),
            .sequence_base = base,
            .montage = montage,
            .play = try callOf(ue, anim, "PlaySlotAnimationAsDynamicMontage", &.{ "Asset", "SlotNodeName", "BlendInTime", "BlendOutTime", "InPlayRate", "LoopCount", "ReturnValue", "BlendOutTriggerTime" }, 7, missing),
            .set_position = try callOf(ue, anim, "Montage_SetPosition", &.{ "Montage", "NewPosition" }, 2, missing),
            .set_rate = try callOf(ue, anim, "Montage_SetPlayRate", &.{ "Montage", "NewPlayRate" }, 2, missing),
            .is_playing = try callOf(ue, anim, "Montage_IsPlaying", &.{ "Montage", "ReturnValue" }, 2, missing),
            .stop = try callOf(ue, anim, "Montage_Stop", &.{ "InBlendOutTime", "Montage" }, 2, missing),
            .to_name = try callOf(ue, strings_class, "Conv_StringToName", &.{ "InString", "ReturnValue" }, 2, missing),
            .strings = strings,
            .slot_node = blk: {
                var node: [1]usize = undefined;
                ue.findIn("/Script/AnimGraphRuntime", &.{"AnimNode_Slot"}, &node);
                if (node[0] == 0) break :blk null;
                break :blk .{ .strct = node[0], .name = ue.offsetOf(node[0], "SlotName") orelse break :blk null };
            },
        };
        if (off.length == null and off.play_length == null) {
            missing.* = "SequenceLength";
            return error.MissingProperty;
        }
        if (off.loops == null) log.info("Clips all show as not looping, since this Unreal's missing AnimSequenceBase.bLoop", .{});
        var puppet_missing: []const u8 = "";
        const puppets = Puppets.find(ue, loop, meshes, off.skeletal_mesh, &puppet_missing) catch |err| blk: {
            log.info("The Studio's clips play as montages, since this Unreal's missing {s}: {t}", .{ puppet_missing, err });
            break :blk null;
        };
        return .{ .service = service, .ue = ue, .loop = loop, .meshes = meshes, .off = off, .puppets = puppets };
    }

    pub fn deinit(self: *Animation) void {
        var it = self.listed.valueIterator();
        while (it.next()) |l| l.free();
        self.listed.deinit(gpa);
        self.asked.deinit(gpa);
        self.given.deinit();
        self.playing.deinit(gpa);
        self.slots.deinit(gpa);
        if (self.puppets) |*p| p.deinit();
    }

    /// Game thread, after `Meshes.tick`: lists clips and plays what the Studio drives.
    pub fn tick(self: *Animation) void {
        if (!self.listing) {
            self.service.setClips(.init(self, giveClips)) catch return;
            self.listing = true;
        }
        var asked: std.ArrayList(u64) = .empty;
        defer asked.deinit(gpa);
        {
            self.lock.lock();
            defer self.lock.unlock();
            std.mem.swap(std.ArrayList(u64), &asked, &self.asked);
        }
        const now = sdk.timing.now();
        var wanted: std.ArrayList(usize) = .empty;
        defer wanted.deinit(gpa);
        for (self.meshes.nearest()) |c| {
            const m = self.meshes.get(c) orelse continue;
            if (!self.ue.objects.isAt(c, m.slot)) continue;
            // Only those Wraith's asked about, since listing looks through every object
            if (std.mem.indexOfScalar(u64, asked.items, c) == null) continue;
            const stale = blk: {
                self.lock.lock();
                defer self.lock.unlock();
                const l = self.listed.get(c) orelse break :blk true;
                break :blk now - l.at >= relist_after;
            };
            if (stale) wanted.append(gpa, c) catch {};
        }
        if (wanted.items.len > 0) self.listClips(wanted.items, now);
        self.drive();
        self.forgetGone();
    }

    /// Plays what the Studio drives on the nearest, and stops the rest.
    fn drive(self: *Animation) void {
        for (self.meshes.nearest()) |c| {
            const m = self.meshes.get(c) orelse continue;
            if (!self.ue.objects.isAt(c, m.slot)) continue;
            const s = self.service.drive(sdk.scene.character(c)) orelse {
                self.stopOn(c);
                continue;
            };
            const clip = self.clipNamed(c, s.clip) orelse {
                self.stopOn(c);
                continue;
            };
            if (self.puppets) |*p| {
                p.play(c, m.slot, clip.object, @floatCast(std.math.clamp(s.time, 0, @max(0, clip.length))));
            } else self.play(c, m.slot, clip, s.time);
        }
        if (self.puppets) |*p| {
            var gone: ?usize = null;
            var it = p.characters();
            while (it.next()) |c| if (!self.meshes.isNearest(c.*)) {
                gone = c.*;
                break;
            };
            if (gone) |c| p.stop(c);
        }
        // Ones no longer nearest
        var it = self.playing.iterator();
        while (it.next()) |kv| {
            if (self.meshes.isNearest(kv.key_ptr.*)) continue;
            self.stopPlaying(kv.key_ptr.*, kv.value_ptr.*);
            self.playing.removeByPtr(kv.key_ptr);
            break;
        }
    }

    /// The listed clip `id`, if it's still loaded.
    fn clipNamed(self: *Animation, component: usize, id: []const u8) ?Clip {
        self.lock.lock();
        defer self.lock.unlock();
        const l = self.listed.get(component) orelse return null;
        for (l.clips) |c| if (std.mem.eql(u8, c.id, id)) {
            return if (self.ue.objects.isAt(c.object, c.slot)) c else null;
        };
        return null;
    }

    fn play(self: *Animation, component: usize, mesh_slot: u32, clip: Clip, time: f64) void {
        const anim = self.ue.mem.live(usize, component + self.meshes.off.anim_instance);
        if (anim == 0) return self.stopOn(component);
        if (self.playing.get(component)) |p| {
            const same = p.anim == anim and p.clip == clip.object;
            // The game can stop it with a montage of its own
            const going = self.ue.objects.isAt(p.montage, p.slot) and self.isPlaying(anim, p.montage);
            if (!same or !going) self.stopOn(component);
        }
        const p = self.playing.get(component) orelse blk: {
            const montage = self.start(anim, clip.object) orelse return;
            const p: Playing = .{ .anim = anim, .clip = clip.object, .montage = montage, .slot = self.ue.objects.slotOf(montage), .mesh_slot = mesh_slot };
            self.playing.put(gpa, component, p) catch return self.stopPlaying(component, p);
            break :blk p;
        };
        const at: f32 = @floatCast(std.math.clamp(time, 0, @max(0, clip.length - end_margin)));
        self.montageCall(anim, self.off.set_position, p.montage, at);
    }

    /// A held still dynamic montage of `asset` in the anim blueprint's slot, or null.
    fn start(self: *Animation, anim: usize, asset: usize) ?usize {
        const slot = self.slotFor(anim) orelse return null;
        const c = self.off.play;
        var p: [128]u8 align(16) = @splat(0);
        if (c.size > p.len) return null;
        std.mem.writeInt(usize, p[c.params[0].?..][0..@sizeOf(usize)], asset, .little);
        self.ue.putName(p[c.params[1].?..], slot);
        writeF32(&p, c.params[2].?, 0);
        writeF32(&p, c.params[3].?, 0);
        writeF32(&p, c.params[4].?, 1);
        std.mem.writeInt(i32, p[c.params[5].?..][0..4], 1, .little);
        if (c.params[7]) |at| writeF32(&p, at, -1);
        self.loop.call(anim, c.function, p[0..c.size]);
        const montage = std.mem.readInt(usize, p[c.params[6].?..][0..@sizeOf(usize)], .little);
        if (montage == 0) {
            log.warn("The game wouldn't play the Studio's clip as a montage", .{});
            return null;
        }
        // Still, so it's only where the Studio puts it
        self.montageCall(anim, self.off.set_rate, montage, 0);
        return montage;
    }

    /// Calls one of the anim instance's montage functions that takes a montage and a float, either way round.
    fn montageCall(self: *Animation, anim: usize, c: Call(2), montage: usize, value: f32) void {
        var p: [32]u8 align(16) = @splat(0);
        if (c.size > p.len) return;
        std.mem.writeInt(usize, p[c.params[0].?..][0..@sizeOf(usize)], montage, .little);
        writeF32(&p, c.params[1].?, value);
        self.loop.call(anim, c.function, p[0..c.size]);
    }

    fn isPlaying(self: *Animation, anim: usize, montage: usize) bool {
        const c = self.off.is_playing;
        var p: [32]u8 align(16) = @splat(0);
        if (c.size > p.len) return false;
        std.mem.writeInt(usize, p[c.params[0].?..][0..@sizeOf(usize)], montage, .little);
        self.loop.call(anim, c.function, p[0..c.size]);
        return p[c.params[1].?] != 0;
    }

    fn stopOn(self: *Animation, component: usize) void {
        if (self.puppets) |*p| p.stop(component);
        const kv = self.playing.fetchRemove(component) orelse return;
        self.stopPlaying(component, kv.value);
    }

    /// Stops its montage at once, back to the game's, if it's all still there. A blend would never
    /// end in a paused world, holding the clip's last frame.
    fn stopPlaying(self: *Animation, component: usize, p: Playing) void {
        if (!self.ue.objects.isAt(component, p.mesh_slot) or !self.ue.objects.isAt(p.montage, p.slot)) return;
        if (self.ue.mem.live(usize, component + self.meshes.off.anim_instance) != p.anim) return;
        const c = self.off.stop;
        var p_: [32]u8 align(16) = @splat(0);
        if (c.size > p_.len) return;
        writeF32(&p_, c.params[0].?, 0);
        std.mem.writeInt(usize, p_[c.params[1].?..][0..@sizeOf(usize)], p.montage, .little);
        self.loop.call(p.anim, c.function, p_[0..c.size]);
    }

    /// Every montage it's playing stopped, as the plugin goes. Game thread.
    pub fn restore(self: *Animation) void {
        var it = self.playing.iterator();
        while (it.next()) |kv| self.stopPlaying(kv.key_ptr.*, kv.value_ptr.*);
        self.playing.clearRetainingCapacity();
        if (self.puppets) |*p| p.stopAll();
    }

    /// DefaultSlot if the anim blueprint has it, else the likeliest of its slots for the whole body.
    /// Looked for once per class.
    fn slotFor(self: *Animation, anim: usize) ?FName {
        const class = self.ue.classOf(anim) orelse return null;
        if (self.slots.get(class)) |s| return s;
        const s = self.findSlot(class, anim);
        self.slots.put(gpa, class, s) catch {};
        return s;
    }

    fn findSlot(self: *Animation, class: usize, anim: usize) ?FName {
        const ue = self.ue;
        const default = self.slotName() orelse return null;
        const node = self.off.slot_node orelse return default;
        var names: [16]FName = undefined;
        var n: usize = 0;
        var c: ?usize = class;
        var depth: usize = 0;
        while (c) |k| : (c = ue.superOf(k)) {
            depth += 1;
            if (depth > 32) break;
            var field = ue.firstField(k);
            while (field) |f| : (field = ue.nextField(f)) {
                const p = ue.property(f) orelse continue;
                if (p.type != node.strct or p.offset < 0) continue;
                const name = ue.readName(anim + @as(usize, @intCast(p.offset)) + node.name) orelse continue;
                if (name.index == default.index and name.number == default.number) return default;
                if (n < names.len) {
                    names[n] = name;
                    n += 1;
                }
            }
        }
        var buf: [256]u8 = undefined;
        var class_buf: [256]u8 = undefined;
        const class_name = ue.nameOf(class, &class_buf) orelse "?";
        if (n == 0) {
            log.info("{s} has no slots found, so clips go to DefaultSlot", .{class_name});
            return default;
        }
        // The whole body's, by its name, else the first
        var pick = names[0];
        for (names[0..n]) |name| {
            const text = ue.nameText(name, &buf) orelse continue;
            if (contains(text, "full") or contains(text, "body") or contains(text, "default") or contains(text, "base")) {
                pick = name;
                break;
            }
        }
        var list: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&list);
        for (names[0..n], 0..) |name, i| w.print("{s}{s}", .{ if (i > 0) ", " else "", ue.nameText(name, &buf) orelse "?" }) catch break;
        log.info("{s} has no DefaultSlot, so clips play in {s}, of {s}", .{ class_name, ue.nameText(pick, &buf) orelse "?", w.buffered() });
        return pick;
    }

    /// DefaultSlot as an FName, made the first time.
    fn slotName(self: *Animation) ?FName {
        if (self.slot) |s| return s;
        const c = self.off.to_name;
        var wide: [slot_name.len + 1]u16 = undefined;
        for (slot_name, 0..) |ch, i| wide[i] = ch;
        wide[slot_name.len] = 0;
        var p: [64]u8 align(16) = @splat(0);
        if (c.size > p.len) return null;
        const s: Unreal.TArray = .{ .data = @intFromPtr(&wide), .num = wide.len, .max = wide.len };
        @memcpy(p[c.params[0].?..][0..@sizeOf(Unreal.TArray)], std.mem.asBytes(&s));
        self.loop.call(self.off.strings, c.function, p[0..c.size]);
        const name = self.ue.nameFrom(p[c.params[1].?..]);
        if (name.index == 0) {
            log.warn("Couldn't name DefaultSlot, so the Studio can't play clips", .{});
            return null;
        }
        self.slot = name;
        return name;
    }

    /// Drops the lists of characters no longer nearest.
    fn forgetGone(self: *Animation) void {
        self.lock.lock();
        defer self.lock.unlock();
        var it = self.listed.iterator();
        while (it.next()) |kv| {
            if (self.meshes.isNearest(@intCast(kv.key_ptr.*))) continue;
            kv.value_ptr.free();
            // Taking one out doesn't move the rest
            self.listed.removeByPtr(kv.key_ptr);
        }
    }

    /// Lists the clips for each of `components`, in one look through every object.
    fn listClips(self: *Animation, components: []const usize, now: u64) void {
        const ue = self.ue;
        const mem = ue.mem;
        const skeletons = gpa.alloc(usize, components.len) catch return;
        defer gpa.free(skeletons);
        const lists = gpa.alloc(std.ArrayList(Clip), components.len) catch return;
        defer gpa.free(lists);
        for (lists) |*l| l.* = .empty;
        for (components, skeletons) |c, *s| {
            const mesh = mem.live(usize, c + self.off.skeletal_mesh);
            s.* = if (mesh != 0) mem.live(usize, mesh + self.off.mesh_skeleton) else 0;
        }
        var buf: [512]u8 = undefined;
        for (0..ue.objects.countPlain()) |i| {
            const obj = ue.objects.getPlain(i);
            if (!ue.isLive(obj, self.off.sequence_base) or ue.isLive(obj, self.off.montage)) continue;
            const skeleton = mem.live(usize, obj + self.off.asset_skeleton);
            if (skeleton == 0) continue;
            for (skeletons, lists) |s, *l| {
                if (s != skeleton or l.items.len == max_clips) continue;
                const path = ue.pathOf(obj, &buf) orelse continue;
                const id = gpa.dupe(u8, path) catch continue;
                const title = gpa.dupe(u8, ue.nameOfLive(obj, &buf) orelse id) catch {
                    gpa.free(id);
                    continue;
                };
                l.append(gpa, .{
                    .id = id,
                    .title = title,
                    .length = self.lengthOf(obj),
                    .loops = if (self.off.loops) |b| mem.live(u8, obj + b.offset) & b.mask != 0 else false,
                    .object = obj,
                    .slot = @intCast(i),
                }) catch {
                    gpa.free(id);
                    gpa.free(title);
                };
            }
        }
        self.lock.lock();
        defer self.lock.unlock();
        for (components, lists) |c, *l| {
            std.mem.sort(Clip, l.items, {}, byTitle);
            const kept: Listing = .{ .clips = l.toOwnedSlice(gpa) catch {
                (Listing{ .clips = l.items }).free();
                continue;
            }, .at = now };
            const got = self.listed.getOrPut(gpa, c) catch {
                kept.free();
                continue;
            };
            if (got.found_existing) got.value_ptr.free();
            got.value_ptr.* = kept;
        }
    }

    fn lengthOf(self: *Animation, clip: usize) f32 {
        if (self.off.length) |at| return self.ue.mem.live(f32, clip + at);
        const c = self.off.play_length.?;
        var p: [16]u8 align(16) = @splat(0);
        if (c.size > p.len) return 0;
        self.loop.call(clip, c.function, p[0..c.size]);
        return @bitCast(std.mem.readInt(u32, p[c.params[0].?..][0..4], .little));
    }

    fn byTitle(_: void, a: Clip, b: Clip) bool {
        return std.ascii.lessThanIgnoreCase(a.title, b.title);
    }

    /// Wraith's ask, on its render thread: what was last listed, and a note to list it again.
    fn giveClips(self: *Animation, id: W.Scene.Id) []const W.Animation.Clip {
        self.lock.lock();
        defer self.lock.unlock();
        self.asked.append(gpa, id.key) catch {};
        _ = self.given.reset(.retain_capacity);
        const l = self.listed.get(id.key) orelse return &.{};
        const a = self.given.allocator();
        const out = a.alloc(W.Animation.Clip, l.clips.len) catch return &.{};
        // Copied, since the game thread can list it again before Wraith's read it
        for (l.clips, out) |c, *o| o.* = .{ .id = a.dupe(u8, c.id) catch "", .title = a.dupe(u8, c.title) catch "", .length = c.length, .loops = c.loops };
        return out;
    }
};

fn writeF32(p: []u8, at: usize, v: f32) void {
    std.mem.writeInt(u32, p[at..][0..4], @bitCast(v), .little);
}
