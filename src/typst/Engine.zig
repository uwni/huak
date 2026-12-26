//! Long-lived native contexts shared by independent typography jobs.
const std = @import("std");
const api = @import("library.zig");
const binding = @import("typst_binding");
const diagnostics = @import("diagnostic.zig");
const c = binding.c;
const a = binding.allocator;

const Engine = @This();

library: *api.Library,
handle: ?*c.TypstContext,
poisoned: std.atomic.Value(bool) = .init(false),

pub fn init(library: *api.Library, options: api.EngineOptions) api.Error!Engine {
    return shared(library, options, false);
}

/// For requests whose result does not depend on fonts, files or inputs, such
/// as PDF page import. Borrows the current context whatever its configuration
/// and creates the default one only when there is none, so the configuration
/// cached for typesetting stays in place.
pub fn initAny(library: *api.Library) api.Error!Engine {
    return shared(library, .{}, true);
}

fn shared(library: *api.Library, options: api.EngineOptions, any_configuration: bool) api.Error!Engine {
    const key = fingerprint(options) orelse
        return .{ .library = library, .handle = try createContext(library, options) };
    std.Io.Threaded.mutexLockUncancelable(&library.resources_mutex);
    defer std.Io.Threaded.mutexUnlock(&library.resources_mutex);
    if (library.shared_context == null or (!any_configuration and library.shared_options != key)) {
        const created = try createContext(library, options);
        library.functions.context_release(library.shared_context);
        library.shared_context = created;
        library.shared_options = key;
    }
    library.functions.context_retain(library.shared_context);
    return .{ .library = library, .handle = library.shared_context };
}

/// Scene handles belong to one job. Neither cache their addresses as keys
/// nor keep the drawings alive in the library's shared context.
fn fingerprint(options: api.EngineOptions) ?u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(&.{ @intFromBool(options.system_fonts), @intFromBool(options.use_bundled_fonts), @intFromBool(options.html) });
    hasher.update(std.mem.asBytes(&options.font_sources.len));
    for (options.font_sources) |font| bytes(&hasher, font.data);
    hasher.update(std.mem.asBytes(&options.font_dirs.len));
    for (options.font_dirs) |dir| bytes(&hasher, dir);
    hasher.update(std.mem.asBytes(&options.files.len));
    for (options.files) |file| {
        bytes(&hasher, file.path);
        bytes(&hasher, file.data);
    }
    hasher.update(std.mem.asBytes(&options.inputs.len));
    for (options.inputs) |input| {
        bytes(&hasher, input.key);
        switch (input.value) {
            .text => |text| bytes(&hasher, text),
            .scene => return null,
        }
    }
    return hasher.final();
}

fn bytes(hasher: *std.hash.Wyhash, data: []const u8) void {
    hasher.update(std.mem.asBytes(&data.len));
    hasher.update(data);
}
pub fn deinit(self: *Engine) void {
    self.library.functions.context_release(self.handle);
    self.handle = null;
}
pub fn compile(self: *Engine, source: []const u8) api.Error!api.Document {
    self.library.clearError();
    const context = self.handle orelse return error.InvalidState;
    if (self.poisoned.load(.acquire)) return error.InvalidState;
    defer evict(self.library);
    var output: ?*c.TypstDocument = null;
    errdefer self.library.functions.document_release(output);
    var report: ?*c.TypstDiagnostics = null;
    defer self.library.functions.diagnostics_release(report);
    const result = self.library.functions.context_compile(context, binding.str(source), binding.str("source"), &output, &report);
    if (result == c.TYPST_PANIC) self.poisoned.store(true, .release);
    const sources = [_]diagnostics.Source{.{ .name = "source", .text = source }};
    try self.library.checkDiagnosed(result, report, &sources);
    const warnings = try diagnostics.format(self.library, report, &sources);
    errdefer a.free(warnings);
    var document = api.Document.fromOwned(self.library, output orelse return error.InvalidResult);
    document.warning_text = .{ .library = self.library, .host = warnings };
    return document;
}
pub fn compileHtml(self: *Engine, source: []const u8) api.Error!api.Buffer {
    self.library.clearError();
    const context = self.handle orelse return error.InvalidState;
    if (self.poisoned.load(.acquire)) return error.InvalidState;
    if (!try self.library.supports(c.TYPST_CAP_HTML)) return error.Unsupported;
    defer evict(self.library);
    var output: ?*c.TypstBuffer = null;
    errdefer self.library.functions.buffer_release(output);
    var report: ?*c.TypstDiagnostics = null;
    defer self.library.functions.diagnostics_release(report);
    const result = self.library.functions.context_compile_html(context, binding.str(source), binding.str("source"), &output, &report);
    if (result == c.TYPST_PANIC) self.poisoned.store(true, .release);
    const sources = [_]diagnostics.Source{.{ .name = "source", .text = source }};
    try self.library.checkDiagnosed(result, report, &sources);
    return api.Buffer.fromOwned(self.library, output orelse return error.InvalidResult);
}
pub fn layoutContent(self: *Engine, requests: []const api.LayoutRequest, metrics: []api.Metrics, diagnostic: ?*api.Diagnostic) api.Error!api.Layout {
    return @import("layout.zig").layoutContent(self, requests, metrics, diagnostic);
}
pub fn layoutBatch(self: *Engine, requests: []const api.LayoutRequest) api.Error!api.BatchResult {
    return @import("layout.zig").layoutBatch(self, requests);
}
/// The metrics of the font that content laid out with `request`'s options
/// starts in; the request's source is not laid out.
pub fn textMetrics(self: *Engine, request: api.LayoutRequest) api.Error!api.TextMetrics {
    return @import("layout.zig").textMetrics(self, request);
}
/// Evaluates Typst code once into a module that later requests use.
pub fn evalModule(self: *Engine, source: api.ModuleSource) api.Error!api.Module {
    return api.Module.init(self, source);
}

fn createContext(library: *api.Library, options: api.EngineOptions) api.Error!*c.TypstContext {
    const fonts = try a.alloc(c.TypstFontSource, options.font_sources.len);
    defer a.free(fonts);
    for (fonts, options.font_sources) |*font, source| font.* = .{ .data = binding.binary(source.data) };
    const dirs = try a.alloc(c.TypstStr, options.font_dirs.len);
    defer a.free(dirs);
    for (dirs, options.font_dirs) |*dir, path| dir.* = binding.str(path);
    const files = try a.alloc(c.TypstFile, options.files.len);
    defer a.free(files);
    for (files, options.files) |*file, entry| file.* = .{ .path = binding.str(entry.path), .data = binding.binary(entry.data) };
    const inputs = try a.alloc(c.TypstBinding, options.inputs.len);
    defer a.free(inputs);
    const values = try a.alloc(c.TypstValueInput, options.inputs.len);
    defer a.free(values);
    for (inputs, values, options.inputs) |*entry, *value, input| {
        if (input.key.len == 0) {
            try library.setError("input keys must be nonempty");
            return error.InvalidArgument;
        }
        value.* = std.mem.zeroes(c.TypstValueInput);
        switch (input.value) {
            .text => |text| {
                value.kind = c.TYPST_VALUE_STRING;
                value.text = binding.str(text);
            },
            .scene => |drawing| {
                if (!library.sameInstance(drawing.library)) return error.InvalidArgument;
                const handle = drawing.handle orelse return error.InvalidState;
                if (handle != .scene) return error.InvalidArgument;
                value.kind = c.TYPST_VALUE_SCENE;
                value.scene = handle.scene;
            },
        }
        entry.* = .{ .name = binding.str(input.key), .value = value };
    }
    var config = std.mem.zeroes(c.TypstContextOptions);
    config.struct_size = @sizeOf(c.TypstContextOptions);
    config.flags = c.TYPST_CONTEXT_DISABLE_PLUGINS;
    if (!options.use_bundled_fonts) config.flags |= c.TYPST_CONTEXT_NO_BUILTIN_FONTS;
    if (options.system_fonts) config.flags |= c.TYPST_CONTEXT_SYSTEM_FONTS;
    if (options.html) {
        if (!try library.supports(c.TYPST_CAP_HTML)) return error.Unsupported;
        config.flags |= c.TYPST_CONTEXT_HTML;
    }
    config.fonts = fonts.ptr;
    config.font_count = fonts.len;
    config.files = files.ptr;
    config.file_count = files.len;
    config.font_dirs = dirs.ptr;
    config.font_dir_count = dirs.len;
    config.inputs = inputs.ptr;
    config.input_count = inputs.len;
    var output: ?*c.TypstContext = null;
    errdefer library.functions.context_release(output);
    var report: ?*c.TypstDiagnostics = null;
    defer library.functions.diagnostics_release(report);
    const result = library.functions.context_create(&config, &output, &report);
    try library.check(result, report);
    return output orelse error.InvalidResult;
}

pub fn evict(library: *api.Library) void {
    // Preserve Huak's existing cache age policy, once per completed batch.
    _ = library.functions.cache_evict(10);
}
