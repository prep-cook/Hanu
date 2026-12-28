const std = @import("std");
const Build = std.Build;
const Module = Build.Module;

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tests = b.step("test", "Run all enabled module tests and forbidden-import checks");
    const compile_tests = b.step("test-compile", "Compile all enabled test suites without running them");
    const dag = b.step("test-dag", "Check that forbidden imports fail to compile");
    tests.dependOn(dag);

    const model = layer(b, "model/types", target, optimize);
    const ownership = layer(b, "ownership", target, optimize);
    const store = layer(b, "store/session", target, optimize);
    const provider = layer(b, "provider/probe", target, optimize);
    fuzz(b, "fuzz-lineage", store, "fuzz multi-branch rewind");
    const exec = layer(b, "exec/bash", target, optimize);
    const mcp = layer(b, "mcp/root", target, optimize);
    const runtime = layer(b, "runtime/engine", target, optimize);
    const proto = layer(b, "term_proto/root", target, optimize);
    const headless = layer(b, "headless/root", target, optimize);
    const config = layer(b, "config/config", target, optimize);
    const app = layer(b, "app/main", target, optimize);
    for ([_]*Module{ store, provider, exec, runtime, proto, headless }) |m| m.addImport("hanu_model", model);
    store.addImport("hanu_ownership", ownership);
    config.addImport("hanu_ownership", ownership);
    exec.addImport("hanu_ownership", ownership);
    runtime.addImport("hanu_store", store);
    runtime.addImport("hanu_provider", provider);
    runtime.addImport("hanu_exec", exec);
    headless.addImport("hanu_runtime", runtime);
    headless.addImport("term_proto", proto);
    app.addImport("hanu_runtime", runtime);
    app.addImport("hanu_mcp", mcp);
    config.addImport("hanu_provider", provider); // consume the same retry value and header validation
    config.addImport("hanu_model", model);
    app.addImport("config", config);
    app.addImport("headless", headless);
    app.addImport("hanu_provider", provider); // DI for the explicit M0 probe only

    const tui_enabled = b.option(bool, "tui", "Build the interactive libvaxis frontend") orelse true;
    const features = b.addOptions();
    features.addOption(bool, "tui", tui_enabled);
    features.addOption([]const u8, "version", revision(b));
    const features_module = features.createModule();
    app.addImport("features", features_module);
    if (tui_enabled) {
        if (b.lazyDependency("vaxis", .{ .target = target, .optimize = optimize })) |dep| {
            const tui = layer(b, "tui/app", target, optimize);
            tui.addImport("vaxis", dep.module("vaxis"));
            tui.addImport("uucode", dep.module("vaxis").import_table.get("uucode").?);
            tui.addImport("hanu_model", model);
            tui.addImport("hanu_runtime", runtime);
            tui.addImport("term_proto", proto);
            tui.addImport("features", features_module);
            app.addImport("tui", tui);
            moduleTest(b, tests, compile_tests, tui);
            fuzz(b, "fuzz-overlay", tui, "fuzz overlay navigation");
            forbidden(b, dag, tui, "src/tui/deny_store.zig", "no module named 'hanu_store' available within module 'root'");
        }
    }

    for ([_]*Module{ model, ownership, store, provider, exec, mcp, runtime, config, proto, headless, app }) |m| moduleTest(b, tests, compile_tests, m);
    // Test assembly only: exercise both data planes without adding a peer production edge.
    const local = layer(b, "exec/integration/roundtrip_test", target, optimize);
    local.addImport("hanu_store", store);
    local.addImport("hanu_exec", exec);
    local.addImport("hanu_model", model);
    moduleTest(b, tests, compile_tests, local);
    forbidden(b, dag, model, "src/model/deny_runtime.zig", "no module named 'hanu_runtime' available within module 'root'");
    forbidden(b, dag, store, "src/store/deny_exec.zig", "no module named 'hanu_exec' available within module 'root'");
    forbidden(b, dag, store, "src/store/deny_relative.zig", "import of file outside module path");
    forbidden(b, dag, exec, "src/exec/deny_store.zig", "no module named 'hanu_store' available within module 'root'");
    forbidden(b, dag, exec, "src/exec/deny_config.zig", "no module named 'config' available within module 'root'");
    forbidden(b, dag, exec, "src/exec/deny_relative.zig", "import of file outside module path");
    forbidden(b, dag, provider, "src/provider/deny_store.zig", "no module named 'hanu_store' available within module 'root'");
    forbidden(b, dag, provider, "src/provider/deny_config.zig", "no module named 'config' available within module 'root'");
    forbidden(b, dag, provider, "src/provider/deny_relative.zig", "import of file outside module path");
    forbidden(b, dag, mcp, "src/mcp/deny_config.zig", "no module named 'config' available within module 'root'");
    forbidden(b, dag, mcp, "src/mcp/deny_provider.zig", "no module named 'hanu_provider' available within module 'root'");
    forbidden(b, dag, mcp, "src/mcp/deny_relative.zig", "import of file outside module path");
    forbidden(b, dag, headless, "src/headless/deny_vaxis.zig", "no module named 'vaxis' available within module 'root'");
    forbidden(b, dag, headless, "src/headless/deny_store.zig", "no module named 'hanu_store' available within module 'root'");

    const exe = b.addExecutable(.{ .name = "hanu", .root_module = app });
    b.installArtifact(exe);
    const fork_test = layer(b, "app/fork_test", target, optimize);
    const bin = b.addOptions();
    bin.addOptionPath("hanu", exe.getEmittedBin());
    fork_test.addOptions("bin", bin);
    fork_test.addImport("config", config);
    moduleTest(b, tests, compile_tests, fork_test);
    if (tui_enabled) {
        const step = b.step("tui-probe", "Compile the real interactive executable (never open a TTY)");
        step.dependOn(&exe.step);
        tests.dependOn(step);
    }
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run hanu").dependOn(&run.step);
}

/// A final release prints its version alone. A pre-release such as
/// `0.1.0-alpha` adds the build commit as SemVer build metadata
/// (`0.1.0-alpha+08e6e91`), or nothing outside a Git checkout.
fn revision(b: *Build) []const u8 {
    const release: []const u8 = @import("build.zig.zon").version;
    if (std.mem.indexOfScalar(u8, release, '-') == null) return release;
    // Zig cannot track Git's ref storage or abbreviation rules. Rerun
    // configure for pre-releases; the build steps still use their caches.
    b.graph.poisonCache();
    var code: u8 = 0;
    const out = b.runAllowFail(&.{ "git", "-C", b.root.toString(b.allocator) catch return release, "rev-parse", "--short", "HEAD" }, &code, .ignore) catch return release;
    const hash = std.mem.trim(u8, out, " \n");
    return if (hash.len == 0) release else b.fmt("{s}+{s}", .{ release, hash });
}

fn layer(b: *Build, comptime root: []const u8, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *Module {
    return b.createModule(.{
        .root_source_file = b.path("src/" ++ root ++ ".zig"),
        .target = target,
        .optimize = optimize,
    });
}

fn moduleTest(b: *Build, step: *Build.Step, compile_tests: *Build.Step, m: *Module) void {
    const unit = b.addTest(.{ .root_module = m });
    compile_tests.dependOn(&unit.step);
    step.dependOn(&b.addRunArtifact(unit).step);
}

// Compile a sibling root in precisely the production module's import scope, not
// a hand-written approximation of the DAG. An added edge must break the guard.
fn forbidden(b: *Build, step: *Build.Step, actual: *Module, path: []const u8, diagnostic: []const u8) void {
    const fixture = b.createModule(.{
        .root_source_file = b.path(path),
        .target = actual.resolved_target,
        .optimize = actual.optimize,
    });
    var edges = actual.import_table.iterator();
    while (edges.next()) |edge| fixture.addImport(edge.key_ptr.*, edge.value_ptr.*);
    const check = b.addTest(.{ .root_module = fixture });
    check.expect_errors = .{ .contains = diagnostic };
    step.dependOn(&check.step);
}

fn fuzz(b: *Build, name: []const u8, mod: *Module, filter: []const u8) void {
    const unit = b.addTest(.{ .root_module = mod, .filters = &.{filter} });
    b.step(name, filter).dependOn(&b.addRunArtifact(unit).step);
}
