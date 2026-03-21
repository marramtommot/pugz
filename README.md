# Pugz

A Pug template engine written in Zig. Templates are parsed and rendered with data at runtime.

## Fork Status

This repository is currently maintained as a fork of the original
[`ankitpatial/pugz`](https://github.com/ankitpatial/pugz).

The main focus of this fork is keeping runtime rendering and precompiled
template rendering aligned, including support for more dynamic template
expressions during direct rendering.

This fork remains MIT-licensed. Vendored MuJS sources in `vendor/mujs` retain
their original ISC license; see `vendor/mujs/COPYING`.

## What This Fork Changes

- Keeps runtime rendering and compiled rendering closer in behavior
- Evaluates more dynamic template expressions during direct rendering
- Uses shared compilation paths to reduce drift between CLI and build-step output

## Features

- Pug syntax (tags, classes, IDs, attributes)
- Interpolation (`#{var}`, `!{unescaped}`)
- Conditionals (`if`, `else if`, `else`, `unless`)
- Iteration (`each`, `while`)
- Template inheritance (`extends`, `block`, `append`, `prepend`)
- Includes
- Mixins with parameters, defaults, rest args, and block content
- Comments (rendered and unbuffered)
- Pretty printing with indentation
- Direct rendering and compiled rendering kept behaviorally aligned
- Runtime evaluation of dynamic template expressions via MuJS
- Compiled templates with support for typed data hints and local template variables

## Installation

Add pugz as a dependency in your `build.zig.zon`:

```bash
zig fetch --save "git+https://github.com/marramtommot/pugz#main"
```

If you want the original project instead of this fork, use
`https://github.com/ankitpatial/pugz`.

Then in your `build.zig`:

```zig
const pugz_dep = b.dependency("pugz", .{
    .target = target,
    .optimize = optimize,
});

exe.root_module.addImport("pugz", pugz_dep.module("pugz"));
```

---

## Usage

### ViewEngine

The `ViewEngine` provides file-based template management for web servers.

```zig
const std = @import("std");
const pugz = @import("pugz");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Initialize once at server startup
    var engine = pugz.ViewEngine.init(.{
        .views_dir = "views",
    });
    defer engine.deinit();

    // Per-request rendering with arena allocator
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const html = try engine.render(arena.allocator(), "pages/index", .{
        .title = "Hello",
        .name = "World",
    });

    std.debug.print("{s}\n", .{html});
}
```

### Inline Templates

For simple use cases or testing, render template strings directly:

```zig
const html = try pugz.renderTemplate(allocator,
    \\h1 Hello, #{name}!
    \\ul
    \\  each item in items
    \\    li= item
, .{
    .name = "World",
    .items = &[_][]const u8{ "one", "two", "three" },
});
```

### With http.zig

```zig
const pugz = @import("pugz");
const httpz = @import("httpz");

var engine: pugz.ViewEngine = undefined;

pub fn main() !void {
    engine = pugz.ViewEngine.init(.{
        .views_dir = "views",
    });
    defer engine.deinit();

    var server = try httpz.Server(*Handler).init(allocator, .{}, handler);
    try server.listen();
}

fn handler(_: *Handler, _: *httpz.Request, res: *httpz.Response) !void {
    res.content_type = .HTML;
    res.body = try engine.render(res.arena, "pages/home", .{
        .title = "Hello",
        .user = .{ .name = "Alice" },
    });
}
```

### Compiled Templates (Maximum Performance)

For production deployments, pre-compile `.pug` templates to Zig functions at build time. This eliminates parsing overhead and provides type-safe data binding.

**Step 1: Update your `build.zig`**

```zig
const std = @import("std");
const pugz = @import("pugz");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const pugz_dep = b.dependency("pugz", .{
        .target = target,
        .optimize = optimize,
    });

    // Add template compilation step
    const compile_templates = pugz.compile_tpls.addCompileStep(b, .{
        .name = "compile-templates",
        .source_dirs = &.{"views/pages", "views/partials"},
        .output_dir = "generated",
    });

    // Templates module from compiled output
    const templates_mod = b.createModule(.{
        .root_source_file = compile_templates.getOutput(),
    });

    const exe = b.addExecutable(.{
        .name = "myapp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "pugz", .module = pugz_dep.module("pugz") },
                .{ .name = "templates", .module = templates_mod },
            },
        }),
    });

    // Ensure templates compile before building
    exe.step.dependOn(&compile_templates.step);

    b.installArtifact(exe);
}
```

**Step 2: Use compiled templates**

```zig
const templates = @import("templates");

fn handler(res: *httpz.Response) !void {
    res.content_type = .HTML;
    res.body = try templates.pages_home.render(res.arena, .{
        .title = "Home",
        .name = "Alice",
    });
}
```

**Template naming:**
- `views/pages/home.pug` → `templates.pages_home`
- `views/pages/product-detail.pug` → `templates.pages_product_detail`
- Directory separators and dashes become underscores

**Benefits:**
- Zero parsing overhead at runtime
- Type-safe data binding with compile-time errors
- Template inheritance (`extends`/`block`) fully resolved at build time
- Better parity with direct runtime rendering for dynamic template logic

**Current limitations:**
- Some JavaScript semantics still depend on MuJS-backed fallbacks
- Compiled-mode support for highly dynamic templates is still evolving

See `examples/demo/` for a complete working example.

Benchmark characteristics may change as runtime rendering and compiled
rendering continue to converge in behavior.

## Performance

Compiled templates avoid parse overhead and remain the recommended path for
production workloads that care about throughput.

Direct runtime rendering in this fork favors behavior parity with compiled
templates, including support for more dynamic expression evaluation, so it is
not necessarily the fastest path in benchmark-heavy workloads.

---

## ViewEngine Options

```zig
var engine = pugz.ViewEngine.init(.{
    .views_dir = "views",           // Root directory for templates
    .extension = ".pug",            // File extension (default: .pug)
    .pretty = false,                // Enable pretty-printed output
});
```

| Option | Default | Description |
|--------|---------|-------------|
| `views_dir` | `"views"` | Root directory containing templates |
| `extension` | `".pug"` | File extension for templates |
| `pretty` | `false` | Enable pretty-printed HTML with indentation |

---

## Memory Management

An `ArenaAllocator` is recommended for request-scoped rendering. Template
rendering creates many small allocations, so short-lived allocators are often
a good fit.

```zig
var arena = std.heap.ArenaAllocator.init(allocator);
defer arena.deinit();

const html = try engine.render(arena.allocator(), "index", data);
```

---

## Documentation

- [Template Syntax](docs/syntax.md) - Complete syntax reference
- [API Reference](docs/api.md) - Detailed API documentation

---

## Benchmarks

The repository includes benchmark templates under
`src/tests/benchmarks/templates/` and a `zig build bench` target covering:

- cached AST rendering
- parse-and-render on every iteration
- precompiled template rendering

Local runs on Apple Silicon and Raspberry Pi 5 show compiled templates
outperforming direct runtime rendering by a large margin, while direct runtime
rendering in this fork trades some throughput for better behavioral parity with
compiled templates.

Benchmark numbers depend heavily on machine, allocator behavior, and workload
shape, so the README intentionally avoids pinning exact results.

### Run Benchmarks

```bash
# Pugz (all modes)
zig build bench

# Optional: Pug.js comparison benchmark
cd src/tests/benchmarks/pugjs && npm install && npm run bench
```

---

## Development

```bash
zig build test    # Run all tests
zig build bench   # Run benchmarks
```

---

## License

MIT
