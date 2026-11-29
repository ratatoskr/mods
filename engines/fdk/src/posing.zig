//! Hands each character's skeleton to posing, once the game's animated it and run its IK, but before
//! the models attached to it are placed. Characters are the models with a listener, which props
//! haven't got. They're named from the name table, by the character whose model it is, else after
//! their model, like `chr0002_c04`.
//!
//! What's attached to a character, like a weapon, is a model of its own, which the game places on the
//! character's bone right after the character's posed. Where a game's schema says how, each is in the
//! scene too, hanging off that bone, and posed as its own update runs.
//!
//! While Wraith's paused the game's update doesn't run, so nothing hands them over. Then the
//! characters from the last update are posed from here each frame, from their bones as the game
//! last gave them, before any edits, so edits never build up. After each, what's attached is put on
//! the posed bones, by the game where it has a function for it, else by moving it as rigidly as it's
//! attached from where the game last put it, and that's posed in turn. For any game's types, `G`,
//! and its `speed.Speed`.
//!
//! Where the game's update still runs while paused, like Ys X's, its dynamic bones would still swing,
//! so characters are held on their bones as the pause found them, posing open or not, and what's
//! attached follows them by hand.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;
const names = @import("names.zig");

const Mat4 = sdk.math.Mat4;
const log = sdk.log.scoped(.fdk);

/// A couple of hundred nodes fit on the stack, and bigger ones go on the heap.
const stack_bytes = 64 * 1024;
const gpa = std.heap.smp_allocator;
/// Characters it remembers before forgetting ones the game's stopped updating.
const seen_room = 256;
/// Deeper than any real chain of attachments, in case one's attached to itself.
const max_depth = 8;

pub fn Posing(comptime G: type, comptime Speed: type) type {
    if (!@hasDecl(G, "ModelInstance")) return struct {
        speed: *const Speed = undefined,
        pub fn start(_: *@This()) !void {
            return error.NotKnownForThisGame;
        }
        pub fn stop(_: *@This()) void {}
        pub fn whilePaused(_: *@This()) void {}
    };
    return struct {
        const Self = @This();
        const ModelInstance = G.ModelInstance;
        const DagNode = G.DagNode;
        /// The game's characters are known, for their names. Else they're named after their models
        const has_chara = @hasDecl(G, "Chara");
        const Chara = if (has_chara) G.Chara else opaque {};
        const UpdateHook = if (has_chara) sdk.hooks.FnHook(Chara.Fns.onModelUpdate) else void;
        const Modifiers = ModelInstance.Fns.updateModifiers;
        const ModifiersHook = sdk.hooks.FnHook(Modifiers);
        /// The game says what's attached to a model, and where
        const has_attachments = @hasDecl(G, "Attachment") and @hasField(ModelInstance, "attachments");
        /// The game places what's attached in a function of its own, which can be called while paused.
        /// Sky's does it inline, so there it's followed by hand.
        const has_place = has_attachments and @hasDecl(G.Attachment, "place");
        /// Placing can leave out the attached model's modifiers, like Kai's. Kuro's always runs
        /// them, so posing it happens from `updateModifiers`, as when the game runs.
        const places_without_modifiers = has_place and @typeInfo(G.Attachment.Fns.place).@"fn".param_types.len == 5;
        /// What's attached is moved with its bone by hand while paused, so it's kept as last put
        const by_hand = has_attachments and !has_place;

        /// A model attached to another's bone: which, as its entity, and the bone, by name.
        const Attached = struct {
            parent: sdk.scene.Id,
            bone_buf: [96]u8 = undefined,
            bone_len: u8 = 0,
            /// The bone's node, as an address
            bone_node: usize,
            /// `Speed.updates` when its parent was last posed
            update: u32,

            fn bone(a: *const Attached) []const u8 {
                return a.bone_buf[0..a.bone_len];
            }
        };

        /// How a model's bones are got: from the game's update, from the last one while paused, just
        /// placed by the game while paused, or while paused, moved with the bone they're attached to,
        /// or kept from the pause on, where the game's update still runs.
        const From = union(enum) { update, paused: *Seen, placed, follows, kept };

        /// What's attached, as the game last put it, for following its bone by hand while paused:
        /// its bones before any edits, and where the bone was then.
        const Held = struct { base: []Mat4, bone: Mat4 };

        const Seen = struct {
            chara: ?*Chara,
            /// `Speed.updates` when the game last updated it
            update: u32,
            /// Its bones as the game last gave them, before posing, kept while posing's open
            base: ?[]Mat4 = null,
            /// `update` when `base` was taken, so it's known to be the latest
            base_update: u32 = 0,
        };

        service: W.Posing = undefined,
        speed: *const Speed = undefined,
        /// Each character model the game's updated, by its address. Under `lock`, since models
        /// update on worker threads at once.
        seen: std.AutoHashMapUnmanaged(usize, Seen) = .empty,
        lock: sdk.sync.RwLock = .{},
        /// Null if it couldn't hook it, and then there are just no names from the table
        update: ?UpdateHook = null,
        modifiers: ModifiersHook = undefined,
        /// What's attached to the models posed, by the attached model's address. Under `attached_lock`.
        attached: std.AutoHashMapUnmanaged(usize, Attached) = .empty,
        attached_lock: sdk.sync.RwLock = .{},
        /// What's attached, as last put, where there's no placing to call. Under `attached_lock`.
        held: std.AutoHashMapUnmanaged(usize, Held) = .empty,
        /// The game's placing of attachments was found, so it can be done while paused
        can_place: bool = false,

        /// The character whose model this thread is updating. Models update on worker threads, and
        /// run their modifiers straight after the character's told.
        threadlocal var updating: ?*Chara = null;
        /// While paused, how deep in attachments this thread's placing, for a game whose placing
        /// runs the attached model's modifiers, which then pose it.
        threadlocal var placing: ?usize = null;

        pub fn start(self: *Self) !void {
            self.service = (sdk.wraith.root() orelse return error.PosingMissing).posing();
            if (has_chara) self.update = hookUpdate(self) catch |err| blk: {
                log.warn("Characters are named after their models, since there's no onModelUpdate: {t}", .{err});
                break :blk null;
            };
            self.modifiers = try sdk.hooks.createFnWith(Modifiers, try ModelInstance.addresses.updateModifiers(), updateModifiers, self, .{ .enabled = true });
            if (has_place) {
                self.can_place = if (G.Attachment.addresses.place()) |_| true else |err| blk: {
                    log.warn("What's attached doesn't follow a pose while paused, since there's no Attachment.place: {t}", .{err});
                    break :blk false;
                };
            }
        }

        pub fn stop(self: *Self) void {
            self.lock.lock();
            defer self.lock.unlock();
            var it = self.seen.valueIterator();
            while (it.next()) |s| if (s.base) |b| gpa.free(b);
            self.seen.deinit(gpa);
            self.seen = .empty;
            self.attached_lock.lock();
            defer self.attached_lock.unlock();
            self.attached.deinit(gpa);
            self.attached = .empty;
            var held = self.held.valueIterator();
            while (held.next()) |h| gpa.free(h.base);
            self.held.deinit(gpa);
            self.held = .empty;
        }

        fn hookUpdate(self: *Self) !UpdateHook {
            return sdk.hooks.createFnWith(Chara.Fns.onModelUpdate, try Chara.addresses.onModelUpdate(), if (told_model) onModelUpdateOf else onModelUpdate, self, .{ .enabled = true });
        }

        /// Ys X's is told the model too
        const told_model = has_chara and @typeInfo(Chara.Fns.onModelUpdate).@"fn".param_types.len == 3;

        fn onModelUpdate(_: *Self, hook: UpdateHook, chara: *Chara, dt: f32) void {
            updating = chara;
            hook.original()(chara, dt);
        }

        fn onModelUpdateOf(_: *Self, hook: UpdateHook, chara: *Chara, dt: f32, model: ?*ModelInstance) void {
            updating = chara;
            hook.original()(chara, dt, model);
        }

        /// After IK and dynamic bones, so they don't undo the pose, and before attached models follow it.
        fn updateModifiers(self: *Self, hook: ModifiersHook, model: *ModelInstance, dt: f32, context: usize, step: ?*f32) void {
            hook.original()(model, dt, context, step);
            const chara = updating;
            updating = null;
            // A sub-step that skips the dynamic bones, like hair, which a later one this frame runs
            if (step) |s| if (s.* < 0) return;
            // Only seen while paused where the game's update still runs, or it's placing
            const paused = self.speed.paused();
            if (model.listener == 0) {
                // Props aren't posed, but what's attached to a character is
                const on = self.attachedTo(model) orelse return;
                if (!self.service.active() and !paused) {
                    // Kept anyway, so it follows its bone if Wraith pauses before posing's opened
                    if (by_hand) {
                        self.snapshot(model, on);
                        self.noteAttached(model, sdk.scene.object(@intFromPtr(model)));
                    }
                    return;
                }
                // Placed while paused, its bones are fresh from the posed one
                if (placing) |depth| self.pose(model, null, .placed, on, depth) else self.pose(model, null, .update, on, 0);
                return;
            }
            const own = if (!has_chara) null else if (chara) |c| (if (c.model == model) c else null) else null;
            if (paused) return self.pose(model, own, .kept, null, 0);
            if (self.service.active()) return self.pose(model, own, .update, null, 0);
            self.remember(model, own, null);
            // What's attached is followed by hand, so it's noted for if Wraith pauses before posing's opened
            if (by_hand) self.noteAttached(model, sdk.scene.character(@intFromPtr(model)));
        }

        /// What `model`'s attached to, if its parent's been posed lately.
        fn attachedTo(self: *Self, model: *ModelInstance) ?Attached {
            if (!has_attachments) return null;
            self.attached_lock.lock();
            defer self.attached_lock.unlock();
            const a = self.attached.get(@intFromPtr(model)) orelse return null;
            // Paused, the count stands still, so it's still fresh
            if (self.speed.updates.load(.acquire) -% a.update > 2) return null;
            return a;
        }

        /// That the game updated it, and with `input`, the bones it gave posing.
        fn remember(self: *Self, model: *ModelInstance, chara: ?*Chara, input: ?[]const Mat4) void {
            const now = self.speed.updates.load(.acquire);
            self.lock.lock();
            defer self.lock.unlock();
            if (self.seen.count() >= seen_room) self.forget(now);
            const got = self.seen.getOrPut(gpa, @intFromPtr(model)) catch return;
            if (!got.found_existing) got.value_ptr.* = .{ .chara = chara, .update = now };
            const s = got.value_ptr;
            s.chara = chara;
            s.update = now;
            const in = input orelse return;
            if (s.base) |b| if (b.len != in.len) {
                gpa.free(b);
                s.base = null;
            };
            if (s.base == null) s.base = gpa.alloc(Mat4, in.len) catch return;
            @memcpy(s.base.?, in);
            s.base_update = now;
        }

        /// While paused where the game's update still runs: `matrices` as the pause found them, kept
        /// from its first frame, or from the update before where posing was open.
        fn keep(self: *Self, model: *ModelInstance, chara: ?*Chara, matrices: []Mat4) void {
            const now = self.speed.updates.load(.acquire);
            self.lock.lock();
            defer self.lock.unlock();
            if (self.seen.count() >= seen_room) self.forget(now);
            const got = self.seen.getOrPut(gpa, @intFromPtr(model)) catch return;
            if (!got.found_existing) got.value_ptr.* = .{ .chara = chara, .update = now };
            const s = got.value_ptr;
            const was = s.update;
            s.chara = chara;
            s.update = now;
            if (s.base) |b| {
                if (b.len == matrices.len and s.base_update == was) {
                    @memcpy(matrices, b);
                    s.base_update = now;
                    return;
                }
                gpa.free(b);
            }
            s.base = gpa.dupe(Mat4, matrices) catch null;
            s.base_update = now;
        }

        /// The ones the game hasn't updated lately, which may be gone. Under `lock`.
        fn forget(self: *Self, now: u32) void {
            var it = self.seen.iterator();
            while (it.next()) |e| {
                if (now -% e.value_ptr.update < 2) continue;
                if (e.value_ptr.base) |b| gpa.free(b);
                self.seen.removeByPtr(e.key_ptr);
                // Removing moves entries about, so start over
                it = self.seen.iterator();
            }
        }

        /// While paused, in place of the game's update: poses the characters from the last update,
        /// from their bones as the pause found them. Game thread.
        pub fn whilePaused(self: *Self) void {
            if (!self.service.active()) return;
            const last = self.speed.updates.load(.acquire);
            self.lock.lock();
            defer self.lock.unlock();
            var it = self.seen.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.update != last) continue;
                const model: *ModelInstance = @ptrFromInt(e.key_ptr.*);
                self.pose(model, e.value_ptr.chara, .{ .paused = e.value_ptr }, null, 0);
            }
        }

        /// Hands the model's skeleton to posing and writes back what it gives, as a character, or
        /// with `on`, as what it's attached to. Its bones are as `from` says. Then while the game's
        /// update isn't running, places what's attached to it, and poses that too.
        fn pose(self: *Self, model: *ModelInstance, chara: ?*Chara, from: From, on: ?Attached, depth: usize) void {
            const root = model.root orelse return;

            // Models update on worker threads at once, so each call has its own
            var stack: [stack_bytes]u8 align(16) = undefined;
            var first: std.heap.BufferFirstAllocator = .init(&stack, gpa);
            const a = first.allocator();
            var tree: Tree = .{};
            defer tree.deinit(a);
            tree.walk(a, root) catch return;
            const nodes = tree.nodes.items;
            const bones = tree.bones.items;
            const matrices = a.alloc(Mat4, nodes.len) catch return;
            defer a.free(matrices);
            const unnamed = a.alloc([12]u8, nodes.len) catch return;
            defer a.free(unnamed);
            for (nodes, bones, unnamed, matrices, 0..) |n, *b, *buf, *m, i| {
                // Edits go by name, so ones without get their place
                if (b.name.len == 0) b.name = std.fmt.bufPrint(buf, "#{d}", .{i}) catch unreachable;
                m.* = if (worldOf(n)) |w| w.* else .identity;
            }
            switch (from) {
                .paused => |s| {
                    // Unless posing was open for the last update, the bones now have no edits in
                    const fresh = if (s.base) |b| s.base_update == s.update and b.len == nodes.len else false;
                    if (fresh) @memcpy(matrices, s.base.?) else {
                        if (s.base) |b| gpa.free(b);
                        s.base = gpa.dupe(Mat4, matrices) catch return;
                        s.base_update = s.update;
                    }
                },
                // What's attached is placed afresh by the game, unless it's followed by hand: kept
                // as put, or where the game still runs while paused, followed so it doesn't swing
                .update => if (on) |att| {
                    if (by_hand) {
                        if (!self.speed.paused()) self.hold(model, matrices, att) else if (!self.follow(model, matrices, att)) return;
                    }
                } else self.remember(model, chara, matrices),
                .placed => {},
                .follows => if (!self.follow(model, matrices, on.?)) return,
                .kept => self.keep(model, chara, matrices),
            }
            // Held while paused with posing closed, so only written back
            const live = self.service.active();
            const model_name = nameOf(root);
            const from_table = if (has_chara) (if (chara) |c| names.nameOf(G, c.chrid) else null) else null;
            const name = from_table orelse if (model_name.len > 0) model_name else "?";
            const id = if (on != null) sdk.scene.object(@intFromPtr(model)) else sdk.scene.character(@intFromPtr(model));
            if (live) {
                sdk.scene.setSkeleton(id, name, .identity, bones);
                if (on) |att| sdk.scene.setAttached(id, att.parent, att.bone());
                self.service.pose(id, &matrices[0]);
            }
            for (nodes, matrices) |n, m| if (worldOf(n)) |w| {
                w.* = m;
            };
            // Where the game still runs, what's attached follows from its own update, after the game's put it
            if (has_attachments) self.attach(model, id, nodes, bones, from != .update and from != .kept, depth);
        }

        /// Notes what's attached to `model`, now it's posed, and while paused, has the game place each
        /// on the posed bones and poses it.
        fn attach(self: *Self, model: *ModelInstance, id: sdk.scene.Id, nodes: []const *DagNode, bones: []const sdk.scene.Bone, paused: bool, depth: usize) void {
            const now = self.speed.updates.load(.acquire);
            for (attachmentsOf(model)) |at| {
                const item = at orelse continue;
                const child = item.model orelse continue;
                const bone = item.bone orelse continue;
                const b = std.mem.indexOfScalar(*DagNode, nodes, bone) orelse continue;
                var a: Attached = .{ .parent = id, .bone_node = @intFromPtr(bone), .update = now };
                const name = bones[b].name;
                a.bone_len = @intCast(@min(name.len, a.bone_buf.len));
                @memcpy(a.bone_buf[0..a.bone_len], name[0..a.bone_len]);
                {
                    self.attached_lock.lock();
                    defer self.attached_lock.unlock();
                    if (self.attached.count() >= seen_room) self.forgetAttached(now);
                    self.attached.put(gpa, @intFromPtr(child), a) catch {};
                }
                if (!paused or depth >= max_depth) continue;
                if (comptime !has_place) {
                    self.pose(child, null, .follows, a, depth + 1);
                } else if (!self.can_place) {
                    continue;
                } else if (places_without_modifiers) {
                    // Its bones from the posed bone, without its modifiers, so nothing moves on its own
                    item.place(0, 0, 0, false);
                    self.pose(child, null, .placed, a, depth + 1);
                } else {
                    // Its modifiers run too, by no time at all, and pose it as they finish
                    const outer = placing;
                    placing = depth + 1;
                    defer placing = outer;
                    item.place(0, 0, 0);
                }
            }
        }

        /// Keeps an attached model's bones as the game just put them, without posing it.
        fn snapshot(self: *Self, model: *ModelInstance, on: Attached) void {
            const root = model.root orelse return;
            var stack: [stack_bytes]u8 align(16) = undefined;
            var first: std.heap.BufferFirstAllocator = .init(&stack, gpa);
            const a = first.allocator();
            var tree: Tree = .{};
            defer tree.deinit(a);
            tree.walk(a, root) catch return;
            const matrices = a.alloc(Mat4, tree.nodes.items.len) catch return;
            defer a.free(matrices);
            for (tree.nodes.items, matrices) |n, *m| m.* = if (worldOf(n)) |w| w.* else .identity;
            self.hold(model, matrices, on);
        }

        /// Keeps `base`, an attached model's bones as the game just put them, and where its bone was.
        fn hold(self: *Self, model: *ModelInstance, base: []const Mat4, on: Attached) void {
            const bone: *DagNode = @ptrFromInt(on.bone_node);
            const at = (worldOf(bone) orelse return).*;
            self.attached_lock.lock();
            defer self.attached_lock.unlock();
            const got = self.held.getOrPut(gpa, @intFromPtr(model)) catch return;
            const fits = got.found_existing and got.value_ptr.base.len == base.len;
            if (got.found_existing and !fits) gpa.free(got.value_ptr.base);
            if (!fits) got.value_ptr.base = gpa.alloc(Mat4, base.len) catch {
                self.held.removeByPtr(got.key_ptr);
                return;
            };
            @memcpy(got.value_ptr.base, base);
            got.value_ptr.bone = at;
        }

        /// `matrices` as the attached model was last put, moved rigidly with its bone from where it
        /// was then to where it's posed now. False if it wasn't kept, or has changed since.
        fn follow(self: *Self, model: *ModelInstance, matrices: []Mat4, on: Attached) bool {
            const bone: *DagNode = @ptrFromInt(on.bone_node);
            const now = (worldOf(bone) orelse return false).*;
            self.attached_lock.lock();
            defer self.attached_lock.unlock();
            const h = self.held.get(@intFromPtr(model)) orelse return false;
            if (h.base.len != matrices.len) return false;
            // Row vectors: each bone's place on the attached bone, put back on where it is now
            const undo = h.bone.inverse() orelse return false;
            const change = undo.mul(now);
            for (matrices, h.base) |*m, b| m.* = b.mul(change);
            return true;
        }

        /// Notes what's attached to `model`, `id` in the scene, while it isn't posed, by its bone's node
        /// alone, which posing names once it's opened.
        fn noteAttached(self: *Self, model: *ModelInstance, id: sdk.scene.Id) void {
            const now = self.speed.updates.load(.acquire);
            self.attached_lock.lock();
            defer self.attached_lock.unlock();
            for (attachmentsOf(model)) |at| {
                const item = at orelse continue;
                const child = item.model orelse continue;
                const bone = item.bone orelse continue;
                if (self.attached.count() >= seen_room) self.forgetAttached(now);
                self.attached.put(gpa, @intFromPtr(child), .{ .parent = id, .bone_node = @intFromPtr(bone), .update = now }) catch {};
            }
        }

        /// What's attached to `model`, some empty.
        fn attachmentsOf(model: *ModelInstance) []const ?*G.Attachment {
            if (model.attachments == 0) return &.{};
            const list: [*]const ?*G.Attachment = @ptrFromInt(model.attachments);
            return list[0..model.attachment_count];
        }

        /// The ones whose parent hasn't been posed lately. Under `attached_lock`.
        fn forgetAttached(self: *Self, now: u32) void {
            var it = self.attached.iterator();
            while (it.next()) |e| {
                if (now -% e.value_ptr.update < 2) continue;
                if (self.held.fetchRemove(e.key_ptr.*)) |kv| gpa.free(kv.value.base);
                self.attached.removeByPtr(e.key_ptr);
                it = self.attached.iterator();
            }
        }

        /// Sky 2nd keeps it apart from the node, which might not have one.
        fn worldOf(n: *DagNode) ?*Mat4 {
            if (comptime @hasField(DagNode, "world")) return &n.world;
            const t = n.transform orelse return null;
            return &t.world;
        }

        /// Sky 2nd's is a string, the others' are kept in the node.
        fn nameOf(n: *const DagNode) []const u8 {
            if (comptime @typeInfo(@TypeOf(n.name)) == .optional) return if (n.name) |text| std.mem.span(text) else "";
            return std.mem.sliceTo(&n.name, 0);
        }

        /// A model's nodes, parents before their children, and each as a bone.
        const Tree = struct {
            nodes: std.ArrayList(*DagNode) = .empty,
            bones: std.ArrayList(sdk.scene.Bone) = .empty,

            fn deinit(t: *Tree, a: std.mem.Allocator) void {
                t.bones.deinit(a);
                t.nodes.deinit(a);
            }

            /// The tree under `root` depth first, so parents come before their children.
            fn walk(t: *Tree, a: std.mem.Allocator, root: *DagNode) !void {
                const Next = struct { node: *DagNode, parent: i32 };
                var stack: std.ArrayList(Next) = .empty;
                defer stack.deinit(a);
                try stack.append(a, .{ .node = root, .parent = -1 });
                while (stack.pop()) |at| {
                    const i = t.nodes.items.len;
                    try t.nodes.append(a, at.node);
                    try t.bones.append(a, .{ .name = nameOf(at.node), .parent = at.parent });
                    // The root's siblings are other things in the scene. Siblings go on first so the
                    // children come straight after their parent
                    if (at.node != root) if (at.node.sibling) |s| try stack.append(a, .{ .node = s, .parent = at.parent });
                    if (at.node.child) |c| try stack.append(a, .{ .node = c, .parent = @intCast(i) });
                }
            }
        };
    };
}
