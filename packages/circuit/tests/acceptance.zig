//! Run in packages/circuit with zig run tests/acceptance.zig -- HUAK LIBTYPST [SNAPSHOT.pdf].
const std = @import("std");
const snapshot = @import("iec_snapshot.zig");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3 or args.len > 4) return error.ExpectedHuakAndLibrary;
    const cwd = std.Io.Dir.cwd();
    const run = Run{ .a = a, .io = io, .binary = try cwd.realPathFileAlloc(io, args[1], a), .library = args[2] };
    try cwd.createDirPath(io, "target/acceptance");
    for ([_][]const u8{ "blocks", "ports", "ports_batch2", "parts", "iec", "iec_devices", "iec_batch1", "iec_batch2", "switching", "width", "width_batch2", "schematic" }) |name| {
        try run.huak(&.{try a.print("tests/{s}.huak", .{name})}, null);
    }

    // Load the README as a consumer, with only the declared package imports.
    try cwd.writeFile(io, .{ .sub_path = "target/acceptance/huak.zon", .data =
        \\.{ .dependencies = .{
        \\    .{ .name = "@uwni/circuit", .path = "../.." },
        \\    .{ .name = "@uwni/nodegraph", .path = "../../../nodegraph" },
        \\} }
    });
    const readme = try run.read("README.md");
    var examples = std.mem.splitSequence(u8, readme, "```huak\n");
    _ = examples.next();
    const quick = examples.next() orelse return error.NoQuickStart;
    const chip = examples.next() orelse return error.NoIcExample;
    const parts = examples.next() orelse return error.NoPartsExample;
    const source = try a.print("{s}\n{s}\n{s}\n", .{ try code(quick), try code(chip), try code(parts) });
    try cwd.writeFile(io, .{ .sub_path = "target/acceptance/readme.huak", .data = source });
    try run.huak(&.{ "target/acceptance/readme.huak", "--output=target/acceptance/readme.svg" }, null);
    const references = try a.print("{s}\n{s}\n{s}\n{s}\n", .{ try run.read("STANDARDS.md"), try run.read("STANDARDS_EM.md"), try run.read("STANDARDS_EM2.md"), try run.read("STANDARDS_RF.md") });
    var presets = try snapshot.readPresets(a, try run.read("circuit/iec/scodes.huak"));
    defer presets.deinit(a);
    if (args.len == 4) {
        const pdf = try cwd.realPathFileAlloc(io, args[3], a);
        const contents = try run.process(&.{ "pdftotext", pdf, "-" }, null);
        try snapshot.verify(a, contents, references, &presets);
    }
    for ([_][2][]const u8{
        .{ "c.mux(1)", "at least two data pins" },
        .{ "c.indicating_instrument(typ[])", "an instrument requires a reading label" },
        .{ "c.square_object(typ[])", "an object requires an identification" },
        .{ "c.winding(4pt, turns: 0)", "at least one turn" },
        .{ "c.winding(0pt)", "chord and sagitta must be positive" },
        .{ "c.winding(4pt, sagitta: -1pt)", "chord and sagitta must be positive" },
        .{ "c.transformer(secondary_turns: -1)", "at least one turn" },
        .{ "c.transformer(primary_taps: {\"CT\": 4})", "between two turns" },
        .{ "c.plates(4pt, 8pt, second: 0pt)", "plate dimensions" },
        .{ "c.diode_body(10pt, -2pt)", "diode dimensions" },
        .{ "c.ground(style: c.Style(thickness: 1.1pt))", "parallel strokes need" },
        .{ "c.capacitor(style: c.Style(unit_length: 0.15mm))", "parallel strokes need" },
        .{ "c.polarity(0pt)", "polarity size" },
        .{ "c.positive_pulse(count: 0)", "pulse count must be positive" },
        .{ "c.marking_stage(stages: 0)", "connecting stage count must be positive" },
        .{ "c.switching_stage(stages: -1)", "connecting stage count must be positive" },
        .{ "c.negative_pulse(count: -1)", "pulse count must be positive" },
        .{ "c.demux(3, pitch: 0pt)", "pin pitch must be positive" },
        .{ "c.and_gate(1)", "at least two inputs" },
        .{ "c.numbered(\"D\", -1)", "pin count must be nonnegative" },
        .{ "c.alu(style: c.Style(thickness: 0pt))", "stroke width must be positive" },
        .{ "c.alu(style: c.Style(unit_length: 0pt))", "unit length must be positive" },
        .{ "c.mux(4, pitch: 3pt, style: c.Style(thickness: 1.2pt))", "two stroke widths of clear space" },
        .{ "c.optical_splitter(ways: 1)", "at least two ways" },
        .{ "c.optical_splitter(ways: 3, directions: [(1, 1), (1, -1)])", "directions must match ways" },
        .{ "c.optical_splitter(directions: [(0, 1), (1, 0)])", "must point toward the curved side" },
        .{ "c.optical_combiner(directions: [(-1, 1), (-2, 2)])", "must run from top to bottom" },
        .{ "c.star_coupler(inputs: 1)", "at least two inputs" },
        .{ "c.reflective_star_coupler(ports: 1)", "at least two ports" },
        .{ "c.mixer(inputs: 1)", "at least two inputs" },
        .{ "c.multi_stub_tuner(stubs: 0)", "at least one stub" },
        .{ "c.amplifier(weights: [typ[+], typ[-]])", "amplifier weights must match inputs" },
        .{ "c.amplifier(width: 10pt)", "amplifier dimensions too small" },
        .{ "ng.geometry([ng.called(c.ic(typ[], left: [\"P\"], top: [\"P\"]), \"ic\")])", "duplicate anchor: P" },
        .{ "ng.geometry([ng.called(c.npn(), \"q\"), c.wire(ng.port(ng.named(\"q\"), \"bar\"), ng.grid(1, 0))])", "is not a port" },
        .{ "c.poles(c.wire(ng.grid(0, 0), ng.grid(1, 0)), \"x-x\")", "invalid poles specification: x-x" },
        .{ "c.poles(c.resistor(), \"*-\")", "poles requires a wire Edge or Bipole" },
        .{ "c.at_pos(c.bipole(c.resistor, ng.grid(0, 0), ng.grid(1, 0)), 1.0)", "bipole position must lie in (0, 1)" },
        .{ "c.bipole(c.resistor, ng.grid(0, 0), ng.grid(1, 0), ports: [\"A\"])", "bipole requires exactly two port names" },
    }) |case| {
        const input = try a.print("import \"@uwni/circuit\" as c\nimport \"@uwni/nodegraph\" as ng\n{s}\n", .{case[0]});
        try cwd.writeFile(io, .{ .sub_path = "target/acceptance/invalid.huak", .data = input });
        try run.huak(&.{"target/acceptance/invalid.huak"}, case[1]);
    }

    // Compare the actual SVG and PDF for both worker configurations.
    for ([_]struct { file: []const u8, exports: []const []const u8 }{
        .{ .file = "examples/components.huak", .exports = &.{ "components", "affine", "multiplexers" } },
        .{ .file = "examples/catalog.huak", .exports = &.{"catalog"} },
        .{ .file = "examples/parts.huak", .exports = &.{"parts"} },
        .{ .file = "examples/filter.huak", .exports = &.{"filter"} },
        .{ .file = "examples/opamp741.huak", .exports = &.{"opamp741"} },
        .{ .file = "examples/switching.huak", .exports = &.{"switching"} },
        .{ .file = "examples/iec.huak", .exports = &.{"iec"} },
        .{ .file = "tests/standards.huak", .exports = &.{"parity"} },
    }) |example| {
        for ([_][]const u8{ "1", "4" }) |jobs| {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(a, &.{ example.file, "--jobs", jobs });
            for (example.exports) |name| for ([_][]const u8{ "svg", "pdf" }) |format| {
                const key = if (example.exports.len > 1) try a.print("{s}=", .{name}) else "";
                try argv.append(a, try a.print("--output={s}target/acceptance/{s}-{s}.{s}", .{ key, name, jobs, format }));
            };
            try run.huak(argv.items, null);
        }
        for (example.exports) |name| {
            for ([_][]const u8{ "svg", "pdf" }) |format| {
                const first = try run.read(try a.print("target/acceptance/{s}-1.{s}", .{ name, format }));
                const second = try run.read(try a.print("target/acceptance/{s}-4.{s}", .{ name, format }));
                if (!std.mem.eql(u8, first, second)) return error.WorkerOutputDiffers;
                if (std.mem.eql(u8, format, "svg")) try checkStrokes(first, name);
            }
            const svg = try a.print("target/acceptance/{s}-1.svg", .{name});
            const pdf = try a.print("target/acceptance/{s}-1.pdf", .{name});
            const png = try a.print("target/acceptance/{s}.png", .{name});
            _ = try run.process(&.{ "rsvg-convert", "-w", "900", "-b", "white", "-o", png, svg }, null);
            const text = try run.process(&.{ "pdftotext", pdf, "-" }, null);
            if (text.len < 4) return error.MissingText;
            if (std.mem.eql(u8, name, "iec")) try snapshot.gallery(text, references, &presets);
            if (std.mem.eql(u8, name, "affine") and std.mem.find(u8, text, "Reflect") == null) return error.MissingCaption;
            if (std.mem.eql(u8, name, "parity")) {
                if (std.mem.find(u8, text, "=1") == null or std.mem.find(u8, text, "2k+1") == null) return error.InvalidParity;
            }
        }
    }
    std.debug.print("Circuit passed shared parts, wiring, stroke styles, ink gaps, README, diagnostics and SVG/PDF figures with 1 and 4 workers.\n", .{});
}

fn checkStrokes(svg: []const u8, name: []const u8) !void {
    const strokes = std.mem.count(u8, svg, " stroke-width=\"");
    // The IEC gallery includes one Typst math fraction bar in S01234 ($f / n$).
    const butt: usize = if (std.mem.eql(u8, name, "iec")) 1 else 0;
    if (strokes == 0 or strokes < butt or
        std.mem.count(u8, svg, " stroke-linecap=\"butt\"") != butt or
        std.mem.count(u8, svg, " stroke-linejoin=\"miter\"") != butt or
        std.mem.count(u8, svg, " stroke-linecap=\"round\"") != strokes - butt or
        std.mem.count(u8, svg, " stroke-linejoin=\"round\"") != strokes - butt) return error.UnexpectedStrokeStyle;
}

fn code(block: []const u8) ![]const u8 {
    return block[0 .. std.mem.find(u8, block, "\n```") orelse return error.UnclosedExample];
}

const Run = struct {
    a: std.mem.Allocator,
    io: std.Io,
    binary: []const u8,
    library: []const u8,

    fn read(self: Run, file: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, file, self.a, .limited(16 * 1024 * 1024));
    }

    fn huak(self: Run, args: []const []const u8, failure: ?[]const u8) !void {
        const argv = try self.a.alloc([]const u8, args.len + 4);
        @memcpy(argv[0..4], &[_][]const u8{ self.binary, "run", "--libtypst", self.library });
        @memcpy(argv[4..], args);
        _ = try self.process(argv, failure);
    }

    fn process(self: Run, argv: []const []const u8, failure: ?[]const u8) ![]const u8 {
        const result = try std.process.run(self.a, self.io, .{ .argv = argv });
        if (result.term == .exited) {
            if (failure) |expected| {
                if (result.term.exited != 0 and std.mem.find(u8, result.stderr, expected) != null) return result.stderr;
            } else if (result.term.exited == 0) return result.stdout;
        }
        std.debug.print("{any}\n{s}\n{s}\n", .{ argv, result.stdout, result.stderr });
        return error.UnexpectedResult;
    }
};
