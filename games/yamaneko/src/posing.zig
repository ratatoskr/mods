//! Poses through each node's adjustment, which the game applies as it works out the node's place,
//! before its children, dynamic bones and skinning. Models are worked out many times a frame, by
//! drawing too, so it has to be in there rather than written over afterwards.
//!
//! The object's own update skins the mesh, so the adjustments stay in for it, and the game's own
//! pose is worked out by taking them back off. Posing changes that, and each node gets what turns
//! what the game will work out, from its posed parent, into its posed place. Objects with `Bone_`
//! nodes count, named by script name and model file.
//!
//! Paused, the game still updates at nearly no speed, so the same hook keeps them posed.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;

const Mat4 = sdk.math.Mat4;
const gpa = std.heap.smp_allocator;
/// A couple of hundred nodes fit on the stack, and bigger ones go on the heap.
const stack_bytes = 64 * 1024;
/// More nodes than any model has, in case one's garbage.
const max_nodes = 1024;
/// Deeper than any real chain of parents, in case one loops.
const max_depth = 64;
/// Models it keeps adjusting before it lets the oldest go.
const max_models = 256;
/// The node flags that take its adjustment another way, so it isn't used.
const other_adjust: u32 = 0x400 | 0x4000;

pub fn Posing(comptime G: type) type {
    return struct {
        const Self = @This();
        const Object = G.Object;
        const Model = G.Model;
        const Node = G.Node;
        /// Ys IX's object updates its model in a function of its own; Ys VIII's does it in its update,
        /// and Nayuta's as it's placed
        const own_model_update = G.has(.Object, .updateModel);
        const placed_update = G.has(.Object, .place);
        const ObjectFn = if (own_model_update) Object.Fns.updateModel else if (placed_update) Object.Fns.place else Object.Fns.update;
        const ObjectHook = sdk.hooks.FnHook(ObjectFn);

        /// A posed model's nodes, the adjustments it gave them, and the game's own they replaced.
        const Adjusted = struct {
            nodes: []*Node,
            /// Where each node's adjustment points while it's ours: `fixes` then the game's own
            ours: []Mat4,
            /// What ours turns the game's place into the pose by, identity where there's none
            fixes: []Mat4,
            /// The game's own, put back when it's let go
            game: []?*Mat4,

            fn free(a: Adjusted) void {
                gpa.free(a.nodes);
                gpa.free(a.ours);
                gpa.free(a.fixes);
                gpa.free(a.game);
            }

            /// Puts the game's own back where ours are.
            fn remove(a: Adjusted) void {
                for (a.nodes, a.ours, a.game) |n, *mine, game| {
                    if (n.adjust == mine) n.adjust = game;
                }
            }
        };

        service: W.Posing = undefined,
        object_update: ObjectHook = undefined,
        /// By model address. Under `lock`.
        adjusted: std.AutoHashMapUnmanaged(usize, Adjusted) = .empty,
        lock: sdk.sync.RwLock = .{},

        pub fn start(self: *Self) !void {
            self.service = (sdk.wraith.root() orelse return error.PosingMissing).posing();
            self.object_update = if (own_model_update)
                try sdk.hooks.createFnWith(Object.Fns.updateModel, try Object.addresses.updateModel(), onModelUpdate, self, .{ .enabled = true })
            else
                try sdk.hooks.createFnWith(ObjectFn, try (if (placed_update) Object.addresses.place else Object.addresses.update)(), onUpdate, self, .{ .enabled = true });
        }

        /// Puts the game's adjustments back.
        pub fn stop(self: *Self) void {
            self.lock.lock();
            defer self.lock.unlock();
            self.dropAll();
            self.adjusted.deinit(gpa);
            self.adjusted = .empty;
        }

        /// Every model's let go, with the game's own adjustments back. Under `lock`.
        fn dropAll(self: *Self) void {
            var it = self.adjusted.valueIterator();
            while (it.next()) |a| {
                a.remove();
                a.free();
            }
            self.adjusted.clearRetainingCapacity();
        }

        fn onModelUpdate(self: *Self, hook: ObjectHook, object: *Object, base: ?*Mat4, a: u64, b: u64, c: i32) void {
            const active = self.before(object);
            hook.original()(object, base, a, b, c);
            if (active) if (object.model) |m| self.pose(object, m);
        }

        fn onUpdate(self: *Self, hook: ObjectHook, object: *Object) u64 {
            const active = self.before(object);
            const r = hook.original()(object);
            if (active) if (object.model) |m| self.pose(object, m);
            return r;
        }

        /// Whether it'll pose `object`. If not, its model's let go. Objects update on worker threads at
        /// once, so each call has its own.
        fn before(self: *Self, object: *Object) bool {
            const active = self.service.active();
            if (!active) if (object.model) |m| self.release(m);
            return active;
        }

        /// Puts the game's own adjustments back on `model` and lets it go.
        fn release(self: *Self, model: *Model) void {
            self.lock.lock();
            defer self.lock.unlock();
            const key = @intFromPtr(model);
            const a = self.adjusted.get(key) orelse return;
            a.remove();
            a.free();
            _ = self.adjusted.remove(key);
        }

        fn pose(self: *Self, object: *Object, model: *Model) void {
            const first = model.nodes orelse return;
            const all: [*]?*Node = @ptrCast(first);
            const count: usize = @intCast(std.math.clamp(model.node_count, 0, max_nodes));
            if (count == 0) return;

            var stack: [stack_bytes]u8 align(16) = undefined;
            var fallback: std.heap.BufferFirstAllocator = .init(&stack, gpa);
            const alloc = fallback.allocator();
            var skeleton = Skeleton.of(alloc, all[0..count]) catch return;
            defer skeleton.deinit(alloc);
            if (!skeleton.has_bones) return;
            const nodes = skeleton.nodes.items;
            const bones = skeleton.bones.items;

            // Where the game put them with ours in, its own pose, then posing's
            const worked = alloc.alloc(Mat4, nodes.len) catch return;
            defer alloc.free(worked);
            const game = alloc.alloc(Mat4, nodes.len) catch return;
            defer alloc.free(game);
            const posed = alloc.alloc(Mat4, nodes.len) catch return;
            defer alloc.free(posed);
            for (nodes, worked) |n, *m| m.* = n.world;

            self.lock.lock();
            defer self.lock.unlock();
            const a = self.slot(model, nodes) orelse return;
            for (nodes, bones, worked, game, a.ours, a.fixes) |n, bone, w, *own, *mine, fix| {
                // Ones the game's swapped its own back in for had no correction
                const ours_in = n.adjust == mine;
                const parent: ?usize = if (bone.parent >= 0) @intCast(bone.parent) else null;
                own.* = gamePlace(w, if (ours_in) fix else .identity, if (parent) |p| worked[p] else null, if (parent) |p| game[p] else null) orelse w;
            }
            // Relative to the model's node, at the top, which the game moves it by
            const to_world = if (game[0].inverse() != null) game[0] else Mat4.identity;
            const from_world = to_world.inverse().?;
            for (posed, game) |*p, g| p.* = g.mul(from_world);

            const id = sdk.scene.character(@intFromPtr(object));
            // Where the player's moved it
            var placed = to_world;
            const moved = self.service.place(id, &placed);
            const names = namesOf(object, model);
            sdk.scene.setSkeleton(id, names.name, placed, bones);
            sdk.scene.setFriendly(id, names.friendly);
            self.service.pose(id, &posed[0]);
            // Back into the world, the game's own exactly where unchanged
            for (posed, game) |*p, g| {
                p.* = if (!moved and std.meta.eql(p.*, g.mul(from_world))) g else p.mul(placed);
            }

            for (nodes, bones, game, posed, a.ours, a.fixes, a.game) |n, bone, own, want, *mine, *fix, *was| {
                if (n.flags & other_adjust != 0) continue;
                const parent: ?usize = if (bone.parent >= 0) @intCast(bone.parent) else null;
                fix.* = correction(own, want, if (parent) |p| game[p] else null, if (parent) |p| posed[p] else null) orelse .identity;
                // The game's own adjustment's in its pose already, so it goes after ours
                if (n.adjust != mine) was.* = n.adjust;
                mine.* = if (was.*) |g| fix.mul(g.*) else fix.*;
                n.adjust = mine;
                n.world = want;
            }
        }

        /// `model`'s adjustments, made for `nodes` if it's new or they've changed. Under `lock`.
        fn slot(self: *Self, model: *Model, nodes: []const *Node) ?*Adjusted {
            const key = @intFromPtr(model);
            if (self.adjusted.getPtr(key)) |a| {
                if (std.mem.eql(*Node, a.nodes, nodes)) return a;
                a.remove();
                a.free();
                _ = self.adjusted.remove(key);
            }
            // Models come and go, so it starts over now and then
            if (self.adjusted.count() >= max_models) self.dropAll();
            const n = gpa.dupe(*Node, nodes) catch return null;
            const ours = gpa.alloc(Mat4, nodes.len) catch {
                gpa.free(n);
                return null;
            };
            const fixes = gpa.alloc(Mat4, nodes.len) catch {
                gpa.free(n);
                gpa.free(ours);
                return null;
            };
            @memset(fixes, .identity);
            const game = gpa.alloc(?*Mat4, nodes.len) catch {
                gpa.free(n);
                gpa.free(ours);
                gpa.free(fixes);
                return null;
            };
            for (n, game) |node, *g| g.* = node.adjust;
            const made: Adjusted = .{ .nodes = n, .ours = ours, .fixes = fixes, .game = game };
            self.adjusted.put(gpa, key, made) catch {
                made.free();
                return null;
            };
            return self.adjusted.getPtr(key);
        }

        /// Like `ADOL (c0005)`.
        /// Its model's file, with its object's id to show beside it.
        fn namesOf(object: *const Object, model: *const Model) struct { name: []const u8, friendly: []const u8 } {
            const id = std.mem.sliceTo(&object.id, 0);
            const file = std.mem.sliceTo(&model.file, 0);
            if (file.len == 0) return .{ .name = if (id.len > 0) id else "?", .friendly = "" };
            return .{ .name = file, .friendly = id };
        }

        /// A model's nodes as bones, parents before their children.
        const Skeleton = struct {
            nodes: std.ArrayList(*Node) = .empty,
            bones: std.ArrayList(sdk.scene.Bone) = .empty,
            /// Any are bones, not just meshes and locators
            has_bones: bool = false,

            fn deinit(s: *Skeleton, a: std.mem.Allocator) void {
                s.bones.deinit(a);
                s.nodes.deinit(a);
            }

            fn of(a: std.mem.Allocator, list: []const ?*Node) !Skeleton {
                var s: Skeleton = .{};
                errdefer s.deinit(a);
                // Each node's depth, so sorting by it puts parents first whatever order they're kept in
                const Entry = struct { node: *Node, depth: u32 };
                var entries: std.ArrayList(Entry) = .empty;
                defer entries.deinit(a);
                for (list) |maybe| {
                    const n = maybe orelse continue;
                    // Ones the game didn't place this frame aren't worked out, so they can't be posed
                    if (!placed(n)) continue;
                    try entries.append(a, .{ .node = n, .depth = depthOf(n) });
                }
                std.sort.pdq(Entry, entries.items, {}, struct {
                    fn lt(_: void, x: Entry, y: Entry) bool {
                        return x.depth < y.depth;
                    }
                }.lt);
                for (entries.items) |e| try s.nodes.append(a, e.node);
                for (s.nodes.items) |n| {
                    const name = std.mem.sliceTo(&n.name, 0);
                    if (std.mem.startsWith(u8, name, "Bone_")) s.has_bones = true;
                    const parent: i32 = if (n.parent) |p| indexOf(s.nodes.items, p) else -1;
                    try s.bones.append(a, .{ .name = name, .parent = parent });
                }
                return s;
            }

            fn placed(n: *const Node) bool {
                return n.flags & 1 != 0 and n.flags & 0x2000 == 0;
            }

            fn depthOf(n: *const Node) u32 {
                var d: u32 = 0;
                var at = n.parent;
                while (at) |p| : (at = p.parent) {
                    d += 1;
                    if (d >= max_depth) break;
                }
                return d;
            }

            fn indexOf(nodes: []const *Node, n: *const Node) i32 {
                for (nodes, 0..) |x, i| if (x == n) return @intCast(i);
                return -1;
            }
        };
    };
}

/// Where the game would have put a node without our correction `fix`, from where it did, `worked`.
/// Its parent's taken back to the game's own place first, so from root to leaves.
fn gamePlace(worked: Mat4, fix: Mat4, parent_worked: ?Mat4, parent_game: ?Mat4) ?Mat4 {
    const undo = fix.inverse() orelse return null;
    const local = undo.mul(worked);
    const pw = parent_worked orelse return local;
    // A parent scaled to nothing, like a blur that's off, only places its children where it is
    const back = pw.inverse() orelse return shifted(local, parent_game.?.getTranslation().sub(pw.getTranslation()));
    return local.mul(back).mul(parent_game.?);
}

/// `m` moved by `by`.
fn shifted(m: Mat4, by: sdk.math.Vec3) Mat4 {
    var out = m;
    out.m[12] += by.x;
    out.m[13] += by.y;
    out.m[14] += by.z;
    return out;
}

/// What turns the place the game works out for a node into `want`, row vectors. The game works it
/// out from the posed parent, so from `own` moved by however the parent was.
fn correction(own: Mat4, want: Mat4, parent_own: ?Mat4, parent_want: ?Mat4) ?Mat4 {
    const from = if (parent_own) |po| blk: {
        const undo = po.inverse() orelse break :blk shifted(own, parent_want.?.getTranslation().sub(po.getTranslation()));
        break :blk own.mul(undo).mul(parent_want.?);
    } else own;
    const back = from.inverse() orelse return null;
    return want.mul(back);
}

test "the correction takes what the game works out to the pose" {
    const parent_own: Mat4 = .translation(.init(0, 0, 1));
    const parent_want: Mat4 = sdk.math.Quat.fromAxisAngle(.init(0, 0, 1), 0.5).toMat4().mul(.translation(.init(0, 0, 1)));
    const own: Mat4 = Mat4.translation(.init(1, 0, 0)).mul(parent_own);
    const want: Mat4 = sdk.math.Quat.fromAxisAngle(.init(1, 0, 0), 0.3).toMat4().mul(own.mul(parent_own.inverse().?).mul(parent_want));
    const fix = correction(own, want, parent_own, parent_want).?;
    // The game works it out from its local place on the posed parent, then applies the correction
    const worked = own.mul(parent_own.inverse().?).mul(parent_want);
    try std.testing.expect(fix.mul(worked).approxEql(want, 1e-5));
}

test "under a parent scaled to nothing, a node only goes where its parent does" {
    // Like a sword blur that's off: its parent has no size, so its child's just at the parent
    const flat: Mat4 = .{ .m = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 1 } };
    var moved = flat;
    moved.m[12] += 5;
    // Where the game put it, from its parent where the move left it, is back where the game has it
    try std.testing.expect(gamePlace(moved, .identity, moved, flat).?.approxEql(flat, 1e-6));
    // And it's asked for where its parent's moved to, once, not twice
    const fix = correction(flat, moved, flat, moved);
    try std.testing.expect(fix == null or fix.?.mul(moved).approxEql(moved, 1e-6));
}

test "taking the correction back off gives the game's own place" {
    const parent_game: Mat4 = .translation(.init(0, 0, 1));
    const parent_want: Mat4 = sdk.math.Quat.fromAxisAngle(.init(0, 0, 1), 0.5).toMat4().mul(parent_game);
    const own: Mat4 = Mat4.translation(.init(1, 0, 0)).mul(parent_game);
    const want: Mat4 = sdk.math.Quat.fromAxisAngle(.init(1, 0, 0), 0.3).toMat4().mul(own.mul(parent_game.inverse().?).mul(parent_want));
    const fix = correction(own, want, parent_game, parent_want).?;
    // What the game works out with the correction in: from its local place on the posed parent
    const worked = fix.mul(own.mul(parent_game.inverse().?).mul(parent_want));
    try std.testing.expect(gamePlace(worked, fix, parent_want, parent_game).?.approxEql(own, 1e-5));
}
