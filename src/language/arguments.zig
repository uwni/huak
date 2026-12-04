//! Parameter ordering shared by execution and conservative effect analysis.
const std = @import("std");

/// A bound argument names its fixed parameter; variadic entries are positional.
/// New named arguments bind only slots at or after `positional_count` and replace
/// bound values; new positional arguments occupy the remaining positional slots
/// before `positional_count`, then spill into variadic entries if allowed.
pub fn bind(
    comptime T: type,
    allocator: std.mem.Allocator,
    parameters: []const []const u8,
    positional_count: usize,
    variadic: bool,
    prior: []const T,
    prior_names: []const ?[]const u8,
    incoming: []const T,
    names: []const ?[]const u8,
) ![]?T {
    if (prior.len != prior_names.len or (names.len != 0 and names.len != incoming.len) or positional_count > parameters.len)
        return error.InvalidArguments;
    var prior_rest: usize = 0;
    for (prior_names) |name| if (name == null) {
        prior_rest += 1;
    };
    var incoming_positional: usize = 0;
    if (names.len == 0) {
        incoming_positional = incoming.len;
    } else for (names) |name| if (name == null) {
        incoming_positional += 1;
    };
    const capacity = parameters.len + if (variadic) prior_rest + incoming_positional else 0;
    const result = try allocator.alloc(?T, capacity);
    errdefer allocator.free(result);
    @memset(result, null);
    const supplied = try allocator.alloc(bool, result.len);
    defer allocator.free(supplied);
    @memset(supplied, false);
    var rest_count: usize = 0;
    for (prior, prior_names) |value, name| {
        const slot = if (name) |label| try resolveName(parameters, 0, false, label) else blk: {
            const index = parameters.len + rest_count;
            rest_count += 1;
            break :blk index;
        };
        if (slot >= result.len or (!variadic and slot >= parameters.len) or result[slot] != null) return error.InvalidArguments;
        result[slot] = value;
    }
    var positional: usize = 0;
    for (incoming, 0..) |value, i| {
        const name = if (names.len == 0) null else names[i];
        const slot = if (name) |label| try resolveName(parameters, positional_count, true, label) else blk: {
            if (prior.len != 0) while (positional < positional_count and result[positional] != null) : (positional += 1) {};
            if (positional < positional_count) {
                const index = positional;
                positional += 1;
                break :blk index;
            }
            if (!variadic) return error.TooManyArguments;
            const index = parameters.len + rest_count;
            rest_count += 1;
            break :blk index;
        };
        if (slot >= result.len) return error.TooManyArguments;
        if (supplied[slot]) return error.DuplicateArgument;
        result[slot] = value;
        supplied[slot] = true;
    }
    return result;
}

/// Single source of truth for matching a named argument label against a
/// parameter list. When `positional_only` is true, slots `0..positional_count`
/// cannot be passed by name and return `error.PositionalOnlyArgument`.
pub fn resolveName(names: []const []const u8, positional_count: usize, positional_only: bool, label: []const u8) error{ PositionalOnlyArgument, UnknownArgument }!usize {
    const start = if (positional_only) positional_count else 0;
    for (names[start..], start..) |name, i| if (std.mem.eql(u8, name, label)) return i;
    if (positional_only) for (names[0..positional_count]) |name| if (std.mem.eql(u8, name, label)) return error.PositionalOnlyArgument;
    return error.UnknownArgument;
}
