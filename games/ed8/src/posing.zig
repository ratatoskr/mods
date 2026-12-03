//! Posing after each model update: edited ones get the posed locals, and the game's go back before its
//! next update. Models update on several threads, so each keeps its own `Seen`.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;

const Mat4 = sdk.math.Mat4;
const gpa = std.heap.smp_allocator;
const log = sdk.log.scoped(.ed8);

/// Frames behind the latest model update, not the game's, which go on while it's tabbed out, before a model's dropped.
const stale_after = 2;

pub fn Posing(comptime G: type, comptime Speed: type) type {
    return struct {
        const Self = @This();
        const Model = G.Model;
        const Skin = G.Skin;
        const Node = G.Node;
        const UpdateHook = sdk.hooks.FnHook(Model.Fns.update);
        const Chara = G.Chara;
        const CharaHook = sdk.hooks.FnHook(Chara.Fns.updateModel);
        const Equip = G.Equip;
        const EquipHook = sdk.hooks.FnHook(Equip.Fns.update);
        /// Through its vtable, or in II, where that's out of reach, the function itself
        const equip_virtual = @hasDecl(Equip, "slots");
        /// II's also takes the character's update mode
        const onEquip = if (@typeInfo(Equip.Fns.update).@"fn".param_types.len == 3) onEquipMode else onEquipDt;

        /// The character whose model's updating on this thread.
        threadlocal var updating: ?*Chara = null;

        /// A copy of a name, which outlives what it came from.
        const Text = struct {
            buf: [64]u8 = undefined,
            len: u8 = 0,

            fn of(text: []const u8) Text {
                var t: Text = .{};
                t.len = @intCast(@min(text.len, t.buf.len));
                @memcpy(t.buf[0..t.len], text[0..t.len]);
                return t;
            }

            fn get(t: *const Text) []const u8 {
                return t.buf[0..t.len];
            }
        };

        /// Something hanging off a character.
        const Held = struct {
            name: Text = .{},
            /// Its bone on the character
            bone: Text = .{},
            /// The character's model
            parent: usize,
            /// `Speed.frames` when its character was last posed
            frame: u64,
        };

        const Next = struct { node: *Node, parent: i32 };

        /// A posed model. Only its own model's updates touch it.
        const Seen = struct {
            id: sdk.scene.Id,
            /// The game's, like C_CHR000
            name: Text,
            /// The name table's, like Rean, if it has one
            friendly: Text = .{},
            /// From `shapeOf`, since another model can reuse the address
            shape: u64 = 0,
            /// Posed by its nodes, being rigid, else by its skins' joints
            rigid: bool,
            /// `Speed.frames` when it was last posed
            frame: u64 = 0,
            built: bool = false,

            // Worked out once
            /// The posed skin's joints, or a rigid model's nodes
            bones: std.ArrayList(sdk.scene.Bone) = .empty,
            unnamed: std.ArrayList([12]u8) = .empty,
            /// A rigid model's nodes, as `bones`
            nodes: std.ArrayList(*Node) = .empty,
            /// Each skin's mesh node, which places it
            meshes: std.ArrayList(?*Node) = .empty,
            /// Each attach point's: whether it places another model's node, so it's put on the posed joints
            foreign: std.ArrayList(bool) = .empty,
            /// For each joint of its other skins, one after the other, the posed skin's it follows, or -1
            links: std.ArrayList(i32) = .empty,

            // Each frame
            /// Its locals as the game left them, before posing wrote over them
            game: std.ArrayList(Mat4) = .empty,
            /// What posing wrote to a rigid model's nodes, so only those unchanged go back
            wrote: std.ArrayList(Mat4) = .empty,
            /// Its bones as posing gave them, and `Speed.frames` then, so posing's asked once a frame
            posed: std.ArrayList(Mat4) = .empty,
            posed_frame: u64 = std.math.maxInt(u64),
            /// Whether it's wanted this frame, picked or edited, so posing may have changed it
            edited: bool = false,
            /// Where its skeleton was last sent, resent only once it's moved
            sent: ?Mat4 = null,
            matrices: std.ArrayList(Mat4) = .empty,
            /// A rigid model's world matrices, as the game had them
            world: std.ArrayList(Mat4) = .empty,
            followed: std.ArrayList(Mat4) = .empty,

            fn destroy(v: *Seen) void {
                inline for (.{ "bones", "unnamed", "nodes", "meshes", "foreign", "links", "game", "wrote", "posed", "matrices", "world", "followed" }) |f| @field(v, f).deinit(gpa);
                gpa.destroy(v);
            }

            /// Poses `matrices`, asking Wraith once a frame. Whether it's wanted; if not, they're left alone.
            fn ask(v: *Seen, service: W.Posing, now: u64, matrices: []Mat4) !bool {
                if (v.posed_frame == now) {
                    if (!v.edited or v.posed.items.len != matrices.len) return false;
                    @memcpy(matrices, v.posed.items);
                    return true;
                }
                v.posed_frame = now;
                v.edited = service.wanted(v.id);
                service.pose(v.id, &matrices[0]);
                if (v.edited) {
                    try v.posed.resize(gpa, matrices.len);
                    @memcpy(v.posed.items, matrices);
                }
                return v.edited;
            }
        };

        speed: ?*const Speed = null,
        service: W.Posing = undefined,
        update: UpdateHook = undefined,
        chara: CharaHook = undefined,
        equip: EquipHook = undefined,
        /// Whether anything's posed or noted below, so models' updates can skip the lock without it
        tracking: sdk.atomic.Value(bool) = .init(false),
        /// Over the maps only, not what's in them
        lock: sdk.sync.RwLock = .{},
        /// Characters and what hangs off them in the scene, by model
        seen: std.AutoHashMapUnmanaged(usize, *Seen) = .empty,
        /// What hangs off the characters posed lately, by model, to show when it updates
        held: std.AutoHashMapUnmanaged(usize, Held) = .empty,
        /// `Speed.frames` when it last swept
        swept: sdk.atomic.Value(u64) = .init(0),
        /// `Speed.frames` when a model last updated
        latest: sdk.atomic.Value(u64) = .init(0),

        pub fn start(self: *Self) !void {
            self.service = (sdk.wraith.root() orelse return error.PosingMissing).posing();
            self.update = try sdk.hooks.createFnWith(Model.Fns.update, try Model.addresses.update(), onUpdate, self, .{ .enabled = true });
            self.chara = try sdk.hooks.createFnWith(Chara.Fns.updateModel, try Chara.addresses.updateModel(), onChara, self, .{ .enabled = true });
            // What characters wear updates its own model, so it's hooked as well
            const at = try Equip.addresses.update();
            self.equip = if (equip_virtual)
                try sdk.hooks.createSlotWith(Equip.Fns.update, at, onEquip, self, .{ .enabled = true })
            else
                try sdk.hooks.createFnWith(Equip.Fns.update, at, onEquip, self, .{ .enabled = true });
        }

        pub fn stop(self: *Self) void {
            self.lock.lock();
            defer self.lock.unlock();
            var it = self.seen.valueIterator();
            while (it.next()) |v| v.*.destroy();
            self.seen.deinit(gpa);
            self.seen = .empty;
            self.held.deinit(gpa);
            self.held = .empty;
            self.tracking.store(false, .release);
        }

        fn frame(self: *const Self) u64 {
            return if (self.speed) |s| s.frames() else 0;
        }

        fn onChara(_: *Self, hook: CharaHook, chara: *Chara, dt: f32) void {
            updating = chara;
            defer updating = null;
            hook.original()(chara, dt);
        }

        fn onUpdate(self: *Self, hook: UpdateHook, model: *Model, dt: f32) void {
            const chara: ?*Chara = if (updating) |c| (if (c.model == model) c else null) else null;
            self.before(model);
            hook.original()(model, dt);
            self.after(model, chara);
        }

        fn onEquipDt(self: *Self, hook: EquipHook, equip: *Equip, dt: f32) void {
            const model = equip.model orelse return hook.original()(equip, dt);
            self.before(model);
            hook.original()(equip, dt);
            self.after(model, null);
        }

        fn onEquipMode(self: *Self, hook: EquipHook, equip: *Equip, dt: f32, mode: i32) void {
            const model = equip.model orelse return hook.original()(equip, dt, mode);
            self.before(model);
            hook.original()(equip, dt, mode);
            self.after(model, null);
        }

        /// The posed model's `Seen`, sharing the lock with other models' updates.
        fn find(self: *Self, key: usize) ?*Seen {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            return self.seen.get(key);
        }

        /// Before the game updates `model`: its own locals back.
        fn before(self: *Self, model: *Model) void {
            if (!self.tracking.load(.acquire)) return;
            const key = @intFromPtr(model);
            const v = self.find(key) orelse return;
            if (v.shape != shapeOf(model)) return self.forget(key);
            if (v.rigid) {
                if (v.game.items.len != v.nodes.items.len or v.wrote.items.len != v.nodes.items.len) return;
                for (v.nodes.items, v.game.items, v.wrote.items) |n, g, w| {
                    if (std.meta.eql(n.local, w)) n.local = g;
                }
                return;
            }
            // Always, since the game's controllers blend from them and posing would build up
            var at: usize = 0;
            for (skinsOf(model)) |s| {
                const skin = s orelse continue;
                const locals = localsOf(skin);
                if (at + locals.len > v.game.items.len) return;
                @memcpy(locals, v.game.items[at..][0..locals.len]);
                at += locals.len;
            }
        }

        /// Takes `key`'s model out of the scene and lets its `Seen` go.
        fn forget(self: *Self, key: usize) void {
            self.lock.lock();
            defer self.lock.unlock();
            const e = self.seen.fetchRemove(key) orelse return;
            sdk.scene.remove(e.value.id);
            e.value.destroy();
            self.retrack();
        }

        /// Once the game's updated `model`: posed, if it's a character's or hangs off one.
        fn after(self: *Self, model: *Model, chara: ?*Chara) void {
            const key = @intFromPtr(model);
            const tracking = self.tracking.load(.acquire);
            // Only characters start anything, and only while posing's in use
            if (!tracking and (chara == null or !self.service.active())) return;
            // From the frames before this one's, so a world that's been still a while keeps all it had
            self.sweepOnce();
            self.latest.store(self.frame(), .release);
            if (!self.service.active()) return self.forget(key);
            if (chara) |c| {
                const skin = skinOf(model) orelse return;
                const v = self.entry(key, sdk.scene.character(key), false, c) catch return;
                self.pose(v, model, skin) catch |err| log.debug("Can't pose a character: {t}", .{err});
                self.noteHeld(c);
                return;
            }
            const held = blk: {
                self.lock.lockShared();
                defer self.lock.unlockShared();
                break :blk self.held.get(key) orelse return;
            };
            if (self.frame() -% held.frame > stale_after) return;
            self.showHeld(model, key, &held) catch |err| log.debug("Can't pose what a character holds: {t}", .{err});
        }

        /// `key`'s `Seen`, made now if it's new.
        fn entry(self: *Self, key: usize, id: sdk.scene.Id, rigid: bool, chara: ?*Chara) !*Seen {
            if (self.find(key)) |v| return v;
            const v = try gpa.create(Seen);
            v.* = .{
                .id = id,
                .rigid = rigid,
                .name = .of(if (chara) |c| objectName(c) else ""),
                .friendly = .of(if (chara) |c| fromTable(c.chrid) orelse "" else ""),
            };
            self.lock.lock();
            defer self.lock.unlock();
            const got = self.seen.getOrPut(gpa, key) catch |err| {
                v.destroy();
                return err;
            };
            if (got.found_existing) {
                v.destroy();
                return got.value_ptr.*;
            }
            got.value_ptr.* = v;
            self.tracking.store(true, .release);
            return v;
        }

        /// What hangs off `chara`, to show under its bones when it updates.
        fn noteHeld(self: *Self, chara: *Chara) void {
            if (chara.children == 0) return;
            const parent = chara.model orelse return;
            const children: [*]const ?*G.Object = @ptrFromInt(chara.children);
            const now = self.frame();
            for (children[0..len(chara.child_count)]) |c| {
                const object = c orelse continue;
                const model = object.model orelse continue;
                const point = pointFor(parent, model) orelse continue;
                const name = std.mem.span(@as([*:0]const u8, @ptrCast(&object.name)));
                const held: Held = .{ .name = .of(name), .bone = .of(boneOf(point)), .parent = @intFromPtr(parent), .frame = now };
                self.lock.lock();
                defer self.lock.unlock();
                self.held.put(gpa, @intFromPtr(model), held) catch return;
                self.tracking.store(true, .release);
            }
        }

        /// Where `child` hangs off `parent`: the attach point placing one of its nodes.
        fn pointFor(parent: *Model, child: *Model) ?*G.AttachPoint {
            for (pointsOf(parent)) |p| {
                const point = p orelse continue;
                const target = point.target orelse continue;
                if (owns(child, target)) return point;
            }
            return null;
        }

        /// Under its bone in the tree, posed by its joints, or its nodes when it's rigid.
        fn showHeld(self: *Self, model: *Model, key: usize, held: *const Held) !void {
            const id = sdk.scene.object(key);
            const skin = skinOf(model);
            const v = try self.entry(key, id, skin == null, null);
            if (v.name.len == 0) v.name = held.name;
            if (skin) |s| try self.pose(v, model, s) else try self.poseRigid(v, model);
            sdk.scene.setAttached(id, sdk.scene.character(held.parent), held.bone.get());
        }

        /// What `v` needs of `model` that doesn't change while it's the same model.
        fn build(v: *Seen, model: *Model, skin: ?*Skin) !void {
            const shape = shapeOf(model);
            if (v.built and v.shape == shape) return;
            v.shape = shape;
            v.built = false;
            v.links.clearRetainingCapacity();
            v.posed_frame = std.math.maxInt(u64);
            v.sent = null;
            if (skin) |posed| {
                try skeleton(v, posed);
                v.meshes.clearRetainingCapacity();
                for (skinsOf(model)) |s| try v.meshes.append(gpa, if (s) |each| meshNode(model, each.world) else null);
                v.foreign.clearRetainingCapacity();
                for (pointsOf(model)) |p| try v.foreign.append(gpa, if (p) |point| (if (point.target) |t| !owns(model, t) else false) else false);
                if (skinsOf(model).len > 1) try link(v, model, posed);
            } else {
                const root = model.root orelse return error.NoRoot;
                try walk(v, root);
            }
            v.built = true;
        }

        /// A model without a skin, like a weapon, posed by its nodes, then its worlds rebuilt from them.
        fn poseRigid(self: *Self, v: *Seen, model: *Model) !void {
            try build(v, model, null);
            const root = model.root orelse return;
            const n = v.nodes.items.len;
            if (n == 0) return;
            const now = self.frame();
            v.frame = now;
            v.game.clearRetainingCapacity();
            try v.matrices.resize(gpa, n);
            const m = v.matrices.items;
            for (v.bones.items, v.nodes.items, m) |b, node, *out| {
                out.* = if (b.parent >= 0) node.local.mul(m[@intCast(b.parent)]) else node.local;
            }
            // Relative to its root, which the game moves it by. Its world's kept for what's unchanged
            const to_world = if (m[0].inverse() != null) m[0] else Mat4.identity;
            const from_world = to_world.inverse().?;
            if (v.posed_frame != now) place(v, to_world);
            try v.world.resize(gpa, n);
            @memcpy(v.world.items, m);
            for (m) |*each| each.* = each.mul(from_world);
            // Not edited, so nothing written, and nothing to give back
            if (!try v.ask(self.service, now, m)) return;
            for (m, v.world.items) |*each, was| {
                each.* = if (std.meta.eql(each.*, was.mul(from_world))) was else each.mul(to_world);
            }
            try v.game.resize(gpa, n);
            for (v.nodes.items, v.game.items) |node, *g| g.* = node.local;
            try v.wrote.resize(gpa, n);
            for (v.nodes.items, v.bones.items, m, v.wrote.items) |node, b, w, *wrote| {
                if (b.parent >= 0) {
                    if (m[@intCast(b.parent)].inverse()) |inv| node.local = w.mul(inv);
                } else node.local = w;
                wrote.* = node.local;
            }
            var base: Mat4 = .identity;
            root.updateWorlds(&base);
        }

        fn pose(self: *Self, v: *Seen, model: *Model, skin: *Skin) !void {
            try build(v, model, skin);
            const locals = localsOf(skin);
            const n = locals.len;
            if (n == 0 or v.bones.items.len != n) return;
            const now = self.frame();
            v.frame = now;
            const mesh = worldOf(v, model, skin);
            // Where the player's moved it, which its bones are relative to
            var moved_to = mesh;
            const moved = v.id.kind == .character and self.service.place(v.id, &moved_to);
            if (v.posed_frame != now) place(v, moved_to);
            v.game.clearRetainingCapacity();
            try v.matrices.resize(gpa, n);
            const m = v.matrices.items;
            for (v.bones.items, locals, m) |b, l, *out| {
                out.* = if (b.parent >= 0) l.mul(m[@intCast(b.parent)]) else l;
            }
            // Not edited, so nothing written, and nothing to give back
            if (!try v.ask(self.service, now, m)) return;
            // Moved, every joint gets the same change, so the other skins and what's attached follow
            if (moved) if (mesh.inverse()) |undo| {
                const change = moved_to.mul(undo);
                for (m) |*each| each.* = each.mul(change);
            };
            for (skinsOf(model)) |s| if (s) |each| try v.game.appendSlice(gpa, localsOf(each));

            // Back to locals, under each parent's posed one, for skinning
            for (locals, v.bones.items, m) |*l, b, w| {
                if (b.parent >= 0) {
                    const inv = m[@intCast(b.parent)].inverse() orelse continue;
                    l.* = w.mul(inv);
                } else l.* = w;
            }
            placeAttached(v, model, skin, m, mesh);
            var at: usize = 0;
            for (skinsOf(model)) |s| {
                const other = s orelse continue;
                if (other == skin) continue;
                const n_other = localsOf(other).len;
                if (at + n_other > v.links.items.len) break;
                try follow(v, model, other, mesh, v.links.items[at..][0..n_other]);
                at += n_other;
            }
        }

        /// Its skeleton into the scene, at `to_world`, the first time and once it's moved.
        fn place(v: *Seen, to_world: Mat4) void {
            if (v.sent) |was| if (near(was, to_world)) return;
            sdk.scene.setSkeleton(v.id, v.name.get(), to_world, v.bones.items);
            sdk.scene.setFriendly(v.id, v.friendly.get());
            v.sent = to_world;
        }

        /// Within a hair, a tenth of a millimetre, of each other.
        fn near(a: Mat4, b: Mat4) bool {
            for (a.m, b.m) |x, y| if (@abs(x - y) > 1e-4) return false;
            return true;
        }

        /// Another of the model's skins, each joint the posed one's by name, else under its posed parent.
        fn follow(v: *Seen, model: *Model, other: *Skin, mesh: Mat4, links: []const i32) !void {
            const skel = other.skeleton orelse return;
            if (skel.parents == 0) return;
            const locals = localsOf(other);
            const n = locals.len;
            if (n == 0 or links.len != n) return;
            const parents: [*]const i32 = @ptrFromInt(skel.parents);
            // From the posed skin's mesh into this one's
            const into = worldOf(v, model, other).inverse() orelse return;
            try v.followed.resize(gpa, n);
            const out = v.followed.items;
            for (0..n) |j| {
                const p = parents[j];
                const parent: ?Mat4 = if (p >= 0 and p < j) out[@intCast(p)] else null;
                const k = links[j];
                out[j] = if (k >= 0) v.matrices.items[@intCast(k)].mul(mesh).mul(into) else if (parent) |pw| locals[j].mul(pw) else locals[j];
                locals[j] = if (parent) |pw| (if (pw.inverse()) |inv| out[j].mul(inv) else locals[j]) else out[j];
            }
            placeAttached(v, model, other, out, worldOf(v, model, other));
        }

        /// Other models' nodes hanging off the posed joints, put on them as the game does.
        fn placeAttached(v: *const Seen, model: *Model, skin: *Skin, joints: []const Mat4, mesh: Mat4) void {
            const points = pointsOf(model);
            if (v.foreign.items.len != points.len) return;
            for (points, v.foreign.items) |p, foreign| {
                if (!foreign) continue;
                const point = p orelse continue;
                if (point.skin != skin or point.joint >= joints.len) continue;
                const target = point.target orelse continue;
                target.local = point.offset.mul(joints[point.joint]).mul(mesh);
            }
        }

        /// For each joint of the model's other skins, the posed skin's joint of the same name.
        fn link(v: *Seen, model: *Model, posed: *Skin) !void {
            var by_name: std.StringHashMapUnmanaged(i32) = .empty;
            defer by_name.deinit(gpa);
            for (v.bones.items, 0..) |b, k| try by_name.put(gpa, b.name, @intCast(k));
            v.links.clearRetainingCapacity();
            for (skinsOf(model)) |s| {
                const other = s orelse continue;
                if (other == posed) continue;
                const n = localsOf(other).len;
                const skel = other.skeleton orelse {
                    try v.links.appendNTimes(gpa, -1, n);
                    continue;
                };
                if (skel.names == 0) {
                    try v.links.appendNTimes(gpa, -1, n);
                    continue;
                }
                const names: [*]const usize = @ptrFromInt(skel.names);
                for (0..n) |j| try v.links.append(gpa, by_name.get(nameAt(names[j])) orelse -1);
            }
        }

        /// The skin's joints as bones, parents before their children.
        fn skeleton(v: *Seen, skin: *Skin) !void {
            const skel = skin.skeleton orelse return error.NoSkeleton;
            if (skel.names == 0 or skel.parents == 0) return error.NoSkeleton;
            const n = len(skel.joint_count);
            const names: [*]const usize = @ptrFromInt(skel.names);
            const parents: [*]const i32 = @ptrFromInt(skel.parents);
            try v.bones.resize(gpa, n);
            try v.unnamed.resize(gpa, n);
            for (v.bones.items, v.unnamed.items, 0..) |*b, *buf, i| {
                const p = parents[i];
                // Parents come first; one that doesn't is left at the top
                b.parent = if (p >= 0 and p < i) p else -1;
                b.name = nameAt(names[i]);
                // Edits go by name, so ones without get their place
                if (b.name.len == 0) b.name = std.fmt.bufPrint(buf, "#{d}", .{i}) catch unreachable;
            }
        }

        /// The model's nodes, its root, the root's siblings and all under them, parents first, as bones.
        fn walk(v: *Seen, root: *Node) !void {
            v.nodes.clearRetainingCapacity();
            v.bones.clearRetainingCapacity();
            var walking: std.ArrayList(Next) = .empty;
            defer walking.deinit(gpa);
            try walking.append(gpa, .{ .node = root, .parent = -1 });
            while (walking.pop()) |at| {
                const i = v.nodes.items.len;
                try v.nodes.append(gpa, at.node);
                try v.bones.append(gpa, .{ .name = nameAt(at.node.name), .parent = at.parent });
                // Siblings first, so children follow their parent
                if (at.node.sibling) |sib| try walking.append(gpa, .{ .node = sib, .parent = at.parent });
                if (at.node.child) |c| try walking.append(gpa, .{ .node = c, .parent = @intCast(i) });
            }
            try v.unnamed.resize(gpa, v.bones.items.len);
            for (v.bones.items, v.unnamed.items, 0..) |*b, *buf, i| {
                if (b.name.len == 0) b.name = std.fmt.bufPrint(buf, "#{d}", .{i}) catch unreachable;
            }
        }

        /// Once a frame, takes the characters that stopped updating, while others didn't, out of the scene.
        fn sweepOnce(self: *Self) void {
            const now = self.frame();
            if (self.swept.load(.acquire) == now) return;
            self.lock.lock();
            defer self.lock.unlock();
            if (self.swept.load(.acquire) == now) return;
            self.swept.store(now, .release);
            const latest = self.latest.load(.acquire);
            var it = self.seen.iterator();
            while (it.next()) |e| {
                if (latest -| e.value_ptr.*.frame <= stale_after) continue;
                sdk.scene.remove(e.value_ptr.*.id);
                e.value_ptr.*.destroy();
                self.seen.removeByPtr(e.key_ptr);
                it = self.seen.iterator();
            }
            var held = self.held.iterator();
            while (held.next()) |e| {
                if (latest -| e.value_ptr.frame <= stale_after) continue;
                self.held.removeByPtr(e.key_ptr);
                held = self.held.iterator();
            }
            self.retrack();
        }

        /// Whether anything's tracked. Under the lock.
        fn retrack(self: *Self) void {
            self.tracking.store(self.seen.count() > 0 or self.held.count() > 0, .release);
        }

        /// The bone an attach point's on, by name.
        fn boneOf(point: *const G.AttachPoint) []const u8 {
            if (point.skin) |skin| {
                const skel = skin.skeleton orelse return "";
                if (skel.names == 0 or point.joint >= len(skel.joint_count)) return "";
                const names: [*]const usize = @ptrFromInt(skel.names);
                return nameAt(names[point.joint]);
            }
            const node = point.node orelse return "";
            return nameAt(node.name);
        }

        /// Whether `node` is one of the model's own.
        fn owns(model: *Model, node: *Node) bool {
            const root = model.root orelse return false;
            return under(root, node, 0);
        }

        /// Whether `node` is `at`, its siblings after it, or under any of them.
        fn under(at: *Node, node: *Node, depth: usize) bool {
            // Deeper than any real model, in case one's ever looped
            if (depth > 512) return false;
            var n: ?*Node = at;
            while (n) |each| : (n = each.sibling) {
                if (each == node) return true;
                if (each.child) |c| if (under(c, node, depth + 1)) return true;
            }
            return false;
        }

        /// The model's node whose world is `world`.
        fn meshNode(model: *Model, world: usize) ?*Node {
            if (world == 0) return null;
            const root = model.root orelse return null;
            return withWorld(root, world, 0);
        }

        fn withWorld(at: *Node, world: usize, depth: usize) ?*Node {
            if (depth > 512) return null;
            var n: ?*Node = at;
            while (n) |each| : (n = each.sibling) {
                if (each.world == world) return each;
                if (each.child) |c| if (withWorld(c, world, depth + 1)) |found| return found;
            }
            return null;
        }

        /// The mesh's place in the world: its node's locals, up to the top.
        fn worldOf(v: *const Seen, model: *Model, skin: *const Skin) Mat4 {
            for (skinsOf(model), 0..) |s, i| if (s == skin) {
                if (i >= v.meshes.items.len) break;
                const node = v.meshes.items[i] orelse break;
                return worldUp(node);
            };
            return .identity;
        }

        /// A node's world, from its locals up to the top.
        fn worldUp(node: *const Node) Mat4 {
            var m = node.local;
            var at = node.parent;
            while (at) |p| : (at = p.parent) m = m.mul(p.local);
            return m;
        }

        /// A model's fingerprint, to tell another at the same address.
        fn shapeOf(model: *Model) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(std.mem.asBytes(&model.root));
            for (skinsOf(model)) |s| {
                h.update(std.mem.asBytes(&s));
                if (s) |skin| h.update(std.mem.asBytes(&skin.locals));
            }
            h.update(std.mem.asBytes(&model.attaches));
            h.update(std.mem.asBytes(&model.attach_count));
            return h.final();
        }

        fn skinsOf(model: *Model) []const ?*Skin {
            if (model.skins == 0) return &.{};
            const skins: [*]const ?*Skin = @ptrFromInt(model.skins);
            return skins[0..len(model.skin_count)];
        }

        fn pointsOf(model: *Model) []const ?*G.AttachPoint {
            if (model.attaches == 0) return &.{};
            const points: [*]const ?*G.AttachPoint = @ptrFromInt(model.attaches);
            return points[0..len(model.attach_count)];
        }

        /// The model's skin with the most joints, its body's, which posing shows.
        fn skinOf(model: *Model) ?*Skin {
            var best: ?*Skin = null;
            var most: u32 = 0;
            for (skinsOf(model)) |s| {
                const skin = s orelse continue;
                const skel = skin.skeleton orelse continue;
                if (skin.locals == 0 or len(skel.joint_count) <= most) continue;
                most = len(skel.joint_count);
                best = skin;
            }
            return best;
        }

        fn localsOf(skin: *Skin) []Mat4 {
            const skel = skin.skeleton orelse return &.{};
            if (skin.locals == 0) return &.{};
            const p: [*]Mat4 = @ptrFromInt(skin.locals);
            return p[0..len(skel.joint_count)];
        }

        /// Its object's, like C_CHR000.
        fn objectName(chara: *const Chara) []const u8 {
            return std.mem.span(@as([*:0]const u8, @ptrCast(&chara.name)));
        }

        /// t_name's, like Rean.
        fn fromTable(chrid: i16) ?[]const u8 {
            if (chrid == -1) return null;
            const game = (G.Game.instance() catch return null) orelse return null;
            const table = game.names orelse return null;
            if (table.rows == 0) return null;
            const rows: [*]const G.NameRow = @ptrFromInt(table.rows);
            for (rows[0..len(table.count)]) |r| if (r.chrid == chrid) {
                const name = nameAt(r.name);
                return if (name.len > 0) name else null;
            };
            return null;
        }

        /// A Phyre array's count, without the flag some games keep in its top bit.
        fn len(n: u32) u32 {
            return n & 0x7fffffff;
        }

        fn nameAt(tagged: usize) []const u8 {
            const p = tagged & ~@as(usize, 1);
            if (p == 0) return "";
            return std.mem.span(@as([*:0]const u8, @ptrFromInt(p)));
        }
    };
}
