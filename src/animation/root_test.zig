//! Tests of typed animation tracks, timing windows, phases, validation order
//! and native `<set>` instant-timing boundaries.
const std = @import("std");
const a = @import("root.zig");
const Path = @import("../drawing/path/Path.zig");

const Animation = a.Animation;
const Error = a.Error;
const PointKey = a.PointKey;
const Property = a.Property;
const ScalarKey = a.ScalarKey;
const Track = a.Track;

fn expectValidationError(expected: Error, animation: Animation) !void {
    try std.testing.expectError(expected, animation.validate());
}

test "animation retains typed object tracks with continuous times and radian angles" {
    const tracks = [_]Track{
        .{ .target = 1, .timing = .{ .duration_seconds = 2 }, .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 100, .y = 30 } } } } },
        .{ .target = 1, .timing = .{ .duration_seconds = 2 }, .property = .{ .rotate = .{ .keys = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = std.math.pi } } } }, .easing = .{ .spline = .{ .x1 = 0.4, .y1 = 0, .x2 = 0.6, .y2 = 1 } } },
    };
    try (Animation{ .tracks = &tracks }).validate();
}

test "invalid keys conflicts opacity easing stages and path topology fail explicitly" {
    var track: Track = .{ .target = 1, .timing = .{ .duration_seconds = 2 }, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } } };
    var animation: Animation = .{ .tracks = &.{track} };
    try animation.validate();
    animation.tracks = &.{ track, track };
    try std.testing.expectError(error.ConflictingTracks, animation.validate());
    // Sequential touching tracks and tracks in different stages do not conflict.
    var next_seq = track;
    next_seq.timing.delay_seconds = 2;
    try (Animation{ .tracks = &.{ track, next_seq } }).validate();
    var next_stage = track;
    next_stage.timing.stage = 1;
    try (Animation{ .stage_count = 2, .tracks = &.{ track, next_stage } }).validate();
    try std.testing.expectError(error.InvalidTiming, (Animation{ .stage_count = 1, .tracks = &.{next_stage} }).validate());
    track.property.opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 0.5, .value = 1 } };
    animation.tracks = &.{track};
    try std.testing.expectError(error.InvalidKeys, animation.validate());
    track.property.opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 2 } };
    animation.tracks = &.{track};
    try std.testing.expectError(error.InvalidOpacity, animation.validate());
    const p0 = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 5, .y = 5 } } });
    const p1 = Path.View.literal(&.{ .{ .move = .zero }, .{ .cubic = .{ .c1 = .zero, .c2 = .zero, .end = .{ .x = 5, .y = 5 } } } });
    animation.tracks = &.{.{ .target = 2, .property = .{ .path = &.{ .{ .time = 0, .value = p0 }, .{ .time = 1, .value = p1 } } } }};
    try std.testing.expectError(error.IncompatiblePaths, animation.validate());
}

test "animation validation preserves diagnostic source order" {
    const valid: Track = .{ .target = 1, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } } };
    const invalid_keys: Track = .{ .target = 2, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 0.5, .value = 1 } } } };
    try expectValidationError(error.InvalidTiming, .{ .stage_count = 0, .tracks = &.{invalid_keys} });
    var bad_dur = valid;
    bad_dur.timing.duration_seconds = -1;
    try expectValidationError(error.InvalidTiming, .{ .tracks = &.{bad_dur} });
    bad_dur.timing.duration_seconds = std.math.nan(f64);
    try expectValidationError(error.InvalidTiming, .{ .tracks = &.{bad_dur} });
    bad_dur.timing.duration_seconds = 0;
    bad_dur.timing.repeat = true;
    try expectValidationError(error.InvalidTiming, .{ .tracks = &.{bad_dur} });
    var invalid = invalid_keys;
    invalid.target = 0;
    try expectValidationError(error.InvalidTarget, .{ .tracks = &.{invalid} });
    try expectValidationError(error.InvalidKeys, .{ .tracks = &.{ valid, invalid_keys } });
    invalid.target = 1;
    try expectValidationError(error.ConflictingTracks, .{ .tracks = &.{ valid, invalid } });
    try expectValidationError(error.InvalidKeys, .{ .tracks = &.{ invalid_keys, invalid_keys } });
    invalid.easing = .{ .spline = .{ .x1 = -1, .y1 = 0, .x2 = 1, .y2 = 1 } };
    try expectValidationError(error.InvalidEasing, .{ .tracks = &.{invalid} });
    const cases = [_]struct { property: Property, expected: Error }{
        .{ .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = std.math.inf(f64), .y = 0 } } } }, .expected = error.NonFinite },
        .{ .property = .{ .scale = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 0, .y = std.math.nan(f64) } } } }, .expected = error.NonFinite },
        .{ .property = .{ .rotate = .{ .center = .{ .x = std.math.nan(f64), .y = 0 }, .keys = &.{} } }, .expected = error.NonFinite },
        .{ .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 2 } } }, .expected = error.InvalidOpacity },
        .{ .property = .{ .stroke_width = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = -1 } } }, .expected = error.InvalidWidth },
        .{ .property = .{ .fill = &.{ .{ .time = 0, .value = .black }, .{ .time = 1, .value = .{ .r = 2 } } } }, .expected = error.InvalidColor },
        .{ .property = .{ .stroke = &.{ .{ .time = 0, .value = .black }, .{ .time = 1, .value = .{ .a = std.math.nan(f64) } } } }, .expected = error.InvalidColor },
        .{ .property = .{ .path = &.{ .{ .time = 0, .value = .empty }, .{ .time = 1, .value = .empty } } }, .expected = error.InvalidPath },
        .{ .property = .{ .path = &.{ .{ .time = 0, .value = Path.View.literal(&.{.{ .move = .zero }}) }, .{ .time = 1, .value = Path.View.literal(&.{ .{ .move = .zero }, .close }) } } }, .expected = error.IncompatiblePaths },
        .{ .property = .{ .motion = .{ .path = .empty } }, .expected = error.InvalidPath },
        .{ .property = .{ .motion = .{ .path = Path.View.literal(&.{.{ .move = .zero }}), .keys = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 2 } } } }, .expected = error.InvalidMotion },
    };
    for (cases) |case| try expectValidationError(case.expected, .{ .tracks = &.{.{ .target = 1, .property = case.property }} });
}

test "phases start tracks partway through a loop or late in a single run" {
    const keys = [_]ScalarKey{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } };
    var loop: Track = .{ .target = 1, .timing = .{ .duration_seconds = 4, .repeat = true, .phase = 0.25 }, .property = .{ .opacity = &keys } };
    var once: Track = .{ .target = 1, .timing = .{ .duration_seconds = 4, .repeat = false, .phase = 0.25 }, .property = .{ .opacity = &keys } };
    try std.testing.expectEqual(@as(f64, -1), loop.timing.startSeconds());
    try std.testing.expectEqual(@as(f64, -1), once.timing.startSeconds());
    // A loop shifts cyclically; a single run starts a quarter cycle late.
    loop.timing.phase = -0.25;
    once.timing.phase = -0.25;
    try std.testing.expectEqual(@as(f64, -3), loop.timing.startSeconds());
    try std.testing.expectEqual(@as(f64, 1), once.timing.startSeconds());
    once.timing.delay_seconds = 2;
    try std.testing.expectEqual(@as(f64, 3), once.timing.startSeconds());
    loop.timing.phase = 1;
    once.timing.phase = 1;
    once.timing.delay_seconds = 0;
    try std.testing.expectEqual(@as(f64, 0), loop.timing.startSeconds());
    try std.testing.expectEqual(@as(f64, -4), once.timing.startSeconds());
    try loop.timing.validateFor(.opacity);
    for ([_]f64{ 1.5, -1.01, std.math.nan(f64), std.math.inf(f64) }) |phase| {
        loop.timing.phase = phase;
        try std.testing.expectError(error.InvalidPhase, loop.timing.validateFor(.opacity));
    }
    // Single-run phase shifts the active conflict window `[start, end)`.
    const late: Track = .{ .target = 1, .timing = .{ .duration_seconds = 4, .phase = -0.25 }, .property = .{ .opacity = &keys } }; // [1, 5)
    const early_ok: Track = .{ .target = 1, .timing = .{ .duration_seconds = 1 }, .property = .{ .opacity = &keys } }; // [0, 1)
    const overlap: Track = .{ .target = 1, .timing = .{ .delay_seconds = 4, .duration_seconds = 2 }, .property = .{ .opacity = &keys } }; // [4, 6)
    const after_ok: Track = .{ .target = 1, .timing = .{ .delay_seconds = 5, .duration_seconds = 2 }, .property = .{ .opacity = &keys } }; // [5, 7)
    try (Animation{ .tracks = &.{ early_ok, late, after_ok } }).validate();
    try std.testing.expectError(error.ConflictingTracks, (Animation{ .tracks = &.{ late, overlap } }).validate());
    // Zero-duration `<set>` is rejected at document load and for transform/motion properties.
    const load_set: Track = .{ .target = 1, .timing = .{ .duration_seconds = 0 }, .property = .{ .opacity = &keys } };
    try expectValidationError(error.InvalidTiming, .{ .tracks = &.{load_set} });
    const delayed_set: Track = .{ .target = 1, .timing = .{ .delay_seconds = 1, .duration_seconds = 0 }, .property = .{ .opacity = &keys } };
    try (Animation{ .tracks = &.{delayed_set} }).validate();
    const staged_set: Track = .{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = .{ .opacity = &keys } };
    try (Animation{ .stage_count = 2, .tracks = &.{staged_set} }).validate();
    // Zero-duration `<set>` rejects intermediate keys and non-linear easing,
    // and allows switching between paths of different topology.
    const three_keys = [_]ScalarKey{ .{ .time = 0, .value = 0 }, .{ .time = 0.5, .value = 0.5 }, .{ .time = 1, .value = 1 } };
    try expectValidationError(error.InvalidKeys, .{ .stage_count = 2, .tracks = &.{.{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = .{ .opacity = &three_keys } }} });
    try expectValidationError(error.InvalidEasing, .{ .stage_count = 2, .tracks = &.{.{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = .{ .opacity = &keys }, .easing = .discrete }} });
    try expectValidationError(error.InvalidEasing, .{ .stage_count = 2, .tracks = &.{.{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = .{ .opacity = &keys }, .easing = .{ .spline = .{ .x1 = 0.4, .y1 = 0, .x2 = 0.6, .y2 = 1 } } }} });
    const line_path = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 10, .y = 0 } } });
    const triangle_path = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 10, .y = 0 } }, .{ .line = .{ .x = 5, .y = 8 } }, .close });
    const diff_path_keys = [_]a.PathKey{ .{ .time = 0, .value = line_path }, .{ .time = 1, .value = triangle_path } };
    try (Animation{ .stage_count = 2, .tracks = &.{.{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = .{ .path = &diff_path_keys } }} }).validate();
    try expectValidationError(error.IncompatiblePaths, .{ .stage_count = 2, .tracks = &.{.{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 1 }, .property = .{ .path = &diff_path_keys } }} });
    const route = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 10, .y = 0 } } });
    const point_keys = [_]PointKey{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 10, .y = 0 } } };
    for ([_]Property{
        .{ .translate = &point_keys },
        .{ .scale = &point_keys },
        .{ .rotate = .{ .keys = &keys } },
        .{ .motion = .{ .path = route } },
    }) |prop| {
        try expectValidationError(error.InvalidTiming, .{ .stage_count = 2, .tracks = &.{.{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = prop }} });
    }
}
