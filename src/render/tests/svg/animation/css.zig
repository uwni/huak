//! Tests of the CSS encoding: shared keyframes, phases as delays, reduced motion, sequential stage-0 animations, paint and motion classes beside SMIL tracks.
const std = @import("std");
const a = @import("../../../../animation/root.zig");
const Path = @import("drawing").Path;
const CssEncoder = @import("../../../svg/CssEncoder.zig");
const t = std.testing;
const svg_animation = @import("../../../svg/animation.zig");
const testing = @import("testing.zig");
const encodeAnimatedSvg = svg_animation.encodeAnimatedSvg;
const fixture = testing.fixture;
const encodeSmil = testing.encodeSmil;

/// Whether `svg` contains the text that `format` makes of `args`.
fn contains(svg: []const u8, comptime format: []const u8, args: anytype) !bool {
    var buffer: [512]u8 = undefined;
    return std.mem.find(u8, svg, try std.mem.print(&buffer, format, args)) != null;
}

test "CSS shares keyframes, writes phases as delays and keeps start states for reduced motion" {
    const pulse = [_]a.ScalarKey{ .{ .time = 0, .value = 0.2 }, .{ .time = 0.5, .value = 1 }, .{ .time = 1, .value = 0.2 } };
    const tracks = [_]a.Track{
        .{ .target = 7, .timing = .{ .duration_seconds = 4, .repeat = true }, .property = .{ .opacity = &pulse } },
        .{ .target = 9, .timing = .{ .duration_seconds = 4, .repeat = true, .phase = 0.25 }, .property = .{ .opacity = &pulse } },
    };
    const result = try encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &tracks });
    defer t.allocator.free(result);
    // One keyframes and one class serve both; the second differs by its delay.
    const body = "0%{opacity:0.2}50%{opacity:1}100%{opacity:0.2}";
    const keyframes: CssEncoder.Name = .of(.keyframes, body);
    var rule: [128]u8 = undefined;
    const rule_text = try std.mem.print(&rule, "animation:{f} 4s linear infinite", .{keyframes});
    const class: CssEncoder.Name = .of(.class, rule_text);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, result, "@keyframes"));
    try t.expect(try contains(result, "<g opacity=\"0.2\" class=\"{f}\">", .{class}));
    // A quarter cycle in, the pulse is halfway up: its start state is 0.6.
    try t.expect(try contains(result, "<g opacity=\"0.6\" class=\"{f}\" style=\"animation-delay:-1s\">", .{class}));
    try t.expect(try contains(result, "<style>@keyframes {f}{{{s}}}@media (prefers-reduced-motion:no-preference){{.{f}{{{s}}}}}</style></svg>", .{ keyframes, body, class, rule_text }));
    try t.expect(std.mem.find(u8, result, "<animate") == null);
}

test "CSS end fallback selects the last key in time order without changing the stylesheet" {
    const route = Path.View.literal(&.{ .{ .move = .{ .x = 20, .y = 30 } }, .{ .line = .{ .x = 100, .y = 30 } } });
    var tracks = [_]a.Track{
        .{ .target = 7, .timing = .{ .delay_seconds = 1 }, .property = .{ .translate = &.{ .{ .time = 0, .value = .{ .x = 10, .y = 0 } }, .{ .time = 1, .value = .{ .x = 10, .y = 20 } } } } },
        .{ .target = 7, .timing = .{ .phase = 0.5 }, .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 10, .y = 0 } } } } },
        .{ .target = 7, .property = .{ .stroke_width = &.{ .{ .time = 0, .value = 1 }, .{ .time = 1, .value = 3 } } } },
        .{ .target = 9, .timing = .{ .phase = -0.25 }, .property = .{ .motion = .{ .path = route, .keys = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 0.75 } } } } },
    };
    const start = try encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &tracks });
    defer t.allocator.free(start);
    for (&tracks) |*track| track.fallback = .end;
    const end = try encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &tracks });
    defer t.allocator.free(end);
    try t.expect(std.mem.find(u8, start, "transform=\"translate(5 0)\"") != null);
    try t.expect(std.mem.find(u8, end, "transform=\"translate(10 20)\"") != null);
    try t.expect(std.mem.find(u8, end, "stroke-width=\"3\"") != null);
    try t.expect(std.mem.find(u8, end, "transform=\"translate(80 30) rotate(0)\"") != null);
    try t.expect(std.mem.find(u8, end, "animation-delay:0.25s;offset-distance:75%") != null);
    try t.expectEqualStrings(start[std.mem.find(u8, start, "<style>").?..], end[std.mem.find(u8, end, "<style>").?..]);
    tracks[0].fallback = .start;
    try t.expectError(error.ConflictingAnimationFallback, encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &tracks }));
}

test "CSS end fallback rejects channels without a finite CSS run or backwards fill" {
    var tracks = [_]a.Track{.{ .target = 7, .fallback = .end, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } } }};
    const animation: a.Animation = .{ .stage_count = 2, .tracks = &tracks };
    try t.expectError(error.InvalidAnimationFallback, encodeSmil(t.allocator, fixture, &animation));
    for ([_]a.Timing{ .{ .repeat = true }, .{ .stage = 1 }, .{ .duration_seconds = 0, .delay_seconds = 1 } }) |timing| {
        tracks[0].timing = timing;
        try t.expectError(error.InvalidAnimationFallback, encodeAnimatedSvg(t.allocator, fixture, &animation));
    }
}

test "CSS paints and motion use classes while tracks marked smil keep SMIL" {
    const first = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 10, .y = 10 } }, .close });
    const last = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 30, .y = 20 } }, .close });
    const route = Path.View.literal(&.{ .{ .move = .{ .x = 20, .y = 30 } }, .{ .line = .{ .x = 100, .y = 30 } } });
    const tracks = [_]a.Track{
        .{ .target = 7, .timing = .{ .duration_seconds = 3 }, .property = .{ .fill = &.{ .{ .time = 0, .value = .{ .r = 0, .g = 0, .b = 1, .a = 0.4 } }, .{ .time = 1, .value = .{ .r = 1, .g = 0, .b = 0 } } } }, .easing = .{ .spline = .{ .x1 = 0.3, .y1 = 0, .x2 = 0.7, .y2 = 1 } } },
        .{ .target = 7, .timing = .{ .duration_seconds = 3 }, .property = .{ .path = &.{ .{ .time = 0, .value = first }, .{ .time = 1, .value = last } } }, .smil = true },
        .{ .target = 9, .timing = .{ .duration_seconds = 3 }, .property = .{ .motion = .{ .path = route, .rotate = .auto } } },
    };
    const result = try encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &tracks });
    defer t.allocator.free(result);
    const fill_body = "0%{fill:rgb(0,0,255);fill-opacity:0.4}100%{fill:rgb(255,0,0);fill-opacity:1}";
    const fill_keyframes: CssEncoder.Name = .of(.keyframes, fill_body);
    var fill_rule: [128]u8 = undefined;
    const fill_text = try std.mem.print(&fill_rule, "animation:{f} 3s cubic-bezier(0.3,0,0.7,1) both", .{fill_keyframes});
    const fill_class: CssEncoder.Name = .of(.class, fill_text);
    try t.expect(try contains(result, "fill=\"rgb(0,0,255)\" fill-opacity=\"0.4\" d=\"M 0 0 L 10 10 Z \" class=\"{f}\"><animate attributeName=\"d\"", .{fill_class}));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, result, "<animate"));
    try t.expect(try contains(result, "@keyframes {f}{{{s}}}", .{ fill_keyframes, fill_body }));
    try t.expect(try contains(result, ".{f}{{{s}}}", .{ fill_class, fill_text }));
    // Motion trades the group's start pose for a place on the path.
    const motion_body = "0%{offset-distance:0%}100%{offset-distance:100%}";
    const motion_keyframes: CssEncoder.Name = .of(.keyframes, motion_body);
    var motion_rule: [160]u8 = undefined;
    const motion_text = try std.mem.print(&motion_rule, "transform:none;offset-path:path(\"M 20 30 L 100 30 \");offset-rotate:auto;animation:{f} 3s linear both", .{motion_keyframes});
    const motion_class: CssEncoder.Name = .of(.class, motion_text);
    try t.expect(try contains(result, "<g transform=\"translate(20 30) rotate(0)\" class=\"{f}\">", .{motion_class}));
    try t.expect(try contains(result, "@keyframes {f}{{{s}}}", .{ motion_keyframes, motion_body }));
    try t.expect(try contains(result, ".{f}{{{s}}}", .{ motion_class, motion_text }));
    // Half a run ahead, the start pose lies halfway along the route; written
    // inline, the distance keeps it there when a page removes the animation.
    var phased = tracks;
    phased[2].timing.phase = 0.5;
    const ahead = try encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &phased });
    defer t.allocator.free(ahead);
    try t.expect(try contains(ahead, "<g transform=\"translate(60 30) rotate(0)\" class=\"{f}\" style=\"animation-delay:-1.5s;offset-distance:50%\">", .{motion_class}));
    const styled = "<svg xmlns='http://www.w3.org/2000/svg'><g data-typst-label='libtypst-object-7'><path class='x' fill='red' d='M0 0L1 1'/></g></svg>";
    const fill: a.Track = tracks[0];
    try t.expectError(error.StyledPathTarget, encodeAnimatedSvg(t.allocator, styled, &.{ .tracks = &.{fill} }));
    const kept = try encodeSmil(t.allocator, styled, &.{ .tracks = &.{fill} });
    t.allocator.free(kept);
}

test "CSS encodes sequential stage-0 tracks on one property with forwards continuation" {
    const tracks = [_]a.Track{
        .{ .target = 7, .timing = .{ .delay_seconds = 0, .duration_seconds = 0.5 }, .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 50, .y = 0 } } } } },
        .{ .target = 7, .timing = .{ .delay_seconds = 0.5, .duration_seconds = 0.5 }, .property = .{ .translate = &.{ .{ .time = 0, .value = .{ .x = 50, .y = 0 } }, .{ .time = 1, .value = .{ .x = 50, .y = 30 } } } } },
    };
    const result = try encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &tracks });
    defer t.allocator.free(result);
    try t.expect(std.mem.find(u8, result, "0.5s linear both,huak-k") != null);
    try t.expect(std.mem.find(u8, result, "0.5s linear forwards") != null);
    try t.expect(std.mem.find(u8, result, "style=\"animation-delay:0s,0.5s\"") != null);
    try t.expect(std.mem.find(u8, result, "<animate") == null);
    // A delayed zero-duration set uses `forwards` so the start state holds until delay.
    const delayed_set = [_]a.Track{
        .{ .target = 7, .timing = .{ .delay_seconds = 1, .duration_seconds = 0 }, .property = .{ .opacity = &.{ .{ .time = 0, .value = 1 }, .{ .time = 1, .value = 0 } } } },
    };
    const jumped = try encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &delayed_set });
    defer t.allocator.free(jumped);
    try t.expect(std.mem.find(u8, jumped, "<g opacity=\"1\"") != null);
    try t.expect(std.mem.find(u8, jumped, "0s linear forwards") != null);
    try t.expect(std.mem.find(u8, jumped, "style=\"animation-delay:1s\"") != null);
}

test "CSS channels sort chronologically, elide channel-constant alpha and defer multi-path motion to SMIL" {
    // Unsorted stage-0 tracks still emit in chronological order (`0s` both before `0.5s` forwards).
    const unsorted = [_]a.Track{
        .{ .target = 7, .timing = .{ .delay_seconds = 0.5, .duration_seconds = 0.5 }, .property = .{ .translate = &.{ .{ .time = 0, .value = .{ .x = 50, .y = 0 } }, .{ .time = 1, .value = .{ .x = 50, .y = 30 } } } } },
        .{ .target = 7, .timing = .{ .delay_seconds = 0, .duration_seconds = 0.5 }, .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 50, .y = 0 } } } } },
    };
    const ordered = try encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &unsorted });
    defer t.allocator.free(ordered);
    try t.expect(std.mem.find(u8, ordered, "style=\"animation-delay:0s,0.5s\"") != null);
    try t.expect(std.mem.find(u8, ordered, "0.5s linear both,huak-k") != null);

    // Delayed continuation after a delayed set keeps `forwards` on both tracks.
    const after_set = [_]a.Track{
        .{ .target = 7, .timing = .{ .delay_seconds = 0.5, .duration_seconds = 0 }, .property = .{ .opacity = &.{ .{ .time = 0, .value = 1 }, .{ .time = 1, .value = 0 } } } },
        .{ .target = 7, .timing = .{ .delay_seconds = 1, .duration_seconds = 0.5 }, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } } },
    };
    const held = try encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &after_set });
    defer t.allocator.free(held);
    try t.expect(std.mem.find(u8, held, "<g opacity=\"1\"") != null);
    try t.expect(std.mem.find(u8, held, "0s linear forwards,") != null);
    try t.expect(std.mem.find(u8, held, "0.5s linear forwards") != null);
    try t.expect(std.mem.find(u8, held, " both") == null);

    // Multi-track opaque fill elides constant fill-opacity across every track.
    const opaque_fills = [_]a.Track{
        .{ .target = 7, .timing = .{ .delay_seconds = 0, .duration_seconds = 0.5 }, .property = .{ .fill = &.{ .{ .time = 0, .value = .{ .b = 1 } }, .{ .time = 1, .value = .{ .r = 1 } } } } },
        .{ .target = 7, .timing = .{ .delay_seconds = 0.5, .duration_seconds = 0.5 }, .property = .{ .fill = &.{ .{ .time = 0, .value = .{ .r = 1 } }, .{ .time = 1, .value = .{ .g = 1 } } } } },
    };
    const filled = try encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &opaque_fills });
    defer t.allocator.free(filled);
    try t.expect(std.mem.find(u8, filled, "fill-opacity:") == null);

    // Sequential stage-0 motions on distinct routes use SMIL so both routes animate.
    const route_a = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 20, .y = 0 } } });
    const route_b = Path.View.literal(&.{ .{ .move = .{ .x = 20, .y = 0 } }, .{ .line = .{ .x = 20, .y = 30 } } });
    const motions = [_]a.Track{
        .{ .target = 9, .timing = .{ .delay_seconds = 0, .duration_seconds = 0.5 }, .property = .{ .motion = .{ .path = route_a } } },
        .{ .target = 9, .timing = .{ .delay_seconds = 0.5, .duration_seconds = 0.5 }, .property = .{ .motion = .{ .path = route_b } } },
    };
    const moved = try encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &motions });
    defer t.allocator.free(moved);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, moved, "<animateMotion "));
    try t.expect(std.mem.find(u8, moved, "offset-path:") == null);
}
