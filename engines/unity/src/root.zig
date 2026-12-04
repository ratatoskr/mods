//! Unity games, on Mono or IL2CPP. Drives Wraith's ticks from Unity's main thread, so every
//! plugin's `onTick` can use Unity's engine calls and methods. Wraith's free camera moves the game's main
//! camera, with the built-in render pipeline, URP or HDRP, posing poses its characters, and game
//! speed goes through Unity's time scale. Everything goes through the game's C# runtime and Unity's
//! own engine calls, so it works without knowing anything about the game.

const std = @import("std");
const sdk = @import("wraith_sdk");
const schema = @import("schema").Unity;

const engine_ = @import("engine.zig");
const Engine = engine_.Engine;
const Camera = @import("camera.zig").Camera;
const Render = @import("render.zig").Render;
const Posing = @import("posing.zig").Posing;
const Photo = @import("photo.zig").Photo;
const Speed = @import("speed.zig").Speed;
const scene_ = @import("scene.zig");
const Scene = scene_.Scene;
const Explorer = @import("explorer.zig").Explorer;
const Loads = @import("resources.zig").Loads;
const Library = @import("library.zig").Library;

pub const std_options: std.Options = .{ .logFn = sdk.logFn };
pub const panic = sdk.panic;

const log = sdk.log.scoped(.unity);

pub const Plugin = struct {
    ctx: *sdk.Context = undefined,
    engine: Engine = undefined,
    /// Set once `engine` is, for other threads.
    ready: sdk.atomic.Value(bool) = .init(false),
    /// Taken in `start`, so nobody's ticks run on the render thread first.
    ticks: ?sdk.Lease = null,
    camera: Camera = .{},
    /// Lens, Look and Clean shot in the scene window
    photo: Photo = .{},
    render: Render = .{},
    scene: ?Scene = null,
    posing: ?Posing = null,
    speed: Speed = .{},
    /// The parts of the game it handles, see `sdk.Lease`. A game's own plugin can hold them instead,
    /// and then what this does for them doesn't count.
    camera_lease: ?sdk.Lease = null,
    posing_lease: ?sdk.Lease = null,
    view_lease: ?sdk.Lease = null,
    /// What the game loads, for Wraith's Resources
    loads: Loads = .{},
    /// The game's GameObjects in the Workbench's World
    explorer: Explorer = .{},
    /// Loaded bundles and objects in the Workbench's Resources
    library: Library = .{},

    pub const services = .{unity};

    pub fn unity(self: *Plugin) schema.Unity {
        return .init(self, sdk.salamander.rt.implement(schema.Unity, Service));
    }

    pub fn start(self: *Plugin, ctx: *sdk.Context) !void {
        self.ctx = ctx;
        self.ticks = sdk.threads.claimTicks(.none) catch |err| blk: {
            log.warn("Wraith won't let Unity's main thread tick ({t}), so plugins' ticks stay on the render thread", .{err});
            break :blk null;
        };
        if (self.ticks) |t| if (!t.held()) log.info("Another plugin has ticks, so Unity's main thread doesn't till it lets them go", .{});
        self.camera_lease = sdk.Lease.claimCamera(.onChange(&self.camera, Camera.leaseChanged)) catch null;
        self.posing_lease = sdk.Lease.claimPosing(.none) catch null;
        self.view_lease = sdk.display.claimView(.none) catch null;
        try ctx.spawn(setUp, .{self});
    }

    /// Before `stop`, while Wraith still ticks it: puts Unity's cameras back from its main thread,
    /// which drives the game thread, the only place that's safe.
    pub fn stopping(self: *Plugin, ctx: *sdk.Context) !void {
        if (!self.ready.load(.acquire)) return;
        try sdk.threads.toGame(ctx.io);
        self.camera.windDown();
        self.photo.windDown();
    }

    pub fn stop(self: *Plugin) void {
        self.loads.library = null;
        self.library.stop();
        self.loads.stop();
        // Waits for its tick and panel, which use the scene
        self.explorer.stop();
        self.photo.stop();
        // Puts the game's own time scale back
        self.speed.stop();
        // Before what they use goes
        self.render.stop();
        self.camera.deinit();
        self.photo.deinit();
        self.handBack();
        if (self.posing) |*p| p.deinit();
        if (self.scene) |*s| s.deinit();
    }

    /// Ticks go back to the render thread, or the next driver.
    fn handBack(self: *Plugin) void {
        if (self.ticks) |t| t.release();
        self.ticks = null;
    }

    /// Waits for the game to start its C# runtime, which comes after Wraith's loaded plugins.
    fn setUp(self: *Plugin) !void {
        // Nothing would tick otherwise
        errdefer self.handBack();
        const io = self.ctx.io;
        try sdk.threads.toWorker(io);
        const managed = self.ctx.wraith.managed();
        try sdk.tasks.wait(managed.running());
        // Waiting lands back on the render thread, and the rest blocks
        try sdk.threads.toWorker(io);
        self.loads.start(self.ctx.wraith, managed);
        var missing: []const u8 = "";
        self.engine = Engine.find(managed, &missing) catch |err| {
            log.err("This Unity's missing {s}, so there's nothing to do", .{missing});
            return err;
        };
        self.scene = Scene.init(self.ctx, &self.engine, managed, &missing) catch |err| blk: {
            log.warn("No finding objects or posing, since this Unity's missing {s}: {t}", .{ missing, err });
            break :blk null;
        };
        self.ready.store(true, .release);
        self.camera.start(&self.engine, managed);
        if (self.scene) |*s| self.posing = Posing.find(&self.engine, s, managed, &missing) catch |err| blk: {
            log.warn("No posing, since this Unity's missing {s}: {t}", .{ missing, err });
            break :blk null;
        };
        if (self.posing) |*p| {
            p.eye_camera = &self.camera;
            p.watchLimits();
        }
        self.speed.start(managed, self.ctx.wraith.game()) catch |err| log.info("No time scale to change ({t}), so game speed goes by the clocks", .{err});
        self.render.speed = &self.speed;
        self.render.scene = if (self.scene) |*s| s else null;
        if (self.scene) |*s| {
            self.photo.start(managed, s, &self.camera);
            self.render.photo = &self.photo;
        }
        self.render.start(&self.engine, managed, self.ticks, &self.camera, if (self.posing) |*p| p else null) catch |err| {
            log.err("Can't tell when Unity renders: {t}", .{err});
            return err;
        };
        if (self.scene) |*s| self.explorer.start(self.ctx, &self.engine, s, managed, self.camera.tools, self.ticks) catch |err| log.warn("Nothing of Unity's in the Workbench: {t}", .{err});
        self.library.loads = &self.loads;
        self.library.start(self.ctx, managed, self.ticks);
        self.loads.library = &self.library;
        log.info("Ready", .{});
        // If neither fires, this Unity renders some other way, which is worth knowing
        try io.sleep(.fromSeconds(10), .awake);
        if (!self.render.seen()) log.warn("Unity hasn't rendered a frame where it was hooked, so there are no frames to hand out", .{});
    }
};

const FindPromise = sdk.salamander.rt.Plain(schema.Unity, "findObjectsOfType");
const FindResolver = @FieldType(@typeInfo(@typeInfo(@TypeOf(FindPromise.make)).@"fn".return_type.?).error_union.payload, "resolver");

/// How long `findObjectsOfType` waits for Unity, in ticks
const find_ticks = 600;

/// A `findObjectsOfType` waiting for Unity's answer.
const Find = struct {
    resolver: FindResolver,
    class: []u8,

    fn run(self: *Plugin, f: *Find) void {
        defer {
            std.heap.smp_allocator.free(f.class);
            std.heap.smp_allocator.destroy(f);
        }
        f.answer(self) catch |err| switch (err) {
            // Settles with what's left
            error.OutOfMemory => f.resolver.fail(err),
            else => f.resolver.drop(),
        };
    }

    fn answer(f: *Find, self: *Plugin) !void {
        const io = self.ctx.io;
        // Till Unity's found
        var ticks: u32 = 0;
        while (!self.ready.load(.acquire)) : (ticks += 1) {
            if (ticks > find_ticks or f.resolver.cancelled()) return error.Gone;
            try sdk.threads.nextTick(io);
        }
        const s = if (self.scene) |*s| s else return f.resolver.settle(&.{});
        // Finding the type may wait on the game's runtime
        try sdk.threads.toWorker(io);
        _ = s.ask(f.class) catch return f.resolver.settle(&.{});
        // Unity's main thread answers
        try sdk.threads.nextTick(io);
        while ((s.ask(f.class) catch 0) == 0) : (ticks += 1) {
            if (ticks > find_ticks or f.resolver.cancelled()) return error.Gone;
            try sdk.threads.nextTick(io);
        }
        const gpa = std.heap.smp_allocator;
        var found: std.ArrayList(scene_.Found) = .empty;
        defer found.deinit(gpa);
        _ = try s.objectsOfType(gpa, f.class, &found);
        const out = try gpa.alloc(schema.UnityObject, found.items.len);
        defer gpa.free(out);
        for (found.items, out) |*x, *o| o.* = .{
            .id = @backingInt(x.object),
            .transform = @backingInt(x.transform),
            .name = x.name.get(),
            .position = x.position,
        };
        f.resolver.settleCopy(out);
    }
};

/// The `Unity` service.
const Service = struct {
    pub fn mainCamera(self: *Plugin) u64 {
        if (!self.ready.load(.acquire)) return 0;
        return @backingInt(self.engine.main_camera());
    }

    pub fn objectOf(self: *Plugin, id: u64) usize {
        if (!self.ready.load(.acquire)) return 0;
        const h: engine_.Handle = @fromBackingInt(@intCast(id));
        return if (engine_.aliveChecked(h)) engine_.objectOf(h) else 0;
    }

    pub fn findObjectsOfType(self: *Plugin, class_name: []const u8) FindPromise {
        const pair = FindPromise.make() catch return .{};
        const gpa = std.heap.smp_allocator;
        const f = gpa.create(Find) catch return failed(pair.resolver);
        f.* = .{ .resolver = pair.resolver, .class = gpa.dupe(u8, class_name) catch {
            gpa.destroy(f);
            return failed(pair.resolver);
        } };
        self.ctx.spawn(Find.run, .{ self, f }) catch {
            gpa.free(f.class);
            gpa.destroy(f);
            pair.resolver.drop();
        };
        return pair.promise;
    }

    fn failed(resolver: FindResolver) FindPromise {
        resolver.fail(error.OutOfMemory);
        return .{};
    }
};

comptime {
    sdk.exportPlugin(Plugin);
}

test {
    _ = @import("camera.zig");
    _ = @import("explorer.zig");
    _ = @import("loop.zig");
    _ = @import("posing.zig");
    _ = @import("animation.zig");
    _ = @import("photo.zig");
    _ = @import("speed.zig");
    _ = @import("viewport.zig");
    _ = @import("scene.zig");
    _ = @import("resources.zig");
    _ = @import("library.zig");
    _ = @import("addressables.zig");
}
