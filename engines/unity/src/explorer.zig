//! Unity in the Workbench's World: GameObjects as a tree, and the picked one's components and fields.
//! A main-thread tick asks Unity while World's watching, a slice of the tree at a time, and hands it to
//! Wraith; what the player does comes back through a queue. Classes are looked up by a task on a worker.

const std = @import("std");
const sdk = @import("wraith_sdk");
const schema = @import("schema").Unity;

const engine_ = @import("engine.zig");
const Engine = engine_.Engine;
const Handle = engine_.Handle;
const Scene = @import("scene.zig").Scene;
const Local = @import("posing.zig").Local;

const ui = sdk.ui;
const W = sdk.api.wraith;
const Vec3 = sdk.math.Vec3;
const Quat = sdk.math.Quat;
const Mat4 = sdk.math.Mat4;
const gpa = std.heap.smp_allocator;
const log = sdk.log.scoped(.unity);
const word = @sizeOf(usize);

/// Asked again this often while it's open
const tree_every_ns = 2 * std.time.ns_per_s;
const details_every_ns = 200 * std.time.ns_per_ms;
/// How long a tick can spend walking the tree
const walk_budget_ns = std.time.ns_per_ms;
/// Most it shows
const max_nodes = 100_000;
const max_components = 64;
const max_fields = 128;
/// Most a filter lists
const max_matches = 500;

/// Unity's engine calls for it, found like `Engine`'s.
const Calls = struct {
    parent: *const fn (Handle) callconv(.c) Handle,
    child_count: *const fn (Handle) callconv(.c) i32,
    child: *const fn (Handle, i32) callconv(.c) Handle,
    sibling_index: *const fn (Handle) callconv(.c) i32,
    game_object: *const fn (Handle) callconv(.c) Handle,
    active_self: *const fn (Handle) callconv(.c) bool,
    active_in_hierarchy: *const fn (Handle) callconv(.c) bool,
    set_active: *const fn (Handle, bool) callconv(.c) void,
    /// `GetComponentsInternal(type, useSearchTypeAsArrayReturnType, recursive, includeInactive, reverse, resultList)`,
    /// without `resultList` from Unity 7.
    components: *const fn (Handle, engine_.TypeArg, bool, bool, bool, bool, usize) callconv(.c) engine_.List,
    get_local_position: *const fn (Handle, *Vec3) callconv(.c) void,
    set_local_position: *const fn (Handle, *const Vec3) callconv(.c) void,
    get_local_rotation: *const fn (Handle, *Quat) callconv(.c) void,
    set_local_rotation: *const fn (Handle, *const Quat) callconv(.c) void,
    get_local_scale: *const fn (Handle, *Vec3) callconv(.c) void,
    set_local_scale: *const fn (Handle, *const Vec3) callconv(.c) void,

    const locals = @import("posing.zig").local_names;

    const names = .{
        .parent = .{ "UnityEngine.Transform", "GetParent", "get_parentInternal" },
        .child_count = .{ "UnityEngine.Transform", "get_childCount" },
        .child = .{ "UnityEngine.Transform", "GetChild" },
        .sibling_index = .{ "UnityEngine.Transform", "GetSiblingIndex" },
        .game_object = .{ "UnityEngine.Component", "get_gameObject", "GetGameObject" },
        .active_self = .{ "UnityEngine.GameObject", "get_activeSelf" },
        .active_in_hierarchy = .{ "UnityEngine.GameObject", "get_activeInHierarchy" },
        .set_active = .{ "UnityEngine.GameObject", "SetActive" },
        .components = .{ "UnityEngine.GameObject", "GetComponentsInternal" },
        .get_local_position = locals.get_local_position,
        .set_local_position = locals.set_local_position,
        .get_local_rotation = locals.get_local_rotation,
        .set_local_rotation = locals.set_local_rotation,
        .get_local_scale = locals.get_local_scale,
        .set_local_scale = locals.set_local_scale,
    };
};

/// A GameObject, by its Transform. Stamps tell it's still the object it was, as it may be long gone.
pub const Target = struct {
    transform: Handle = .none,
    stamp: usize = 0,
    object: Handle = .none,
    object_stamp: usize = 0,
};

/// A Transform as walked, before it's linked to its parent.
const Node = struct {
    target: Target,
    name: []const u8,
    active: bool,
    sibling: i32,
    parent_transform: Handle,
};

/// How a field's shown and changed.
pub const Kind = enum { flag, i8, u8, i16, u16, char, i32, u32, i64, u64, f32, f64, text, vec2, vec3, vec4, quat, color, enumeration, structure, reference };

pub const FieldValue = union(enum) {
    flag: bool,
    integer: i64,
    number: f64,
    text: []const u8,
    floats: [4]f32,
    /// A struct's or object's address, or 0 for null, as it was read
    address: usize,
    /// Its type hasn't been looked up yet
    unknown,
};

pub const Field = struct {
    name: []const u8,
    type: []const u8,
    kind: Kind,
    offset: usize,
    /// For enums, how many bytes
    size: u8,
    value: FieldValue,
};

const Component = struct {
    class: []const u8,
    object: Handle,
    stamp: usize,
    fields: []const Field,
};

const Text = struct {
    buf: [256]u8 = undefined,
    len: u16 = 0,

    fn init(s: []const u8) Text {
        var t: Text = .{ .len = @intCast(@min(s.len, 256)) };
        @memcpy(t.buf[0..t.len], s[0..t.len]);
        return t;
    }

    fn get(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }
};

/// What the player did, queued for the tick.
const Action = union(enum) {
    set_active: struct { target: Target, on: bool },
    set_local: struct { target: Target, what: W.World.Part, value: Vec3 },
    /// Dragged with the gizmo to here
    moved: struct { target: Target, world: Mat4 },
    /// Plain bytes in a component: numbers, flags, enums and float structs
    set_bytes: struct { component: Handle, stamp: usize, offset: usize, bytes: [16]u8, len: u8 },
    set_text: struct { component: Handle, stamp: usize, field: Text, text: Text },
    focus: Target,
    /// It and what's under it, for the clipboard
    copy: Target,
    /// A component's class, or with none the GameObject's
    show_class: Handle,
    refresh,
};

/// Most a copy goes through
const max_copied = 5000;
/// Deeper than any game's hierarchy goes, so a loop can't run away
const max_copy_depth = 256;

/// A type's fields, own and inherited, up to Unity's base classes.
const FieldInfo = struct { name: []const u8, type: []const u8, offset: usize };
const TypeInfo = struct { kind: Kind, size: u8 };

/// A tree being walked, a slice a tick.
const Walk = struct {
    /// Before Unity 7 held through their array
    transforms: std.ArrayList(Handle) = .empty,
    hold: u32,
    at: usize = 0,
    a: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
};

/// What the player did, as Wraith handed it over, with its strings copied.
const Wanted = struct {
    action: W.World.Action,
    name: Text,
    text: Text,
};

pub const Explorer = struct {
    ctx: *sdk.Context = undefined,
    managed: W.Managed = undefined,
    engine: *const Engine = undefined,
    scene: *Scene = undefined,
    calls: Calls = undefined,
    tools: ?W.FreeCamera = null,
    ticks: ?sdk.Lease = null,
    transform_type: engine_.TypeArg = .none,
    component_type: engine_.TypeArg = .none,
    tick_sub: ?sdk.threads.Subscription = null,
    /// For others' panels that name `unity` as their parent
    holder: sdk.workbench.Holder = .{ .options = .{ .title = "Unity", .kind = "unity" } },
    tab: ?sdk.workbench.Tab = null,
    view: ?W.World.View = null,
    wanted: sdk.workbench.Queue(Wanted) = .{},

    // Game thread from here down
    walk: ?Walk = null,
    walk_arena: std.heap.ArenaAllocator = .init(gpa),
    details_arena: std.heap.ArenaAllocator = .init(gpa),
    tree_due: u64 = 0,
    details_due: u64 = 0,
    selected: ?Target = null,
    /// On the selected Transform and GameObject
    selected_holds: [2]u32 = .{ 0, 0 },
    /// The last tree's, by id, for what the player picks
    targets: std.AutoHashMapUnmanaged(u64, Target) = .empty,
    /// Class names by an object's first word, its class or vtable, so a copy asks once a class
    class_names: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,

    // Game thread and the lookup task, under `types_lock`
    types_lock: sdk.sync.RwLock = .{},
    types_arena: std.heap.ArenaAllocator = .init(gpa),
    class_fields: std.StringHashMapUnmanaged([]const FieldInfo) = .empty,
    types: std.StringHashMapUnmanaged(TypeInfo) = .empty,
    /// Every class and type the tick's wanted, so each is looked up once
    asked: std.StringHashMapUnmanaged(void) = .empty,
    want_fields: std.ArrayList([]const u8) = .empty,
    want_types: std.ArrayList([]const u8) = .empty,
    /// The task's running
    looking: bool = false,
    /// It's found more since the details were last read
    found_more: sdk.atomic.Value(bool) = .init(false),

    /// Blocks while the game's runtime looks, so not on the render thread. World and all, or
    /// nothing if this Unity's missing what it needs.
    pub fn start(self: *Explorer, ctx: *sdk.Context, engine: *const Engine, scene: *Scene, managed: W.Managed, tools: ?W.FreeCamera, ticks: ?sdk.Lease) !void {
        self.* = .{ .ctx = ctx, .engine = engine, .scene = scene, .managed = managed, .tools = tools, .ticks = ticks };
        var missing: []const u8 = "";
        self.calls = engine_.findCalls(Calls, Calls.names, managed, &missing) catch |err| {
            log.warn("Nothing in the Workbench's World, since this Unity's missing {s}", .{missing});
            return err;
        };
        self.transform_type = try engine_.typeArg(managed, "UnityEngine.Transform");
        self.component_type = try engine_.typeArg(managed, "UnityEngine.Component");
        self.tick_sub = try sdk.threads.onTick(self, tick);
        errdefer {
            self.tick_sub.?.unsubscribe();
            self.tick_sub = null;
        }
        self.tab = try sdk.workbench.addHolder(&self.holder);
        errdefer {
            self.tab.?.remove();
            self.tab = null;
        }
        self.view = try ctx.wraith.world().add(.{ .title = "Unity", .noun = "objects", .hide_help = "Its GameObject's SetActive" }, .init(self, onAct));
    }

    /// Waits for a tick in flight, so it's fine to free what they use after.
    pub fn stop(self: *Explorer) void {
        if (self.view) |v| v.remove();
        if (self.tab) |t| t.remove();
        if (self.tick_sub) |s| s.unsubscribe();
        self.view = null;
        self.tab = null;
        self.tick_sub = null;
        if (self.walk) |*w| self.endWalk(w);
        self.walk = null;
        self.unhold();
        self.targets.deinit(gpa);
        self.class_fields.deinit(gpa);
        self.class_names.deinit(gpa);
        self.types.deinit(gpa);
        self.asked.deinit(gpa);
        self.want_fields.deinit(gpa);
        self.want_types.deinit(gpa);
        self.types_arena.deinit();
        self.walk_arena.deinit();
        self.details_arena.deinit();
        self.wanted.deinit();
    }

    /// From Wraith's threads: queued for the tick.
    fn onAct(self: *Explorer, a: W.World.Action) void {
        var w: Wanted = .{ .action = a, .name = .init(a.name), .text = .init(a.value.text) };
        w.action.name = "";
        w.action.value.text = "";
        self.wanted.push(w);
    }

    // The game thread

    /// Unity's main thread, once a frame, while Unity drives ticks.
    fn tick(self: *Explorer) void {
        // Ticks on the render thread would call Unity from the wrong thread
        const ticks = self.ticks orelse return;
        if (!ticks.held()) return;
        const view = self.view orelse return;
        for (self.wanted.drain()) |*w| if (self.actionOf(w)) |a| self.apply(a);
        if (self.found_more.swap(false, .acquire)) self.details_due = 0;
        if (!view.watched()) return;
        self.follow(view.picked());
        self.tickGizmo(view);
        const now = sdk.timing.now();
        if (self.walk) |*w| {
            self.walkSome(w, view);
        } else if (now >= self.tree_due) {
            self.tree_due = now + tree_every_ns;
            self.startWalk();
        }
        if (self.selected != null and now >= self.details_due) {
            self.details_due = now + details_every_ns;
            _ = self.details_arena.reset(.retain_capacity);
            view.details(self.readDetails(self.details_arena.allocator()));
        }
    }

    /// Selects what the player's picked, if it's changed.
    fn follow(self: *Explorer, id: u64) void {
        const now: u64 = if (self.selected) |t| @backingInt(t.transform) else 0;
        if (id == now) return;
        self.unhold();
        self.selected = null;
        const t = self.targets.get(id) orelse return;
        self.selected = t;
        self.selected_holds = .{ engine_.hold(self.managed, t.transform), engine_.hold(self.managed, t.object) };
        self.details_due = 0;
    }

    /// Where the picked one is, for the gizmo, which hands back where it's dragged.
    fn tickGizmo(self: *Explorer, view: W.World.View) void {
        const picked = self.selected orelse return;
        if (!engine_.same(picked.transform, picked.stamp)) return;
        var world: Mat4 = .identity;
        self.engine.local_to_world(picked.transform, &world);
        view.placed(@backingInt(picked.transform), world);
    }

    /// What the player did, as the tick does it, or null if it's for something gone.
    fn actionOf(self: *Explorer, w: *const Wanted) ?Action {
        const a = w.action;
        const target = self.targets.get(a.id) orelse if (self.selected) |t| (if (@backingInt(t.transform) == a.id) t else null) else null;
        return switch (a.kind) {
            .set_hidden => .{ .set_active = .{ .target = target orelse return null, .on = !a.hidden } },
            .set_part => .{ .set_local = .{ .target = target orelse return null, .what = a.part, .value = a.vec } },
            .move => .{ .moved = .{ .target = target orelse return null, .world = a.world } },
            .focus => .{ .focus = target orelse return null },
            .copy => .{ .copy = target orelse return null },
            .show_class => .{ .show_class = @fromBackingInt(@intCast(a.section)) },
            .refresh => .refresh,
            .set_field => fieldAction(w),
            .call, _ => null,
        };
    }

    /// A component's field set to what the player typed or dragged.
    fn fieldAction(w: *const Wanted) ?Action {
        const a = w.action;
        const component: Handle = @fromBackingInt(@intCast(a.section));
        if (a.value.kind == .text) return .{ .set_text = .{ .component = component, .stamp = @truncate(a.check), .field = w.name, .text = w.text } };
        var out: Action = .{ .set_bytes = .{ .component = component, .stamp = @truncate(a.check), .offset = @truncate(a.field), .bytes = undefined, .len = 0 } };
        const s = &out.set_bytes;
        const v = a.value;
        switch (v.kind) {
            .flag => {
                s.bytes[0] = @intFromBool(v.flag);
                s.len = 1;
            },
            .integer => {
                s.len = @min(if (a.bytes == 0) 4 else a.bytes, 8);
                @memcpy(s.bytes[0..s.len], std.mem.asBytes(&v.integer)[0..s.len]);
            },
            .number => if (a.bytes == 8) {
                @memcpy(s.bytes[0..8], std.mem.asBytes(&v.number));
                s.len = 8;
            } else {
                const x: f32 = @floatCast(v.number);
                @memcpy(s.bytes[0..4], std.mem.asBytes(&x));
                s.len = 4;
            },
            .floats => {
                const n: u8 = @min(v.count, 4);
                var x: [4]f32 = undefined;
                for (&x, v.floats) |*o, y| o.* = @floatCast(y);
                s.len = n * 4;
                @memcpy(s.bytes[0..s.len], std.mem.sliceAsBytes(x[0..n]));
            },
            else => return null,
        }
        return out;
    }

    fn startWalk(self: *Explorer) void {
        // On the stack, where the garbage collector sees it, till it's held
        const list = self.scene.finder.objects(self.transform_type, true);
        defer list.deinit();
        _ = self.walk_arena.reset(.retain_capacity);
        var w: Walk = .{ .hold = list.hold(self.managed), .a = self.walk_arena.allocator() };
        list.read(gpa, &w.transforms, max_nodes) catch {};
        w.nodes.ensureTotalCapacity(w.a, w.transforms.items.len) catch {};
        self.walk = w;
    }

    fn walkSome(self: *Explorer, w: *Walk, view: W.World.View) void {
        const started = sdk.timing.now();
        while (w.at < w.transforms.items.len) {
            if (w.at % 32 == 0 and sdk.timing.now() - started > walk_budget_ns) return;
            const t = w.transforms.items[w.at];
            w.at += 1;
            if (!engine_.alive(t)) continue;
            const go = engine_.some(self.calls.game_object(t)) orelse continue;
            const name = self.scene.nameBy(go, t);
            w.nodes.append(w.a, .{
                .target = .{ .transform = t, .stamp = engine_.stampOf(t), .object = go, .object_stamp = engine_.stampOf(go) },
                .name = w.a.dupe(u8, name.get()) catch "",
                .active = self.calls.active_self(go),
                .sibling = self.calls.sibling_index(t),
                .parent_transform = self.calls.parent(t),
            }) catch break;
        }
        const nodes = self.link(w) catch &.{};
        view.tree(nodes, w.transforms.items.len == max_nodes);
        self.endWalk(w);
        self.walk = null;
    }

    fn endWalk(self: *Explorer, w: *Walk) void {
        engine_.release(self.managed, w.hold);
        w.transforms.deinit(gpa);
    }

    /// Wraith's nodes, children in Unity's order under their parents.
    fn link(self: *Explorer, w: *Walk) ![]const W.World.Node {
        const nodes = w.nodes.items;
        self.targets.clearRetainingCapacity();
        for (nodes) |n| self.targets.put(gpa, @backingInt(n.target.transform), n.target) catch {};
        const order = try w.a.alloc(u32, nodes.len);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.mem.sort(u32, order, nodes, struct {
            fn less(ns: []Node, x: u32, y: u32) bool {
                const px = @backingInt(ns[x].parent_transform);
                const py = @backingInt(ns[y].parent_transform);
                if (px != py) return px < py;
                return ns[x].sibling < ns[y].sibling;
            }
        }.less);
        const out = try w.a.alloc(W.World.Node, nodes.len);
        for (out, order) |*o, i| {
            const n = &nodes[i];
            const parent: u64 = @backingInt(n.parent_transform);
            o.* = .{
                .id = @backingInt(n.target.transform),
                .parent = if (self.targets.contains(parent)) parent else 0,
                .name = n.name,
                .hidden = !n.active,
            };
        }
        return out;
    }

    fn apply(self: *Explorer, action: Action) void {
        switch (action) {
            .set_active => |s| if (engine_.same(s.target.object, s.target.object_stamp)) {
                self.calls.set_active(s.target.object, s.on);
                self.details_due = 0;
                self.tree_due = 0;
            },
            .set_local => |s| if (engine_.same(s.target.transform, s.target.stamp)) {
                const t = s.target.transform;
                switch (s.what) {
                    .position => self.calls.set_local_position(t, &s.value),
                    .rotation => self.calls.set_local_rotation(t, &fromEuler(s.value)),
                    .scale => self.calls.set_local_scale(t, &s.value),
                    _ => {},
                }
                self.details_due = 0;
            },
            .moved => |s| if (engine_.same(s.target.transform, s.target.stamp)) {
                const t = s.target.transform;
                // Unity sets transforms by their parents', so take the parent's off
                var parent: Mat4 = .identity;
                if (engine_.some(self.calls.parent(t))) |p| self.engine.local_to_world(p, &parent);
                const from_parent = parent.inverse() orelse return;
                const local: Local = .of(s.world.mul(from_parent));
                self.calls.set_local_position(t, &local.position);
                self.calls.set_local_rotation(t, &local.rotation);
                self.calls.set_local_scale(t, &local.scale);
                self.details_due = 0;
            },
            .set_bytes => |s| if (engine_.same(s.component, s.stamp)) {
                const object = engine_.pin(s.component);
                defer object.release();
                if (object.at == 0) return;
                const at: [*]u8 = @ptrFromInt(object.at + s.offset);
                @memcpy(at[0..s.len], s.bytes[0..s.len]);
                self.details_due = 0;
            },
            .set_text => |s| if (engine_.same(s.component, s.stamp)) {
                const object = engine_.pin(s.component);
                defer object.release();
                if (object.at == 0) return;
                self.managed.setField(object.at, s.field.get(), .{ .kind = .text, .text = s.text.get() }) catch |err| log.warn("Couldn't set {s}: {t}", .{ s.field.get(), err });
                self.details_due = 0;
            },
            .focus => |t| if (engine_.same(t.transform, t.stamp)) {
                const tools = self.tools orelse return;
                var at: Vec3 = .{};
                self.engine.get_position(t.transform, &at);
                tools.focus(at);
            },
            .copy => |t| if (engine_.same(t.transform, t.stamp)) {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                const lines = self.hierarchy(arena.allocator(), t) catch &.{};
                if (self.view) |v| v.copied(lines);
            },
            .show_class => |component| {
                const class = if (component == .none) "UnityEngine.GameObject" else self.classNameOf(component) orelse return;
                sdk.workbench.showClass(class);
            },
            .refresh => {
                self.tree_due = 0;
                self.details_due = 0;
            },
        }
    }

    /// It and everything under it, one a line, indented by depth: its name, whether it's on, and
    /// its components.
    fn hierarchy(self: *Explorer, a: std.mem.Allocator, top: Target) ![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        try self.copyNode(a, &lines, top.transform, 0);
        return lines.items;
    }

    /// Recursing, so each child's on the stack, where the garbage collector sees it, while it's
    /// asked about.
    fn copyNode(self: *Explorer, a: std.mem.Allocator, lines: *std.ArrayList([]const u8), t: Handle, depth: u32) !void {
        if (lines.items.len >= max_copied or depth > max_copy_depth) {
            if (lines.items.len == max_copied) try lines.append(a, "...and more");
            return;
        }
        if (!engine_.alive(t)) return;
        const go = engine_.some(self.calls.game_object(t)) orelse return;
        var line: std.Io.Writer.Allocating = .init(a);
        const w = &line.writer;
        for (0..depth) |_| try w.writeAll("  ");
        try w.print("{s}\t{s}\t", .{ self.scene.nameBy(go, t).get(), if (self.calls.active_self(go)) "on" else "off" });
        try self.writeComponents(w, go);
        try lines.append(a, line.written());
        const n = self.calls.child_count(t);
        var k: i32 = 0;
        while (k < n) : (k += 1) {
            const child = engine_.some(self.calls.child(t, k)) orelse continue;
            try self.copyNode(a, lines, child, depth + 1);
        }
    }
    /// Its components' classes, but the Transform everything has.
    fn writeComponents(self: *Explorer, w: *std.Io.Writer, go: Handle) !void {
        var buf: [max_components]Handle = undefined;
        var first = true;
        for (self.componentsOf(go, &buf)) |component| {
            const name = self.classNameOf(component) orelse continue;
            if (std.mem.eql(u8, name, "UnityEngine.Transform")) continue;
            if (!first) try w.writeAll(", ");
            first = false;
            try w.writeAll(name);
        }
    }

    /// A GameObject's components, up to what fits.
    fn componentsOf(self: *Explorer, go: Handle, buf: []Handle) []Handle {
        // On the stack, where the garbage collector sees it, as are the C# ones in it
        const list = self.calls.components(go, self.component_type, true, false, true, false, 0);
        defer list.deinit();
        var out: std.ArrayList(Handle) = .initBuffer(buf);
        list.read(std.mem.Allocator.failing, &out, buf.len) catch {};
        return out.items;
    }

    fn classNameOf(self: *Explorer, component: Handle) ?[]const u8 {
        const object = engine_.pin(component);
        defer object.release();
        if (object.at == 0) return null;
        const class: usize = @as(*const usize, @ptrFromInt(object.at)).*;
        if (self.class_names.get(class)) |n| return n;
        const got = self.managed.classOf(object.at) catch return null;
        self.types_lock.lock();
        defer self.types_lock.unlock();
        const name = self.types_arena.allocator().dupe(u8, got) catch return null;
        self.class_names.put(gpa, class, name) catch {};
        return name;
    }

    fn unhold(self: *Explorer) void {
        for (self.selected_holds) |h| if (h != 0) self.managed.release(h);
        self.selected_holds = .{ 0, 0 };
    }

    fn readDetails(self: *Explorer, a: std.mem.Allocator) W.World.Details {
        const t = self.selected.?;
        const id: u64 = @backingInt(t.transform);
        if (!engine_.same(t.transform, t.stamp) or !engine_.same(t.object, t.object_stamp)) return .{ .id = id, .gone = true };
        const transform = t.transform;
        const go = t.object;
        const active = self.calls.active_self(go);
        var d: W.World.Details = .{
            .id = id,
            .name = a.dupe(u8, self.scene.nameBy(go, transform).get()) catch "",
            .type = "GameObject",
            .hideable = true,
            .hidden = !active,
            .hidden_above = active and !self.calls.active_in_hierarchy(go),
            .has_transform = true,
            .rotation_help = "X, Y and Z, in degrees, as Unity's Inspector has them",
        };
        var rotation: Quat = .identity;
        self.calls.get_local_position(transform, &d.position);
        self.calls.get_local_rotation(transform, &rotation);
        self.calls.get_local_scale(transform, &d.scale);
        d.rotation = toEuler(rotation);
        self.readComponents(a, go, &d) catch {};
        return d;
    }

    /// Each component but the Transform as a section of its fields.
    fn readComponents(self: *Explorer, a: std.mem.Allocator, go: Handle, d: *W.World.Details) !void {
        var buf: [max_components]Handle = undefined;
        var sections: std.ArrayList(W.World.Section) = .empty;
        var fields: std.ArrayList(W.World.Field) = .empty;
        for (self.componentsOf(go, &buf)) |component| {
            const object = engine_.pin(component);
            defer object.release();
            const address = object.at;
            if (address == 0) continue;
            const class = a.dupe(u8, self.managed.classOf(address) catch continue) catch continue;
            if (std.mem.eql(u8, class, "UnityEngine.Transform")) continue;
            // Empty till the task's looked it up
            const infos = self.fieldsOf(class) orelse &.{};
            const first = fields.items.len;
            for (infos[0..@min(infos.len, max_fields)]) |info| {
                const ti = self.typeOf(info.type);
                const kind: Kind = if (ti) |x| x.kind else .reference;
                const size: u8 = if (ti) |x| x.size else 0;
                var f: W.World.Field = .{ .name = info.name, .type = info.type, .key = info.offset, .bytes = bytesOf(kind, size) };
                if (ti == null) {
                    f.label = "...";
                } else {
                    shownValue(a, &f, readValue(a, address + info.offset, kind, size), kind);
                }
                try fields.append(a, f);
            }
            try sections.append(a, .{
                .title = shortName(class),
                .class = class,
                .first = @intCast(first),
                .count = @intCast(fields.items.len - first),
                .open = true,
                .key = @backingInt(component),
                .check = engine_.stampOf(component),
            });
        }
        d.sections = sections.items;
        d.fields = fields.items;
    }

    /// Unity's own base classes, whose fields are its internals.
    fn isBase(class: []const u8) bool {
        const bases = [_][]const u8{ "UnityEngine.Object", "UnityEngine.Component", "UnityEngine.Behaviour", "UnityEngine.MonoBehaviour", "System.Object" };
        for (bases) |b| if (std.mem.eql(u8, b, class)) return true;
        return false;
    }

    /// A class's fields and its parents', kept for good. Null till the task's looked them up.
    fn fieldsOf(self: *Explorer, class: []const u8) ?[]const FieldInfo {
        self.types_lock.lock();
        defer self.types_lock.unlock();
        if (self.class_fields.get(class)) |f| return f;
        self.want(&self.want_fields, class);
        return null;
    }

    /// Null till the task's looked it up.
    fn typeOf(self: *Explorer, type_name: []const u8) ?TypeInfo {
        if (plainKind(type_name)) |k| return .{ .kind = k, .size = 0 };
        self.types_lock.lock();
        defer self.types_lock.unlock();
        if (self.types.get(type_name)) |t| return t;
        self.want(&self.want_types, type_name);
        return null;
    }

    /// Under `types_lock`. Starts the task if it isn't going.
    fn want(self: *Explorer, list: *std.ArrayList([]const u8), name: []const u8) void {
        if (self.asked.contains(name)) return;
        const key = self.types_arena.allocator().dupe(u8, name) catch return;
        self.asked.put(gpa, key, {}) catch return;
        list.append(gpa, key) catch return;
        if (self.looking) return;
        self.ctx.spawn(lookUp, .{self}) catch return;
        self.looking = true;
    }

    // The lookup task

    /// Looks up what the tick's wanted, on a worker, till there's nothing left.
    fn lookUp(self: *Explorer) !void {
        try sdk.threads.toWorker(self.ctx.io);
        while (true) {
            const fields, const name = blk: {
                self.types_lock.lock();
                defer self.types_lock.unlock();
                if (self.want_fields.pop()) |n| break :blk .{ true, n };
                if (self.want_types.pop()) |n| break :blk .{ false, n };
                self.looking = false;
                return;
            };
            if (fields) self.lookUpFields(name) else self.lookUpType(name);
            self.found_more.store(true, .release);
        }
    }

    fn lookUpFields(self: *Explorer, class: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.ArrayList(FieldInfo) = .empty;
        var name = class;
        var depth: u32 = 0;
        while (!isBase(name) and depth < 16) : (depth += 1) {
            for (engine_.lookup.fields(a, self.managed, name) catch break) |f| {
                if (f.is_static or f.literal) continue;
                out.append(a, .{ .name = f.name, .type = f.type, .offset = f.offset }) catch break;
            }
            const info = engine_.lookup.find(a, self.managed, name) catch break;
            if (info.parent.len == 0) break;
            name = info.parent;
        }
        self.types_lock.lock();
        defer self.types_lock.unlock();
        const kept = self.types_arena.allocator();
        const list = kept.alloc(FieldInfo, out.items.len) catch return;
        for (list, out.items) |*k, f| k.* = .{ .name = kept.dupe(u8, f.name) catch "", .type = kept.dupe(u8, f.type) catch "", .offset = f.offset };
        self.class_fields.put(gpa, class, list) catch {};
    }

    fn lookUpType(self: *Explorer, type_name: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const info: TypeInfo = if (engine_.lookup.find(arena.allocator(), self.managed, type_name)) |c| blk: {
            if (!c.value_type) break :blk .{ .kind = .reference, .size = 0 };
            const bytes = c.size -| 2 * word;
            if (std.mem.eql(u8, c.parent, "System.Enum") and (bytes == 1 or bytes == 2 or bytes == 4 or bytes == 8)) break :blk .{ .kind = .enumeration, .size = @intCast(bytes) };
            break :blk .{ .kind = .structure, .size = 0 };
        } else |_| .{ .kind = .reference, .size = 0 };
        self.types_lock.lock();
        defer self.types_lock.unlock();
        self.types.put(gpa, type_name, info) catch {};
    }
};

/// `Game.Party/Member` as `Member`.
fn shortName(type_name: []const u8) []const u8 {
    const generic = std.mem.indexOfScalar(u8, type_name, '<') orelse type_name.len;
    const head = type_name[0..generic];
    const from = if (std.mem.lastIndexOfAny(u8, head, "./")) |i| i + 1 else 0;
    return type_name[from..];
}

/// A whole number's or enum's size, or a number's, for writing it back.
fn bytesOf(kind: Kind, size: u8) u8 {
    return switch (kind) {
        .flag, .i8, .u8 => 1,
        .i16, .u16, .char => 2,
        .i32, .u32, .f32 => 4,
        .i64, .u64, .f64 => 8,
        .enumeration => size,
        .vec2, .vec3, .vec4, .quat, .color => 4,
        else => 0,
    };
}

/// `v` as Wraith shows it, and whether the player can change it.
fn shownValue(a: std.mem.Allocator, f: *W.World.Field, v: FieldValue, kind: Kind) void {
    f.editable = true;
    switch (v) {
        .flag => |b| f.value = .{ .kind = .flag, .flag = b },
        .integer => |n| f.value = .{ .kind = .integer, .integer = n },
        .number => |x| f.value = .{ .kind = .number, .number = x },
        .text => |t| f.value = .{ .kind = .text, .text = t },
        .floats => |fl| {
            f.value = .{ .kind = .floats, .count = switch (kind) {
                .vec2 => 2,
                .vec3 => 3,
                else => 4,
            } };
            for (&f.value.floats, fl) |*o, x| o.* = x;
        },
        .address => |at| {
            f.editable = false;
            f.label = switch (kind) {
                .structure => shortName(f.type),
                else => if (at == 0) "null" else std.fmt.allocPrint(a, "{s} at 0x{x}", .{ shortName(f.type), at }) catch "",
            };
        },
        .unknown => {
            f.editable = false;
            f.label = "...";
        },
    }
}

fn plainKind(type_name: []const u8) ?Kind {
    const map = std.StaticStringMap(Kind).initComptime(.{
        .{ "System.Boolean", .flag },
        .{ "System.SByte", .i8 },
        .{ "System.Byte", .u8 },
        .{ "System.Int16", .i16 },
        .{ "System.UInt16", .u16 },
        .{ "System.Char", .char },
        .{ "System.Int32", .i32 },
        .{ "System.UInt32", .u32 },
        .{ "System.Int64", .i64 },
        .{ "System.UInt64", .u64 },
        .{ "System.Single", .f32 },
        .{ "System.Double", .f64 },
        .{ "System.String", .text },
        .{ "UnityEngine.Vector2", .vec2 },
        .{ "UnityEngine.Vector3", .vec3 },
        .{ "UnityEngine.Vector4", .vec4 },
        .{ "UnityEngine.Quaternion", .quat },
        .{ "UnityEngine.Color", .color },
    });
    return map.get(type_name);
}

/// A field's value at `at`, inside an object Unity's just handed over, so plain reads.
fn readValue(a: std.mem.Allocator, at: usize, kind: Kind, size: u8) FieldValue {
    const p: [*]const u8 = @ptrFromInt(at);
    return switch (kind) {
        .flag => .{ .flag = p[0] != 0 },
        .i8 => .{ .integer = std.mem.bytesToValue(i8, p[0..1]) },
        .u8 => .{ .integer = p[0] },
        .i16 => .{ .integer = std.mem.bytesToValue(i16, p[0..2]) },
        .u16, .char => .{ .integer = std.mem.bytesToValue(u16, p[0..2]) },
        .i32 => .{ .integer = std.mem.bytesToValue(i32, p[0..4]) },
        .u32 => .{ .integer = std.mem.bytesToValue(u32, p[0..4]) },
        .i64, .u64 => .{ .integer = std.mem.bytesToValue(i64, p[0..8]) },
        .enumeration => .{ .integer = switch (size) {
            1 => std.mem.bytesToValue(i8, p[0..1]),
            2 => std.mem.bytesToValue(i16, p[0..2]),
            4 => std.mem.bytesToValue(i32, p[0..4]),
            else => std.mem.bytesToValue(i64, p[0..8]),
        } },
        .f32 => .{ .number = std.mem.bytesToValue(f32, p[0..4]) },
        .f64 => .{ .number = std.mem.bytesToValue(f64, p[0..8]) },
        .text => .{ .text = readText(a, std.mem.bytesToValue(usize, p[0..word])) },
        .vec2 => .{ .floats = .{ std.mem.bytesToValue(f32, p[0..4]), std.mem.bytesToValue(f32, p[4..8]), 0, 0 } },
        .vec3 => .{ .floats = .{ std.mem.bytesToValue(f32, p[0..4]), std.mem.bytesToValue(f32, p[4..8]), std.mem.bytesToValue(f32, p[8..12]), 0 } },
        .vec4, .quat, .color => .{ .floats = std.mem.bytesToValue([4]f32, p[0..16]) },
        .structure => .{ .address = at },
        .reference => .{ .address = std.mem.bytesToValue(usize, p[0..word]) },
    };
}

/// A C# string: the header, its length, then UTF-16. Plain reads, as the object holding it is live.
fn readText(a: std.mem.Allocator, at: usize) []const u8 {
    if (at == 0) return "";
    const len: *align(1) const i32 = @ptrFromInt(at + 2 * word);
    const chars: [*]align(1) const u16 = @ptrFromInt(at + 2 * word + 4);
    const n = @min(@as(usize, @intCast(@max(len.*, 0))), 255);
    const units = a.alloc(u16, n) catch return "";
    for (units, chars[0..n]) |*u, ch| u.* = ch;
    return std.unicode.utf16LeToUtf8Alloc(a, units) catch "";
}

const deg = 180.0 / std.math.pi;

/// Unity's `Quaternion.Euler`: z degrees round z, then x round x, then y round y.
pub fn fromEuler(degrees: Vec3) Quat {
    const x = Quat.fromAxisAngle(.unit_x, degrees.x / deg);
    const y = Quat.fromAxisAngle(.unit_y, degrees.y / deg);
    const z = Quat.fromAxisAngle(.unit_z, degrees.z / deg);
    return z.mul(x).mul(y);
}

/// Unity's `eulerAngles`, from -180 to 180.
pub fn toEuler(q: Quat) Vec3 {
    const sx = std.math.clamp(2 * (q.w * q.x - q.y * q.z), -1, 1);
    return .{
        .x = std.math.asin(sx) * deg,
        .y = std.math.atan2(2 * (q.w * q.y + q.x * q.z), 1 - 2 * (q.x * q.x + q.y * q.y)) * deg,
        .z = std.math.atan2(2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.x * q.x + q.z * q.z)) * deg,
    };
}

const testing = std.testing;

test "euler angles go round Unity's way and back" {
    // Unity's Euler(90, 0, 0) tips forward down
    const down = fromEuler(.{ .x = 90 }).rotate(.unit_z);
    try testing.expect(down.approxEql(.{ .y = -1 }, 1e-5));
    // Y turns forward to the right
    const right = fromEuler(.{ .y = 90 }).rotate(.unit_z);
    try testing.expect(right.approxEql(.{ .x = 1 }, 1e-5));
    const angles: Vec3 = .{ .x = 30, .y = -60, .z = 45 };
    try testing.expect(toEuler(fromEuler(angles)).approxEql(angles, 1e-3));
}

test "short type names" {
    try testing.expectEqualStrings("Member", shortName("Game.Party/Member"));
    try testing.expectEqualStrings("List<Game.Item>", shortName("System.Collections.Generic.List<Game.Item>"));
    try testing.expectEqualStrings("Thing", shortName("Thing"));
}
