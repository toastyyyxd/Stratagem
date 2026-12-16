const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    const optimize = b.standardOptimizeOption(.{});
    const io_options = b.addOptions();
    io_options.addOption(bool, "force_epoll", false);
    const io_options_epoll = b.addOptions();
    io_options_epoll.addOption(bool, "force_epoll", true);

    const main_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .optimize = optimize,
        .target = target,
        .link_libc = true,
    });
    main_mod.addImport("io_options", io_options.createModule());

    const z_wgpu_native_pkg = b.dependency("z_wgpu_native", .{
        .target = target,
        .optimize = optimize,
        .mode = "minimal",
    });
    const wgpu = z_wgpu_native_pkg.module("z_wgpu_native");
    const wgpu_artifact = z_wgpu_native_pkg.artifact("z_wgpu_native");
    main_mod.linkLibrary(wgpu_artifact);
    main_mod.addImport("wgpu", wgpu);

    const diffz_pkg = b.dependency("diffz", .{});
    const diffz = diffz_pkg.module("diffz");
    main_mod.addImport("diffz", diffz);

    const conduit_pkg = b.dependency("conduit", .{
        .target = target,
        .optimize = optimize,
    });
    const conduit = conduit_pkg.module("conduit");
    main_mod.addImport("conduit", conduit);

    const hwloc_translate_c = b.addTranslateC(.{
        .optimize = optimize,
        .target = target,
        .root_source_file = b.path("src/utils/hwloc_c.h"),
        .link_libc = true,
    });
    hwloc_translate_c.linkSystemLibrary("hwloc", .{});
    const hwloc = hwloc_translate_c.createModule();
    main_mod.addImport("hwloc", hwloc);

    const exe = b.addExecutable(.{
        .name = "Stratagem",
        .root_module = main_mod,
        .use_llvm = true,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run Stratagem");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .optimize = optimize,
        .target = target,
        .link_libc = true,
    });
    test_mod.linkLibrary(wgpu_artifact);
    test_mod.addImport("wgpu", wgpu);
    test_mod.addImport("diffz", diffz);
    test_mod.addImport("conduit", conduit);
    test_mod.addImport("hwloc", hwloc);
    test_mod.addImport("io_options", io_options.createModule());

    const tests = b.addTest(.{
        .root_module = test_mod,
        .use_llvm = true,
    });

    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);

    // We run the same test suite with the Linux backend forced to epoll, so
    // standing subscription migration and pool event handling are covered
    // there too.
    const test_epoll_mod = b.createModule(.{
        .root_source_file = b.path("src/tests_epoll.zig"),
        .optimize = optimize,
        .target = target,
        .link_libc = true,
    });
    test_epoll_mod.linkLibrary(wgpu_artifact);
    test_epoll_mod.addImport("wgpu", wgpu);
    test_epoll_mod.addImport("diffz", diffz);
    test_epoll_mod.addImport("conduit", conduit);
    test_epoll_mod.addImport("hwloc", hwloc);
    test_epoll_mod.addImport("io_options", io_options_epoll.createModule());

    const tests_epoll = b.addTest(.{
        .root_module = test_epoll_mod,
        .use_llvm = true,
    });

    const run_tests_epoll = b.addRunArtifact(tests_epoll);
    const test_epoll_step = b.step("test-epoll", "Run tests with the Linux backend forced to epoll");
    test_epoll_step.dependOn(&run_tests_epoll.step);

    // The engine has no real application yet. We compile and run the backends
    // against real sockets and timers so the layer stays analysed.
    const io_check_mod = b.createModule(.{
        .root_source_file = b.path("src/check_io.zig"),
        .optimize = optimize,
        .target = target,
        .link_libc = true,
    });
    io_check_mod.addImport("conduit", conduit);
    io_check_mod.addImport("io_options", io_options.createModule());

    const io_check_exe = b.addExecutable(.{
        .name = "io_check",
        .root_module = io_check_mod,
        .use_llvm = true,
    });
    const run_io_check = b.addRunArtifact(io_check_exe);
    const io_check_step = b.step("check-io", "Compile and run the io backend smoke check");
    io_check_step.dependOn(&run_io_check.step);

    const io_check_epoll_mod = b.createModule(.{
        .root_source_file = b.path("src/check_io_epoll.zig"),
        .optimize = optimize,
        .target = target,
        .link_libc = true,
    });
    io_check_epoll_mod.addImport("conduit", conduit);
    io_check_epoll_mod.addImport("io_options", io_options.createModule());

    const io_check_epoll_exe = b.addExecutable(.{
        .name = "io_check_epoll",
        .root_module = io_check_epoll_mod,
        .use_llvm = true,
    });
    const run_io_check_epoll = b.addRunArtifact(io_check_epoll_exe);
    const io_check_epoll_step = b.step("check-io-epoll", "Compile and run the io smoke check on epoll");
    io_check_epoll_step.dependOn(&run_io_check_epoll.step);

    // We build the Linux smoke checks without running them, so the kernel VM
    // matrix can boot a kernel with a compatible glibc and run them there.
    const io_check_install = b.addInstallArtifact(io_check_exe, .{});
    const io_check_epoll_install = b.addInstallArtifact(io_check_epoll_exe, .{});
    const build_io_checks_step = b.step("build-io-checks", "Build the Linux io smoke checks for the target");
    build_io_checks_step.dependOn(&io_check_install.step);
    build_io_checks_step.dependOn(&io_check_epoll_install.step);

    // We test automatic fallback. Seccomp denies io_uring_setup, so the Linux
    // wrapper must probe it, choose epoll and create the file sidecar.
    const io_check_fallback_mod = b.createModule(.{
        .root_source_file = b.path("src/check_io_fallback.zig"),
        .optimize = optimize,
        .target = target,
        .link_libc = true,
    });
    io_check_fallback_mod.addImport("conduit", conduit);
    io_check_fallback_mod.addImport("io_options", io_options.createModule());

    const io_check_fallback_exe = b.addExecutable(.{
        .name = "io_check_fallback",
        .root_module = io_check_fallback_mod,
        .use_llvm = true,
    });
    const run_io_check_fallback = b.addRunArtifact(io_check_fallback_exe);
    const io_check_fallback_step = b.step("check-io-fallback", "Compile and run the io check with io_uring denied by seccomp");
    io_check_fallback_step.dependOn(&run_io_check_fallback.step);

    // We cross-build it here and the FreeBSD VM runs it. This step only builds
    // it.
    const freebsd_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .freebsd });
    const io_check_freebsd_mod = b.createModule(.{
        .root_source_file = b.path("src/check_io_kqueue.zig"),
        .optimize = optimize,
        .target = freebsd_target,
        .link_libc = true,
    });
    io_check_freebsd_mod.addImport("conduit", conduit);
    io_check_freebsd_mod.addImport("io_options", io_options.createModule());
    const io_check_freebsd_exe = b.addExecutable(.{
        .name = "io_check_freebsd",
        .root_module = io_check_freebsd_mod,
        .use_llvm = true,
    });
    const io_check_freebsd_install = b.addInstallArtifact(io_check_freebsd_exe, .{});
    const io_check_freebsd_step = b.step("check-io-freebsd", "Cross-build the kqueue io smoke check for FreeBSD");
    io_check_freebsd_step.dependOn(&io_check_freebsd_install.step);

    // We only cross-build it. There is no macOS runner here yet, so this
    // catches compile and link errors in the Darwin shim, not runtime
    // behaviour.
    const io_check_macos_step = b.step("check-io-macos", "Cross-build the kqueue io smoke check for macOS");
    for ([_]std.Target.Query{
        .{ .cpu_arch = .aarch64, .os_tag = .macos },
        .{ .cpu_arch = .x86_64, .os_tag = .macos },
    }) |query| {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/check_io_kqueue.zig"),
            .optimize = optimize,
            .target = b.resolveTargetQuery(query),
            .link_libc = true,
        });
        mod.addImport("conduit", conduit);
        mod.addImport("io_options", io_options.createModule());
        const macos_exe = b.addExecutable(.{
            .name = b.fmt("io_check_macos_{s}", .{@tagName(query.cpu_arch.?)}),
            .root_module = mod,
            .use_llvm = true,
        });
        const macos_install = b.addInstallArtifact(macos_exe, .{});
        io_check_macos_step.dependOn(&macos_install.step);
    }

    // We cross-build it here and the Windows VM runs it. This step only builds
    // it.
    const windows_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows });
    const io_check_windows_mod = b.createModule(.{
        .root_source_file = b.path("src/check_io.zig"),
        .optimize = optimize,
        .target = windows_target,
        .link_libc = true,
    });
    io_check_windows_mod.linkSystemLibrary("ws2_32", .{});
    io_check_windows_mod.addImport("conduit", conduit);
    io_check_windows_mod.addImport("io_options", io_options.createModule());
    const io_check_windows_exe = b.addExecutable(.{
        .name = "io_check_windows",
        .root_module = io_check_windows_mod,
        .use_llvm = true,
    });
    const io_check_windows_install = b.addInstallArtifact(io_check_windows_exe, .{});
    const io_check_windows_step = b.step("check-io-windows", "Cross-build the IOCP io smoke check for Windows");
    io_check_windows_step.dependOn(&io_check_windows_install.step);
}
