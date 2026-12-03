//! What Resources can preview, down to the texture behind it: textures, materials, sprites, brushes and fonts.

const std = @import("std");
const sdk = @import("wraith_sdk");

const Unreal = @import("ue/Unreal.zig");
const Loop = @import("loop.zig").Loop;
const TArray = Unreal.TArray;

const log = sdk.log.scoped(.unreal);
const P = @sizeOf(usize);

/// How many hops it follows, like an image's brush to a sprite to its atlas.
const max_depth = 4;
const max_params = 256;
/// A font's pages are named `Page 0` and on
const page_prefix = "Page ";

/// Each's class or struct, by its package and name.
const wanted = [_][2][]const u8{
    .{ "/Script/Engine", "Texture2D" },
    .{ "/Script/Engine", "TextureRenderTarget2D" },
    .{ "/Script/Engine", "Texture2DDynamic" },
    .{ "/Script/Engine", "MaterialInstance" },
    .{ "/Script/Engine", "TextureParameterValue" },
    .{ "/Script/Engine", "SlateBrushAsset" },
    .{ "/Script/Engine", "Font" },
    .{ "/Script/Paper2D", "PaperSprite" },
    .{ "/Script/SlateCore", "SlateBrush" },
    .{ "/Script/UMG", "Image" },
    .{ "/Script/Engine", "Material" },
    .{ "/Script/Engine", "MaterialInterface" },
    .{ "/Script/Engine", "MaterialCachedExpressionData" },
    .{ "/Script/Engine", "MaterialTextureInfo" },
};

pub const Source = struct {
    texture: usize,
    /// Its part of the texture: x, y, width, height. 0 wide for all of it
    crop: [4]u32 = @splat(0),
    /// With no `texture`, the name of one a base material uses, to look for among the objects
    by_name: ?Unreal.FName = null,
};

pub const Kind = enum { texture2d, render_target, dynamic };

/// An extra item a loaded asset has: one of a material's texture parameters, or a font's pages.
pub const Extra = struct { name: []const u8, type: []const u8 };

pub const Textures = struct {
    texture2d: usize,
    render_target: usize,
    dynamic: usize,
    size_x: ?Unreal.Call,
    size_y: ?Unreal.Call,
    /// `SetForceMipLevelsToBeResident`, by its `Seconds`
    force: ?Unreal.Call,
    /// `SizeX` and `SizeY`, where they're properties
    target_size: ?[2]usize,
    dynamic_size: ?[2]usize,

    material: usize = 0,
    /// MaterialInstance's `TextureParameterValues` and `Parent`
    params_at: ?usize = null,
    parent_at: ?usize = null,
    /// A `FTextureParameterValue`'s size, its name's FName, and its texture
    param_stride: usize = 0,
    param_name_at: usize = 0,
    param_value_at: usize = 0,

    sprite: usize = 0,
    sprite_texture_at: ?usize = null,
    sprite_uv_at: ?usize = null,
    sprite_size_at: ?usize = null,

    brush_asset: usize = 0,
    brush_asset_at: ?usize = null,
    image: usize = 0,
    image_brush_at: ?usize = null,
    /// `FSlateBrush::ResourceObject`
    resource_at: ?usize = null,

    font: usize = 0,
    font_textures_at: ?usize = null,

    base_material: usize = 0,
    /// `CachedExpressionData.ReferencedTextures`, where it's a property, 4.26 to 5.1
    refs_at: ?usize = null,
    /// MaterialInterface's `TextureStreamingData`, and a `FMaterialTextureInfo`'s size and texture name
    streaming_at: ?usize = null,
    info_stride: usize = 0,
    info_name_at: usize = 0,

    /// Walks every object once, so on a worker. Null without Texture2D.
    pub fn find(ue: *const Unreal) ?Textures {
        var c: [wanted.len]usize = undefined;
        findAll(ue, &wanted, &c);
        const texture2d, const render_target, const dynamic, const material, const param, const brush_asset, const font, const sprite, const brush, const image, const base_material, const interface, const cached, const info = c;
        if (texture2d == 0) {
            log.info("No textures in Resources: this Unreal's missing Texture2D", .{});
            return null;
        }
        var missing: []const u8 = "";
        var t: Textures = .{
            .texture2d = texture2d,
            .render_target = render_target,
            .dynamic = dynamic,
            .size_x = ue.callOf(texture2d, "Blueprint_GetSizeX", &.{"ReturnValue"}, &missing) catch null,
            .size_y = ue.callOf(texture2d, "Blueprint_GetSizeY", &.{"ReturnValue"}, &missing) catch null,
            .force = ue.callOf(texture2d, "SetForceMipLevelsToBeResident", &.{"Seconds"}, &missing) catch null,
            .target_size = sizeFields(ue, render_target),
            .dynamic_size = sizeFields(ue, dynamic),
        };
        if (material != 0 and param != 0) {
            const name_at = ue.offsetOf(param, "ParameterInfo") orelse ue.offsetOf(param, "ParameterName");
            const value_at = ue.offsetOf(param, "ParameterValue");
            const stride = ue.structSize(param) orelse 0;
            if (name_at != null and value_at != null and stride > 0) {
                t.material = material;
                t.params_at = ue.offsetOf(material, "TextureParameterValues");
                t.parent_at = ue.offsetOf(material, "Parent");
                // ParameterInfo's name is its first field
                t.param_name_at = name_at.?;
                t.param_value_at = value_at.?;
                t.param_stride = @intCast(stride);
            }
        }
        if (sprite != 0) {
            t.sprite = sprite;
            t.sprite_texture_at = ue.offsetOf(sprite, "BakedSourceTexture") orelse ue.offsetOf(sprite, "SourceTexture");
            t.sprite_uv_at = ue.offsetOf(sprite, "BakedSourceUV") orelse ue.offsetOf(sprite, "SourceUV");
            t.sprite_size_at = ue.offsetOf(sprite, "BakedSourceDimension") orelse ue.offsetOf(sprite, "SourceDimension");
        }
        if (brush != 0) t.resource_at = ue.offsetOf(brush, "ResourceObject");
        if (brush_asset != 0) {
            t.brush_asset = brush_asset;
            t.brush_asset_at = ue.offsetOf(brush_asset, "Brush");
        }
        if (image != 0) {
            t.image = image;
            t.image_brush_at = ue.offsetOf(image, "Brush");
        }
        if (font != 0) {
            t.font = font;
            t.font_textures_at = ue.offsetOf(font, "Textures");
        }
        if (base_material != 0) {
            t.base_material = base_material;
            if (cached != 0) if (ue.offsetOf(base_material, "CachedExpressionData")) |at| {
                if (ue.offsetOf(cached, "ReferencedTextures")) |refs| t.refs_at = at + refs;
            };
            if (interface != 0 and info != 0) {
                const name_at = ue.offsetOf(info, "TextureName");
                const stride = ue.structSize(info) orelse 0;
                if (name_at != null and stride > 0) {
                    t.streaming_at = ue.offsetOf(interface, "TextureStreamingData");
                    t.info_name_at = name_at.?;
                    t.info_stride = @intCast(stride);
                }
            }
            log.debug("Base materials' textures: cached at {?x}, streaming data at {?x}", .{ t.refs_at, t.streaming_at });
        }
        return t;
    }

    // Game thread from here down

    /// What kind of texture `obj` is, if it's one the viewer can show.
    pub fn kindOf(t: *const Textures, ue: *const Unreal, obj: usize) ?Kind {
        if (ue.isLive(obj, t.texture2d)) return .texture2d;
        if (t.render_target != 0 and ue.isLive(obj, t.render_target)) return .render_target;
        if (t.dynamic != 0 and ue.isLive(obj, t.dynamic)) return .dynamic;
        return null;
    }

    /// Whether it's one `resolve` takes, by its class.
    pub fn previewable(t: *const Textures, ue: *const Unreal, obj: usize) bool {
        if (t.kindOf(ue, obj) != null or t.brushOf(ue, obj) != null) return true;
        for ([_]usize{ t.material, t.base_material, t.sprite, t.font }) |class| if (class != 0 and ue.isLive(obj, class)) return true;
        return false;
    }

    /// The texture behind `obj`, by `param`, a texture parameter's name or `Page N`, if it's given.
    pub fn resolve(t: *const Textures, ue: *const Unreal, obj: usize, param: []const u8) ?Source {
        return t.resolveAt(ue, obj, param, 0);
    }

    fn resolveAt(t: *const Textures, ue: *const Unreal, obj: usize, param: []const u8, depth: usize) ?Source {
        if (obj == 0 or depth > max_depth) return null;
        if (t.kindOf(ue, obj) != null) return .{ .texture = obj };
        if (t.material != 0 and ue.isLive(obj, t.material)) {
            if (t.materialTexture(ue, obj, param)) |tex| return t.resolveAt(ue, tex, "", depth + 1);
            const parent = ue.mem.ptr(obj + (t.parent_at orelse return null)) orelse return null;
            return t.resolveAt(ue, parent, param, depth + 1);
        }
        if (t.base_material != 0 and ue.isLive(obj, t.base_material)) return t.baseTexture(ue, obj, param);
        if (t.sprite != 0 and ue.isLive(obj, t.sprite)) {
            const tex = ue.mem.ptr(obj + (t.sprite_texture_at orelse return null)) orelse return null;
            var s = t.resolveAt(ue, tex, "", depth + 1) orelse return null;
            if (t.sprite_uv_at != null and t.sprite_size_at != null) {
                const uv = t.vector2(ue, obj + t.sprite_uv_at.?);
                const size = t.vector2(ue, obj + t.sprite_size_at.?);
                s.crop = .{ texels(uv[0]), texels(uv[1]), texels(size[0]), texels(size[1]) };
            }
            return s;
        }
        if (t.brushOf(ue, obj)) |brush| {
            const res = ue.mem.ptr(brush + (t.resource_at orelse return null)) orelse return null;
            return t.resolveAt(ue, res, param, depth + 1);
        }
        if (t.font != 0 and ue.isLive(obj, t.font)) {
            const pages = t.fontPages(ue, obj) orelse return null;
            const page: usize = if (std.mem.startsWith(u8, param, page_prefix)) std.fmt.parseInt(usize, param[page_prefix.len..], 10) catch 0 else 0;
            if (page >= pages.len) return null;
            return t.resolveAt(ue, ue.mem.ptr(pages.ptr + page * P) orelse return null, "", depth + 1);
        }
        return null;
    }

    /// Its size at its biggest, or 0 if it can't say.
    pub fn sizeOf(t: *const Textures, ue: *const Unreal, loop: *Loop, obj: usize, kind: Kind) [2]u32 {
        return switch (kind) {
            .texture2d => .{ intCall(loop, obj, t.size_x), intCall(loop, obj, t.size_y) },
            .render_target => fieldSize(ue, obj, t.target_size),
            .dynamic => fieldSize(ue, obj, t.dynamic_size),
        };
    }

    /// Asks a streamed texture for all its mips for a while.
    pub fn forceResident(t: *const Textures, loop: *Loop, obj: usize, seconds: f32) void {
        const f = t.force orelse return;
        if (f.size > 64) return;
        var params: [64]u8 align(16) = @splat(0);
        @memcpy(params[f.params[0]..][0..4], std.mem.asBytes(&seconds));
        loop.call(obj, f.function, params[0..f.size]);
    }

    /// Whether it has `extras` to list inside it.
    pub fn hasExtras(t: *const Textures, ue: *const Unreal, obj: usize) bool {
        if (t.material != 0 and ue.isLive(obj, t.material)) return t.paramsOf(ue, obj) != null;
        if (t.base_material != 0 and ue.isLive(obj, t.base_material)) return t.refsOf(ue, obj) != null or t.streamingOf(ue, obj) != null;
        if (t.font != 0 and ue.isLive(obj, t.font)) return t.fontPages(ue, obj) != null;
        return false;
    }

    /// A loaded asset's own textures to list inside it: a material's parameters or textures, or a font's pages.
    pub fn extras(t: *const Textures, ue: *const Unreal, a: std.mem.Allocator, obj: usize, out: *std.ArrayList(Extra)) !void {
        if (t.material != 0 and ue.isLive(obj, t.material)) {
            const arr = t.paramsOf(ue, obj) orelse return;
            var buf: [256]u8 = undefined;
            for (0..arr.n) |i| {
                const at = arr.data + i * t.param_stride;
                if ((ue.mem.ptr(at + t.param_value_at) orelse 0) == 0) continue;
                const name = ue.fname(at + t.param_name_at, &buf) orelse continue;
                try out.append(a, .{ .name = try a.dupe(u8, name), .type = "Texture parameter" });
            }
        } else if (t.base_material != 0 and ue.isLive(obj, t.base_material)) {
            var buf: [256]u8 = undefined;
            if (t.refsOf(ue, obj)) |refs| for (0..refs.n) |i| {
                const tex = ue.mem.ptr(refs.data + i * P) orelse continue;
                if (t.kindOf(ue, tex) == null) continue;
                try addOnce(a, out, ue.nameOf(tex, &buf) orelse continue);
            };
            if (out.items.len > 0) return;
            const infos = t.streamingOf(ue, obj) orelse return;
            for (0..infos.n) |i| try addOnce(a, out, ue.fname(infos.data + i * t.info_stride + t.info_name_at, &buf) orelse continue);
        } else if (t.font != 0 and ue.isLive(obj, t.font)) {
            const pages = t.fontPages(ue, obj) orelse return;
            for (0..pages.len) |i| try out.append(a, .{ .name = try std.fmt.allocPrint(a, page_prefix ++ "{d}", .{i}), .type = "Font texture" });
        }
    }

    /// A material instance's texture by parameter name, or the one most like a base colour.
    fn materialTexture(t: *const Textures, ue: *const Unreal, obj: usize, param: []const u8) ?usize {
        const arr = t.paramsOf(ue, obj) orelse return null;
        var buf: [256]u8 = undefined;
        var best: usize = 0;
        var best_score: u8 = 0;
        for (0..arr.n) |i| {
            const at = arr.data + i * t.param_stride;
            const tex = ue.mem.ptr(at + t.param_value_at) orelse continue;
            const name = ue.fname(at + t.param_name_at, &buf) orelse continue;
            if (param.len > 0) {
                if (std.ascii.eqlIgnoreCase(name, param)) return tex;
                continue;
            }
            const score = colourScore(name);
            if (score > best_score) {
                best = tex;
                best_score = score;
            }
        }
        return if (best != 0) best else null;
    }

    /// A base material's texture by name, else the most base colour one; streaming ones by name to find.
    fn baseTexture(t: *const Textures, ue: *const Unreal, obj: usize, param: []const u8) ?Source {
        var buf: [256]u8 = undefined;
        var best: usize = 0;
        var best_score: u8 = 0;
        if (t.refsOf(ue, obj)) |refs| for (0..refs.n) |i| {
            const tex = ue.mem.ptr(refs.data + i * P) orelse continue;
            if (t.kindOf(ue, tex) == null) continue;
            const score = matchScore(ue.nameOf(tex, &buf) orelse continue, param);
            if (score > best_score) {
                best = tex;
                best_score = score;
            }
        };
        if (best != 0) return .{ .texture = best };
        const infos = t.streamingOf(ue, obj) orelse return null;
        var best_name: ?Unreal.FName = null;
        for (0..infos.n) |i| {
            const at = infos.data + i * t.info_stride + t.info_name_at;
            const score = matchScore(ue.fname(at, &buf) orelse continue, param);
            if (score > best_score) {
                best_name = ue.readName(at);
                best_score = score;
            }
        }
        return .{ .texture = 0, .by_name = best_name orelse return null };
    }

    fn refsOf(t: *const Textures, ue: *const Unreal, obj: usize) ?struct { data: usize, n: usize } {
        const arr = ue.mem.read(TArray, obj + (t.refs_at orelse return null)) orelse return null;
        if (arr.data == 0 or arr.num <= 0) return null;
        return .{ .data = arr.data, .n = @intCast(@min(arr.num, max_params)) };
    }

    fn streamingOf(t: *const Textures, ue: *const Unreal, obj: usize) ?struct { data: usize, n: usize } {
        const arr = ue.mem.read(TArray, obj + (t.streaming_at orelse return null)) orelse return null;
        if (arr.data == 0 or arr.num <= 0) return null;
        return .{ .data = arr.data, .n = @intCast(@min(arr.num, max_params)) };
    }

    fn paramsOf(t: *const Textures, ue: *const Unreal, obj: usize) ?struct { data: usize, n: usize } {
        const arr = ue.mem.read(TArray, obj + (t.params_at orelse return null)) orelse return null;
        if (arr.data == 0 or arr.num <= 0) return null;
        return .{ .data = arr.data, .n = @intCast(@min(arr.num, max_params)) };
    }

    fn fontPages(t: *const Textures, ue: *const Unreal, obj: usize) ?struct { ptr: usize, len: usize } {
        const arr = ue.mem.read(TArray, obj + (t.font_textures_at orelse return null)) orelse return null;
        if (arr.data == 0 or arr.num <= 0) return null;
        return .{ .ptr = arr.data, .len = @intCast(@min(arr.num, max_params)) };
    }

    /// Where its `FSlateBrush` is, for a brush asset or a UMG image.
    fn brushOf(t: *const Textures, ue: *const Unreal, obj: usize) ?usize {
        if (t.brush_asset != 0 and ue.isLive(obj, t.brush_asset)) return obj + (t.brush_asset_at orelse return null);
        if (t.image != 0 and ue.isLive(obj, t.image)) return obj + (t.image_brush_at orelse return null);
        return null;
    }

    fn vector2(t: *const Textures, ue: *const Unreal, at: usize) [2]f64 {
        _ = t;
        if (ue.layout.doubles) return ue.mem.read([2]f64, at) orelse .{ 0, 0 };
        const v = ue.mem.read([2]f32, at) orelse return .{ 0, 0 };
        return .{ v[0], v[1] };
    }
};

/// By a class's name, for what isn't loaded to look at, like the registry's or a request's.
pub fn previewableClass(name: []const u8) bool {
    if (std.mem.endsWith(u8, name, "Texture2D")) return true;
    for ([_][]const u8{ "TextureRenderTarget2D", "Texture2DDynamic", "MaterialInstanceConstant", "MaterialInstanceDynamic", "Material", "PaperSprite", "SlateBrushAsset", "Font" }) |n| {
        if (std.mem.eql(u8, name, n)) return true;
    }
    return false;
}

/// Asked for by name, only that one; else how much it sounds like a base colour.
fn matchScore(name: []const u8, param: []const u8) u8 {
    if (param.len > 0) return if (std.ascii.eqlIgnoreCase(name, param)) 1 else 0;
    return colourScore(name);
}

fn addOnce(a: std.mem.Allocator, out: *std.ArrayList(Extra), name: []const u8) !void {
    for (out.items) |e| if (std.mem.eql(u8, e.name, name)) return;
    try out.append(a, .{ .name = try a.dupe(u8, name), .type = "Texture" });
}

/// How much a parameter's name sounds like a base colour, 0 for no texture, 1 for any.
fn colourScore(name: []const u8) u8 {
    var buf: [64]u8 = undefined;
    const lower = std.ascii.lowerString(buf[0..@min(name.len, buf.len)], name[0..@min(name.len, buf.len)]);
    for ([_][]const u8{ "basecolor", "base_color", "base color", "albedo", "diffuse" }) |w| if (std.mem.indexOf(u8, lower, w) != null) return 4;
    for ([_][]const u8{ "color", "colour", "main" }) |w| if (std.mem.indexOf(u8, lower, w) != null) return 3;
    for ([_][]const u8{ "normal", "mask", "rough", "metal", "orm", "noise" }) |w| if (std.mem.indexOf(u8, lower, w) != null) return 1;
    return 2;
}

fn texels(v: f64) u32 {
    if (!(v > 0)) return 0;
    return @intFromFloat(@min(@round(v), 1 << 20));
}

fn sizeFields(ue: *const Unreal, class: usize) ?[2]usize {
    if (class == 0) return null;
    return .{ ue.offsetOf(class, "SizeX") orelse return null, ue.offsetOf(class, "SizeY") orelse return null };
}

fn fieldSize(ue: *const Unreal, obj: usize, at: ?[2]usize) [2]u32 {
    const f = at orelse return .{ 0, 0 };
    const x = ue.mem.read(i32, obj + f[0]) orelse 0;
    const y = ue.mem.read(i32, obj + f[1]) orelse 0;
    return .{ @intCast(@max(x, 0)), @intCast(@max(y, 0)) };
}

/// A whole number a UFunction gives, 0 if it can't.
fn intCall(loop: *Loop, obj: usize, call: ?Unreal.Call) u32 {
    const c = call orelse return 0;
    if (c.size > 64) return 0;
    var params: [64]u8 align(16) = @splat(0);
    loop.call(obj, c.function, params[0..c.size]);
    return @intCast(@max(std.mem.readInt(i32, params[c.params[0]..][0..4], .little), 0));
}

/// Each of `wants`, by package and name, in one pass over the objects. 0 for missing ones.
fn findAll(ue: *const Unreal, wants: []const [2][]const u8, out: []usize) void {
    @memset(out, 0);
    var buf: [256]u8 = undefined;
    var pkg_buf: [256]u8 = undefined;
    for (0..ue.objects.count()) |i| {
        const obj = ue.objects.get(i) orelse continue;
        const outer = ue.outerOf(obj) orelse continue;
        // Classes and structs sit right in their package
        if (ue.outerOf(outer) != null) continue;
        const name = ue.nameOf(obj, &buf) orelse continue;
        for (wants, out) |w, *o| {
            if (o.* != 0 or !std.ascii.eqlIgnoreCase(name, w[1])) continue;
            const pkg = ue.nameOf(outer, &pkg_buf) orelse continue;
            if (std.ascii.eqlIgnoreCase(pkg, w[0])) o.* = obj;
        }
    }
}

test "previewable classes" {
    try std.testing.expect(previewableClass("Texture2D") and previewableClass("LightMapTexture2D") and previewableClass("PaperSprite"));
    try std.testing.expect(!previewableClass("TextureCube") and !previewableClass("StaticMesh") and !previewableClass("MaterialFunction"));
}

test "by name, else by colour" {
    try std.testing.expectEqual(@as(u8, 1), matchScore("T_Sky", "t_sky"));
    try std.testing.expectEqual(@as(u8, 0), matchScore("T_Clouds", "T_Sky"));
    try std.testing.expect(matchScore("T_Sky_BaseColor", "") > matchScore("T_Sky_N", ""));
}

test "base colours first" {
    try std.testing.expect(colourScore("BaseColor_Tex") > colourScore("Normal"));
    try std.testing.expect(colourScore("Albedo") > colourScore("Tint Color"));
    try std.testing.expect(colourScore("Detail") > colourScore("ORM"));
}

test "texels" {
    try std.testing.expectEqual(@as(u32, 12), texels(11.6));
    try std.testing.expectEqual(@as(u32, 0), texels(-3));
    try std.testing.expectEqual(@as(u32, 0), texels(std.math.nan(f64)));
}
