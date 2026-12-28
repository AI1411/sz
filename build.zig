const std = @import("std");
const manifest = @import("build.zig.zon");

const Import = struct {
    name: []const u8,
    module: *std.Build.Module,
};

fn moduleWithImports(
    b: *std.Build,
    root_path: []const u8,
    imports: []const Import,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path(root_path),
    });
    for (imports) |item| {
        mod.addImport(item.name, item.module);
    }
    return mod;
}

fn addModuleTest(
    b: *std.Build,
    step: *std.Build.Step,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    root_path: []const u8,
    imports: []const Import,
    options: ?*std.Build.Step.Options,
) void {
    const mod = b.createModule(.{
        .root_source_file = b.path(root_path),
        .target = target,
        .optimize = optimize,
    });
    for (imports) |item| {
        mod.addImport(item.name, item.module);
    }
    if (options) |opts| mod.addOptions("build_options", opts);
    const test_exe = b.addTest(.{ .root_module = mod });
    const run = b.addRunArtifact(test_exe);
    step.dependOn(&run.step);
}

fn addModuleTests(
    b: *std.Build,
    step: *std.Build.Step,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    roots: []const []const u8,
    imports: []const Import,
    options: ?*std.Build.Step.Options,
) void {
    for (roots) |root_path| {
        addModuleTest(b, step, target, optimize, root_path, imports, options);
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const types_mod = moduleWithImports(b, "src/scanner/types.zig", &.{});
    const size_fmt_mod = moduleWithImports(b, "src/utils/size_fmt.zig", &.{});
    const term_safe_mod = moduleWithImports(b, "src/utils/term_safe.zig", &.{});
    const ansi_imports = [_]Import{
        .{ .name = "term_safe", .module = term_safe_mod },
    };
    const ansi_mod = moduleWithImports(b, "src/utils/ansi.zig", &ansi_imports);
    const error_text_mod = moduleWithImports(b, "src/utils/error_text.zig", &.{});
    const bar_imports = [_]Import{
        .{ .name = "ansi", .module = ansi_mod },
    };
    const bar_mod = moduleWithImports(b, "src/render/bar.zig", &bar_imports);
    const json_imports = [_]Import{
        .{ .name = "types", .module = types_mod },
    };
    const json_export_mod = moduleWithImports(b, "src/export/json.zig", &json_imports);
    const csv_imports = [_]Import{
        .{ .name = "types", .module = types_mod },
        .{ .name = "term_safe", .module = term_safe_mod },
    };
    const csv_export_mod = moduleWithImports(b, "src/export/csv.zig", &csv_imports);
    const snapshot_imports = [_]Import{
        .{ .name = "types", .module = types_mod },
        .{ .name = "json_export", .module = json_export_mod },
        .{ .name = "term_safe", .module = term_safe_mod },
    };
    const shared_snapshot_mod = moduleWithImports(b, "src/export/snapshot.zig", &snapshot_imports);
    const pattern_mod = moduleWithImports(b, "src/filter/pattern.zig", &.{});
    const preset_mod = moduleWithImports(b, "src/filter/preset.zig", &.{});
    const jobs_mod = moduleWithImports(b, "src/utils/jobs.zig", &.{});
    const size_filter_mod = moduleWithImports(b, "src/filter/size.zig", &.{});

    const exe_imports = [_]Import{
        .{ .name = "types", .module = types_mod },
        .{ .name = "size_fmt", .module = size_fmt_mod },
        .{ .name = "bar", .module = bar_mod },
        .{ .name = "snapshot", .module = shared_snapshot_mod },
        .{ .name = "json_export", .module = json_export_mod },
        .{ .name = "csv_export", .module = csv_export_mod },
        .{ .name = "pattern", .module = pattern_mod },
        .{ .name = "preset", .module = preset_mod },
        .{ .name = "term_safe", .module = term_safe_mod },
        .{ .name = "ansi", .module = ansi_mod },
        .{ .name = "error_text", .module = error_text_mod },
        .{ .name = "jobs", .module = jobs_mod },
    };

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (exe_imports) |item| {
        exe_mod.addImport(item.name, item.module);
    }

    // バージョンの正は build.zig.zon の .version。本体とテストへ同じ値を渡す。
    const version_options = b.addOptions();
    version_options.addOption([]const u8, "version", manifest.version);
    exe_mod.addOptions("build_options", version_options);

    const exe = b.addExecutable(.{
        .name = "sz",
        .root_module = exe_mod,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run sz");
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run unit tests");
    addModuleTest(b, test_step, target, optimize, "src/main.zig", &exe_imports, version_options);

    const args_imports = [_]Import{
        .{ .name = "jobs", .module = jobs_mod },
        .{ .name = "size_fmt", .module = size_fmt_mod },
        .{ .name = "ansi", .module = ansi_mod },
        .{ .name = "preset", .module = preset_mod },
    };
    addModuleTest(b, test_step, target, optimize, "src/utils/args.zig", &args_imports, null);

    addModuleTests(b, test_step, target, optimize, &.{
        "src/scanner/types.zig",
        "src/utils/size_fmt.zig",
        "src/utils/term_safe.zig",
        "src/filter/pattern.zig",
        "src/filter/size.zig",
        "src/filter/preset.zig",
        "src/filter/age.zig",
        "src/scanner/queue.zig",
    }, &.{}, null);

    addModuleTest(b, test_step, target, optimize, "src/utils/ansi.zig", &ansi_imports, null);
    addModuleTest(b, test_step, target, optimize, "src/render/bar.zig", &bar_imports, null);

    const parallel_imports = [_]Import{
        .{ .name = "types", .module = types_mod },
        .{ .name = "pattern", .module = pattern_mod },
        .{ .name = "term_safe", .module = term_safe_mod },
        .{ .name = "error_text", .module = error_text_mod },
        .{ .name = "jobs", .module = jobs_mod },
    };
    addModuleTest(b, test_step, target, optimize, "src/scanner/parallel.zig", &parallel_imports, null);

    const tree_imports = [_]Import{
        .{ .name = "types", .module = types_mod },
        .{ .name = "size_fmt", .module = size_fmt_mod },
        .{ .name = "bar", .module = bar_mod },
        .{ .name = "term_safe", .module = term_safe_mod },
        .{ .name = "ansi", .module = ansi_mod },
    };
    addModuleTest(b, test_step, target, optimize, "src/render/tree.zig", &tree_imports, null);

    const flat_imports = [_]Import{
        .{ .name = "types", .module = types_mod },
        .{ .name = "size_fmt", .module = size_fmt_mod },
        .{ .name = "term_safe", .module = term_safe_mod },
        .{ .name = "ansi", .module = ansi_mod },
    };
    addModuleTest(b, test_step, target, optimize, "src/render/flat.zig", &flat_imports, null);

    const compare_imports = [_]Import{
        .{ .name = "types", .module = types_mod },
        .{ .name = "size_fmt", .module = size_fmt_mod },
        .{ .name = "snapshot", .module = shared_snapshot_mod },
        .{ .name = "term_safe", .module = term_safe_mod },
    };
    addModuleTest(b, test_step, target, optimize, "src/render/compare.zig", &compare_imports, null);

    const tui_imports = [_]Import{
        .{ .name = "types", .module = types_mod },
        .{ .name = "size_fmt", .module = size_fmt_mod },
        .{ .name = "term_safe", .module = term_safe_mod },
    };
    addModuleTest(b, test_step, target, optimize, "src/render/tui.zig", &tui_imports, null);

    const cli_options = b.addOptions();
    cli_options.addOptionPath("sz_exe", exe.getEmittedBin());
    addModuleTests(b, test_step, target, optimize, &.{
        "tests/interactive_tty_test.zig",
        "tests/access_error_test.zig",
        "tests/option_conflict_test.zig",
        "tests/reports_test.zig",
        "tests/color_output_test.zig",
    }, &.{}, cli_options);

    const version_cli_options = b.addOptions();
    version_cli_options.addOption([]const u8, "version", manifest.version);
    version_cli_options.addOptionPath("sz_exe", exe.getEmittedBin());
    addModuleTest(b, test_step, target, optimize, "tests/version_test.zig", &.{}, version_cli_options);

    const tree_filter_imports = [_]Import{
        .{ .name = "types", .module = types_mod },
        .{ .name = "pattern", .module = pattern_mod },
    };
    addModuleTest(b, test_step, target, optimize, "src/filter/tree.zig", &tree_filter_imports, null);

    const worker_imports = [_]Import{
        .{ .name = "pattern", .module = pattern_mod },
        .{ .name = "term_safe", .module = term_safe_mod },
        .{ .name = "error_text", .module = error_text_mod },
    };
    addModuleTest(b, test_step, target, optimize, "src/scanner/worker.zig", &worker_imports, null);

    const filter_integration_imports = [_]Import{
        .{ .name = "filter_pattern", .module = pattern_mod },
        .{ .name = "filter_size", .module = size_filter_mod },
        .{ .name = "filter_preset", .module = preset_mod },
    };
    addModuleTest(b, test_step, target, optimize, "tests/filter_test.zig", &filter_integration_imports, null);

    addModuleTest(b, test_step, target, optimize, "src/export/json.zig", &json_imports, null);
    addModuleTest(b, test_step, target, optimize, "src/export/csv.zig", &csv_imports, null);
    addModuleTest(b, test_step, target, optimize, "src/export/snapshot.zig", &snapshot_imports, null);

    const bench_step = b.step("bench", "Run benchmark tests");
    const bench_imports = [_]Import{
        .{ .name = "scanner", .module = moduleWithImports(b, "src/scanner/parallel.zig", &parallel_imports) },
        .{ .name = "args", .module = moduleWithImports(b, "src/utils/args.zig", &args_imports) },
    };
    addModuleTest(b, bench_step, target, optimize, "tests/bench_test.zig", &bench_imports, null);
}
