//! The Studio playing the game's clips: each Animator's, sampled before posing reads the bones. Main thread.

const std = @import("std");
const sdk = @import("wraith_sdk");

const engine_ = @import("engine.zig");
const Handle = engine_.Handle;

const W = sdk.api.wraith;
const gpa = std.heap.smp_allocator;
const log = sdk.log.scoped(.unity);

/// How far up from a skeleton's root it looks for its Animator
const max_up = 8;
/// Most clips listed for one character
const max_clips = 512;

const Calls = struct {
    parent: *const fn (Handle) callconv(.c) Handle,
    game_object: *const fn (Handle) callconv(.c) Handle,
    /// Like the explorer's
    components: *const fn (Handle, engine_.TypeArg, bool, bool, bool, bool, usize) callconv(.c) engine_.List,
    controller: *const fn (Handle) callconv(.c) Handle,
    clips: *const fn (Handle) callconv(.c) engine_.List,
    name: *const fn (Handle) callconv(.c) engine_.Text,
    length: *const fn (Handle) callconv(.c) f32,
    /// `(GameObject go, AnimationClip clip, float time, WrapMode mode)`
    sample: *const fn (Handle, Handle, f32, i32) callconv(.c) void,

    const names = .{
        .parent = .{ "UnityEngine.Transform", "GetParent", "get_parentInternal" },
        .game_object = .{ "UnityEngine.Component", "get_gameObject", "GetGameObject" },
        .components = .{ "UnityEngine.GameObject", "GetComponentsInternal" },
        .controller = .{ "UnityEngine.Animator", "get_runtimeAnimatorController_Injected", "get_runtimeAnimatorController" },
        .clips = .{ "UnityEngine.RuntimeAnimatorController", "get_animationClips_Injected", "get_animationClips" },
        .name = .{ "UnityEngine.Object", "GetName" },
        .length = .{ "UnityEngine.AnimationClip", "get_length_Injected", "get_length" },
        .sample = .{ "UnityEngine.AnimationClip", "SampleAnimation_Injected", "SampleAnimation" },
    };
    /// IL2CPP's, for when it's stripped their metadata
    pub const lists = .{ .clips = engine_.Back.ref };
};

const Optional = struct {
    looping: ?*const fn (Handle) callconv(.c) bool = null,

    const names = .{
        .looping = .{ "UnityEngine.Motion", "get_isLooping_Injected", "get_isLooping" },
    };
};

/// A clip as listed, owned.
const Clip = struct { id: []const u8, length: f32, loops: bool };

/// A character's clips, by its skeleton's root.
const Listing = struct {
    clips: []Clip = &.{},

    fn free(l: Listing) void {
        for (l.clips) |c| gpa.free(c.id);
        gpa.free(l.clips);
    }
};

pub const Animation = struct {
    service: W.Animation,
    calls: Calls,
    optional: Optional,
    animator_type: engine_.TypeArg,
    /// Told Wraith it lists clips
    listing: bool = false,
    /// For what follows, which Wraith's render thread reads
    lock: sdk.sync.Mutex = .{},
    listed: std.AutoHashMapUnmanaged(u64, Listing) = .empty,
    /// Asked for since the main thread last looked, to list again
    asked: std.ArrayList(u64) = .empty,
    /// What the last ask gave Wraith, good till the next
    given: std.heap.ArenaAllocator = .init(gpa),

    /// Null without the calls. Blocks while the game's runtime looks, so not on the render thread.
    pub fn find(managed: W.Managed, missing: *[]const u8) !?Animation {
        const service = (sdk.wraith.root() orelse return null).animation();
        const calls = try engine_.findCalls(Calls, Calls.names, managed, missing);
        const animator_type = try engine_.typeArg(managed, "UnityEngine.Animator");
        const optional = engine_.findOptionalCalls(Optional, Optional.names, managed);
        if (optional.looping == null) log.info("Clips all show as not looping, since this Unity's missing Motion::get_isLooping", .{});
        return .{ .service = service, .calls = calls, .optional = optional, .animator_type = animator_type };
    }

    pub fn deinit(self: *Animation) void {
        var it = self.listed.valueIterator();
        while (it.next()) |l| l.free();
        self.listed.deinit(gpa);
        self.asked.deinit(gpa);
        self.given.deinit();
    }

    /// Main thread, before posing reads `roots`: lists clips and samples what the Studio plays.
    pub fn run(self: *Animation, roots: []const Handle) void {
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
        for (roots) |root| {
            const key: u64 = @backingInt(root);
            const fresh = blk: {
                self.lock.lock();
                defer self.lock.unlock();
                break :blk !self.listed.contains(key);
            };
            if (fresh or std.mem.indexOfScalar(u64, asked.items, key) != null) self.listClips(root);
            if (self.service.drive(sdk.scene.character(key))) |s| self.sample(root, s.clip, s.time);
        }
        self.forgetGone(roots);
    }

    /// Drops the lists of characters posing's let go of.
    fn forgetGone(self: *Animation, roots: []const Handle) void {
        self.lock.lock();
        defer self.lock.unlock();
        var it = self.listed.iterator();
        while (it.next()) |kv| {
            const kept = for (roots) |r| {
                if (@as(u64, @backingInt(r)) == kv.key_ptr.*) break true;
            } else false;
            if (kept) continue;
            kv.value_ptr.free();
            // Taking one out doesn't move the rest
            self.listed.removeByPtr(kv.key_ptr);
        }
    }

    const Found = struct { animator: Handle, object: Handle };

    /// The Animator on the root, or the nearest over it, and its GameObject.
    fn animatorOf(self: *Animation, root: Handle) ?Found {
        const c = &self.calls;
        var at: ?Handle = root;
        var n: usize = 0;
        while (at) |t| : (at = engine_.some(c.parent(t))) {
            if (n == max_up) break;
            n += 1;
            const go = engine_.some(c.game_object(t)) orelse continue;
            // On the stack, where the garbage collector sees it
            const list = c.components(go, self.animator_type, true, false, true, false, 0);
            defer list.deinit();
            var buf: [1]Handle = undefined;
            var out: std.ArrayList(Handle) = .initBuffer(&buf);
            list.read(std.mem.Allocator.failing, &out, 1) catch {};
            if (out.items.len > 0) return .{ .animator = out.items[0], .object = go };
        }
        return null;
    }

    /// Its controller's clips into `out`, which the stack keeps while they're used.
    fn clipsOf(self: *Animation, a: std.mem.Allocator, animator: Handle, out: *std.ArrayList(Handle)) void {
        const controller = engine_.some(self.calls.controller(animator)) orelse return;
        const list = self.calls.clips(controller);
        defer list.deinit();
        list.read(a, out, max_clips) catch {};
    }

    fn listClips(self: *Animation, root: Handle) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var clips: std.ArrayList(Clip) = .empty;
        if (self.animatorOf(root)) |found| {
            var handles: std.ArrayList(Handle) = .empty;
            self.clipsOf(a, found.animator, &handles);
            var buf: [256 * 3]u8 = undefined;
            for (handles.items) |h| {
                const text = self.calls.name(h);
                defer text.deinit();
                const name = text.read(&buf);
                // A controller can use one clip in several states
                const seen = for (clips.items) |c| {
                    if (std.mem.eql(u8, c.id, name)) break true;
                } else false;
                if (seen or name.len == 0) continue;
                clips.append(a, .{
                    .id = a.dupe(u8, name) catch continue,
                    .length = self.calls.length(h),
                    .loops = if (self.optional.looping) |f| f(h) else false,
                }) catch break;
            }
        }
        const owned: Listing = .{ .clips = gpa.alloc(Clip, clips.items.len) catch return };
        var done: usize = 0;
        for (clips.items, owned.clips) |c, *o| {
            o.* = .{ .id = gpa.dupe(u8, c.id) catch break, .length = c.length, .loops = c.loops };
            done += 1;
        }
        const kept: Listing = .{ .clips = owned.clips[0..done] };
        self.lock.lock();
        defer self.lock.unlock();
        const got = self.listed.getOrPut(gpa, @backingInt(root)) catch return kept.free();
        if (got.found_existing) got.value_ptr.free();
        got.value_ptr.* = kept;
    }

    /// Puts `clip` at `time` on the character, through its Animator's object, which the clip's paths start from.
    fn sample(self: *Animation, root: Handle, clip: []const u8, time: f64) void {
        const found = self.animatorOf(root) orelse return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var handles: std.ArrayList(Handle) = .empty;
        self.clipsOf(arena.allocator(), found.animator, &handles);
        var buf: [256 * 3]u8 = undefined;
        for (handles.items) |h| {
            const text = self.calls.name(h);
            defer text.deinit();
            if (!std.mem.eql(u8, text.read(&buf), clip)) continue;
            return self.calls.sample(found.object, h, @floatCast(time), 0);
        }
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
        // Copied, since the main thread can list it again before Wraith's read it
        for (l.clips, out) |c, *o| o.* = .{ .id = a.dupe(u8, c.id) catch "", .title = "", .length = c.length, .loops = c.loops };
        return out;
    }
};
