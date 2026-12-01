//! Party members fade out while they're in the way of the camera's view of the player. With the free
//! camera that's wherever it's been moved, so they're kept in view while it's on.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = sdk.api.wraith;

pub fn Fade(comptime G: type) type {
    return struct {
        const Self = @This();
        const Object = G.Object;
        const FadeHook = sdk.hooks.FnHook(Object.Fns.fadeForCamera);

        tools: ?W.FreeCamera = null,
        fade: FadeHook = undefined,

        pub fn start(self: *Self) !void {
            self.tools = if (sdk.wraith.root()) |w| w.camera() else null;
            self.fade = try sdk.hooks.createFnWith(Object.Fns.fadeForCamera, try Object.addresses.fadeForCamera(), onFade, self, .{ .enabled = true });
        }

        fn onFade(self: *Self, hook: FadeHook, object: *Object) void {
            hook.original()(object);
            const tools = self.tools orelse return;
            if (tools.active()) object.opacity = 1;
        }
    };
}
