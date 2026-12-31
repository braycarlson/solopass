const std = @import("std");

const assert = std.debug.assert;

const Artifact = struct {
    name: []const u8,
    root: []const u8,
};

const Asset = struct {
    name: []const u8,
    path: []const u8,
};

const Context = struct {
    builder: *std.Build,
    filters: []const []const u8,
    optimize: std.lang.Optimize,
    snapshot_directory: []const u8,
    steps: Steps,
    strip: bool,
    target: std.Build.ResolvedTarget,
};

const Steps = struct {
    check: *std.Build.Step,
    continuous_integration: *std.Build.Step,
    run: *std.Build.Step,
    snapshot: *std.Build.Step,
    test_all: *std.Build.Step,
    test_format: *std.Build.Step,
    test_unit: *std.Build.Step,
};

const artifact_main: Artifact = .{ .name = "solopass", .root = "src/main.zig" };
const artifact_snapshot: Artifact = .{ .name = "snapshot", .root = "src/view.zig" };
const artifact_tidy: Artifact = .{ .name = "tidy", .root = "src/tidy.zig" };
const artifact_unit_tests: Artifact = .{ .name = "unit_tests", .root = "src/unit_tests.zig" };

const assets = [_]Asset{
    .{ .name = "busy.rgba", .path = "assets/busy.rgba" },
    .{ .name = "connected.rgba", .path = "assets/connected.rgba" },
    .{ .name = "disconnected.rgba", .path = "assets/disconnected.rgba" },
    .{ .name = "font_medium", .path = "assets/atkinson-hyperlegible-next-medium.ttf" },
    .{ .name = "font_regular", .path = "assets/atkinson-hyperlegible-next-regular.ttf" },
    .{ .name = "font_semibold", .path = "assets/atkinson-hyperlegible-next-semibold.ttf" },
    .{ .name = "icon", .path = "assets/solopass-icon-on-dark-256.png" },
};

const format_paths = [_][]const u8{ "build.zig", "src" };
const icon_sizes = [_]u32{ 16, 24, 32, 48, 64, 128, 256, 512 };
const snapshot_filters = [_][]const u8{"view.test."};

const supported_targets = [_]std.Target.Query{
    .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu },
};

comptime {
    assert(assets.len == 7);
    assert(format_paths.len == 2);
    assert(supported_targets.len == 1);
}

pub fn build(builder: *std.Build) void {
    assert(builder.graph.host.result.ptrBitWidth() == 64);

    const filters = builder.option(
        []const []const u8,
        "test-filter",
        "Skip tests that do not match any filter",
    ) orelse &.{};

    const snapshot_directory = builder.option(
        []const u8,
        "snapshot-dir",
        "Directory the snapshot step writes the window images to",
    ) orelse "zig-out/snapshots";

    const target = builder.standardTargetOptions(.{ .whitelist = null, .default_target = .{} });
    const optimize = builder.standardOptimizeOption(.{ .preferred_optimize_mode = null });

    const strip = builder.option(
        bool,
        "strip",
        "Strip debug info and symbol tables",
    ) orelse strip_default(optimize);

    const context = Context{
        .builder = builder,
        .filters = filters,
        .optimize = optimize,
        .snapshot_directory = snapshot_directory,
        .steps = steps_declare(builder),
        .strip = strip,
        .target = target,
    };

    assert(context.target.result.os.tag == .linux);

    add_check(&context);
    add_desktop_files(&context);
    add_format(&context);
    add_licenses(&context);
    add_run(&context);
    add_snapshot(&context);
    add_tidy_tests(&context);
    add_unit_tests(&context);

    context.steps.continuous_integration.dependOn(context.steps.check);
    context.steps.continuous_integration.dependOn(context.steps.test_all);
}

fn steps_declare(builder: *std.Build) Steps {
    assert(builder.graph.host.result.ptrBitWidth() == 64);

    const result = Steps{
        .check = builder.step("check", "Compile every artifact without running it"),
        .continuous_integration = builder.step("ci", "Run every check and test"),
        .run = builder.step("run", "Build and run the application"),
        .snapshot = builder.step("snapshot", "Render the window states to PNG images"),
        .test_all = builder.step("test", "Run every test suite and the format check"),
        .test_format = builder.step("test:fmt", "Check that every source file is formatted"),
        .test_unit = builder.step("test:unit", "Run the unit tests and the tidy check"),
    };

    assert(result.check != result.test_all);
    assert(result.snapshot != result.test_all);

    return result;
}

fn strip_default(optimize: std.lang.Optimize) bool {
    assert(@backingInt(optimize) <= @backingInt(std.lang.Optimize.small));
    assert(@typeInfo(std.lang.Optimize).@"enum".field_names.len == 4);

    return switch (optimize) {
        .debug, .safe => false,
        .fast, .small => true,
    };
}

fn ghost(context: *const Context, target: std.Build.ResolvedTarget) *std.Build.Dependency {
    assert(target.result.ptrBitWidth() == 64);
    assert(context.snapshot_directory.len > 0);

    return context.builder.dependency("ghost", .{
        .target = target,
        .optimize = context.optimize,
        .strip = context.strip,
    });
}

fn module(
    context: *const Context,
    target: std.Build.ResolvedTarget,
    artifact: *const Artifact,
) *std.Build.Module {
    assert(target.result.ptrBitWidth() == 64);
    assert(std.mem.startsWith(u8, artifact.root, "src/"));
    assert(std.mem.endsWith(u8, artifact.root, ".zig"));

    const builder = context.builder;
    const dependency_options: struct {} = .{};
    const json = builder.dependency("json", dependency_options);
    const options = builder.addOptions();
    const umbra = builder.dependency("umbra", .{ .target = target, .optimize = context.optimize });

    options.addOption(bool, "enabled", std.mem.eql(u8, artifact.name, artifact_snapshot.name));
    options.addOption([]const u8, "directory", context.snapshot_directory);

    const result = builder.createModule(.{
        .root_source_file = builder.path(artifact.root),
        .target = target,
        .optimize = context.optimize,
        .strip = context.strip,
        .omit_frame_pointer = if (context.strip) true else null,
        .unwind_tables = if (context.strip) .none else null,
    });

    result.addImport("ghost", ghost(context, target).module("ghost"));
    result.addImport("json", json.module("json"));
    result.addImport("umbra", umbra.module("umbra"));
    result.addOptions("snapshot_options", options);

    for (assets) |asset| {
        result.addAnonymousImport(asset.name, .{ .root_source_file = builder.path(asset.path) });
    }

    return result;
}

fn executable(context: *const Context, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    assert(target.result.os.tag == .linux);
    assert(artifact_main.name.len > 0);

    return context.builder.addExecutable(.{
        .name = artifact_main.name,
        .root_module = module(context, target, &artifact_main),
    });
}

fn snapshots(context: *const Context, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    assert(target.result.ptrBitWidth() == 64);
    assert(snapshot_filters.len > 0);

    return context.builder.addTest(.{
        .name = artifact_snapshot.name,
        .root_module = module(context, target, &artifact_snapshot),
        .filters = &snapshot_filters,
    });
}

fn tidy_tests(context: *const Context) *std.Build.Step.Compile {
    assert(context.filters.len < 64);
    assert(artifact_tidy.root.len > 0);

    return context.builder.addTest(.{
        .name = artifact_tidy.name,
        .root_module = context.builder.createModule(.{
            .root_source_file = context.builder.path(artifact_tidy.root),
            .target = context.builder.graph.host,
            .optimize = .debug,
        }),
        .filters = context.filters,
    });
}

fn unit_tests(context: *const Context, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    assert(target.result.ptrBitWidth() == 64);
    assert(context.filters.len < 64);

    return context.builder.addTest(.{
        .name = artifact_unit_tests.name,
        .root_module = module(context, target, &artifact_unit_tests),
        .filters = context.filters,
    });
}

fn add_check(context: *const Context) void {
    assert(supported_targets.len > 0);
    assert(context.steps.check != context.steps.test_all);

    for (supported_targets) |query| {
        const resolved = context.builder.resolveTargetQuery(query);

        context.steps.check.dependOn(&executable(context, resolved).step);
        context.steps.check.dependOn(&snapshots(context, resolved).step);
        context.steps.check.dependOn(&unit_tests(context, resolved).step);
    }

    context.steps.check.dependOn(&tidy_tests(context).step);
}

fn add_desktop_files(context: *const Context) void {
    assert(icon_sizes.len > 0);
    assert(icon_sizes[icon_sizes.len - 1] == 512);

    const builder = context.builder;

    builder.installFile("contrib/50-solopass.rules", "share/polkit-1/rules.d/50-solopass.rules");
    builder.installFile("contrib/solopass.desktop", "share/applications/solopass.desktop");
    builder.installFile("contrib/solopass.service", "share/systemd/user/solopass.service");

    builder.installFile(
        "assets/solopass-icon-on-dark.svg",
        "share/icons/hicolor/scalable/apps/solopass.svg",
    );

    for (icon_sizes) |size| {
        const source = builder.fmt("assets/solopass-icon-on-dark-{d}.png", .{size});

        const target = builder.fmt(
            "share/icons/hicolor/{d}x{d}/apps/solopass.png",
            .{ size, size },
        );

        builder.installFile(source, target);
    }
}

fn add_format(context: *const Context) void {
    assert(format_paths.len > 0);
    assert(context.steps.test_format != context.steps.test_all);

    const format = context.builder.addFmt(.{
        .paths = context.builder.pathList(&format_paths),
        .check = true,
    });

    context.steps.test_format.dependOn(&format.step);
    context.steps.test_all.dependOn(&format.step);
}

fn add_licenses(context: *const Context) void {
    assert(context.target.result.ptrBitWidth() == 64);
    assert(context.snapshot_directory.len > 0);

    const builder = context.builder;

    builder.installFile(
        "assets/atkinson-hyperlegible-next-license.txt",
        "share/licenses/solopass/atkinson-hyperlegible-next-license.txt",
    );

    const license = builder.addInstallFileWithDir(
        ghost(context, context.target).path("LICENSE"),
        .prefix,
        "share/licenses/solopass/ghost-license.txt",
    );

    builder.getInstallStep().dependOn(&license.step);
}

fn add_run(context: *const Context) void {
    assert(context.steps.run != context.steps.check);
    assert(artifact_main.root.len > 0);

    const main = executable(context, context.target);
    const run = context.builder.addRunArtifact(main);

    context.builder.installArtifact(main);
    run.addArg("--background");
    run.step.dependOn(context.builder.getInstallStep());

    context.steps.run.dependOn(&run.step);
}

fn add_snapshot(context: *const Context) void {
    assert(context.steps.snapshot != context.steps.check);
    assert(context.snapshot_directory.len > 0);

    const run = context.builder.addRunArtifact(snapshots(context, context.target));

    run.setCwd(context.builder.path("."));
    run.has_side_effects = true;

    context.steps.snapshot.dependOn(&run.step);
}

fn add_tidy_tests(context: *const Context) void {
    assert(context.steps.test_unit != context.steps.test_all);
    assert(artifact_tidy.root.len > 0);

    const run = context.builder.addRunArtifact(tidy_tests(context));

    run.setCwd(context.builder.path("."));
    run.has_side_effects = true;

    context.steps.test_unit.dependOn(&run.step);
    context.steps.test_all.dependOn(&run.step);
}

fn add_unit_tests(context: *const Context) void {
    assert(context.steps.test_unit != context.steps.test_all);
    assert(artifact_unit_tests.root.len > 0);

    const run = context.builder.addRunArtifact(unit_tests(context, context.target));

    run.setCwd(context.builder.path("."));

    context.steps.test_unit.dependOn(&run.step);
    context.steps.test_all.dependOn(&run.step);
}
