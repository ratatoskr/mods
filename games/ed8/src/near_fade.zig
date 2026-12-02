//! Lens's "Don't fade characters", on to start with: mid hooks where the field's clipping asks a
//! character near the camera to fade ask it back in instead.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;
const ui = sdk.ui;

const log = sdk.log.scoped(.ed8);

pub fn NearFade(comptime G: type) type {
    // Where the clipping asks a character to fade, and what says out
    const Place = struct { name: @EnumLiteral(), reg: enum { rdx, r12, stack } };
    const all = [_]Place{
        .{ .name = .clipFade, .reg = .rdx },
        .{ .name = .clipHide, .reg = .r12 },
        .{ .name = .clipHideAlso, .reg = .r12 },
        .{ .name = .clipHideStack, .reg = .stack },
        .{ .name = .clipHideStackAlso, .reg = .stack },
    };
    const places = comptime blk: {
        var found: []const Place = &.{};
        for (all) |p| {
            if (G.has(.Chara, p.name)) found = found ++ &[_]Place{p};
        }
        break :blk found;
    };
    if (places.len == 0) return struct {
        pub fn start(_: *@This()) void {}
        pub fn stop(_: *@This()) void {}
    };
    return struct {
        const Self = @This();

        /// Keeps characters from fading near the camera. Any thread.
        never: std.atomic.Value(bool) = .init(true),
        hooks: [places.len]?sdk.hooks.MidHook = @splat(null),
        /// For a flag on the stack: where it is from ebp, each hook its own
        locals: [places.len]Local = undefined,
        part: sdk.slots.ScenePart = .{ .info = .{ .id = "lens", .kind = "camera", .title = "Lens", .presentation = .foldout, .open = true, .order = 300 } },
        section: ?W.Contribution = null,

        pub fn start(self: *Self) void {
            var any = false;
            inline for (places, 0..) |p, i| {
                if (self.place(p, i)) any = true;
            }
            // No Lens without a hook, or on an older Wraith without slots
            if (any) self.section = sdk.slots.addScenePart("scene.inspector", &self.part, self, draw) catch null;
        }

        const Local = struct { owner: *Self, from_ebp: i8 };

        fn place(self: *Self, comptime p: Place, i: usize) bool {
            const at = @field(G.Chara.addresses, @tagName(p.name))() catch |err| {
                log.warn("No keeping characters near the camera from fading: {t}", .{err});
                return false;
            };
            const made = switch (p.reg) {
                .rdx => sdk.hooks.createMidWith(at, onDl, self, .{ .enabled = true }),
                .r12 => sdk.hooks.createMidWith(at, onR12, self, .{ .enabled = true }),
                .stack => blk: {
                    self.locals[i] = .{ .owner = self, .from_ebp = pushedLocal(at) orelse {
                        log.warn("No keeping characters near the camera from fading: what takes the flag isn't where it should be", .{});
                        return false;
                    } };
                    break :blk sdk.hooks.createMidWith(at, onStack, &self.locals[i], .{ .enabled = true });
                },
            };
            self.hooks[i] = made catch |err| {
                log.warn("No keeping characters near the camera from fading: {t}", .{err});
                return false;
            };
            return true;
        }

        /// The ebp offset of the first `push [ebp+x]` or `mov reg, [ebp+x]` from `at`, which takes the flag.
        fn pushedLocal(at: usize) ?i8 {
            const code: [*]const u8 = @ptrFromInt(at);
            for (0..16) |k| {
                const push = code[k] == 0xFF and code[k + 1] == 0x75;
                // mod 01, rm ebp: [ebp+disp8], into any register
                const mov = code[k] == 0x8B and code[k + 1] & 0xC7 == 0x45;
                if (push or mov) return @bitCast(code[k + 2]);
            }
            return null;
        }

        /// Lens goes, and the game fades characters again.
        pub fn stop(self: *Self) void {
            if (self.section) |c| c.remove();
            self.section = null;
            self.never.store(false, .release);
        }

        /// The character's being asked to fade out, with dl 1, or back in. Back in, while it's on.
        fn onDl(cpu: *sdk.hooks.CpuContext, self: *Self) void {
            if (self.never.load(.acquire)) cpu.rdx &= ~@as(u64, 0xff);
        }

        /// Likewise with r12b, which then also keeps the rest of its group from fading.
        fn onR12(cpu: *sdk.hooks.CpuContext, self: *Self) void {
            if (self.never.load(.acquire)) cpu.r12 &= ~@as(u64, 0xff);
        }

        /// Likewise with the local the flag's pushed from, which its group's checked by too.
        fn onStack(cpu: *sdk.hooks.CpuContext, local: *Local) void {
            if (!local.owner.never.load(.acquire)) return;
            const flag: *u8 = @ptrFromInt(@as(usize, @intCast(@as(isize, @intCast(cpu.ebp)) + local.from_ebp)));
            flag.* = 0;
        }

        fn draw(self: *Self, _: W.Slot.Target) void {
            var never = self.never.load(.acquire);
            if (ui.checkbox("Don't fade characters", &never)) self.never.store(never, .release);
            ui.tooltip("Characters the camera gets close to stay, rather than vanishing.", .{});
        }
    };
}
