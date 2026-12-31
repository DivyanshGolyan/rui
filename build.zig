const std = @import("std");
const product = @import("build/product.zig");
const ci_module = @import("build/ci.zig");
const darwin = @import("build/darwin.zig");
const screen_module = @import("build/screen.zig");
const unit_module = @import("build/unit.zig");
const cross_module = @import("build/cross.zig");
const fixtures_module = @import("build/fixtures.zig");
const link_table = @import("build/link_table.zig");
const deep_modules = @import("build/deep_modules.zig");

pub fn build(b: *std.Build) void {
    const pr_ci = b.option(bool, "pr-ci", "Use the Linux x86_64 PR-only integration artifact") orelse false;
    const ci_targets = b.option([]const u8, "ci-targets", "Comma-separated CI targets to compile");
    const ci_part = b.option(ci_module.CiPart, "ci-part", "Which selected CI compiles this producer emits") orelse .all;
    const ci: ci_module.CiArtifacts = .{
        .b = b,
        .directory = b.option([]const u8, "ci-artifacts", "Verified native CI executables"),
        .fresh_tests = b.option(bool, "ci-fresh-tests", "Run every Zig test in the in-place CI graph") orelse false,
    };
    const ci_screen_observer = b.option([]const u8, "ci-screen-observer", "Verified baseline CI screen observer");
    const ci_mode = ci_targets != null or ci.directory != null;
    if (ci_screen_observer != null and ci_targets == null) @panic("A cached screen observer is only used by CI producers");
    const ci_query: std.Target.Query = .{ .cpu_model = .baseline };
    const target = b.standardTargetOptions(.{ .default_target = if (ci_mode) ci_query else .{} });
    const optimize = b.standardOptimizeOption(.{});
    if (pr_ci and (target.result.cpu.arch != .x86_64 or target.result.os.tag != .linux))
        @panic("The fast PR artifact is qualified only for x86_64 Linux");
    if (ci_mode and (!target.query.eql(ci_query) or optimize != .debug))
        @panic("CI artifacts require the native platform, baseline CPU and default optimization");
    // Zig: dependencies share b.graph.host.
    if (ci_mode) b.graph.host = target;
    product.addTranslationContract(b);
    const ci_cpu = std.json.Stringify.valueAlloc(b.allocator, .{
        .policy = "baseline",
        .arch = @tagName(target.result.cpu.arch),
        .model = target.result.cpu.model.name,
        .features = std.fmt.bytesToHex(target.result.cpu.features.asBytes().*, .lower),
    }, .{}) catch @panic("OOM");
    if (ci.directory) |directory| {
        const manifest_path = b.pathJoin(&.{ directory, "ci-cpu.json" });
        b.dependOnFileContents(.{ .cwd_relative = manifest_path });
        const recorded = std.Io.Dir.cwd().readFileAlloc(b.graph.io, manifest_path, b.allocator, .limited(4096)) catch
            @panic("Missing CI CPU identity");
        if (!std.mem.eql(u8, recorded, ci_cpu)) @panic("CI CPU identity mismatch");
    }
    const pinned_transport = if (b.option([]const u8, "ci-linux-transport", "Verified Linux release transport libraries")) |directory| blk: {
        if (ci_mode or optimize != .safe or target.result.os.tag != .linux or
            target.result.cpu.arch != .x86_64 or target.result.abi != .gnu)
            @panic("A verified transport bundle requires the x86_64 GNU/Linux ReleaseSafe build");
        break :blk product.PinnedTransport{ .output = .{ .cwd_relative = directory } };
    } else product.addPinnedTransport(b, target);
    product.addDependencyCacheSeed(b, target, pinned_transport);
    if (b.option([]const u8, "ci-export-linux-transport", "Export the trusted Linux transport bundle")) |destination| {
        const runner = b.graph.environ_map.get("RUNNER_TEMP") orelse @panic("Export requires the CI native tools identity");
        const pack = b.addSystemCommand(&.{ "python3", "-B" });
        pack.addFileArg(b.path("tests/ci/native_transport_bundle.py"));
        pack.addArgs(&.{ "--compiler", b.graph.zig_exe, "--tools", b.pathJoin(&.{ runner, "rui-native-tools.txt" }), "pack" });
        pack.addDirectoryArg2(pinned_transport.output, .{ .make_absolute = true });
        pack.addArg(destination);
        pack.has_side_effects = true;
        b.step("ci-export-linux-transport", "Pack the pinned Linux transport libraries").dependOn(&pack.step);
    }

    product.bundled_tools = b.option(bool, "bundled-tools", "Include the bundled Host tools") orelse true;
    const test_pauses = b.option(bool, "test-pauses", "Enable test pause points in the product executable") orelse false;
    const split_release_host = b.option(bool, "split-release-host", "Compile the serving Host separately in the native release") orelse false;
    const split_release_target = (target.result.os.tag == .linux and target.result.cpu.arch == .x86_64) or
        darwin.splitReleaseHostSupported(target);
    if (split_release_host and (test_pauses or optimize != .safe or !split_release_target))
        @panic("Separate release Host compilation requires Linux x86_64 or macOS ARM64 ReleaseSafe without test pauses");
    const rui = if (split_release_host)
        product.addSplitReleaseRui(b, target, pinned_transport)
    else if (test_pauses)
        product.addPauseRui(b, target, optimize, "rui", pinned_transport)
    else
        product.addRui(b, target, optimize, "rui", pinned_transport);
    b.installArtifact(rui);
    b.installFile("THIRD_PARTY_NOTICES.md", "THIRD_PARTY_NOTICES.md");

    const test_filters = b.option([]const []const u8, "test-filter", "Run tests whose names contain this text (repeatable)") orelse &.{};
    if (ci.directory != null and test_filters.len != 0) @panic("CI artifacts contain unfiltered tests");
    const test_reach = b.option([]const u8, "test-reach", "Unit and Store tests run with edge counters, and each test process records what every test ran under this absolute directory (tests/ci/unit_reach.py)");
    if (test_reach) |directory| if (!std.fs.path.isAbsolute(directory)) @panic("-Dtest-reach takes an absolute directory");
    const units = unit_module.add(b, ci, target, pinned_transport, test_filters, test_reach, pr_ci, ci_mode);
    const ci_names = ci_module.nameTests(b, ci, target, optimize);
    if (test_filters.len == 0) {
        const logic = &b.top_level_steps.get("test-logic").?.step;
        logic.dependOn(ci_names);
        const modes = b.addSystemCommand(&.{ "python3", "-B" });
        modes.addFileArg(b.path("tests/ci/product_build_modes.py"));
        modes.addArg(b.graph.zig_exe);
        modes.has_side_effects = true;
        logic.dependOn(&modes.step);
    }
    @import("build/vaxis_clipboard.zig").add(b, ci, target, optimize, ci_names);
    var unit_runs = units.runs;

    const openapi_emitter = b.addExecutable(.{
        .name = "openapi",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/openapi_main.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    openapi_emitter.root_module.addImport("url", product.addUrl(b));
    openapi_emitter.root_module.addImport("http1", product.addHttp1(b));
    openapi_emitter.root_module.addImport("mysql_limits", product.addMysqlLimits(b));
    openapi_emitter.root_module.addImport("transport_environment", product.addTransportEnvironment(b));
    openapi_emitter.root_module.addImport("wire_identity", product.addWireIdentity(b));
    _ = product.useOs(b, openapi_emitter.root_module);
    const emit_openapi = b.addRunArtifact(openapi_emitter);
    const update_openapi = b.addUpdateSourceFiles();
    update_openapi.addCopyFileToSource(emit_openapi.addOutputFileArg("openapi.json"), "openapi.json");
    update_openapi.addCopyFileToSource(emit_openapi.addOutputFileArg("rejections.ts"), "clients/ts/src/rejections.ts");
    update_openapi.addCopyFileToSource(emit_openapi.addOutputFileArg("host-environment.ts"), "clients/ts/src/host-environment.ts");
    update_openapi.addCopyFileToSource(emit_openapi.addOutputFileArg("turn-endings.ts"), "clients/ts/src/turn-endings.ts");
    update_openapi.addCopyFileToSource(emit_openapi.addOutputFileArg("session-update.ts"), "clients/ts/src/session-update.ts");
    b.step("openapi", "Write openapi.json from the wire types, and the TS client's rejection sentences, Turn ending signs, update fields and inherited transport variables; unit tests fail while any is stale").dependOn(&update_openapi.step);

    const catalog_emitter = b.addExecutable(.{
        .name = "model-catalog",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/model_catalog_main.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const emit_catalog = b.addRunArtifact(catalog_emitter);
    const snapshot = emit_catalog.addOutputFileArg("model_catalog_snapshot.zig");
    emit_catalog.addPassthruArgs();
    const update_catalog = b.addUpdateSourceFiles();
    update_catalog.addCopyFileToSource(snapshot, "src/model_catalog_snapshot.zig");
    b.step("model-catalog", "Write the shipped catalog from a models.dev api.json snapshot").dependOn(&update_catalog.step);

    const http_root = unit_module.root(.http);
    const http_test_step = b.step(http_root.target, "Run the HTTP/2 client's own tests");
    if (product.addTlsClient(b, target, .ReleaseSafe, pinned_transport, product.addUrl(b), product.addOs(b))) |tls_client| {
        const http = product.addHttp(b, target, .ReleaseSafe, pinned_transport, product.addTestPoll(b), tls_client, product.addHttp1(b));
        http.root_source_file = b.path(http_root.source);
        const http_tests = b.addTest(.{ .name = http_root.name, .root_module = http, .filters = test_filters });
        const run_http_tests = ci.run(http_tests);
        run_http_tests.has_side_effects = true;
        unit_runs.set(.http, &run_http_tests.step);
        unit_module.attach(http_root.target, .all, http_test_step, &unit_runs, .runs);
    }

    const test_actor_llvm: ?bool = if (target.result.cpu.arch == .x86_64) false else null;
    const terminal_notice = b.addExecutable(.{
        .name = "rui-terminal-notice-test",
        .use_llvm = test_actor_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/terminal_notice_test.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
    });
    product.configureTerminalEditor(b, terminal_notice);
    product.configureSettingsImports(b, terminal_notice.root_module);
    product.addHostIdentity(b, terminal_notice.root_module);

    const production_safe = product.addRui(b, target, .ReleaseSafe, "rui-release-safe-check", pinned_transport);
    const pr_actor_core: ?*std.Build.Step.Compile = shared: {
        if (!pr_ci) break :shared null;
        var selected = std.mem.splitScalar(u8, ci_targets orelse break :shared null, ',');
        while (selected.next()) |name| {
            if (std.mem.eql(u8, name, "upgrade-integration"))
                break :shared product.addPrActorCore(b, target, pinned_transport);
        }
        break :shared null;
    };
    const reach_dir = b.option([]const u8, "fixture-reach", "Fixtures run rui built with edge counters, and each process records what it ran under this absolute directory (tests/ci/fixture_reach.py)");
    if (reach_dir) |directory| if (!std.fs.path.isAbsolute(directory)) @panic("-Dfixture-reach takes an absolute directory");
    const release_safe_compile = if (reach_dir) |directory|
        product.addReachRui(b, target, "rui-reach-check", pinned_transport, directory, false)
    else if (pr_actor_core) |core|
        product.linkPrActor(b, core, "rui-pr-check", product.buildIdentity(b))
    else if (pr_ci)
        product.addIntegrationRui(b, target, "rui-pr-check", pinned_transport, pr_ci, product.buildIdentity(b))
    else
        production_safe;
    const rui_under_test = b.option([]const u8, "rui-under-test", "Run ReleaseSafe integrations against this prebuilt rui instead of compiling one");
    const release_safe: std.Build.LazyPath = if (rui_under_test) |path| .{ .cwd_relative = path } else ci.path(release_safe_compile);
    const debug = product.addRui(b, target, .Debug, "rui-debug-check", pinned_transport);
    const pause_rui = if (reach_dir) |directory|
        product.addReachRui(b, target, "rui-reach-pause-check", pinned_transport, directory, true)
    else
        product.addPauseIntegrationRui(b, target, "rui-pause-check", pinned_transport, pr_ci, ci_mode);
    if (reach_dir != null) {
        const binaries = b.step("fixture-reach-binaries", "Install the reach builds, which tests/ci/fixture_reach.py reads each recording against");
        binaries.dependOn(&b.addInstallArtifact(release_safe_compile, .{}).step);
        binaries.dependOn(&b.addInstallArtifact(pause_rui, .{}).step);
    }
    const pause_fixture = b.addExecutable(.{
        .name = "pause-socket-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/pause_socket_fixture.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
        }),
    });
    product.configurePauses(b, pause_fixture, true);
    _ = product.useOs(b, pause_fixture.root_module);
    const screen_emulator = screen_module.addScreenEmulator(b, ci, ci_mode, ci_screen_observer);
    const screen = screen_emulator.library;
    const screen_emulator_step = b.step("screen-emulator", "Install the PTY screen observer and the verification renderer");
    screen_emulator_step.dependOn(&b.addInstallLibFile(screen_emulator.library, screen_emulator.name).step);
    const verify_render = b.addExecutable(.{
        .name = "rui-verify-render",
        .use_llvm = test_actor_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/verify_render.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    product.configureTerminalEditor(b, verify_render);
    product.configureSettingsImports(b, verify_render.root_module);
    screen_emulator_step.dependOn(&b.addInstallArtifact(verify_render, .{}).step);
    const terminal_restoration = screen_module.screenCommand(b, screen, &.{});
    terminal_restoration.addPrefixedFileArg("RUI_TEST_TERMINAL_NOTICE=", ci.path(terminal_notice));
    terminal_restoration.addArg("python3");
    terminal_restoration.addFileArg(b.path("tests/integration/terminal_restoration_integration.py"));
    terminal_restoration.addFileArg(release_safe);
    terminal_restoration.addPassthruArgs();
    const terminal_restoration_step = b.step("terminal-restoration-integration", "Run native terminal restoration with build-owned bindings");
    terminal_restoration_step.dependOn(&terminal_restoration.step);

    const renderer_selftests = b.step(
        "renderer-contracts-selftest",
        "Run the direct-PTY, verifier and mutation harness self-tests (nonblocking)",
    );
    const render_tests = screen_module.screenCommand(b, screen, &.{});
    render_tests.addPrefixedFileArg("RUI_TEST_VERIFY_RENDER=", verify_render.getEmittedBin());
    render_tests.addArgs(&.{ "python3", "-B" });
    render_tests.addFileArg(b.path("tests/ci/test_verify_rui.py"));
    render_tests.addArg("SubmissionTest");
    render_tests.has_side_effects = true;
    renderer_selftests.dependOn(&render_tests.step);
    for ([_][]const u8{
        "tests/qualification/direct-pty/test_driver.py",
        "tests/ci/renderer_mutation_test.py",
    }) |path| {
        const selftest = screen_module.screenCommand(b, screen, &.{ "python3", "-B" });
        selftest.addFileArg(b.path(path));
        selftest.has_side_effects = true;
        renderer_selftests.dependOn(&selftest.step);
    }
    b.step(
        "direct-pty",
        "Run the synthetic direct-PTY key matrix (nonblocking)",
    ).dependOn(&screen_module.addPtyHarness(b, screen, "tests/qualification/direct-pty/matrix.py", release_safe).step);
    b.step(
        "direct-pty-controls",
        "Run direct-PTY driver and disposal controls (nonblocking)",
    ).dependOn(&screen_module.addPtyHarness(b, screen, "tests/qualification/direct-pty/controls.py", release_safe).step);
    b.step(
        "input-equivalence",
        "Run TD2 original-recovery encodings through the direct-PTY matrix (nonblocking)",
    ).dependOn(&screen_module.addPtyHarness(b, screen, "tests/integration/input_equivalence.py", release_safe).step);

    const public_parts_seed = b.addTest(.{
        .name = "public-parts-seed",
        // Zig 0.17.1: the x86-64 backend crashes (SIGSEGV) on this compile.
        .use_llvm = true,
        .root_module = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = .ReleaseSafe }),
        .filters = &.{"seed CLI mixed parts fixture"},
    });
    product.configureUnitRoot(b, public_parts_seed, target, pinned_transport, null, product.unitTestOptions(b, pr_ci));
    const public_parts_integration = b.addSystemCommand(&.{ "python3", "-B" });
    public_parts_integration.addFileArg(b.path("tests/integration/public_parts_integration.py"));
    public_parts_integration.addFileArg(release_safe);
    public_parts_integration.addFileArg(ci.path(public_parts_seed));
    b.step("public-parts-integration", "List and read Store-seeded Message and Action parts through the CLI").dependOn(&public_parts_integration.step);

    const cli_image_integration = b.addSystemCommand(&.{ "python3", "-B" });
    cli_image_integration.addFileArg(b.path("tests/integration/cli_image_integration.py"));
    cli_image_integration.addFileArg(release_safe);
    b.step("cli-image-integration", "Run ordered CLI image capture through provider fixtures").dependOn(&cli_image_integration.step);

    const session_list_client = b.addExecutable(.{
        .name = "rui-session-list-client-test",
        .use_llvm = test_actor_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration/session_list_client.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
    });
    session_list_client.root_module.link_libc = true;
    const read_client = product.addClientReader(b, target);
    session_list_client.root_module.addImport("rui_client", read_client);
    const session_list_integration = b.addSystemCommand(&.{"python3"});
    session_list_integration.addFileArg(b.path("tests/integration/session_list_integration.py"));
    session_list_integration.addFileArg(release_safe);
    session_list_integration.addFileArg(ci.path(session_list_client));
    b.step("session-list-integration", "Run native Session listing and idle Host resource checks").dependOn(&session_list_integration.step);
    const activity_client = b.addExecutable(.{
        .name = "rui-activity-client-test",
        .use_llvm = test_actor_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration/activity_client.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
    });
    activity_client.root_module.link_libc = true;
    activity_client.root_module.addImport("rui_client", read_client);
    const activity_integration = b.addSystemCommand(&.{"python3"});
    activity_integration.addFileArg(b.path("tests/integration/activity_integration.py"));
    activity_integration.addFileArg(release_safe);
    activity_integration.addFileArg(ci.path(activity_client));
    b.step("activity-integration", "Run complete Session activity reads and typed Client consumption").dependOn(&activity_integration.step);
    const integration = b.addSystemCommand(&.{"sh"});
    integration.addFileArg(b.path("tests/integration/admission_integration.sh"));
    integration.addFileArg(release_safe);
    const integration_step = b.step(
        "admission-integration",
        "Run fresh-process configuration/message admission and recovery cases",
    );
    integration_step.dependOn(&integration.step);

    const h2_integration = b.addSystemCommand(&.{"python3"});
    h2_integration.addFileArg(b.path("tests/integration/transport_h2_integration.py"));
    h2_integration.addFileArg(ci.path(pause_rui));
    const h2_oracle_tests = b.addSystemCommand(&.{"python3"});
    h2_oracle_tests.addFileArg(b.path("tests/integration/transport_h2_integration_test.py"));
    h2_oracle_tests.addFileArg(release_safe);
    h2_integration.step.dependOn(&h2_oracle_tests.step);
    const h2_integration_step = b.step(
        "transport-h2-integration",
        "Run the native TLS/H2 stream and bounded connection fixture (requires Python h2==4.3.0)",
    );
    h2_integration_step.dependOn(&h2_integration.step);

    const credential_actor = b.addExecutable(.{
        .name = "codex-credential-actor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration/codex_credential_actor.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
    });
    credential_actor.root_module.link_libc = true;
    const credentials_module = b.createModule(.{
        .root_source_file = b.path("src/codex_credentials.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
    });
    product.configurePosix(b, credentials_module);
    credential_actor.root_module.addImport("codex_credentials", credentials_module);
    const credential_integration = b.addSystemCommand(&.{"python3"});
    credential_integration.addFileArg(b.path("tests/integration/codex_credential_integration.py"));
    credential_integration.addFileArg(ci.path(credential_actor));
    const credential_integration_step = b.step(
        "codex-credential-integration",
        "Run native cross-process credential lock and refresh-generation transitions",
    );
    credential_integration_step.dependOn(&credential_integration.step);

    const preference_policy_actor = b.addExecutable(.{
        .name = "rui-preference-policy-test",
        .use_llvm = test_actor_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration/preference_policy.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
    });
    preference_policy_actor.root_module.link_libc = true;
    const preferences_module = product.addSettingsReader(b, "src/preferences.zig", target);
    preference_policy_actor.root_module.addImport("preferences", preferences_module);
    const preference_policy_integration = b.addSystemCommand(&.{"python3"});
    preference_policy_integration.addFileArg(b.path("tests/integration/preference_policy_integration.py"));
    preference_policy_integration.addFileArg(ci.path(preference_policy_actor));
    const preference_policy_step = b.step("preference-policy-integration", "Run native preference publication and privacy cases");
    preference_policy_step.dependOn(&preference_policy_integration.step);

    const mysql_root = unit_module.root(.mysql);
    const mysql_wire_tests = b.addTest(.{
        .name = mysql_root.name,
        .use_llvm = test_actor_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path(mysql_root.source),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
    });
    const mysql_connection = b.createModule(.{
        .root_source_file = b.path("src/store/wire/mysql_connection.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    const wire_options = b.addOptions();
    wire_options.addOption([]const u8, "store_metrics_prefix", "");
    mysql_connection.addOptions("build_options", wire_options);
    mysql_connection.addImport("mysql_limits", product.addMysqlLimits(b));
    if (product.addTlsClient(b, target, .ReleaseSafe, pinned_transport, product.addUrl(b), product.addOs(b))) |tls_client| {
        mysql_connection.addImport("tls_client", tls_client);
        mysql_connection.addImport("os", tls_client.import_table.get("os").?);
    }
    mysql_wire_tests.root_module.addImport("mysql_connection", mysql_connection);
    const mysql_wire_integration = b.addSystemCommand(&.{"python3"});
    mysql_wire_integration.addFileArg(b.path("tests/integration/mysql_wire_integration.py"));
    mysql_wire_integration.addFileArg(ci.path(mysql_wire_tests));
    const mysql_wire_integration_step = b.step(
        mysql_root.target,
        "Run the MySQL wire client against a real MySQL 8.4 server in Docker",
    );
    unit_runs.set(.mysql, &mysql_wire_integration.step);
    unit_module.attach(mysql_root.target, .all, mysql_wire_integration_step, &unit_runs, .runs);

    const mysql_launch_admin = b.addExecutable(.{
        .name = "rui-mysql-launch-admin",
        .use_llvm = test_actor_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration/mysql_launch_admin.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
        }),
    });
    mysql_launch_admin.root_module.addImport("mysql_connection", mysql_connection);

    const empty = b.addSystemCommand(&.{"env"});
    empty.addPrefixedFileArg("RUI_TEST_MYSQL_ADMIN=", ci.path(mysql_launch_admin));
    empty.addArgs(&.{ "python3", "-B" });
    empty.addFileArg(b.path("tests/integration/empty_install.py"));
    empty.addFileArg(release_safe);
    if (!product.bundled_tools) empty.addArg("--bare");
    b.step("empty-install", "Run a conversation, compaction and restart with no tools selected").dependOn(&empty.step);

    const host_status_actor = b.addExecutable(.{
        .name = "rui-host-status-test",
        .use_llvm = test_actor_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration/host_status_actor.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
    });
    host_status_actor.root_module.link_libc = true;
    host_status_actor.root_module.addImport("client", read_client);
    const host_status_integration = b.addSystemCommand(&.{"env"});
    host_status_integration.addPrefixedFileArg("RUI_TEST_MYSQL_ADMIN=", ci.path(mysql_launch_admin));
    host_status_integration.addArg("python3");
    host_status_integration.addFileArg(b.path("tests/integration/host_status_integration.py"));
    host_status_integration.addFileArg(release_safe);
    host_status_integration.addFileArg(ci.path(host_status_actor));
    const host_status_step = b.step("host-status-integration", "Run native Host information and lease observation cases");
    host_status_step.dependOn(&host_status_integration.step);

    var upgrade_identity = product.buildIdentity(b);
    upgrade_identity.version = b.fmt("0.{d}.10000", .{product.schema_version});
    const upgrade_release = if (pr_actor_core) |core|
        product.linkPrActor(b, core, "rui-upgrade-release-fixture", upgrade_identity)
    else
        product.addIntegrationRui(b, target, "rui-upgrade-release-fixture", pinned_transport, pr_ci, upgrade_identity);
    if (pr_ci) upgrade_release.root_module.strip = true;
    const upgrade_fixture_step = b.step("upgrade-fixture", "Build the same-source native actor with synthetic release identity for upgrade evidence");
    upgrade_fixture_step.dependOn(&b.addInstallArtifact(upgrade_release, .{}).step);
    const upgrade_integration = screen_module.screenCommand(b, screen, &.{});
    upgrade_integration.addPrefixedFileArg("RUI_TEST_MYSQL_ADMIN=", ci.path(mysql_launch_admin));
    upgrade_integration.addArg("python3");
    upgrade_integration.addFileArg(b.path("tests/integration/upgrade_integration.py"));
    upgrade_integration.addFileArg(if (rui_under_test != null) release_safe else ci.path(upgrade_release));
    const upgrade_step = b.step("upgrade-integration", "Run isolated release publication and exact Host upgrade lifecycle cases");
    upgrade_step.dependOn(&upgrade_integration.step);

    const settings_integration = screen_module.screenCommand(b, screen, &.{"python3"});
    settings_integration.addFileArg(b.path("tests/integration/settings_integration.py"));
    settings_integration.addFileArg(release_safe);
    settings_integration.addArg("--require-mcp-sdk");
    const mysql_settings_integration = screen_module.screenCommand(b, screen, &.{"python3"});
    mysql_settings_integration.addFileArg(b.path("tests/integration/settings_mysql_integration.py"));
    mysql_settings_integration.addFileArg(release_safe);
    mysql_settings_integration.addFileArg(ci.path(mysql_launch_admin));
    const settings_step = b.step("settings-integration", "Run SQLite and MySQL settings documents: readiness, safe credentials, ownership and stdin liveness");
    settings_step.dependOn(&settings_integration.step);
    settings_step.dependOn(&mysql_settings_integration.step);
    const mysql_loss_integration = screen_module.screenCommand(b, screen, &.{"python3"});
    mysql_loss_integration.addFileArg(b.path("tests/integration/mysql_loss_integration.py"));
    mysql_loss_integration.addArgs(&.{ "--rui", b.fmt("{d}", .{product.store_lanes.?}) });
    mysql_loss_integration.addFileArg(release_safe);
    settings_step.dependOn(&mysql_loss_integration.step);

    const ts_client = b.addSystemCommand(&.{"python3"});
    ts_client.addFileArg(b.path("tests/integration/host_process.py"));
    ts_client.addArgs(&.{ "exec-mysql", "env" });
    ts_client.addPrefixedFileArg("RUI_BINARY=", release_safe);
    ts_client.addPrefixedFileArg("RUI_TEST_MYSQL_ADMIN=", ci.path(mysql_launch_admin));
    ts_client.addArgs(&.{ "npm", "test" });
    ts_client.setCwd(b.path("clients/ts"));
    b.step("ts-client", "Run the TypeScript client against a built Rui (needs Node 22.6 or later)").dependOn(&ts_client.step);

    const host_stop_integration = b.addSystemCommand(&.{"python3"});
    host_stop_integration.addFileArg(b.path("tests/integration/host_stop_integration.py"));
    host_stop_integration.addFileArg(ci.path(pause_rui));
    host_stop_integration.addFileArg(ci.path(host_status_actor));
    const host_stop_step = b.step("host-stop-integration", "Run native exact-instance Host shutdown and custody drain");
    host_stop_step.dependOn(&host_stop_integration.step);

    const human_cli = screen_module.screenCommand(b, screen, &.{});
    human_cli.addPrefixedFileArg("RUI_TEST_TERMINAL_NOTICE=", ci.path(terminal_notice));
    human_cli.addPrefixedFileArg("RUI_TEST_MYSQL_ADMIN=", ci.path(mysql_launch_admin));
    human_cli.addArg("python3");
    human_cli.addFileArg(b.path("tests/integration/human_cli_integration.py"));
    human_cli.addFileArg(release_safe);
    b.step(
        "human-cli-integration",
        "Run public caller recovery, the interactive frontend and exact Bash authorization (includes terminal restoration and canonical failure)",
    ).dependOn(&human_cli.step);
    const host_process_test = b.addSystemCommand(&.{"python3"});
    host_process_test.addFileArg(b.path("tests/integration/host_process_test.py"));
    b.step("host-process-test", "Run the bounded Host process fixture's own failure checks").dependOn(&host_process_test.step);

    const debug_integration = b.addSystemCommand(&.{"sh"});
    debug_integration.addFileArg(b.path("tests/integration/admission_integration.sh"));
    debug_integration.addFileArg(ci.path(debug));
    const debug_integration_step = b.step(
        "admission-debug-integration",
        "Run the documented Debug artifact through configuration/message recovery",
    );
    debug_integration_step.dependOn(&debug_integration.step);
    fixtures_module.add(b, screen, release_safe, ci.path(debug), ci.path(pause_rui), ci.path(pause_fixture));

    const check_step = b.step(
        "check",
        "Run formatting, native tests, process integrations in parallel, and production builds",
    );
    const format = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "fmt",
        "--check",
        "--ast-check",
    });
    unit_module.attach("check", .all, check_step, &unit_runs, .shell);
    format.addFileArg(b.path("build.zig"));
    format.addDirectoryArg(b.path("build"));
    format.addDirectoryArg(b.path("src"));
    format.addDirectoryArg(b.path("tests/ci/deep_modules"));
    const release_small = product.addRuiBuildCheck(b, target, .ReleaseSmall, "rui-release-small-check", pinned_transport);
    const fast_integrations = screen_module.screenCommand(b, screen, &.{"env"});
    fast_integrations.addPrefixedFileArg("RUI_TEST_MYSQL_ADMIN=", ci.path(mysql_launch_admin));
    fast_integrations.addPrefixedFileArg("RUI_TEST_PAUSE_BINARY=", ci.path(pause_rui));
    fast_integrations.addPrefixedFileArg("RUI_TEST_PAUSE_SOCKET_BINARY=", ci.path(pause_fixture));
    fast_integrations.addArg("sh");
    fast_integrations.addFileArg(b.path("tests/integration/check.sh"));
    fast_integrations.addFileArg(release_safe);
    fast_integrations.addFileArg(ci.path(debug));
    fast_integrations.addArg("parallel");
    if (unit_module.includes("check", .all, .native_pair)) fast_integrations.addFileArg(ci.path(units.native_binaries[0])) else fast_integrations.addArg("");
    fast_integrations.addFileArg(ci.path(host_status_actor));
    fast_integrations.addFileArg(ci.path(session_list_client));
    fast_integrations.addFileArg(ci.path(activity_client));
    fast_integrations.addFileArg(ci.path(preference_policy_actor));
    fast_integrations.addFileArg(ci.path(terminal_notice));
    fast_integrations.addFileArg(ci.path(mysql_launch_admin));
    if (unit_module.includes("check", .all, .native_pair)) {
        for (units.native_binaries[1..]) |compile| fast_integrations.addFileArg(ci.path(compile));
    }
    fast_integrations.step.dependOn(&format.step);
    if (!pr_ci) fast_integrations.addFileInput(ci.path(release_small));
    fast_integrations.step.dependOn(&units.run_renderer_allocation.step);
    fast_integrations.step.dependOn(&units.signal_stack_probe.step);
    fast_integrations.step.dependOn(&units.run_os_tests.step);
    check_step.dependOn(&fast_integrations.step);
    const unread_schema: ?*std.Build.Step = if (units.native_binaries.len == 2 and target.result.os.tag == .linux) check: {
        const run = b.addSystemCommand(&.{ "python3", "-B" });
        run.addFileArg(b.path("tests/ci/unread_schema.py"));
        run.addFileArg(if (ci_mode or rui_under_test != null) release_safe else ci.path(debug));
        run.addFileArg(ci.path(units.native_binaries[1]));
        run.has_side_effects = true;
        if (pr_ci) for ([_]*std.Build.Step.Compile{ pr_actor_core orelse release_safe_compile, debug, pause_rui }) |compile| {
            compile.step.max_rss = 8 << 30;
        };
        break :check &run.step;
    } else null;
    if (unread_schema) |step| {
        for ([_][]const u8{ "test-store", "test" }) |gate| b.top_level_steps.get(gate).?.step.dependOn(step);
        check_step.dependOn(step);
    }
    const host_memory_step = b.step(
        "host-memory",
        "Enforce Host memory limits for waiting agents and the mixed workload on Linux (-Drui-under-test=<rui> selects the executable)",
    );
    if (target.result.os.tag == .linux) {
        const host_memory = b.addSystemCommand(&.{ "python3", "-B" });
        host_memory.addFileArg(b.path("tests/ci/host_memory.py"));
        host_memory.addFileArg(release_safe);
        host_memory.has_side_effects = true;
        host_memory_step.dependOn(&host_memory.step);
    }
    const rsql_table_step = b.step(
        "rsql-table",
        "Fail when src/store/rsql_table.zig differs from what rsql's comptime path renders (Linux only)",
    );
    if (target.result.os.tag == .linux) {
        const rsql_table = b.addSystemCommand(&.{ "python3", "-B" });
        rsql_table.addFileArg(b.path("tests/ci/rsql_table.py"));
        rsql_table.addArgs(&.{ "check", "--zig", b.graph.zig_exe });
        rsql_table.has_side_effects = true;
        rsql_table_step.dependOn(&rsql_table.step);
    }
    if (!pr_ci) check_step.dependOn(rsql_table_step);
    product.addRsqlKeysStep(b);

    const full_check_step = b.step(
        "check-full",
        "Run routine native tests and process integrations (long witnesses are separate)",
    );
    const check_part = b.option(unit_module.Part, "check-part", "Isolated full-check part (default all)") orelse .all;
    const full_execution = b.option(enum { all, units, processes }, "full-execution", "Run one part of full execution") orelse .all;
    if (full_execution != .all and check_part != .execution) @panic("Only full execution has separate unit and process parts");
    const execution_schedule = darwin.executionSchedule(b, target, full_execution == .processes);
    const process_integrations = screen_module.screenCommand(b, screen, &.{"env"});
    process_integrations.addPrefixedFileArg("RUI_TEST_MYSQL_ADMIN=", ci.path(mysql_launch_admin));
    process_integrations.addPrefixedFileArg("RUI_TEST_PAUSE_BINARY=", ci.path(pause_rui));
    process_integrations.addPrefixedFileArg("RUI_TEST_PAUSE_SOCKET_BINARY=", ci.path(pause_fixture));
    process_integrations.addArg("sh");
    process_integrations.addFileArg(b.path("tests/integration/check.sh"));
    process_integrations.addFileArg(release_safe);
    process_integrations.addFileArg(ci.path(debug));
    process_integrations.addFileArg(ci.path(host_status_actor));
    process_integrations.addFileArg(ci.path(session_list_client));
    process_integrations.addFileArg(ci.path(activity_client));
    process_integrations.addFileArg(ci.path(preference_policy_actor));
    process_integrations.addArg(execution_schedule.checkPart(@tagName(check_part)));
    process_integrations.addFileArg(ci.path(terminal_notice));
    process_integrations.addFileArg(ci.path(mysql_launch_admin));
    process_integrations.step.dependOn(&format.step);
    const native_gate = if (check_part == .execution) full_check_step else &process_integrations.step;
    if (full_execution != .processes) unit_module.attach("check-full", check_part, native_gate, &unit_runs, .runs);
    if (full_execution != .units and execution_schedule != .exclusive and unit_module.includes("check-full", check_part, .native_pair)) {
        native_gate.dependOn(&units.run_renderer_allocation.step);
        native_gate.dependOn(&units.run_os_tests.step);
        if (unread_schema) |step| native_gate.dependOn(step);
    }
    if (!pr_ci and rui_under_test == null) process_integrations.addFileInput(ci.path(release_small));
    if (full_execution != .units) full_check_step.dependOn(&process_integrations.step);

    cross_module.add(b, target, pinned_transport);

    darwin.configureAcceptance(b, ci.directory);
    link_table.add(b);
    const deep_modules_step = deep_modules.add(b, rui.root_module);
    if (!pr_ci) check_step.dependOn(deep_modules_step);

    const ci_build = b.step("ci-build", "Compile selected CI gates without running tests");
    if (ci_targets) |selected| {
        const cpu_manifest_name = if (ci_part == .rest) "ci-runtime-cpu.json" else "ci-cpu.json";
        const cpu_manifest = b.addWriteFiles().add(cpu_manifest_name, ci_cpu);
        ci_build.dependOn(&b.addInstallBinFile(cpu_manifest, cpu_manifest_name).step);
        var collection: ci_module.CiCollection = .{ .b = b, .destination = ci_build, .part = ci_part, .screen = screen_emulator };
        for (unit_module.members("check-full", .execution)) |root| {
            if (unit_runs.get(root)) |run| collection.markUnit(run);
        }
        var names = std.mem.splitScalar(u8, selected, ',');
        while (names.next()) |name| {
            const root = b.top_level_steps.get(name) orelse @panic("Unknown CI target");
            if (&root.step == ci_build) @panic("ci-build cannot select itself");
            collection.collect(&root.step);
        }
        if (ci_part != .all and !collection.reached_unit)
            @panic("Split CI producers selected without the unit test compile; update UNIT_TARGETS");
    }
}
