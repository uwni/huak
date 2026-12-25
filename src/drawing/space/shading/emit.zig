//! Per-region patch emission for a single-sided `Sheet`:
//! - `single_layer`: zero-sorting fast path (overlapping cells + 1-ring UV neighbors);
//! - `self_ordinal == 0`: Newell (1972) far-to-near ordering;
//! - `self_ordinal > 0`: exact in-region depth-rank peeling (`rank_peel.zig`).
const std = @import("std");
const g = @import("../../geometry.zig");
const space_shading = @import("../shading.zig");
const cylinder = @import("cylinder.zig");
const cone = @import("cone.zig");
const Node = @import("Node.zig");
const Sheet = @import("Sheet.zig");
const pair = @import("pair.zig");
const patches = @import("patches.zig");
const depth_order = @import("depth_order.zig");
const rank_peel = @import("rank_peel.zig");
const Shading = space_shading.Shading;
const Face = space_shading.Face;
const Output = space_shading.Output;
const Field = space_shading.Field;
const Error = space_shading.Error;
const RegionRequest = space_shading.RegionRequest;
const DepthPatch = patches.DepthPatch;
const SkirtPatch = patches.SkirtPatch;

/// Computes smooth fields for all front and back regions of one face across
/// all covering layers, sharing analytic queries or a two-sided `Sheet` build.
pub fn faceFields(
    shading: *Shading,
    out: *Output,
    whole: Face,
    front_reqs: []const RegionRequest,
    front_out: []Field,
    back_reqs: []const RegionRequest,
    back_out: []Field,
) Error!void {
    std.debug.assert(front_reqs.len == front_out.len and back_reqs.len == back_out.len);
    @memset(front_out, .none);
    @memset(back_out, .none);
    if (front_reqs.len == 0 and back_reqs.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(shading.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const front_face: Face = .{ .source = whole.source, .index = whole.index, .back = false };
    const back_face: Face = .{ .source = whole.source, .index = whole.index, .back = true };
    const info = try shading.surfaces.info(front_face);
    var front_done = front_reqs.len == 0;
    var back_done = back_reqs.len == 0;
    if (shading.scalar == null) switch (info.kind) {
        .planar => {
            var center: [1]Node = undefined;
            try shading.evaluate(scratch, front_face, &.{.{ .x = (info.u[0] + info.u[1]) / 2, .y = (info.v[0] + info.v[1]) / 2 }}, &center);
            if (center[0].singular) return error.UndefinedNormal;
            if (!front_done) @memset(front_out, .{ .constant = center[0].shine });
            if (!back_done) {
                const n = center[0].normal;
                @memset(back_out, .{ .constant = shading.shine(.{ -n[0], -n[1], -n[2] }) });
            }
            return;
        },
        .cylindrical => {
            if (!front_done) if (try cylinder.profile(shading, scratch, out, front_face, info)) |f| {
                @memset(front_out, f);
                front_done = true;
            };
            if (!back_done) if (try cylinder.profile(shading, scratch, out, back_face, info)) |f| {
                @memset(back_out, f);
                back_done = true;
            };
        },
        .conical => {
            if (!front_done) if (try cone.fan(shading, scratch, out, front_face, info)) |f| {
                @memset(front_out, f);
                front_done = true;
            };
            if (!back_done) if (try cone.fan(shading, scratch, out, back_face, info)) |f| {
                @memset(back_out, f);
                back_done = true;
            };
        },
        else => {},
    };
    if (front_done and back_done) return;
    if (!front_done and !back_done) {
        var front_sheet: Sheet = try .init(shading, scratch, front_face, info);
        var back_sheet: Sheet = try front_sheet.initFromGrid(back_face);
        try pair.build(&front_sheet, &back_sheet);
        try emitRegions(&front_sheet, shading, scratch, out, front_reqs, front_out);
        try emitRegions(&back_sheet, shading, scratch, out, back_reqs, back_out);
        return;
    }
    var sheet: Sheet = try .init(shading, scratch, if (!front_done) front_face else back_face, info);
    try sheet.build();
    try emitRegions(&sheet, shading, scratch, out, if (!front_done) front_reqs else back_reqs, if (!front_done) front_out else back_out);
}

pub fn emitRegions(sheet: *const Sheet, shading: *Shading, scratch: std.mem.Allocator, out: *Output, requests: []const RegionRequest, result: []Field) Error!void {
    std.debug.assert(requests.len == result.len);
    if (requests.len == 0) return;

    const member = try scratch.alloc(bool, sheet.cells.len);
    var primary: std.ArrayList(usize) = .empty;
    var members: std.ArrayList(usize) = .empty;
    var skirts_list: std.ArrayList(*const SkirtPatch) = .empty;
    var depth_list: std.ArrayList(*const DepthPatch) = .empty;

    for (requests, result) |req, *field| {
        if (req.single_layer) {
            field.* = try emitSingleLayer(sheet, shading, scratch, out, req.bounds, member, &primary, &members);
        } else if (req.self_ordinal == 0) {
            field.* = try emitFrontNewell(sheet, shading, scratch, out, req.bounds, &skirts_list, &depth_list);
        } else {
            field.* = try rank_peel.emitRegion(shading, sheet, scratch, out, req);
        }
    }
}

fn emitSingleLayer(sheet: *const Sheet, shading: *Shading, scratch: std.mem.Allocator, out: *Output, box: g.BBox, member: []bool, primary: *std.ArrayList(usize), members: *std.ArrayList(usize)) Error!Field {
    @memset(member, false);
    primary.clearRetainingCapacity();
    for (sheet.cells, 0..) |cell, index| {
        const bounds = cell.bounds orelse continue;
        if (!cell.front or !box.overlaps(bounds, 0)) continue;
        member[index] = true;
        try primary.append(scratch, index);
    }
    members.clearRetainingCapacity();
    try members.appendSlice(scratch, primary.items);
    for (primary.items) |index| {
        const i: i64 = @intCast(index % sheet.cu);
        const j: i64 = @intCast(index / sheet.cu);
        for ([3]i64{ -1, 0, 1 }) |dj| for ([3]i64{ -1, 0, 1 }) |di| {
            const neighbour = sheet.cellAt(i + di, j + dj) orelse continue;
            if (member[neighbour] or !sheet.cells[neighbour].front) continue;
            member[neighbour] = true;
            try members.append(scratch, neighbour);
        };
    }
    if (members.items.len == 0) return .none;
    std.mem.sort(usize, members.items, {}, std.sort.asc(usize));
    var total: usize = 0;
    for (primary.items) |index| {
        var cur = sheet.cells[index].patch_head;
        while (cur != Sheet.no_patch) {
            const node = sheet.patch_nodes.items[cur];
            total += node.dp.skirt_len;
            cur = node.next;
        }
    }
    for (members.items) |index| total += sheet.cells[index].patch_count;
    if (total > shading.budget) return error.ShadingLimit;
    const start = out.patches.items.len;
    try out.patches.ensureUnusedCapacity(shading.allocator, total);
    for (primary.items) |index| {
        var cur = sheet.cells[index].patch_head;
        while (cur != Sheet.no_patch) {
            const node = sheet.patch_nodes.items[cur];
            for (sheet.skirts.items[node.dp.skirt_start..][0..node.dp.skirt_len]) |*sp| out.patches.appendAssumeCapacity(sp.patch);
            cur = node.next;
        }
    }
    for (members.items) |index| {
        var cur = sheet.cells[index].patch_head;
        while (cur != Sheet.no_patch) {
            const node = sheet.patch_nodes.items[cur];
            out.patches.appendAssumeCapacity(node.dp.patch);
            cur = node.next;
        }
    }
    shading.budget -= total;
    return .{ .patches = .{ .start = start, .count = total } };
}

fn emitFrontNewell(sheet: *const Sheet, shading: *Shading, scratch: std.mem.Allocator, out: *Output, box: g.BBox, skirts_list: *std.ArrayList(*const SkirtPatch), depth_list: *std.ArrayList(*const DepthPatch)) Error!Field {
    skirts_list.clearRetainingCapacity();
    depth_list.clearRetainingCapacity();
    for (sheet.cells) |cell| {
        const bounds = cell.bounds orelse continue;
        if (!cell.front or !box.overlaps(bounds, 0)) continue;
        var cur = cell.patch_head;
        while (cur != Sheet.no_patch) {
            const node = sheet.patch_nodes.items[cur];
            const dp = node.dp;
            if (box.overlaps(g.BBox.fromSlice(&dp.patch.points), 0)) try depth_list.append(scratch, dp);
            for (sheet.skirts.items[dp.skirt_start..][0..dp.skirt_len]) |*sp| {
                if (box.overlaps(g.BBox.fromSlice(&sp.patch.points), 0)) try skirts_list.append(scratch, sp);
            }
            cur = node.next;
        }
    }
    if (depth_list.items.len == 0 and skirts_list.items.len == 0) return .none;
    std.mem.sort(*const SkirtPatch, skirts_list.items, {}, struct {
        fn farther(_: void, a: *const SkirtPatch, b: *const SkirtPatch) bool {
            return a.depth < b.depth;
        }
    }.farther);
    if (skirts_list.items.len + depth_list.items.len > shading.budget) return error.ShadingLimit;
    const start = out.patches.items.len;
    try out.patches.ensureUnusedCapacity(shading.allocator, skirts_list.items.len + depth_list.items.len);
    for (skirts_list.items) |sp| out.patches.appendAssumeCapacity(sp.patch);
    shading.budget -= skirts_list.items.len;
    try depth_order.emit(shading.allocator, scratch, depth_list.items, shading.tolerance, &shading.budget, &out.patches);
    return .{ .patches = .{ .start = start, .count = out.patches.items.len - start } };
}
