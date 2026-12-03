//! Unity's `FindObjectsOfType`, cached for about a second a type, since it looks through everything.
//! The main thread asks again, a type a frame, for types asked about lately. Destroyed ones are left out.
//!
//! Before Unity 7 what it finds is held till the next answer. Check `engine.alive` on later frames.

const std = @import("std");
const sdk = @import("wraith_sdk");

const engine_ = @import("engine.zig");
const Engine = engine_.Engine;
const Handle = engine_.Handle;

const W = sdk.api.wraith;
const Vec3 = sdk.math.Vec3;
const gpa = std.heap.smp_allocator;

/// Asked again once it's this many frames old, about a second
const fresh_frames = 60;
/// Not asked again once nobody's wanted it for this many frames
const idle_frames = 120;
/// Of one type
const max_objects = 4096;

/// For the Timings window
var zone_ask: sdk.timing.Zone = .init("Scene: asking Unity");
// Where asking's time goes, each a refresh's total
var zone_find: sdk.timing.Zone = .init("Scene: finding objects");
var zone_where: sdk.timing.Zone = .init("Scene: transforms and positions");
var zone_hold: sdk.timing.Zone = .init("Scene: holding");
var zone_names: sdk.timing.Zone = .init("Scene: names");

pub const Name = struct {
    buf: [48]u8 = undefined,
    len: u8 = 0,

    /// Cut short at a whole character.
    pub fn init(s: []const u8) Name {
        var len = @min(s.len, 48);
        if (len < s.len) while (len > 0 and s[len] & 0xc0 == 0x80) {
            len -= 1;
        };
        var n: Name = .{ .len = @intCast(len) };
        @memcpy(n.buf[0..n.len], s[0..n.len]);
        return n;
    }

    pub fn get(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
};

/// A component, and where it is.
pub const Found = struct {
    object: Handle,
    transform: Handle,
    /// Its GameObject's
    name: Name,
    /// As of when Unity was last asked
    position: Vec3,
    /// Holds on the object and its Transform, till the next answer
    holds: [2]u32 = .{ 0, 0 },
};

const Calls = struct {
    name: *const fn (Handle) callconv(.c) engine_.Text,

    const names = .{
        .name = .{ "UnityEngine.Object", "GetName" },
    };
};

/// Time since `t`, moving it on.
fn lap(t: *u64) u64 {
    const now = sdk.timing.now();
    defer t.* = now;
    return now -| t.*;
}

fn has(list: []const []u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// One type's answer.
const Cached = struct {
    class: []u8,
    type_arg: engine_.TypeArg,
    found: std.ArrayList(Found) = .empty,
    /// Frames, by `Scene.frame`. `asked` from any thread.
    refreshed: ?u32 = null,
    /// Counts Unity's answers
    answer: u32 = 0,
    asked: sdk.atomic.Value(u32) = .init(0),
    /// Only the nearest this many to `near` are held and handed out, 0 for all. Holding thousands a
    /// second is what's slow. `near` under the scene's lock
    nearest: sdk.atomic.Value(u32) = .init(0),
    near: Vec3 = .{},
    /// When someone last wanted every one, which outweighs `nearest`. 0 for never
    all_asked: sdk.atomic.Value(u32) = .init(0),
};

/// One that may be kept, before it's held.
const Spot = struct { object: Handle, position: Vec3, distance: f32 = 0 };

pub const Scene = struct {
    ctx: *sdk.Context = undefined,
    managed: W.Managed,
    engine: *const Engine,
    calls: Calls,
    finder: engine_.Finder,

    /// Over `types` and what's in them, `looking` and `unknown`
    lock: sdk.sync.RwLock = .{},
    types: std.ArrayList(*Cached) = .empty,
    /// Types a task's looking up, and ones the game hasn't got, so each's asked once
    looking: std.ArrayList([]u8) = .empty,
    unknown: std.ArrayList([]u8) = .empty,
    frame: sdk.atomic.Value(u32) = .init(0),
    // Main thread only from here down
    /// Asking Unity makes a string each time, so names are kept, by Transform
    names: std.AutoHashMapUnmanaged(Handle, Name) = .empty,
    /// Which type to look at first next frame, so they take turns
    turn: usize = 0,

    /// Blocks while the game's runtime looks, so not on the render thread.
    pub fn init(ctx: *sdk.Context, engine: *const Engine, managed: W.Managed, missing: *[]const u8) !Scene {
        sdk.timing.list(&zone_ask);
        inline for (.{ &zone_find, &zone_where, &zone_hold, &zone_names }) |z| sdk.timing.list(z);
        return .{
            .ctx = ctx,
            .managed = managed,
            .engine = engine,
            .calls = try engine_.findCalls(Calls, Calls.names, managed, missing),
            .finder = try .find(managed, missing),
        };
    }

    pub fn deinit(self: *Scene) void {
        for (self.types.items) |c| {
            self.release(c.found.items);
            c.found.deinit(gpa);
            gpa.free(c.class);
            gpa.destroy(c);
        }
        self.types.deinit(gpa);
        self.names.deinit(gpa);
        for (self.looking.items) |n| gpa.free(n);
        self.looking.deinit(gpa);
        for (self.unknown.items) |n| gpa.free(n);
        self.unknown.deinit(gpa);
    }

    /// Asks Unity about `class` if nobody has lately. Which answer it's on, 0 for none yet.
    pub fn ask(self: *Scene, class: []const u8) !u32 {
        const c = try self.cached(class);
        c.asked.store(self.frame.load(.monotonic), .monotonic);
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return c.answer;
    }

    /// Every live component of `class` in Unity's last answer, into `out`; empty till there's one.
    /// Main thread from Unity 7, whose checks are engine calls. Gives which answer, 0 for none yet.
    pub fn objectsOfType(self: *Scene, a: std.mem.Allocator, class: []const u8, out: *std.ArrayList(Found)) !u32 {
        const c = try self.cached(class);
        c.all_asked.store(@max(self.frame.load(.monotonic), 1), .monotonic);
        return self.answerOf(c, a, out);
    }

    /// `objectsOfType`, but from Unity's next answer only the `limit` nearest `at`, so the rest aren't held.
    /// Every one still comes while anyone else asks for them all.
    pub fn nearestOfType(self: *Scene, a: std.mem.Allocator, class: []const u8, limit: u32, at: Vec3, out: *std.ArrayList(Found)) !u32 {
        const c = try self.cached(class);
        {
            self.lock.lock();
            defer self.lock.unlock();
            c.near = at;
        }
        c.nearest.store(limit, .monotonic);
        return self.answerOf(c, a, out);
    }

    fn answerOf(self: *Scene, c: *Cached, a: std.mem.Allocator, out: *std.ArrayList(Found)) !u32 {
        c.asked.store(self.frame.load(.monotonic), .monotonic);
        self.lock.lockShared();
        defer self.lock.unlockShared();
        for (c.found.items) |f| {
            if (!engine_.alive(f.object) or !engine_.alive(f.transform)) continue;
            try out.append(a, f);
        }
        return c.answer;
    }

    /// `NotYet` on the game or render thread till a task's looked the type up.
    fn cached(self: *Scene, class: []const u8) !*Cached {
        {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            for (self.types.items) |c| if (std.mem.eql(u8, c.class, class)) return c;
            if (has(self.unknown.items, class)) return error.NotFound;
        }
        if (sdk.threads.onGameThread() or sdk.threads.onRenderThread()) {
            self.lookUpLater(class);
            return error.NotYet;
        }
        const type_arg = engine_.typeArg(self.managed, class) catch {
            self.lock.lock();
            defer self.lock.unlock();
            const n = gpa.dupe(u8, class) catch return error.NotFound;
            self.unknown.append(gpa, n) catch gpa.free(n);
            return error.NotFound;
        };
        self.lock.lock();
        defer self.lock.unlock();
        // Someone else might have got there first
        for (self.types.items) |c| if (std.mem.eql(u8, c.class, class)) return c;
        const c = try gpa.create(Cached);
        errdefer gpa.destroy(c);
        c.* = .{ .class = try gpa.dupe(u8, class), .type_arg = type_arg };
        errdefer gpa.free(c.class);
        try self.types.append(gpa, c);
        return c;
    }

    fn lookUpLater(self: *Scene, class: []const u8) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (has(self.looking.items, class)) return;
        const n = gpa.dupe(u8, class) catch return;
        self.looking.append(gpa, n) catch return gpa.free(n);
        self.ctx.spawn(lookUp, .{ self, n }) catch {
            _ = self.looking.pop();
            gpa.free(n);
        };
    }

    fn lookUp(self: *Scene, class: []u8) !void {
        defer {
            self.lock.lock();
            for (self.looking.items, 0..) |n, i| if (n.ptr == class.ptr) {
                _ = self.looking.swapRemove(i);
                break;
            };
            self.lock.unlock();
            gpa.free(class);
        }
        try sdk.threads.toWorker(self.ctx.io);
        _ = self.cached(class) catch {};
    }

    /// Main thread, once a frame. Asks Unity about one type that's due.
    pub fn tick(self: *Scene) void {
        const f = self.frame.fetchAdd(1, .monotonic) +% 1;
        const due = blk: {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            const n = self.types.items.len;
            for (0..n) |i| {
                const c = self.types.items[(self.turn + i) % n];
                if (f -% c.asked.load(.monotonic) > idle_frames) continue;
                if (c.refreshed) |r| if (f -% r < fresh_frames) continue;
                self.turn = (self.turn + i + 1) % n;
                break :blk c;
            }
            break :blk null;
        };
        if (due) |c| self.refresh(c, f);
    }

    fn refresh(self: *Scene, c: *Cached, f: u32) void {
        const z = zone_ask.begin();
        defer z.end();
        var found: std.ArrayList(Found) = .empty;
        var t = sdk.timing.now();
        // On the stack, where the garbage collector sees it, and what's in it through it
        const list = self.finder.objects(c.type_arg, false);
        defer list.deinit();
        var objects: std.ArrayList(Handle) = .empty;
        defer objects.deinit(gpa);
        list.read(gpa, &objects, max_objects) catch {};
        found.ensureTotalCapacity(gpa, objects.items.len) catch {};
        var spent: [3]u64 = @splat(0);
        zone_find.record(lap(&t));
        defer for ([_]*sdk.timing.Zone{ &zone_where, &zone_hold, &zone_names }, spent) |zone, ns| zone.record(ns);
        // Where each is first, so only the nearest are held when that's all that's wanted
        var spots: std.ArrayList(Spot) = .empty;
        defer spots.deinit(gpa);
        spots.ensureTotalCapacity(gpa, objects.items.len) catch {};
        for (objects.items) |object| {
            const transform = self.engine.transform(object);
            if (transform == .none) continue;
            var position: Vec3 = .{};
            self.engine.get_position(transform, &position);
            spots.append(gpa, .{ .object = object, .position = position }) catch break;
        }
        const keep = self.keptOf(c, f, spots.items);
        spent[0] += lap(&t);
        for (keep) |spot| {
            const object = spot.object;
            const position = spot.position;
            // Again, since one fetched a while ago may have been collected; the component's safe in `list`
            const transform = self.engine.transform(object);
            if (transform == .none) continue;
            spent[0] += lap(&t);
            // Held before anything else can make garbage and set the collector off
            const holds: [2]u32 = .{ engine_.hold(self.managed, object), engine_.hold(self.managed, transform) };
            spent[1] += lap(&t);
            const name = self.nameOf(transform);
            spent[2] += lap(&t);
            found.append(gpa, .{
                .object = object,
                .transform = transform,
                .name = name,
                .position = position,
                .holds = holds,
            }) catch {
                for (holds) |h| engine_.release(self.managed, h);
                break;
            };
        }
        self.lock.lock();
        std.mem.swap(std.ArrayList(Found), &c.found, &found);
        c.refreshed = f;
        c.answer +%= 1;
        if (c.answer == 0) c.answer = 1;
        self.lock.unlock();
        // The last answer's, now nobody can be reading them
        self.release(found.items);
        found.deinit(gpa);
        // Names of what's gone, now and then
        if (self.names.count() > 4 * max_objects) self.names.clearRetainingCapacity();
    }

    /// The nearest `c.nearest` of `spots`, or all of them while someone wants every one.
    fn keptOf(self: *Scene, c: *Cached, f: u32, spots: []Spot) []Spot {
        const limit = c.nearest.load(.monotonic);
        const all = c.all_asked.load(.monotonic);
        if (limit == 0 or spots.len <= limit or (all != 0 and f -% all <= idle_frames)) return spots;
        const at = blk: {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            break :blk c.near;
        };
        for (spots) |*s| s.distance = s.position.distance(at);
        std.mem.sort(Spot, spots, {}, struct {
            fn nearer(_: void, x: Spot, y: Spot) bool {
                return x.distance < y.distance;
            }
        }.nearer);
        return spots[0..limit];
    }

    fn release(self: *Scene, found: []const Found) void {
        for (found) |f| for (f.holds) |h| engine_.release(self.managed, h);
    }

    /// Main thread, once its GameObject's been renamed, so what's handed out says so before Unity's
    /// next answer. `object` is the component, `transform` what its name's kept by.
    pub fn rename(self: *Scene, object: Handle, transform: Handle, name: []const u8) void {
        const n: Name = .init(name);
        self.names.put(gpa, transform, n) catch {};
        self.lock.lock();
        defer self.lock.unlock();
        // Every component on it has its GameObject's name
        for (self.types.items) |c| for (c.found.items) |*f| {
            if (f.object == object or f.transform == transform) f.name = n;
        };
    }

    /// Main thread. The GameObject's name, from any of its components or itself, kept by `key`.
    pub fn nameOf(self: *Scene, object: Handle) Name {
        return self.nameBy(object, object);
    }

    /// Main thread. Kept by `key`, like its Transform, so its components share it.
    pub fn nameBy(self: *Scene, object: Handle, key: Handle) Name {
        if (self.names.get(key)) |n| return n;
        var buf: [48 * 3]u8 = undefined;
        const text = self.calls.name(object);
        defer text.deinit();
        const name: Name = .init(text.read(&buf));
        self.names.put(gpa, key, name) catch {};
        return name;
    }
};

const testing = std.testing;

test "names are cut at a whole character" {
    try testing.expectEqualStrings("Hips", Name.init("Hips").get());
    const a47: [47]u8 = @splat('a');
    const long = a47 ++ "\u{e9}";
    try testing.expectEqualStrings(&a47, Name.init(long).get());
}
