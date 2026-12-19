// Build step for compiling Pug templates at build time
//
// Usage in build.zig:
//   const pugz = @import("pugz");
//   const compile_step = pugz.addCompileStep(b, .{
//       .name = "compile-templates",
//       .source_dirs = &.{"src/views", "src/pages"},
//       .output_dir = "generated",
//   });
//   exe.step.dependOn(&compile_step.step);

const std = @import("std");
const fs = std.fs;
const mem = std.mem;
const Build = std.Build;
const Step = Build.Step;
const GeneratedFile = Build.GeneratedFile;

const compile_core = @import("tpl_compiler/compile_core.zig");

pub const CompileOptions = struct {
    /// Name for the compile step
    name: []const u8 = "compile-pug-templates",

    /// Source directories containing .pug files (can be multiple)
    source_dirs: []const []const u8,

    /// Output directory for generated .zig files
    output_dir: []const u8,

    /// Base directory for resolving includes/extends
    /// If not specified, automatically inferred as the common parent of all source_dirs
    /// e.g., ["views/pages", "views/partials"] -> "views"
    views_root: ?[]const u8 = null,
};

pub const CompileStep = struct {
    step: Step,
    options: CompileOptions,
    output_file: GeneratedFile,

    pub fn create(owner: *Build, options: CompileOptions) *CompileStep {
        const self = owner.allocator.create(CompileStep) catch @panic("OOM");

        self.* = .{
            .step = Step.init(.{
                .id = .custom,
                .name = options.name,
                .owner = owner,
                .makeFn = make,
            }),
            .options = options,
            .output_file = .{ .step = &self.step },
        };

        return self;
    }

    fn make(step: *Step, options: Step.MakeOptions) !void {
        _ = options;
        const self: *CompileStep = @fieldParentPtr("step", step);
        const b = step.owner;
        const allocator = b.allocator;

        // Use output_dir relative to project root (not zig-out/)
        const output_path = b.pathFromRoot(self.options.output_dir);
        try fs.cwd().makePath(output_path);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        // Track all compiled templates
        var all_templates = std.StringHashMap([]const u8).init(allocator);
        defer {
            var iter = all_templates.iterator();
            while (iter.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*);
            }
            all_templates.deinit();
        }

        // Determine views_root (common parent directory for all templates)
        const views_root = if (self.options.views_root) |root|
            b.pathFromRoot(root)
        else if (self.options.source_dirs.len > 0) blk: {
            // Infer common parent from all source_dirs
            // e.g., ["views/pages", "views/partials"] -> "views"
            const first_dir = b.pathFromRoot(self.options.source_dirs[0]);
            const common_parent = fs.path.dirname(first_dir) orelse first_dir;

            // Verify all source_dirs share this parent
            for (self.options.source_dirs) |dir| {
                const abs_dir = b.pathFromRoot(dir);
                if (!mem.startsWith(u8, abs_dir, common_parent)) {
                    // Dirs don't share common parent, use first dir's parent
                    break :blk common_parent;
                }
            }

            break :blk common_parent;
        } else b.pathFromRoot(".");

        var man = b.graph.cache.obtain();
        defer man.deinit();

        man.hash.addBytes(self.options.output_dir);
        man.hash.addBytes(views_root);
        for (self.options.source_dirs) |source_dir| {
            man.hash.addBytes(source_dir);
        }

        const compiler_inputs = [_][]const u8{
            "lib/pugz/src/compile_tpls.zig",
            "lib/pugz/src/mixin.zig",
            "lib/pugz/src/view_engine.zig",
            "lib/pugz/src/tpl_compiler/compile_core.zig",
            "lib/pugz/src/tpl_compiler/helpers_template.zig",
            "lib/pugz/src/tpl_compiler/zig_codegen.zig",
        };
        for (compiler_inputs) |compiler_input| {
            _ = try man.addFile(b.pathFromRoot(compiler_input), null);
        }

        const tracked_templates = try compile_core.findPugFiles(arena_allocator, views_root);
        for (tracked_templates) |template_path| {
            _ = try man.addFile(template_path, null);
        }

        const root_output_path = try fs.path.join(allocator, &.{ output_path, "root.zig" });
        const root_valid = blk: {
            const stat = fs.cwd().statFile(root_output_path) catch break :blk false;
            break :blk stat.size > 0;
        };

        if (root_valid) {
            if (try step.cacheHitAndWatch(&man)) {
                self.output_file.path = root_output_path;
                return;
            }
        } else {
            const input_digest = man.hash.peekBin();
            const input_file_count = man.files.count();
            man.want_shared_lock = false;

            if (try step.cacheHit(&man)) {
                man.manifest_dirty = true;
                man.unhit(input_digest, input_file_count);
                step.result_cached = false;
            }
        }

        // Compile each source directory
        for (self.options.source_dirs) |source_dir| {
            const abs_source_dir = b.pathFromRoot(source_dir);

            std.debug.print("Compiling templates from {s}...\n", .{source_dir});

            try compile_core.compileDirectoryFlat(
                allocator,
                arena_allocator,
                abs_source_dir,
                views_root,
                output_path,
                &all_templates,
                false,
            );
        }

        // Generate root.zig
        try compile_core.generateRootZig(
            allocator,
            output_path,
            &all_templates,
            "// Auto-generated by Pugz build step\n// This file exports all compiled templates",
        );

        // Copy helpers.zig
        try compile_core.copyHelpersZig(allocator, output_path);

        std.debug.print("Compiled {d} templates to {s}/root.zig\n", .{ all_templates.count(), output_path });

        // Set the output file path
        self.output_file.path = root_output_path;
        try step.writeManifestAndWatch(&man);
    }

    pub fn getOutput(self: *CompileStep) Build.LazyPath {
        return .{ .generated = .{ .file = &self.output_file } };
    }
};

/// Convenience function to add a compile step to the build
pub fn addCompileStep(b: *Build, options: CompileOptions) *CompileStep {
    return CompileStep.create(b, options);
}

pub const TemplateRun = struct {
    run: *Step.Run,
    root: Build.LazyPath,
};

pub fn addTemplateRun(b: *Build, source: Build.LazyPath, views: Build.LazyPath, dirs: []const Build.LazyPath) TemplateRun {
    const generator = b.addExecutable(.{
        .name = "pugz-generate",
        .root_module = b.createModule(.{
            .root_source_file = source,
            .target = b.graph.host,
        }),
    });
    const run = b.addRunArtifact(generator);
    const output = run.addOutputDirectoryArg("generated");
    run.addDirectoryArg(views);
    for (dirs) |dir| run.addDirectoryArg(dir);
    return .{ .run = run, .root = output.path(b, "root.zig") };
}
