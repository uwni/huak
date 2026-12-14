//! Tests of wrapper-group tracks and timing: nested parametric transforms, native motion poses and fallbacks, SMIL timing, phases and trigger stages.
const std = @import("std");
const a = @import("../../../animation/root.zig");
const Path = @import("../../../drawing/path/Path.zig");
const t = std.testing;
const testing = @import("testing.zig");
const svg_animation = @import("../animation.zig");
const encodeAnimatedSvg = svg_animation.encodeAnimatedSvg;
const encodeSmil = testing.encodeSmil;
const fixture = testing.fixture;

test "parametric transforms are nested continuously and shared glyph definitions stay unchanged" {
    const tracks = [_]a.Track{
        .{ .target = 7, .timing = .{ .duration_seconds = 2, .repeat = true }, .property = .{ .translate = &.{ .{ .time = 0, .value = .{ .x = 10, .y = 20 } }, .{ .time = 1, .value = .{ .x = 50, .y = 60 } } } } },
        .{ .target = 7, .timing = .{ .duration_seconds = 2, .repeat = true }, .property = .{ .rotate = .{ .keys = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = std.math.pi } } } } },
        .{ .target = 9, .timing = .{ .duration_seconds = 2, .repeat = true }, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0.2 }, .{ .time = 1, .value = 1 } } } },
    };
    const result = try encodeSmil(t.allocator, fixture, &.{ .tracks = &tracks });
    defer t.allocator.free(result);
    try t.expect(std.mem.find(u8, result, "<g transform=\"translate(10 20)\"><animateTransform") != null);
    // Wrappers never carry IDs.
    try t.expect(std.mem.find(u8, result, " id=\"") == null);
    try t.expect(std.mem.find(u8, result, "values=\"10 20;50 60\"") != null);
    try t.expect(std.mem.find(u8, result, "values=\"0 0 0;180 0 0\"") != null);
    try t.expect(std.mem.find(u8, result, "transform='translate(5 6)'") != null);
    try t.expect(std.mem.find(u8, result, "<defs><path id='glyph' d='M0 0L1 1'/></defs>") != null);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, result, "<defs>"));
    try t.expect(std.mem.find(u8, result, "<g opacity=\"0.2\">") != null);
}

test "native motion uses exact fallback pose without double translation and constant motion stays static" {
    const route = Path.View.literal(&.{ .{ .move = .{ .x = 20, .y = 30 } }, .{ .line = .{ .x = 100, .y = 30 } } });
    const dynamic: a.Animation = .{ .tracks = &.{.{ .target = 7, .timing = .{ .duration_seconds = 2 }, .property = .{ .motion = .{ .path = route, .keys = &.{ .{ .time = 0, .value = 0.25 }, .{ .time = 1, .value = 0.75 } } } } }} };
    const result = try encodeSmil(t.allocator, fixture, &dynamic);
    defer t.allocator.free(result);
    try expectMotionPose(result, 40, 30, 0);
    try t.expect(std.mem.find(u8, result, "<animateTransform attributeName=\"transform\" type=\"translate\" additive=\"replace\" values=\"0 0;0 0\" calcMode=\"discrete\"") != null);
    try t.expect(std.mem.find(u8, result, "<set") == null);
    try t.expect(std.mem.find(u8, result, "<animateMotion path=\"M 20 30 L 100 30 \" rotate=\"0\" keyPoints=\"0.25;0.75\"") != null);
    const fixed: a.Animation = .{ .tracks = &.{.{ .target = 7, .timing = .{ .duration_seconds = 2, .repeat = true }, .property = .{ .motion = .{ .path = route, .rotate = .auto_reverse, .keys = &.{ .{ .time = 0, .value = 0.5 }, .{ .time = 1, .value = 0.5 } } } } }} };
    const still = try encodeSmil(t.allocator, fixture, &fixed);
    defer t.allocator.free(still);
    try expectMotionPose(still, 60, 30, 180);
    try t.expect(std.mem.find(u8, still, "<animate") == null);
    try t.expect(std.mem.find(u8, still, "<set") == null);
}

test "motion fallbacks match SVG at exact corners subpath jumps and move-only paths" {
    const corner = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 10, .y = 0 } }, .{ .line = .{ .x = 10, .y = 10 } } });
    const jump = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 10, .y = 0 } }, .{ .move = .{ .x = 1000, .y = 1000 } }, .{ .line = .{ .x = 1000, .y = 1010 } } });
    for ([_]Path.View{ corner, jump }) |route| {
        const animation: a.Animation = .{ .tracks = &.{.{ .target = 7, .timing = .{ .duration_seconds = 2, .repeat = true }, .property = .{ .motion = .{
            .path = route,
            .rotate = .auto,
            .keys = &.{ .{ .time = 0, .value = 0.5 }, .{ .time = 1, .value = 1 } },
        } } }} };
        const output = try encodeSmil(t.allocator, fixture, &animation);
        defer t.allocator.free(output);
        try expectMotionPose(output, 10, 0, 0);
    }
    const moves = Path.View.literal(&.{ .{ .move = .{ .x = 20, .y = 30 } }, .{ .move = .{ .x = 50, .y = 60 } } });
    const animation: a.Animation = .{ .tracks = &.{.{ .target = 7, .timing = .{ .duration_seconds = 2, .repeat = true }, .property = .{ .motion = .{ .path = moves, .rotate = .auto } } }} };
    const output = try encodeSmil(t.allocator, fixture, &animation);
    defer t.allocator.free(output);
    try expectMotionPose(output, 50, 60, 0);
}

fn expectMotionPose(svg: []const u8, x: f64, y: f64, angle: f64) !void {
    // The motion wrapper; the static fixture quotes its attributes with '.
    const needle = "<g transform=\"translate(";
    const begin = (std.mem.find(u8, svg, needle) orelse return error.TestUnexpectedResult) + needle.len;
    const end = std.mem.findScalarPos(u8, svg, begin, '"').?;
    var values = std.mem.tokenizeAny(u8, svg[begin..end], " ()");
    try t.expectApproxEqAbs(x, try std.fmt.parseFloat(f64, values.next().?), 1e-5);
    try t.expectApproxEqAbs(y, try std.fmt.parseFloat(f64, values.next().?), 1e-5);
    try t.expectEqualStrings("rotate", values.next().?);
    try t.expectApproxEqAbs(angle, try std.fmt.parseFloat(f64, values.next().?), 1e-7);
}

test "SMIL timing omits defaults and numbers follow Typst's SVG precision" {
    // Evenly spaced linear keys, begin at 0, linear calcMode and the freeze of
    // an endless loop are all SMIL defaults.
    var keys: [26]a.ScalarKey = undefined;
    for (&keys, 0..) |*key, index| key.* = .{ .time = @as(f64, @floatFromInt(index)) / 25.0, .value = if (index % 2 == 0) 0.30974058379240427 else 0.1 };
    const looped = try encodeSmil(t.allocator, fixture, &.{ .tracks = &.{.{ .target = 9, .timing = .{ .duration_seconds = 60, .repeat = true }, .property = .{ .opacity = &keys } }} });
    defer t.allocator.free(looped);
    try t.expect(std.mem.find(u8, looped, "<g opacity=\"0.309740584\"><animate attributeName=\"opacity\" values=\"0.309740584;0.1;0.309740584;") != null);
    try t.expect(std.mem.find(u8, looped, ";0.1\" dur=\"60s\" repeatCount=\"indefinite\"/>") != null);
    for ([_][]const u8{ "keyTimes", "calcMode", "begin", "fill=\"freeze\"" }) |omitted| try t.expect(std.mem.find(u8, looped, omitted) == null);
    // Uneven, discrete and motion timing stay explicit, as does the freeze of
    // a single run.
    const route = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 10, .y = 0 } } });
    const explicit = try encodeSmil(t.allocator, fixture, &.{ .tracks = &.{
        .{ .target = 7, .timing = .{ .duration_seconds = 2 }, .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 0.37, .value = .{ .x = 1, .y = 0 } }, .{ .time = 1, .value = .{ .x = 2, .y = 0 } } } } },
        .{ .target = 9, .timing = .{ .duration_seconds = 2 }, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 0.5, .value = 1 }, .{ .time = 1, .value = 0 } } }, .easing = .discrete },
        .{ .target = 9, .timing = .{ .duration_seconds = 2 }, .property = .{ .motion = .{ .path = route } } },
    } });
    defer t.allocator.free(explicit);
    try t.expect(std.mem.find(u8, explicit, "values=\"0 0;1 0;2 0\" dur=\"2s\" fill=\"freeze\" keyTimes=\"0;0.37;1\"/>") != null);
    try t.expect(std.mem.find(u8, explicit, "values=\"0;1;0\" dur=\"2s\" fill=\"freeze\" calcMode=\"discrete\" keyTimes=\"0;0.5;1\"/>") != null);
    try t.expect(std.mem.find(u8, explicit, "keyPoints=\"0;1\" dur=\"2s\" fill=\"freeze\" calcMode=\"linear\" keyTimes=\"0;1\"/>") != null);
    try t.expect(std.mem.find(u8, explicit, "repeatCount") == null);
    try t.expect(std.mem.find(u8, explicit, "begin") == null);
}

test "SMIL writes phases as begin offsets over evaluated start states" {
    const pulse = [_]a.ScalarKey{ .{ .time = 0, .value = 0.2 }, .{ .time = 0.5, .value = 1 }, .{ .time = 1, .value = 0.2 } };
    // A loop runs three quarters ahead, starting on the falling half.
    const looped = try encodeSmil(t.allocator, fixture, &.{ .tracks = &.{.{ .target = 9, .timing = .{ .duration_seconds = 4, .repeat = true, .phase = -0.25 }, .property = .{ .opacity = &pulse } }} });
    defer t.allocator.free(looped);
    try t.expect(std.mem.find(u8, looped, "<g opacity=\"0.6\"><animate attributeName=\"opacity\" values=\"0.2;1;0.2\" dur=\"4s\" begin=\"-3s\" repeatCount=\"indefinite\"/>") != null);
    // A single run starts a quarter cycle late and holds its first key.
    const late = try encodeSmil(t.allocator, fixture, &.{ .tracks = &.{.{ .target = 9, .timing = .{ .duration_seconds = 4, .phase = -0.25 }, .property = .{ .opacity = &pulse } }} });
    defer t.allocator.free(late);
    try t.expect(std.mem.find(u8, late, "<g opacity=\"0.2\"><animate attributeName=\"opacity\" values=\"0.2;1;0.2\" dur=\"4s\" begin=\"1s\" fill=\"freeze\"/>") != null);
}

test "triggered stages emit one indefinite SMIL anchor per trigger and sync stage tracks" {
    const route = Path.View.literal(&.{ .{ .move = .{ .x = 20, .y = 30 } }, .{ .line = .{ .x = 100, .y = 30 } } });
    const tracks = [_]a.Track{
        // Stage 1: translate + delayed opacity (base opacity=0 comes from the track's start key).
        .{ .target = 7, .timing = .{ .stage = 1, .duration_seconds = 0.8 }, .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 50, .y = 0 } } } } },
        .{ .target = 9, .timing = .{ .stage = 1, .delay_seconds = 0.3, .duration_seconds = 0.4 }, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } } },
        // Stage 2: relay translate on same wrapper + motion with synced fallback.
        .{ .target = 7, .timing = .{ .stage = 2, .duration_seconds = 0.6 }, .property = .{ .translate = &.{ .{ .time = 0, .value = .{ .x = 50, .y = 0 } }, .{ .time = 1, .value = .{ .x = 100, .y = 20 } } } } },
        .{ .target = 9, .timing = .{ .stage = 2, .duration_seconds = 1.0 }, .property = .{ .motion = .{ .path = route } } },
    };
    const result = try encodeAnimatedSvg(t.allocator, fixture, &.{ .stage_count = 3, .tracks = &tracks });
    defer t.allocator.free(result);
    // Exactly two indefinite trigger anchors (stage 1 and stage 2) with no synthetic dur.
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, result, "begin=\"indefinite\"/>"));
    try t.expect(std.mem.find(u8, result, "0.001s") == null);
    const anchor_prefix = "<set id=\"";
    const s1_start = (std.mem.find(u8, result, anchor_prefix) orelse return error.TestUnexpectedResult) + anchor_prefix.len;
    const s1_end = std.mem.findScalarPos(u8, result, s1_start, '"').?;
    const s1_id = result[s1_start..s1_end];
    try t.expect(std.mem.startsWith(u8, s1_id, "huak-e"));
    try t.expect(std.mem.endsWith(u8, s1_id, "-s1"));
    const s2_start = (std.mem.findPos(u8, result, s1_end, anchor_prefix) orelse return error.TestUnexpectedResult) + anchor_prefix.len;
    const s2_end = std.mem.findScalarPos(u8, result, s2_start, '"').?;
    const s2_id = result[s2_start..s2_end];
    try t.expect(std.mem.endsWith(u8, s2_id, "-s2"));
    // Both translate tracks share one wrapper group on target 7.
    var buf: [256]u8 = undefined;
    try t.expect(std.mem.find(u8, result, try std.mem.print(&buf, "values=\"0 0;50 0\" dur=\"0.8s\" begin=\"{s}.begin\" fill=\"freeze\"/>", .{s1_id})) != null);
    try t.expect(std.mem.find(u8, result, try std.mem.print(&buf, "values=\"50 0;100 20\" dur=\"0.6s\" begin=\"{s}.begin\" fill=\"freeze\"/>", .{s2_id})) != null);
    try t.expect(std.mem.find(u8, result, try std.mem.print(&buf, "<g opacity=\"0\"><animate attributeName=\"opacity\" values=\"0;1\" dur=\"0.4s\" begin=\"{s}.begin+0.3s\" fill=\"freeze\"/>", .{s1_id})) != null);
    // Motion fallback clear and animateMotion both sync to stage 2.
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, result, try std.mem.print(&buf, "dur=\"1s\" begin=\"{s}.begin\" fill=\"freeze\"", .{s2_id})));
    try t.expect(std.mem.find(u8, result, "<style>") == null);
    // Different keyframe values or easing on the same static SVG get distinct trigger IDs.
    var alt = tracks;
    alt[0].property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 99, .y = 0 } } } };
    const other = try encodeAnimatedSvg(t.allocator, fixture, &.{ .stage_count = 3, .tracks = &alt });
    defer t.allocator.free(other);
    const o1_start = (std.mem.find(u8, other, anchor_prefix) orelse return error.TestUnexpectedResult) + anchor_prefix.len;
    const o1_end = std.mem.findScalarPos(u8, other, o1_start, '"').?;
    try t.expect(!std.mem.eql(u8, s1_id, other[o1_start..o1_end]));
}

test "zero-duration triggered attributes emit native SMIL set and reject transform or motion" {
    const p0 = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 10, .y = 0 } } });
    const p1 = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 30, .y = 0 } }, .{ .line = .{ .x = 15, .y = 20 } }, .close });
    const tracks = [_]a.Track{
        .{ .target = 9, .timing = .{ .stage = 1, .delay_seconds = 0.25, .duration_seconds = 0 }, .property = .{ .opacity = &.{ .{ .time = 0, .value = 1 }, .{ .time = 1, .value = 0 } } } },
        .{ .target = 7, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = .{ .fill = &.{ .{ .time = 0, .value = .black }, .{ .time = 1, .value = .{ .r = 1 } } } } },
        .{ .target = 7, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = .{ .stroke_width = &.{ .{ .time = 0, .value = 1 }, .{ .time = 1, .value = 4 } } } },
        .{ .target = 7, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = .{ .path = &.{ .{ .time = 0, .value = p0 }, .{ .time = 1, .value = p1 } } } },
    };
    const result = try encodeAnimatedSvg(t.allocator, fixture, &.{ .stage_count = 2, .tracks = &tracks });
    defer t.allocator.free(result);
    try t.expect(std.mem.find(u8, result, "dur=") == null);
    try t.expect(std.mem.find(u8, result, "fill=\"freeze\"") == null);
    const anchor_prefix = "<set id=\"";
    const s1_start = (std.mem.find(u8, result, anchor_prefix) orelse return error.TestUnexpectedResult) + anchor_prefix.len;
    const s1_end = std.mem.findScalarPos(u8, result, s1_start, '"').?;
    const s1 = result[s1_start..s1_end];
    var buf: [256]u8 = undefined;
    try t.expect(std.mem.find(u8, result, try std.mem.print(&buf, "<g opacity=\"1\"><set attributeName=\"opacity\" to=\"0\" begin=\"{s}.begin+0.25s\"/>", .{s1})) != null);
    try t.expect(std.mem.find(u8, result, try std.mem.print(&buf, "<set attributeName=\"fill\" to=\"rgb(255,0,0)\" begin=\"{s}.begin\"/>", .{s1})) != null);
    try t.expect(std.mem.find(u8, result, try std.mem.print(&buf, "<set attributeName=\"stroke-width\" to=\"4\" begin=\"{s}.begin\"/>", .{s1})) != null);
    try t.expect(std.mem.find(u8, result, try std.mem.print(&buf, "<set attributeName=\"d\" to=\"M 0 0 L 30 0 L 15 20 Z \" begin=\"{s}.begin\"/>", .{s1})) != null);
    // Transform and motion do not have a native SMIL `<set>` and fail explicitly at duration 0.
    const bad_tr = [_]a.Track{.{ .target = 7, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 40, .y = 10 } } } } }};
    try t.expectError(error.InvalidTiming, encodeAnimatedSvg(t.allocator, fixture, &.{ .stage_count = 2, .tracks = &bad_tr }));
}
