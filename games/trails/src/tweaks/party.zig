//! The Party window: each route's members in order, who leads, attacks, supports or waits in
//! reserve, and their flags. The game thread copies the shown party out each tick while it's open
//! and the window draws from that.
//! Changes go back to the game thread, where Party's own methods make them, and the field puts the
//! new party out on its next update. Kuro2 has some of those inlined in its scripts, so it does the
//! same as they do. The Ed8 games have one lineup in the save instead, with no flags, changed through
//! the save's own join and leave, and what their scripts do after.

const std = @import("std");
const sdk = @import("wraith_sdk");
const common = @import("common.zig");

const ui = sdk.ui;
const log = sdk.log.scoped(.trails);
const gpa = std.heap.smp_allocator;
const no_one = 0xFFFF;
const gold: ui.Color = .{ 1, 0.8, 0.3, 1 };
const cyan: ui.Color = .{ 0.4, 0.85, 1, 1 };

/// For game `G`'s types.
pub fn Party(comptime G: type) type {
    return struct {
        const Self = @This();
        const schema = G;

        const FieldManager = schema.FieldManager;
        const GameStateManager = schema.GameStateManager;
        const Flags = schema.PartyFlags;

        /// The Ed8 games' one lineup, in the save
        const reverie = G.has(.GameStateManager, .lineup);
        const party_count = if (reverie) 1 else FieldManager.party_count;
        const party_state = if (G.has(.FieldState, .party)) G.FieldState.party else 0;
        /// Kuro has no attackers, support or reserve, so no front count or locks to go with it
        const has_front = !reverie and G.has(.Party, .front);
        /// Attackers, support and reserve, though the Ed8 games' count of them can't be changed
        const shows_front = has_front or reverie;
        /// Kuro's slots are inside its party
        const max_slots = 64;
        /// Far past any real party, so a count read from the game that's garbage can't run off the end
        const max_members = 64;
        /// Everyone the game has a slot for, so the view always has room
        const max_roster = if (reverie) 64 else @typeInfo(@FieldType(GameStateManager, "roster")).array.len;
        /// Attack, the rest of the lineup supports
        const fighters = 4;
        const drag_kind = "trails_party_member";

        const Member = struct {
            chrid: u32,
            flags: Flags,
        };

        /// What the window draws, copied out on the game thread.
        const View = struct {
            ready: bool = false,
            playing: u32 = 0,
            route: u32 = 0,
            members: [max_members]Member = undefined,
            count: u32 = 0,
            leader: u32 = 0,
            front: u32 = 0,
            /// The Ed8 games', who's controlled, which needn't be the leader. `no_one` if they aren't in it
            active: u32 = no_one,
            /// Each route's leader, to tell them apart. `no_one` for an empty one
            leaders: [party_count]u32 = @splat(no_one),
            roster: [max_roster]u32 = undefined,
            roster_count: u32 = 0,

            fn shown(self: *const View) []const Member {
                return self.members[0..self.count];
            }

            fn has(self: *const View, chrid: u32) bool {
                for (self.shown()) |m| if (m.chrid == chrid) return true;
                return false;
            }
        };

        const Change = struct {
            route: u32,
            what: union(enum) {
                add: u32,
                remove: u32,
                swap: [2]u32,
                /// Adds the first if they're not in it, then trades places with the second
                swap_in: [2]u32,
                leader: u32,
                /// The Ed8 games', who to control
                active: u32,
                front: u32,
                flags: struct { who: u32, flags: Flags },
            },
        };

        /// A flag's checkbox in the window.
        const FlagInfo = struct {
            field: []const u8,
            label: [:0]const u8,
            tip: []const u8,
        };

        const flag_infos = present(&.{
            .{ .field = "equip_locked", .label = "Equipment locked", .tip = "Their equipment can't be changed" },
            .{ .field = "off_hud", .label = "Not on screen", .tip = "Left out of the party shown on screen" },
        });

        /// Bits nobody's worked out yet, shown raw.
        const unknown_infos = present(&.{
            .{ .field = "unknown_4", .label = "0x4", .tip = "A script command clears it with 0x100" },
            .{ .field = "unknown_10", .label = "0x10", .tip = "A script command sets it, but nothing in the party reads it" },
            .{ .field = "unknown_20", .label = "0x20", .tip = "A script command sets and clears it" },
            .{ .field = "unknown_100", .label = "0x100", .tip = "Not known" },
            .{ .field = "unknown_200", .label = "0x200", .tip = "Not seen used" },
            .{ .field = "unknown_400", .label = "0x400", .tip = "Checked with Equipment locked before the party menu swaps them" },
        });

        /// The ones this game's flags have, since the schema leaves out what a game doesn't use.
        fn present(comptime all: []const FlagInfo) []const FlagInfo {
            comptime {
                var kept: [all.len]FlagInfo = undefined;
                var n = 0;
                for (all) |f| if (@hasField(Flags, f.field)) {
                    kept[n] = f;
                    n += 1;
                };
                const out = kept[0..n].*;
                return &out;
            }
        }

        const join_names = [_][:0]const u8{ "Normal", "Guest", "Extra" };
        const lock_names = [_][:0]const u8{ "Not locked", "Locked to reserve", "Locked in the lineup" };

        const Choice = struct { value: f64, label: []const u8 };

        // The window
        window: ui.Window = .{ .title = "Party##trails", .size = .{ 340, 460 }, .min_size = .{ 280, 260 } },
        ctx: *sdk.Context = undefined,
        tick_sub: ?sdk.threads.Subscription = null,
        lock: sdk.sync.RwLock = .{},
        /// Under `lock`
        view: View = .{},
        /// Under `lock`. What the window's asked for since the last tick
        pending: std.ArrayList(Change) = .empty,
        /// Under `lock`. The route the window shows, or `no_one` for the one that's playing
        route: u32 = no_one,
        /// Render thread only
        picked: u32 = no_one,
        /// Who the Add picker's on, render thread only
        adding: f64 = no_one,

        pub fn start(self: *Self, ctx: *sdk.Context) !void {
            // Calling one that wasn't found panics, so go without the window instead
            const needed = if (reverie) .{ GameStateManager, G.FieldMap } else .{ schema.Party, FieldManager };
            inline for (needed) |T| if (comptime @hasDecl(T, "addresses")) {
                inline for (comptime std.meta.declarations(T.addresses)) |name| {
                    _ = @field(T.addresses, name)() catch |err| {
                        log.err("No Party window, since {s} wasn't found: {t}", .{ name, err });
                        return err;
                    };
                }
            };
            self.ctx = ctx;
            try ctx.addWindow(self);
            try ctx.hubButton("Party", "user", &self.window.open);
            self.tick_sub = try sdk.threads.onTick(self, tick);
        }

        /// Waits for a tick in flight.
        pub fn stop(self: *Self) void {
            if (self.tick_sub) |s| s.unsubscribe();
            self.tick_sub = null;
            self.pending.deinit(gpa);
            self.pending = .empty;
        }

        // The game thread

        fn tick(self: *Self) void {
            var wanted: u32 = no_one;
            // Taken whole, so the window can ask for more meanwhile
            var changes = blk: {
                self.lock.lock();
                defer self.lock.unlock();
                wanted = self.route;
                const taken = self.pending;
                self.pending = .empty;
                break :blk taken;
            };
            defer changes.deinit(gpa);
            if (comptime reverie) return self.tickLineup(changes.items);
            const field = (FieldManager.instance() catch null) orelse return self.publish(.{});
            const parties: [*]schema.Party = @ptrCast(field.parties orelse return self.publish(.{}));
            var refresh = false;
            for (changes.items) |c| {
                if (c.route >= party_count) continue;
                if (!apply(&parties[c.route], c)) log.warn("The game wouldn't change the party ({t})", .{c.what});
                if (c.route == field.current_party) refresh = true;
            }
            if (refresh) applyLater(field);
            if (!self.window.open) return;

            var v: View = .{ .ready = true, .playing = field.current_party };
            v.route = if (wanted < party_count) wanted else field.current_party;
            if (v.route >= party_count) return self.publish(.{});
            for (0..party_count) |i| {
                const p = &parties[i];
                const slots = slotsOf(p);
                if (slots.len > 0) v.leaders[i] = slots[@min(p.leader, slots.len - 1)].chrid;
            }
            const party = &parties[v.route];
            const slots = slotsOf(party);
            v.count = @intCast(@min(slots.len, max_members));
            for (slots[0..v.count], v.members[0..v.count]) |s, *m| m.* = .{ .chrid = s.chrid, .flags = s.flags };
            v.leader = party.leader;
            v.front = if (has_front) party.front else 0;
            if (GameStateManager.instance() catch null) |manager| {
                for (&manager.roster) |*s| {
                    if (s.id == 0 or s.id >= no_one or v.roster_count == max_roster) continue;
                    const seen = std.mem.findScalar(u32, v.roster[0..v.roster_count], s.id) != null;
                    if (!seen) {
                        v.roster[v.roster_count] = s.id;
                        v.roster_count += 1;
                    }
                }
            }
            self.publish(v);
        }

        fn publish(self: *Self, v: View) void {
            self.lock.lock();
            defer self.lock.unlock();
            self.view = v;
        }

        fn slotsOf(party: *schema.Party) []schema.PartySlot {
            const slots: [*]schema.PartySlot = @ptrCast(party.slots orelse return &.{});
            return slots[0..@min(party.count, max_members)];
        }

        fn apply(party: *schema.Party, c: Change) bool {
            return switch (c.what) {
                .add => |who| add(party, who),
                .remove => |who| remove(party, who),
                .swap => |pair| swap(party, pair[0], pair[1]),
                .swap_in => |pair| blk: {
                    if (indexIn(slotsOf(party), pair[0]) == null and !add(party, pair[0])) break :blk false;
                    break :blk swap(party, pair[0], pair[1]);
                },
                .leader => |who| blk: {
                    setLeader(party, who);
                    break :blk true;
                },
                .front => |count| if (has_front) party.setFrontCount(count) else false,
                .flags => |f| setFlags(party, f.who, f.flags),
                .active => false,
            };
        }

        // The Ed8 games'

        fn tickLineup(self: *Self, changes: []const Change) void {
            const manager = (GameStateManager.instance() catch null) orelse return self.publish(.{});
            for (changes) |c| {
                if (!applyLineup(manager, c)) log.warn("The game wouldn't change the party ({t})", .{c.what});
            }
            if (!self.window.open) return;
            var v: View = .{ .ready = true };
            const ids = lineupIds(&manager.lineup);
            v.count = @intCast(ids.len);
            for (ids, v.members[0..ids.len]) |id, *m| m.* = .{ .chrid = id, .flags = @bitCast(@as(u32, 0)) };
            if (ids.len > 0) v.leaders[0] = ids[0];
            // The leader's whoever's first
            v.leader = 0;
            if (manager.field_map) |field| {
                if (std.mem.findScalar(u16, ids, field.controlled)) |i| v.active = @intCast(i);
            }
            v.front = @intCast(@min(ids.len, fighters + lineupIds(&manager.support).len));
            // Everyone with a flag, those who've joined in any route's flags first. The rest haven't yet,
            // but can still be added. Reverie's tables follow on from the first
            // Cs1's join marks nobody, so its list is everyone in order
            const flagged = G.has(.GameStateManager, .chr_flags);
            const count = if (flagged) @min(max_roster, GameStateManager.flag_count) else max_roster;
            for ([_]bool{ true, false }) |want| {
                for (0..count) |id| {
                    var flags: u32 = 0;
                    if (comptime flagged) {
                        const f: [*]const u32 = &manager.chr_flags;
                        for (0..GameStateManager.flag_tables) |t| flags |= f[t * GameStateManager.flag_count + id];
                    }
                    if ((!flagged or flags & GameStateManager.joined != 0) != want) continue;
                    v.roster[v.roster_count] = @intCast(id);
                    v.roster_count += 1;
                }
            }
            self.publish(v);
        }

        fn applyLineup(manager: *GameStateManager, c: Change) bool {
            const ids = lineupIds(&manager.lineup);
            switch (c.what) {
                .add => |who| {
                    if (who >= no_one or std.mem.findScalar(u16, ids, @intCast(who)) != null) return false;
                    joinField(manager, @intCast(who));
                },
                .remove => |who| {
                    const id = std.math.cast(u16, who) orelse return false;
                    // The field gets lost if who it's controlling leaves, so hand it to another attacker first
                    if (manager.field_map) |field| if (field.controlled == id) {
                        const next = for (ids[0..@min(ids.len, fighters)]) |other| {
                            if (other != id) break other;
                        } else return false;
                        field.setControlled(next);
                    };
                    manager.leaveParty(id);
                },
                .swap => |pair| return swapLineup(manager, pair[0], pair[1]),
                .swap_in => |pair| {
                    if (pair[0] >= no_one) return false;
                    if (std.mem.findScalar(u16, ids, @intCast(pair[0])) == null) joinField(manager, @intCast(pair[0]));
                    return swapLineup(manager, pair[0], pair[1]);
                },
                .leader => |who| return ids.len > 0 and swapLineup(manager, who, ids[0]),
                // One of the attackers
                .active => |who| {
                    const id = std.math.cast(u16, who) orelse return false;
                    const i = std.mem.findScalar(u16, ids, id) orelse return false;
                    if (i >= fighters) return false;
                    (manager.field_map orelse return false).setControlled(id);
                },
                .front, .flags => return false,
            }
            return true;
        }

        /// Then onto the field, which Cs4's and Cs2's join leave to their caller, like their scripts do.
        /// Cs2's leaves support too: past the 4 attacking, they join it.
        fn joinField(manager: *GameStateManager, who: u16) void {
            manager.joinParty(who);
            if (comptime G.has(.GameStateManager, .addSupport)) {
                if (common.lenOf(manager.lineup) - common.lenOf(manager.support) > fighters) manager.addSupport(who);
            } else if (comptime G.has(.CharList, .append)) {
                const support = common.lenOf(manager.support);
                if (common.lenOf(manager.lineup) - support > fighters) {
                    var id = who;
                    if (GameStateManager.allocate((support + 1) * 2, 2)) |buffer| manager.support.append(buffer, &id);
                }
            }
            if (comptime G.has(.GameStateManager, .field_flags)) {
                if (manager.field_flags & GameStateManager.no_field != 0) return;
                if (manager.field_map) |field| place(field);
            }
        }

        fn place(field: *G.FieldMap) void {
            if (comptime G.has(.FieldMap, .place)) field.place() else field.placeParty(1);
        }

        fn lineupIds(list: *G.CharList) []u16 {
            const ids: [*]u16 = @ptrCast(list.ids orelse return &.{});
            return ids[0..@min(common.lenOf(list.*), max_members)];
        }

        /// In place, then the support list's made a copy of the lineup's again, as leaving does, and the
        /// field puts them out.
        fn swapLineup(manager: *GameStateManager, a: u32, b: u32) bool {
            const ids = lineupIds(&manager.lineup);
            const i = std.mem.findScalar(u16, ids, std.math.cast(u16, a) orelse return false) orelse return false;
            const j = std.mem.findScalar(u16, ids, std.math.cast(u16, b) orelse return false) orelse return false;
            std.mem.swap(u16, &ids[i], &ids[j]);
            for (lineupIds(&manager.support), fighters..) |*s, k| {
                if (k < ids.len) s.* = ids[k];
            }
            if (manager.field_map) |field| {
                // Who's controlled stays an attacker
                const attackers = ids[0..@min(ids.len, fighters)];
                if (attackers.len > 0 and std.mem.findScalar(u16, attackers, field.controlled) == null) field.setControlled(attackers[0]);
                place(field);
            }
            return true;
        }

        /// Trades their places. The game's own rule is that guests stay put and whoever must fight
        /// stays in the first 4.
        fn swap(party: *schema.Party, a: u32, b: u32) bool {
            // The game won't swap someone locked out of where they're going, so unlock them first
            unlockFor(party, a, b);
            unlockFor(party, b, a);
            const slots = slotsOf(party);
            const i = indexIn(slots, a) orelse return false;
            const j = indexIn(slots, b) orelse return false;
            if (i == j) return true;
            if (isGuest(slots[i].flags) or isGuest(slots[j].flags)) return false;
            if (has_front and (!fits(slots[i].flags, j, party.front) or !fits(slots[j].flags, i, party.front))) return false;
            const leader = if (party.leader < slots.len) slots[party.leader].chrid else no_one;
            std.mem.swap(schema.PartySlot, &slots[i], &slots[j]);
            // The leader's kept by who they are, not where
            if (leader != no_one) setLeader(party, leader);
            return true;
        }

        /// Takes `who`'s lock off if it'd keep them from `other`'s place: out of reserve going into the
        /// lineup, through the game, which moves them to fit, or out of the lineup going into reserve.
        fn unlockFor(party: *schema.Party, who: u32, other: u32) void {
            if (!has_front) return;
            const slots = slotsOf(party);
            const i = indexIn(slots, who) orelse return;
            const j = indexIn(slots, other) orelse return;
            switch (slots[i].flags.lock) {
                .reserve => if (j < party.front) {
                    _ = party.lockToReserve(who, false);
                },
                .lineup => if (j >= party.front) {
                    slots[i].flags.lock = .none;
                },
                else => {},
            }
        }

        /// Puts the party out on the field's next update.
        fn applyLater(field: *schema.FieldManager) void {
            if (comptime G.has(.FieldManager, .applyParty)) return field.applyParty(0, false);
            // Like the Kuros' script commands for it
            if (comptime G.has(.FieldManager, .party_wait)) {
                if (field.party_wait != 0) return;
                field.party_wait = 8;
            } else {
                if (@atomicRmw(u8, &field.party_waiting, .Xchg, 1, .acq_rel) != 0) return;
                field.party_unknown = 0;
            }
            field.party_flags = 0;
            const top = field.state_top + 1;
            if (top < 0 or top >= field.states.len) return;
            field.state_top = top;
            field.states[@intCast(top)] = .{ .id = -1, .state = party_state, .extra = 0 };
        }

        /// Joins at the back. Kuro's scripts do it themselves, like this.
        fn add(party: *schema.Party, who: u32) bool {
            if (comptime G.has(.Party, .add)) return party.add(who, 0);
            const slots = slotsOf(party);
            if (indexIn(slots, who) != null or party.count >= max_slots) return false;
            const all: [*]schema.PartySlot = @ptrCast(party.slots orelse return false);
            all[party.count] = .{ .chrid = who, .flags = @bitCast(@as(u32, 0)) };
            party.count += 1;
            return true;
        }

        /// Like Kuro2's script command: takes them out, then keeps the leader in it.
        fn remove(party: *schema.Party, who: u32) bool {
            if (comptime G.has(.Party, .remove)) return party.remove(who);
            const slots = slotsOf(party);
            const i = indexIn(slots, who) orelse return false;
            if (comptime G.has(.Party, .erase)) party.erase(&slots[i]) else {
                // Kuro's, like Kuro2's erase: the rest move up
                std.mem.copyForwards(schema.PartySlot, slots[i .. slots.len - 1], slots[i + 1 ..]);
                party.count -= 1;
            }
            if (party.count > 0) party.leader = @min(party.leader, party.count - 1);
            return true;
        }

        /// Like Kuro2's script command, which just points at them. The window only offers attackers.
        fn setLeader(party: *schema.Party, who: u32) void {
            if (comptime G.has(.Party, .setLeader)) return party.setLeader(who);
            if (indexIn(slotsOf(party), who)) |i| party.leader = @intCast(i);
        }

        /// Whether their flags let them be at `at`, like the game's own party menu checks.
        fn fits(f: Flags, at: usize, front: u32) bool {
            return switch (f.lock) {
                .lineup => at < front,
                .reserve => at >= front,
                else => true,
            };
        }

        /// Locking to reserve goes through the game, which moves them to fit. The rest are just bits.
        fn setFlags(party: *schema.Party, who: u32, flags: Flags) bool {
            const slots = slotsOf(party);
            const i = indexIn(slots, who) orelse return false;
            const old = slots[i].flags;
            const was_reserve = old.lock == .reserve;
            const now_reserve = flags.lock == .reserve;
            var plain = flags;
            // Bit 6 is the reserve lock, which the game sets itself below
            if (now_reserve != was_reserve) plain.lock = if (was_reserve) .reserve else .none;
            slots[i].flags = plain;
            if (now_reserve != was_reserve) {
                if (comptime !G.has(.Party, .lockToReserve)) {
                    slots[i].flags = flags;
                    return true;
                }
                if (!party.lockToReserve(who, now_reserve)) return false;
                // Reserve and lineup share the bits, so set lineup once it's out of reserve
                if (flags.lock == .lineup) if (indexIn(slotsOf(party), who)) |k| {
                    slotsOf(party)[k].flags.lock = .lineup;
                };
            }
            return true;
        }

        fn indexIn(slots: []const schema.PartySlot, chrid: u32) ?usize {
            for (slots, 0..) |s, i| if (s.chrid == chrid) return i;
            return null;
        }

        fn isGuest(f: Flags) bool {
            return f.join != .normal;
        }

        // The render thread

        fn request(self: *Self, route: u32, what: @FieldType(Change, "what")) void {
            self.lock.lock();
            defer self.lock.unlock();
            self.pending.append(gpa, .{ .route = route, .what = what }) catch log.warn("Out of memory, so the party wasn't changed", .{});
        }

        pub fn draw(self: *Self) void {
            const v = blk: {
                self.lock.lockShared();
                defer self.lock.unlockShared();
                break :blk self.view;
            };
            if (!v.ready) {
                ui.textDisabled("Load a save to see the party", .{});
                return;
            }
            if (!v.has(self.picked)) self.picked = if (v.count > 0) v.members[0].chrid else no_one;
            if (party_count > 1) self.drawRoutes(&v);
            if (has_front) self.drawFront(&v);
            self.drawMembers(&v);
            self.drawPicked(&v);
            self.drawAdd(&v);
        }

        fn drawRoutes(self: *Self, v: *const View) void {
            var buf: [96]u8 = undefined;
            ui.setNextItemWidth(ui.fill);
            const combo = ui.comboBegin("##route", routeLabel(&buf, v, v.route), .{}) orelse return;
            defer combo.end();
            for (0..party_count) |i| {
                const route: u32 = @intCast(i);
                if (v.leaders[i] == no_one) continue;
                var item: [96]u8 = undefined;
                const label = routeLabel(&item, v, route);
                if (ui.selectable(label, route == v.route)) {
                    self.lock.lock();
                    defer self.lock.unlock();
                    self.route = if (route == v.playing) no_one else route;
                    self.picked = no_one;
                }
            }
        }

        fn routeLabel(buf: []u8, v: *const View, route: u32) [:0]const u8 {
            const leader = v.leaders[route];
            const playing: []const u8 = if (route == v.playing) ", playing" else "";
            if (leader == no_one) return std.fmt.bufPrintSentinel(buf, "Party {d} (empty{s})", .{ route + 1, playing }, 0) catch "";
            var name_buf: [16]u8 = undefined;
            return std.fmt.bufPrintSentinel(buf, "{s}'s party ({d}{s})", .{ nameOr(&name_buf, leader), route + 1, playing }, 0) catch "";
        }

        fn drawFront(self: *Self, v: *const View) void {
            ui.alignTextToFramePadding();
            ui.text("Attackers and support: {d}", .{v.front});
            ui.tooltip("How many are in the battle lineup. The first 4 attack, the rest support, and anyone past them is in reserve", .{});
            ui.sameLine();
            {
                const off = ui.disabled(v.front <= 1);
                defer off.end();
                if (ui.smallButton("-##front")) self.request(v.route, .{ .front = v.front - 1 });
            }
            ui.sameLine();
            const off = ui.disabled(v.front >= 8);
            defer off.end();
            if (ui.smallButton("+##front")) self.request(v.route, .{ .front = v.front + 1 });
        }

        fn drawMembers(self: *Self, v: *const View) void {
            // Leaves room for the picked one's flags
            const height = ui.getContentRegionAvailPixels()[1] * 0.45 / ui.scale();
            const t = ui.table("##members", 3, .{ .row_background = true, .scroll_y = true, .height = @max(height, 80) }) orelse return;
            defer t.end();
            ui.tableColumnWith("#", .{ .fixed = true, .width = 22 });
            ui.tableColumnWith("Name", .{ .stretch = true });
            ui.tableColumnWith("Role", .{ .fixed = true, .width = 80 });
            var buf: [16]u8 = undefined;
            var label: [32]u8 = undefined;
            for (v.shown(), 0..) |m, i| {
                const row = ui.id(@as(i32, @intCast(i)));
                defer row.end();
                ui.tableNextRow();
                _ = ui.tableNextColumn();
                const text = std.fmt.bufPrintSentinel(&label, "{d}", .{i + 1}, 0) catch "";
                if (ui.selectableWith(text, m.chrid == self.picked, .{ .span_columns = true })) self.picked = m.chrid;
                self.dragAndDrop(v, m);
                self.rowMenu(v, m, i);
                _ = ui.tableNextColumn();
                ui.text("{s}", .{nameOr(&buf, m.chrid)});
                _ = ui.tableNextColumn();
                const r = role(v, i, m.flags);
                if (i == v.leader) ui.textColored(gold, "Leader", .{}) else if (i == v.active) ui.textColored(cyan, "Active", .{}) else if (r.dim) ui.textDisabled("{s}", .{r.label}) else ui.text("{s}", .{r.label});
                if (i == v.leader and i == v.active) ui.tooltip("{s}, leading, and the one you control", .{r.label}) else if (i == v.leader) ui.tooltip("{s}, and leading", .{r.label}) else if (i == v.active) ui.tooltip("{s}, and the one you control", .{r.label});
            }
        }

        /// Dropping one on another trades their places.
        fn dragAndDrop(self: *Self, v: *const View, m: Member) void {
            if (!isGuest(m.flags)) {
                if (ui.dragSource(drag_kind, std.mem.asBytes(&m.chrid))) |src| {
                    defer src.end();
                    var buf: [16]u8 = undefined;
                    ui.text("Swap {s} with...", .{nameOr(&buf, m.chrid)});
                }
            }
            const drop = ui.dropTarget(drag_kind) orelse return;
            if (!drop.delivered) return;
            const from = drop.as(u32) orelse return;
            if (from != m.chrid) self.request(v.route, .{ .swap = .{ from, m.chrid } });
        }

        fn rowMenu(self: *Self, v: *const View, m: Member, i: usize) void {
            const menu = ui.contextMenu("##member") orelse return;
            defer menu.end();
            self.picked = m.chrid;
            const guest = isGuest(m.flags);
            if (ui.menuItem("Make leader", .{ .enabled = i != v.leader and i < fighters and !guest })) self.request(v.route, .{ .leader = m.chrid });
            if (reverie and ui.menuItem("Make active", .{ .enabled = i != v.active and i < fighters })) self.request(v.route, .{ .active = m.chrid });
            if (ui.menuItem("Move up", .{ .enabled = i > 0 and !guest })) self.request(v.route, .{ .swap = .{ m.chrid, v.members[i - 1].chrid } });
            if (ui.menuItem("Move down", .{ .enabled = i + 1 < v.count and !guest })) self.request(v.route, .{ .swap = .{ m.chrid, v.members[i + 1].chrid } });
            ui.separator();
            if (ui.menuItem("Take out", .{ .enabled = v.count > 1 })) self.request(v.route, .{ .remove = m.chrid });
        }

        fn drawPicked(self: *Self, v: *const View) void {
            const at = for (v.shown(), 0..) |m, i| {
                if (m.chrid == self.picked) break i;
            } else return;
            const m = v.members[at];
            var buf: [16]u8 = undefined;
            var title: [48]u8 = undefined;
            ui.separatorText(std.fmt.bufPrintSentinel(&title, "{s}", .{nameOr(&buf, m.chrid)}, 0) catch "");
            const guest = isGuest(m.flags);
            {
                const off = ui.disabled(at == v.leader or at >= fighters or guest);
                defer off.end();
                if (ui.smallButton("Make leader")) self.request(v.route, .{ .leader = m.chrid });
            }
            if (reverie) {
                ui.sameLine();
                const off = ui.disabled(at == v.active or at >= fighters);
                defer off.end();
                if (ui.smallButton("Make active")) self.request(v.route, .{ .active = m.chrid });
                ui.tooltip("Who you walk around as", .{});
            }
            ui.sameLine();
            {
                const off = ui.disabled(at == 0 or guest);
                defer off.end();
                if (ui.smallButton("Up")) self.request(v.route, .{ .swap = .{ m.chrid, v.members[at - 1].chrid } });
            }
            ui.sameLine();
            {
                const off = ui.disabled(at + 1 >= v.count or guest);
                defer off.end();
                if (ui.smallButton("Down")) self.request(v.route, .{ .swap = .{ m.chrid, v.members[at + 1].chrid } });
            }
            ui.sameLine();
            {
                const off = ui.disabled(v.count <= 1);
                defer off.end();
                if (ui.smallButton("Take out")) self.request(v.route, .{ .remove = m.chrid });
            }
            if (!reverie) self.drawFlags(v, m);
        }

        fn drawFlags(self: *Self, v: *const View, m: Member) void {
            const Join = @FieldType(Flags, "join");
            const Lock = @FieldType(Flags, "lock");
            var join: usize = @min(@backingInt(m.flags.join), join_names.len - 1);
            ui.setNextItemWidth(ui.fill);
            if (ui.combo("##join", &join, &join_names)) {
                var flags = m.flags;
                flags.join = @fromBackingInt(@as(@typeInfo(Join).@"enum".tag_type, @intCast(join)));
                self.request(v.route, .{ .flags = .{ .who = m.chrid, .flags = flags } });
            }
            ui.tooltip("How they joined. Guests and extras can't be moved or swapped", .{});
            // Kuro has no lineup or reserve to lock them to
            if (has_front) {
                var lock: usize = @min(@backingInt(m.flags.lock), lock_names.len - 1);
                ui.setNextItemWidth(ui.fill);
                if (ui.combo("##lock", &lock, &lock_names)) {
                    var flags = m.flags;
                    flags.lock = @fromBackingInt(@as(@typeInfo(Lock).@"enum".tag_type, @intCast(lock)));
                    self.request(v.route, .{ .flags = .{ .who = m.chrid, .flags = flags } });
                }
                ui.tooltip("Kept in reserve, or kept attacking or supporting", .{});
            }
            self.checkboxes(v, m, flag_infos);
            if (ui.treeNode("Unknown flags")) |node| {
                defer node.end();
                self.checkboxes(v, m, unknown_infos);
            }
        }

        fn checkboxes(self: *Self, v: *const View, m: Member, comptime infos: []const FlagInfo) void {
            inline for (infos) |f| {
                var on = @field(m.flags, f.field) == 1;
                if (ui.checkbox(f.label, &on)) {
                    var flags = m.flags;
                    @field(flags, f.field) = @intFromBool(on);
                    self.request(v.route, .{ .flags = .{ .who = m.chrid, .flags = flags } });
                }
                ui.tooltip("{s}", .{f.tip});
            }
        }

        /// Anyone in the save, searchable, or any id with Ctrl+click, to add or swap in.
        fn drawAdd(self: *Self, v: *const View) void {
            var choices: [max_roster]Choice = undefined;
            var n: usize = 0;
            for (v.roster[0..v.roster_count]) |chrid| {
                const name = common.Tables(schema).nameOf(chrid) orelse continue;
                choices[n] = .{ .value = @floatFromInt(chrid), .label = name };
                n += 1;
            }
            const listed = for (choices[0..n]) |c| {
                if (c.value == self.adding) break true;
            } else false;
            // A typed-in id stays
            if (!listed and self.adding == no_one) self.adding = if (n > 0) choices[0].value else no_one;
            ui.spacing();
            const style = ui.getStyle();
            // The style's unscaled, the rest in pixels
            const pad = ui.scaled(style.frame_padding[0]);
            const gap = ui.scaled(style.item_spacing[0]);
            const buttons = ui.calcTextSize("Add")[0] + ui.calcTextSize("Swap")[0] + pad * 4 + gap;
            ui.setNextItemWidthPixels(ui.getContentRegionAvailPixels()[0] - buttons - gap);
            if (ui.choose("##adding", choices[0..n], self.adding, false)) |picked| self.adding = picked;
            ui.tooltip("Ctrl+click to type an id", .{});
            const who: u32 = std.math.lossyCast(u32, self.adding);
            const valid = who != 0 and who < no_one;
            ui.sameLine();
            {
                const off = ui.disabled(!valid or v.has(who));
                defer off.end();
                if (ui.button("Add")) {
                    self.request(v.route, .{ .add = who });
                    self.picked = who;
                }
            }
            ui.tooltip("Adds them at the back", .{});
            ui.sameLine();
            const off = ui.disabled(!valid or !v.has(self.picked) or who == self.picked);
            defer off.end();
            if (ui.button("Swap")) {
                self.request(v.route, .{ .swap_in = .{ who, self.picked } });
                self.picked = who;
            }
            ui.tooltip("Puts them where the picked one is, adding them first if they're not in the party", .{});
        }

        const Role = struct {
            label: []const u8,
            dim: bool = false,
        };

        fn role(v: *const View, i: usize, f: Flags) Role {
            if (!shows_front) return if (f.join == .guest) .{ .label = "Guest", .dim = true } else .{ .label = "Member" };
            if (f.join == .guest) return .{ .label = "Guest", .dim = true };
            if (f.join == .extra) return .{ .label = "Extra", .dim = true };
            if (i < fighters and i < v.front) return .{ .label = "Attacker" };
            if (i < v.front) return .{ .label = "Support" };
            return .{ .label = "Reserve", .dim = true };
        }

        /// Their t_name name, else their id.
        fn nameOr(buf: []u8, chrid: u32) []const u8 {
            if (common.Tables(schema).nameOf(chrid)) |name| return name;
            return std.fmt.bufPrint(buf, "#{d}", .{chrid}) catch "?";
        }
    };
}
