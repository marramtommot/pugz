// CLI tool to compile .pug templates to Zig code
//
// Usage:
//   pug-compile <input.pug> <output.zig>
//   pug-compile --dir views --out generated

const std = @import("std");
const fs = std.fs;
const mem = std.mem;

const pugz = @import("pugz");
const view_engine = pugz.view_engine;
const mixin = pugz.mixin;
const compile_core = pugz.compile_core;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer {
        const leaked = gpa.deinit();
        if (leaked == .leak) {
            std.debug.print("Memory leak detected!\n", .{});
        }
    }
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 3) {
        try printUsage();
        return error.InvalidArgs;
    }

    const mode = args[1];

    if (mem.eql(u8, mode, "--dir")) {
        // Directory mode: compile all .pug files in a directory recursively
        if (args.len < 5) {
            try printUsage();
            return error.InvalidArgs;
        }

        const input_dir = args[2];
        if (!mem.eql(u8, args[3], "--out")) {
            try printUsage();
            return error.InvalidArgs;
        }
        const output_dir = args[4];

        try compileDirectory(allocator, input_dir, output_dir);
    } else {
        // Single file mode
        if (args.len < 3) {
            try printUsage();
            return error.InvalidArgs;
        }

        const input_file = args[1];
        const output_file = args[2];

        try compileSingleFile(allocator, input_file, output_file, null, null);
    }

    std.debug.print("Compilation complete!\n", .{});
}

fn printUsage() !void {
    std.debug.print(
        \\Usage:
        \\  pug-compile <input.pug> <output.zig>         Compile single file
        \\  pug-compile --dir <dir> --out <output>       Compile directory recursively
        \\
        \\Examples:
        \\  pug-compile home.pug home.zig
        \\  pug-compile --dir views --out generated      (compiles all .pug files in views/)
        \\  pug-compile --dir pages --out generated      (compiles all .pug files in pages/)
        \\
        \\Directory mode compiles ALL .pug files found recursively in the input directory.
        \\The input directory is used as the views root for resolving extends/includes.
        \\
    , .{});
}

fn compileSingleFile(allocator: mem.Allocator, input_path: []const u8, output_path: []const u8, views_dir: ?[]const u8, output_base_dir: ?[]const u8) !void {
    std.debug.print("Compiling {s} -> {s}\n", .{ input_path, output_path });

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const temp_allocator = arena.allocator();

    const view_basedir = views_dir orelse compile_core.detectViewsRoot(input_path);

    var engine = view_engine.ViewEngine.init(.{
        .views_dir = view_basedir,
    });
    defer engine.deinit();

    var registry = mixin.MixinRegistry.init(temp_allocator);
    defer registry.deinit();

    // Calculate relative path to helpers.zig from output file
    var helpers_path: ?[]const u8 = null;

    if (output_base_dir) |base_dir| {
        // Get the relative path from output file to the base output directory
        const output_dir = fs.path.dirname(output_path) orelse ".";

        // Count directory depth relative to base_dir
        if (mem.startsWith(u8, output_dir, base_dir)) {
            const rel_output = output_dir[base_dir.len..];
            const trimmed = if (rel_output.len > 0 and rel_output[0] == '/') rel_output[1..] else rel_output;

            if (trimmed.len > 0) {
                // Count the number of directories deep
                var depth: usize = 1;
                for (trimmed) |c| {
                    if (c == '/') depth += 1;
                }

                // Build "../" prefix for each level
                var path_buf: std.ArrayList(u8) = .empty;
                defer path_buf.deinit(temp_allocator);
                for (0..depth) |_| {
                    try path_buf.appendSlice(temp_allocator, "../");
                }
                try path_buf.appendSlice(temp_allocator, "helpers.zig");
                helpers_path = try path_buf.toOwnedSlice(temp_allocator);
            }
        }
    }

    const zig_code = try compile_core.generateTemplateCode(
        temp_allocator,
        &engine,
        &registry,
        input_path,
        view_basedir,
        helpers_path,
        true,
    );

    try fs.cwd().writeFile(.{ .sub_path = output_path, .data = zig_code });

    std.debug.print("  Generated {d} bytes of Zig code\n", .{zig_code.len});
}

fn compileDirectory(allocator: mem.Allocator, input_dir: []const u8, output_dir: []const u8) !void {
    std.debug.print("Compiling directory {s} -> {s}\n", .{ input_dir, output_dir });
    std.debug.print("  Compiling all .pug files recursively\n", .{});

    // Create output directory if it doesn't exist
    fs.cwd().makeDir(output_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };

    const pug_files = try compile_core.findPugFiles(allocator, input_dir);
    defer {
        for (pug_files) |file| allocator.free(file);
        allocator.free(pug_files);
    }

    std.debug.print("Found {d} templates\n", .{pug_files.len});

    // Track compiled templates for root.zig generation
    var template_map = std.StringHashMap([]const u8).init(allocator);
    defer {
        var iter = template_map.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        template_map.deinit();
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    for (pug_files) |pug_file| {
        std.debug.print("Processing: {s}\n", .{pug_file});
    }

    try compile_core.compileDirectoryFlat(
        allocator,
        arena.allocator(),
        input_dir,
        input_dir,
        output_dir,
        &template_map,
        true,
    );

    try copyHelpersZig(allocator, output_dir);
    try generateRootZig(allocator, output_dir, &template_map);
}

/// Copy helpers.zig to the generated directory so generated templates can import it
fn copyHelpersZig(allocator: mem.Allocator, output_dir: []const u8) !void {
    try compile_core.copyHelpersZig(allocator, output_dir);
    const output_path = try fs.path.join(allocator, &.{ output_dir, "helpers.zig" });
    defer allocator.free(output_path);
    std.debug.print("Copied helpers.zig to {s}\n", .{output_path});
}

/// Generate root.zig that exports all compiled templates
fn generateRootZig(allocator: mem.Allocator, output_dir: []const u8, template_map: *std.StringHashMap([]const u8)) !void {
    try compile_core.generateRootZig(
        allocator,
        output_dir,
        template_map,
        "// Auto-generated by pug-compile\n// This file exports all compiled templates",
    );

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);

    var iter = template_map.keyIterator();
    while (iter.next()) |key| {
        try names.append(allocator, key.*);
    }

    const names_slice = try names.toOwnedSlice(allocator);
    defer allocator.free(names_slice);
    std.debug.print("\nGenerated {s}/root.zig with {d} templates\n", .{ output_dir, names_slice.len });
}
