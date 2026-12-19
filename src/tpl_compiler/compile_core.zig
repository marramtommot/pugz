const std = @import("std");
const fs = std.fs;
const files = @import("../template_fs.zig");
const mem = std.mem;

const mixin = @import("../mixin.zig");
const view_engine = @import("../view_engine.zig");
const zig_codegen = @import("zig_codegen.zig");

pub fn detectViewsRoot(input_path: []const u8) []const u8 {
    const marker = std.fs.path.sep_str ++ "views" ++ std.fs.path.sep_str;
    if (std.mem.indexOf(u8, input_path, marker)) |idx| {
        return input_path[0 .. idx + marker.len - 1];
    }

    if (std.mem.endsWith(u8, input_path, std.fs.path.sep_str ++ "views")) {
        return input_path;
    }

    return if (fs.path.dirname(input_path)) |dir| dir else ".";
}

pub fn generateTemplateCode(
    temp_allocator: mem.Allocator,
    engine: *view_engine.ViewEngine,
    registry: *mixin.MixinRegistry,
    input_path: []const u8,
    views_root: []const u8,
    helpers_path: ?[]const u8,
    verbose: bool,
) ![]const u8 {
    // Keep the CLI and build-step compilation paths on the same pipeline so
    // includes, mixins, and generated code stay aligned across both entry points.
    const views_rel = if (mem.startsWith(u8, input_path, views_root))
        input_path[views_root.len..]
    else
        input_path;

    const trimmed_views = if (views_rel.len > 0 and views_rel[0] == '/')
        views_rel[1..]
    else
        views_rel;

    const template_name = if (mem.endsWith(u8, trimmed_views, ".pug"))
        trimmed_views[0 .. trimmed_views.len - 4]
    else
        trimmed_views;

    const final_ast = try engine.parseTemplate(temp_allocator, template_name, registry);
    const expanded_ast = try mixin.expandMixins(temp_allocator, final_ast, registry);
    const fields = try zig_codegen.extractFieldNames(temp_allocator, expanded_ast);

    if (verbose) {
        std.debug.print("  Found {d} data fields: ", .{fields.len});
        for (fields, 0..) |field, i| {
            if (i > 0) std.debug.print(", ", .{});
            std.debug.print("{s}", .{field});
        }
        std.debug.print("\n", .{});
    }

    var codegen = zig_codegen.Codegen.init(temp_allocator);
    defer codegen.deinit();

    return codegen.generate(expanded_ast, "render", fields, helpers_path);
}

pub fn compileSingleFileFlat(
    allocator: mem.Allocator,
    temp_allocator: mem.Allocator,
    engine: *view_engine.ViewEngine,
    registry: *mixin.MixinRegistry,
    pug_file: []const u8,
    views_root: []const u8,
    output_dir: []const u8,
    template_map: *std.StringHashMap([]const u8),
    verbose: bool,
) !void {
    const zig_code = try generateTemplateCode(
        temp_allocator,
        engine,
        registry,
        pug_file,
        views_root,
        null,
        verbose,
    );

    const views_rel = if (mem.startsWith(u8, pug_file, views_root))
        pug_file[views_root.len..]
    else
        pug_file;

    const trimmed_views = if (views_rel.len > 0 and views_rel[0] == '/')
        views_rel[1..]
    else
        views_rel;

    const flat_name = try makeFlatFileName(allocator, trimmed_views);
    defer allocator.free(flat_name);

    const output_path = try fs.path.join(allocator, &.{ output_dir, flat_name });
    defer allocator.free(output_path);

    try files.write(output_path, zig_code);

    const name = try makeTemplateName(allocator, trimmed_views);
    const output_copy = try allocator.dupe(u8, flat_name);
    try template_map.put(name, output_copy);
}

pub fn compileDirectoryFlat(
    allocator: mem.Allocator,
    temp_allocator: mem.Allocator,
    input_dir: []const u8,
    views_root: []const u8,
    output_dir: []const u8,
    template_map: *std.StringHashMap([]const u8),
    verbose: bool,
) !void {
    const pug_files = try findPugFiles(temp_allocator, input_dir);

    var engine = view_engine.ViewEngine.init(.{
        .views_dir = views_root,
    });
    defer engine.deinit();

    var registry = mixin.MixinRegistry.init(temp_allocator);
    defer registry.deinit();

    for (pug_files) |pug_file| {
        compileSingleFileFlat(
            allocator,
            temp_allocator,
            &engine,
            &registry,
            pug_file,
            views_root,
            output_dir,
            template_map,
            verbose,
        ) catch |err| {
            std.debug.print("  ERROR: Failed to compile {s}: {s}\n", .{ pug_file, @errorName(err) });
            return err;
        };
    }
}

pub fn findPugFiles(allocator: mem.Allocator, dir_path: []const u8) ![][]const u8 {
    var results: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (results.items) |item| allocator.free(item);
        results.deinit(allocator);
    }

    try findPugFilesRecursive(allocator, dir_path, &results);
    return results.toOwnedSlice(allocator);
}

fn findPugFilesRecursive(allocator: mem.Allocator, dir_path: []const u8, results: *std.ArrayList([]const u8)) !void {
    var dir = if (files.legacy) try fs.cwd().openDir(dir_path, .{ .iterate = true }) else try std.Io.Dir.cwd().openDir(files.io(), dir_path, .{ .iterate = true });
    defer if (files.legacy) dir.close() else dir.close(files.io());

    var iter = dir.iterate();
    while (if (files.legacy) try iter.next() else try iter.next(files.io())) |entry| {
        const full_path = try fs.path.join(allocator, &.{ dir_path, entry.name });
        errdefer allocator.free(full_path);

        switch (entry.kind) {
            .file => {
                if (mem.endsWith(u8, entry.name, ".pug")) {
                    try results.append(allocator, full_path);
                } else {
                    allocator.free(full_path);
                }
            },
            .directory => {
                try findPugFilesRecursive(allocator, full_path, results);
                allocator.free(full_path);
            },
            else => {
                allocator.free(full_path);
            },
        }
    }
}

pub fn makeTemplateName(allocator: mem.Allocator, path: []const u8) ![]const u8 {
    const without_ext = if (mem.endsWith(u8, path, ".pug"))
        path[0 .. path.len - 4]
    else
        path;

    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);

    for (without_ext) |c| {
        if (c == '/' or c == '-' or c == '.') {
            try result.append(allocator, '_');
        } else {
            try result.append(allocator, c);
        }
    }

    return result.toOwnedSlice(allocator);
}

pub fn makeFlatFileName(allocator: mem.Allocator, path: []const u8) ![]const u8 {
    const without_ext = if (mem.endsWith(u8, path, ".pug"))
        path[0 .. path.len - 4]
    else
        path;

    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);

    for (without_ext) |c| {
        if (c == '/' or c == '-') {
            try result.append(allocator, '_');
        } else {
            try result.append(allocator, c);
        }
    }

    try result.appendSlice(allocator, ".zig");
    return result.toOwnedSlice(allocator);
}

pub fn generateRootZig(
    allocator: mem.Allocator,
    output_dir: []const u8,
    template_map: *std.StringHashMap([]const u8),
    banner: []const u8,
) !void {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);

    try output.appendSlice(allocator, banner);
    try output.appendSlice(allocator, "\n\n");

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);

    var iter = template_map.keyIterator();
    while (iter.next()) |key| {
        try names.append(allocator, key.*);
    }

    const names_slice = try names.toOwnedSlice(allocator);
    defer allocator.free(names_slice);

    std.mem.sort([]const u8, names_slice, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    for (names_slice) |name| {
        const file_path = template_map.get(name).?;
        const import_path = file_path[0 .. file_path.len - 4];

        try output.appendSlice(allocator, "pub const ");
        if (std.ascii.isAlphabetic(name[0]) or name[0] == '_') {
            try output.appendSlice(allocator, name);
        } else {
            try output.append(allocator, '_');
            try output.appendSlice(allocator, name);
        }
        try output.appendSlice(allocator, " = @import(\"");
        try output.appendSlice(allocator, import_path);
        try output.appendSlice(allocator, ".zig\");\n");
    }

    const root_path = try fs.path.join(allocator, &.{ output_dir, "root.zig" });
    defer allocator.free(root_path);

    try files.write(root_path, output.items);
}

pub fn copyHelpersZig(allocator: mem.Allocator, output_dir: []const u8) !void {
    const helpers_source = @embedFile("helpers_template.zig");
    const output_path = try fs.path.join(allocator, &.{ output_dir, "helpers.zig" });
    defer allocator.free(output_path);

    try files.write(output_path, helpers_source);
}
