//! Stand-ins for characters the game has no data for, like Kurt or Luke in Sky 1st, so menus that show
//! the party don't crash once the Party window puts them in it. A missing portrait gets Estelle's, and
//! tables that only list the playable characters get copies of her rows.

const std = @import("std");
const sdk = @import("wraith_sdk");

const log = sdk.log.scoped(.trails);

/// For game `G`'s types. Always on while it's loaded: it only steps in where the game would crash.
pub fn StandIns(comptime G: type) type {
    return struct {
        const Self = @This();
        const Cache = G.ResourceCache;
        const TextureHook = sdk.hooks.Hook(Cache, .texture);

        /// What each kind of portrait starts with, then a character like `c0100`
        const kinds = [_][]const u8{ "st_", "fc_", "cn_", "sn_", "at_", "avf" };
        /// Estelle, who has every portrait and row
        const stand_in = "c5000";
        const stand_in_id = 0;
        /// Ticks between looking at the party
        const every = 30;
        /// More than any party has, so a garbage count can't run off
        const max_members = 64;

        texture: TextureHook = undefined,
        tick_sub: ?sdk.threads.Subscription = null,
        ticks: u32 = 0,

        pub fn start(self: *Self) !void {
            self.texture = try sdk.hooks.hook(Cache, .texture, if (has_extra) textureDetourExtra else textureDetour, self);
            try self.texture.enable();
            self.tick_sub = try sdk.threads.onTick(self, tick);
        }

        pub fn stop(self: *Self) void {
            if (self.tick_sub) |s| s.unsubscribe();
            self.tick_sub = null;
            self.texture.disable() catch {};
        }

        // Portraits

        /// Sky 2nd's lookup takes one more
        const has_extra = @typeInfo(Cache.Fns.texture).@"fn".param_types.len == 4;

        fn textureDetour(_: *Self, hook: TextureHook, cache: *Cache, name: ?[*:0]const u8, flags: u32) usize {
            const found = hook.original()(cache, name, flags);
            if (found != 0) return found;
            var buf: [64]u8 = undefined;
            const other = standInFor(name, &buf) orelse return 0;
            return hook.original()(cache, other.ptr, flags);
        }

        fn textureDetourExtra(_: *Self, hook: TextureHook, cache: *Cache, name: ?[*:0]const u8, flags: u32, extra: u32) usize {
            const found = hook.original()(cache, name, flags, extra);
            if (found != 0) return found;
            var buf: [64]u8 = undefined;
            const other = standInFor(name, &buf) orelse return 0;
            return hook.original()(cache, other.ptr, flags, extra);
        }

        /// Estelle's portrait of the same kind, when `name` is a portrait that isn't hers.
        fn standInFor(name: ?[*:0]const u8, buf: *[64]u8) ?[:0]const u8 {
            const text = std.mem.span(name orelse return null);
            const kind = kindOf(text) orelse return null;
            const other = std.fmt.bufPrintSentinel(buf, "{s}{s}", .{ kind, stand_in }, 0) catch return null;
            if (std.mem.eql(u8, other, text)) return null;
            log.debug("No portrait {s}, so {s} stands in", .{ text, other });
            return other;
        }

        /// The kind of portrait `name` is, like `st_` for `st_c0100`.
        fn kindOf(name: []const u8) ?[]const u8 {
            for (kinds) |k| {
                if (!std.mem.startsWith(u8, name, k)) continue;
                const rest = name[k.len..];
                if (rest.len < 5 or rest[0] != 'c') return null;
                for (rest[1..5]) |c| if (!std.ascii.isDigit(c)) return null;
                return k;
            }
            return null;
        }

        // Table rows, on the game's thread

        fn tick(self: *Self) void {
            self.ticks +%= 1;
            if (self.ticks % every != 0) return;
            const tables = (G.DataTableManager.instance() catch return) orelse return;
            const field = (G.FieldManager.instance() catch return) orelse return;
            var ids: [max_members]u16 = undefined;
            const members = partyIds(field, &ids);
            if (members.len == 0) return;
            standIn(tables.chr_data, members, "ChrDataParam");
            standIn(tables.battle_results, members, "BTResultTable");
        }

        /// Everyone in any route's party, each once.
        fn partyIds(field: *G.FieldManager, out: []u16) []u16 {
            const parties: [*]G.Party = @ptrCast(field.parties orelse return out[0..0]);
            var n: usize = 0;
            for (0..G.FieldManager.party_count) |r| {
                const party = &parties[r];
                const slots: [*]G.PartySlot = @ptrCast(party.slots orelse continue);
                for (slots[0..@min(party.count, max_members)]) |s| {
                    if (s.chrid > std.math.maxInt(u16)) continue;
                    const id: u16 = @intCast(s.chrid);
                    if (std.mem.indexOfScalar(u16, out[0..n], id) != null or n == out.len) continue;
                    out[n] = id;
                    n += 1;
                }
            }
            return out[0..n];
        }

        const Section = G.TableSection;

        /// Gives each of `ids` without a row in the table copies of Estelle's. The table's file is copied
        /// whole into one with room for them, since the game's own is shared by its sections and can't
        /// grow. The old one's left alone, for anything still pointing into it.
        fn standIn(holder: ?*G.NameTableHolder, ids: []const u16, comptime name: []const u8) void {
            const t = (holder orelse return).table orelse return;
            const sections: [*]Section = @ptrCast(t.sections orelse return);
            const s = sections[t.section];
            if (s.stride < 2) return;
            const rows: [*]u8 = @ptrFromInt(t.data + s.offset);

            var missing: [max_members]u16 = undefined;
            var n_missing: usize = 0;
            var n_own: usize = 0;
            for (ids) |id| {
                if (rowCount(rows, s, id) == 0) {
                    missing[n_missing] = id;
                    n_missing += 1;
                }
            }
            if (n_missing == 0) return;
            n_own = rowCount(rows, s, stand_in_id);
            if (n_own == 0) return;

            // Where the file ends: after the furthest section's rows
            const data: [*]u8 = @ptrFromInt(t.data);
            const count = std.mem.readInt(u32, data[4..8], .little);
            var end: usize = 8 + count * @sizeOf(Section);
            for (sections[0..count]) |x| end = @max(end, x.offset + @as(usize, x.stride) * x.count);
            end = std.mem.alignForward(usize, end, 16);

            const added = n_own * n_missing;
            const rows_size = (@as(usize, s.count) + added) * s.stride;
            // From the game's own memory, since it frees its tables' files when it exits
            const memory = (G.GameMemory.instance() catch return) orelse return;
            const at_addr = memory.heap.alloc(end + rows_size);
            if (at_addr == 0) return;
            const buf = @as([*]align(8) u8, @ptrFromInt(at_addr))[0 .. end + rows_size];
            @memcpy(buf[0..end], data[0..end]);
            const new_rows = buf[end..];
            @memcpy(new_rows[0 .. s.count * s.stride], rows[0 .. s.count * s.stride]);
            var at: usize = s.count;
            for (missing[0..n_missing]) |id| {
                for (0..s.count) |i| {
                    const row = rows[i * s.stride ..][0..s.stride];
                    if (std.mem.readInt(u16, row[0..2], .little) != stand_in_id) continue;
                    const copy = new_rows[at * s.stride ..][0..s.stride];
                    @memcpy(copy, row);
                    std.mem.writeInt(u16, copy[0..2], id, .little);
                    at += 1;
                }
            }

            const new_sections: [*]Section = @ptrCast(@alignCast(buf.ptr + 8));
            new_sections[t.section].offset = @intCast(end);
            new_sections[t.section].count = @intCast(at);
            t.start = @intFromPtr(buf.ptr);
            t.sections = @ptrCast(new_sections);
            @atomicStore(usize, &t.data, @intFromPtr(buf.ptr), .release);
            log.info("Gave {d} character(s) Estelle's rows in {s}, so menus can show them", .{ n_missing, name });
        }

        fn rowCount(rows: [*]const u8, s: Section, id: u16) usize {
            var n: usize = 0;
            for (0..s.count) |i| {
                if (std.mem.readInt(u16, rows[i * s.stride ..][0..2], .little) == id) n += 1;
            }
            return n;
        }
    };
}
