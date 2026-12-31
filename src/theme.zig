const std = @import("std");

const ghost = @import("ghost");

const assert = std.debug.assert;

const Color = ghost.Color;
const ColorScheme = ghost.ColorScheme;

pub const FontStorage = struct {
    faces: [face_count_max][]const u8,
    regular: [font_bytes_max]u8,
    semibold: [font_bytes_max]u8,
};

pub const Fonts = struct {
    faces: []const []const u8,
    regular: []const u8,
};

pub const Scheme = enum {
    dark,
    light,
};

const SystemFont = struct {
    regular: []const u8,
    semibold: ?[]const u8,
};

pub const font_bytes_max: u32 = 4 * 1024 * 1024;
pub const font_medium = @embedFile("font_medium");
pub const font_regular = @embedFile("font_regular");
pub const font_semibold = @embedFile("font_semibold");
pub const font_faces = [_][]const u8{ font_medium, font_semibold };
pub const night = Color.rgb(0x18181b);
pub const night_header = Color.rgb(0x1e1e22);
pub const night_recess = Color.rgb(0x141417);
pub const night_selected = Color.rgb(0x34343a);
pub const night_surface = Color.rgb(0x222226);
pub const night_surface_high = Color.rgb(0x2a2a2f);
pub const night_surface_low = Color.rgb(0x1f1f23);

pub const palette_overrides: ghost.PaletteSchemes = .{
    .dark = .{
        .base = night_recess,
        .header = night_header,
        .surface = night_surface,
        .surface_high = night_surface_high,
        .surface_inverse = night_selected,
        .surface_low = night_surface_low,
        .tooltip = night_header,
        .window = night,
    },
};

const face_count_max: u32 = 1;

const system_fonts = [_]SystemFont{
    .{ .regular = "/usr/share/fonts/adwaita-sans-fonts/AdwaitaSans-Regular.ttf", .semibold = null },
    .{ .regular = "/usr/share/fonts/truetype/ubuntu/Ubuntu-R.ttf", .semibold = null },
    .{ .regular = "/usr/share/fonts/google-noto-vf/NotoSans[wght].ttf", .semibold = null },
    .{ .regular = "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf", .semibold = null },
    .{ .regular = "/usr/share/fonts/noto/NotoSans-Regular.ttf", .semibold = null },
    .{ .regular = "/usr/share/fonts/google-noto/NotoSans-Regular.ttf", .semibold = null },
    .{ .regular = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", .semibold = null },
    .{ .regular = "/usr/share/fonts/TTF/DejaVuSans.ttf", .semibold = null },
    .{ .regular = "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf", .semibold = null },
};

pub const stylesheet_source =
    \\label.brand { font-size: 18px; font-weight: 600; }
    \\label.display { font-size: 18px; font-weight: 600; }
    \\label.overline { color: palette(placeholder-text); font-size: 13px; font-weight: 600; }
    \\label.section { color: palette(placeholder-text); font-size: 13px; font-weight: 600; }
    \\label.caption { color: palette(placeholder-text); font-size: 13px; }
    \\label.caption-md { color: palette(placeholder-text); font-size: 14px; }
    \\label.entry { color: palette(placeholder-text); font-size: 13px; }
    \\box.banner-failure {
    \\    background-color: #f6dbdd; border: 1px solid #ecb4b8; border-radius: 6px;
    \\}
    \\box.banner-info { background-color: #dceee6; border: 1px solid #b5dccb; border-radius: 6px; }
    \\label.banner-failure { color: #9e1319; font-size: 14px; }
    \\label.banner-info { color: #1b714a; font-size: 14px; }
    \\button.banner-failure { color: #9e1319; }
    \\button.banner-info { color: #1b714a; }
    \\@media (prefers-color-scheme: dark) {
    \\    box.banner-failure { background-color: #3d2126; border: 1px solid #6b2931; }
    \\    box.banner-info { background-color: #23342f; border: 1px solid #2b5a46; }
    \\    label.banner-failure { color: #f08a8f; }
    \\    label.banner-info { color: #7cd4aa; }
    \\    button.banner-failure { color: #f08a8f; }
    \\    button.banner-info { color: #7cd4aa; }
    \\}
;

pub const sheet_capacity = ghost.stylesheet.Capacity.of(
    stylesheet_source,
    .rules,
) catch |err| @compileError(@errorName(err));

pub const Sheet = ghost.StylesheetType(sheet_capacity);

comptime {
    assert(font_regular.len > 0);
    assert(font_medium.len > 0);
    assert(font_semibold.len > 0);
    assert(stylesheet_source.len > 0);
}

pub fn color_scheme_of(scheme: Scheme) ColorScheme {
    assert(@backingInt(scheme) <= @backingInt(Scheme.light));

    const result: ColorScheme = switch (scheme) {
        .dark => .dark,
        .light => .light,
    };

    assert(scheme_of(result) == scheme);

    return result;
}

pub fn fonts_load(io: std.Io, storage: *FontStorage) Fonts {
    assert(storage.regular.len == font_bytes_max);
    assert(storage.semibold.len == font_bytes_max);

    for (system_fonts) |candidate| {
        const regular = font_read(io, candidate.regular, &storage.regular) orelse continue;

        if (candidate.semibold) |path| {
            if (font_read(io, path, &storage.semibold)) |semibold| {
                storage.faces[0] = semibold;

                return .{ .faces = storage.faces[0..1], .regular = regular };
            }
        }

        return .{ .faces = &.{}, .regular = regular };
    }

    return .{ .faces = &font_faces, .regular = font_regular };
}

pub fn scheme_of(scheme: ColorScheme) Scheme {
    assert(@backingInt(scheme) <= @backingInt(ColorScheme.dark));

    const result: Scheme = switch (scheme) {
        .dark => .dark,
        .light => .light,
    };

    assert(@backingInt(result) <= @backingInt(Scheme.light));

    return result;
}

pub fn sheet_parse(sheet: *Sheet) void {
    assert(stylesheet_source.len > 0);
    assert(sheet_capacity.rules_max > 0);

    sheet.parse(stylesheet_source, .rules) catch |err| {
        std.debug.panic("the native stylesheet did not parse: {t}", .{err});
    };

    assert(sheet.base.counts.rules > 0);
    assert(sheet.base.counts.rules <= sheet_capacity.rules_max);
}

fn font_file_read(io: std.Io, path: []const u8, buffer: []u8) error{FontUnavailable}![]const u8 {
    assert(path.len > 0);
    assert(buffer.len == font_bytes_max);

    return std.Io.Dir.cwd().readFile(io, path, buffer) catch return error.FontUnavailable;
}

fn font_read(io: std.Io, path: []const u8, buffer: []u8) ?[]const u8 {
    assert(path.len > 0);
    assert(buffer.len == font_bytes_max);

    const bytes = font_file_read(io, path, buffer) catch |err| switch (err) {
        error.FontUnavailable => return null,
    };

    if (bytes.len == 0) return null;

    assert(bytes.len <= buffer.len);

    return bytes;
}

const testing = std.testing;

const Pair = struct {
    background: Color,
    foreground: Color,
};

fn contrast(pair: Pair) f64 {
    assert(pair.background.alpha == 255);
    assert(pair.foreground.alpha > 0);

    const shown = pair.foreground.over(&pair.background);
    const top = luminance(shown);
    const bottom = luminance(pair.background);
    const result = (@max(top, bottom) + 0.05) / (@min(top, bottom) + 0.05);

    assert(result >= 1);
    assert(result <= 21);

    return result;
}

fn luminance(color: Color) f64 {
    assert(color.alpha == 255);

    const weights = [3]f64{ 0.2126, 0.7152, 0.0722 };
    const values = [3]u8{ color.red, color.green, color.blue };
    var result: f64 = 0;

    for (weights, values) |weight, value| {
        const ratio = @as(f64, @floatFromInt(value)) / 255;

        const linear = if (ratio <= 0.03928) ratio / 12.92 else std.math.pow(
            f64,
            (ratio + 0.055) / 1.055,
            2.4,
        );

        result += weight * linear;
    }

    assert(result >= 0);
    assert(result <= 1);

    return result;
}

test "the contrast measure gives 21 for black on white and 1 for a colour on itself" {
    try testing.expectApproxEqAbs(
        @as(f64, 21),
        contrast(.{ .background = Color.white, .foreground = Color.black }),
        0.01,
    );

    try testing.expectApproxEqAbs(
        @as(f64, 1),
        contrast(.{ .background = night, .foreground = night }),
        0.0001,
    );
}

test "the dark palette keeps captions legible and lifts each card off the page" {
    const caption = Color.white.faded(128);

    const pairs = [_]Pair{
        .{ .background = night, .foreground = caption },
        .{ .background = night_header, .foreground = caption },
        .{ .background = night_recess, .foreground = caption },
        .{ .background = night_surface, .foreground = caption },
        .{ .background = night_surface_high, .foreground = caption },
        .{ .background = night_selected, .foreground = Color.white },
    };

    for (pairs) |pair| {
        try testing.expect(contrast(pair) >= 4.5);
    }

    try testing.expect(luminance(night_recess) < luminance(night));
    try testing.expect(luminance(night) < luminance(night_surface));
    try testing.expect(luminance(night_surface) < luminance(night_surface_high));
}

test "scheme conversions round-trip between app and ghost" {
    for (std.enums.values(Scheme)) |scheme| {
        try testing.expectEqual(scheme, scheme_of(color_scheme_of(scheme)));
    }
}

test "the native stylesheet parses into its compile-time capacity" {
    var sheet: Sheet = undefined;

    sheet_parse(&sheet);

    try testing.expect(sheet.base.counts.rules > 0);
}

test "fonts_load always yields a non-empty regular font" {
    const storage = try testing.allocator.create(FontStorage);
    defer testing.allocator.destroy(storage);

    const loaded = fonts_load(testing.io, storage);

    try testing.expect(loaded.regular.len > 0);
}
