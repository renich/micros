const std = @import("std");

/// Read a secret from the environment. Returns null when unset or empty.
/// Secrets must never travel on argv: command lines leak via make echo,
/// `ps`, shell history, and zig's own failing-command output.
fn getSecretEnv(b: *std.Build, name: []const u8) ?[]const u8 {
    const val = b.graph.environ_map.get(name) orelse return null;
    if (val.len == 0) return null;
    return val;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // MicrOS Init (PID 1 Sandbox)
    const init_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    init_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    const init_exe = b.addExecutable(.{
        .name = "micros-init",
        .root_module = init_mod,
    });
    b.installArtifact(init_exe);

    // µShell (ush)
    const ush_mod = b.createModule(.{
        .root_source_file = b.path("src/ush_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    ush_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    const ush_exe = b.addExecutable(.{
        .name = "ush",
        .root_module = ush_mod,
    });
    b.installArtifact(ush_exe);

    // Macros Language Runner (macros)
    const macros_runner_mod = b.createModule(.{
        .root_source_file = b.path("src/macros_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    macros_runner_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    const macros_runner_exe = b.addExecutable(.{
        .name = "macros",
        .root_module = macros_runner_mod,
    });
    b.installArtifact(macros_runner_exe);

    // Resident AI Provider Options
    const ai_provider_str = b.option([]const u8, "ai-provider", "Resident AI Provider: gemini, openai, anthropic, local_http, mock") orelse "gemini";
    const ai_api_key = b.option([]const u8, "ai-api-key", "Resident AI API Key (prefer GEMINI_API_KEY env var)") orelse
        b.option([]const u8, "gemini-api-key", "Legacy Gemini API Key alias") orelse
        getSecretEnv(b, "GEMINI_API_KEY") orelse
        getSecretEnv(b, "AI_API_KEY") orelse
        getSecretEnv(b, "AI_KEY") orelse "";
    const ai_model = b.option([]const u8, "ai-model", "Resident AI Model name") orelse
        (if (std.mem.eql(u8, ai_provider_str, "openai")) "gpt-4o" else if (std.mem.eql(u8, ai_provider_str, "anthropic")) "claude-3-7-sonnet" else if (std.mem.eql(u8, ai_provider_str, "local_http")) "llama3.3:70b" else "gemini-3.8-flash");
    const ai_endpoint = b.option([]const u8, "ai-endpoint", "Resident AI endpoint host") orelse
        (if (std.mem.eql(u8, ai_provider_str, "openai")) "api.openai.com" else if (std.mem.eql(u8, ai_provider_str, "anthropic")) "api.anthropic.com" else if (std.mem.eql(u8, ai_provider_str, "local_http")) "10.0.2.2" else "generativelanguage.googleapis.com");
    const ai_port = b.option(u16, "ai-port", "Resident AI port (default: 443)") orelse
        (if (std.mem.eql(u8, ai_provider_str, "local_http")) @as(u16, 11434) else @as(u16, 443));
    const ai_use_tls = b.option(bool, "ai-use-tls", "Enable TLS 1.3 encryption (default: true)") orelse
        (!std.mem.eql(u8, ai_provider_str, "local_http") and !std.mem.eql(u8, ai_provider_str, "mock"));
    const ai_thinking_level = b.option([]const u8, "ai-thinking-level", "Resident AI Thinking Level: high, medium, low") orelse "high";
    const trial_canary = b.option(bool, "trial", "Build trial-slot candidate image (prints canary banner at boot)") orelse false;

    const kernel_options = b.addOptions();
    kernel_options.addOption([]const u8, "ai_provider", ai_provider_str);
    kernel_options.addOption([]const u8, "ai_api_key", ai_api_key);
    kernel_options.addOption([]const u8, "ai_model", ai_model);
    kernel_options.addOption([]const u8, "ai_endpoint", ai_endpoint);
    kernel_options.addOption(u16, "ai_port", ai_port);
    kernel_options.addOption(bool, "ai_use_tls", ai_use_tls);
    kernel_options.addOption([]const u8, "ai_thinking_level", ai_thinking_level);
    kernel_options.addOption([]const u8, "gemini_api_key", ai_api_key);
    kernel_options.addOption(bool, "trial_canary", trial_canary);

    // Ring-3 pkgd pilot (SPEC-TECH-AGENT-001 Step 4): freestanding ELF
    // linked at the kernel-mandated user base, embedded into the kernel.
    const ring3_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
    });
    const pkgd_ring3_mod = b.createModule(.{
        .root_source_file = b.path("src/userland/pkgd/ring3_main.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    const libmicros_mod = b.createModule(.{
        .root_source_file = b.path("src/libmicros/libmicros.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    pkgd_ring3_mod.addImport("libmicros", libmicros_mod);
    pkgd_ring3_mod.addAssemblyFile(b.path("src/libmicros/start.s"));
    pkgd_ring3_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    const pkgd_ring3_exe = b.addExecutable(.{
        .name = "pkgd-ring3",
        .root_module = pkgd_ring3_mod,
    });
    // PIC at the high user base: Zig's x86_64 codegen still emits 32S
    // absolute relocations for some accesses regardless of -mcmodel, and
    // those truncate above the signed 2 GiB range (and every address
    // below 4 GiB collides with present cloned identity leaves anyway).
    // PIC uses RIP/GOT-relative addressing only, which is base-safe.
    pkgd_ring3_exe.image_base = 0x600000000000;
    b.installArtifact(pkgd_ring3_exe);

    // Ring-3 p2pd pilot (same link discipline as pkgd-ring3).
    const p2pd_ring3_mod = b.createModule(.{
        .root_source_file = b.path("src/userland/p2pd/ring3_main.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    const libmicros_mod_p2pd = b.createModule(.{
        .root_source_file = b.path("src/libmicros/libmicros.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    p2pd_ring3_mod.addImport("libmicros", libmicros_mod_p2pd);
    const replication_mod = b.createModule(.{
        .root_source_file = b.path("src/userland/p2pd/replication.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    p2pd_ring3_mod.addImport("replication", replication_mod);
    p2pd_ring3_mod.addAssemblyFile(b.path("src/libmicros/start.s"));
    p2pd_ring3_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    const p2pd_ring3_exe = b.addExecutable(.{
        .name = "p2pd-ring3",
        .root_module = p2pd_ring3_mod,
    });
    p2pd_ring3_exe.image_base = 0x600000000000;
    b.installArtifact(p2pd_ring3_exe);

    // Ring-3 storaged pilot (same link discipline; pure CAS chunk logic).
    const storaged_ring3_mod = b.createModule(.{
        .root_source_file = b.path("src/userland/storaged/ring3_main.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    const libmicros_mod_storaged = b.createModule(.{
        .root_source_file = b.path("src/libmicros/libmicros.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    const chunk_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/storage/chunk.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    storaged_ring3_mod.addImport("libmicros", libmicros_mod_storaged);
    storaged_ring3_mod.addImport("chunk", chunk_mod);
    storaged_ring3_mod.addAssemblyFile(b.path("src/libmicros/start.s"));
    storaged_ring3_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    const storaged_ring3_exe = b.addExecutable(.{
        .name = "storaged-ring3",
        .root_module = storaged_ring3_mod,
    });
    storaged_ring3_exe.image_base = 0x600000000000;
    b.installArtifact(storaged_ring3_exe);

    // Ring-3 netd pilot (same link discipline; pure packet modules).
    const netd_ring3_mod = b.createModule(.{
        .root_source_file = b.path("src/userland/netd/ring3_main.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    const libmicros_mod_netd = b.createModule(.{
        .root_source_file = b.path("src/libmicros/libmicros.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    netd_ring3_mod.addImport("libmicros", libmicros_mod_netd);
    inline for ([_][]const u8{ "arp", "ipv4", "udp" }) |name| {
        const pkt_mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/kernel/net/{s}.zig", .{name})),
            .target = ring3_target,
            .optimize = .ReleaseSmall,
            .pic = true,
        });
        netd_ring3_mod.addImport(name, pkt_mod);
    }
    netd_ring3_mod.addAssemblyFile(b.path("src/libmicros/start.s"));
    netd_ring3_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    const netd_ring3_exe = b.addExecutable(.{
        .name = "netd-ring3",
        .root_module = netd_ring3_mod,
    });
    netd_ring3_exe.image_base = 0x600000000000;
    b.installArtifact(netd_ring3_exe);

    // Ring-3 aid pilot (same link discipline; pure provider/tools/mock).
    const aid_ring3_mod = b.createModule(.{
        .root_source_file = b.path("src/userland/aid/ring3_main.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    const libmicros_mod_aid = b.createModule(.{
        .root_source_file = b.path("src/libmicros/libmicros.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    aid_ring3_mod.addImport("libmicros", libmicros_mod_aid);
    inline for ([_][]const u8{ "provider", "tools", "mock" }) |name| {
        const ai_mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/kernel/ai/{s}.zig", .{name})),
            .target = ring3_target,
            .optimize = .ReleaseSmall,
            .pic = true,
        });
        aid_ring3_mod.addImport(name, ai_mod);
    }
    aid_ring3_mod.addAssemblyFile(b.path("src/libmicros/start.s"));
    aid_ring3_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    const aid_ring3_exe = b.addExecutable(.{
        .name = "aid-ring3",
        .root_module = aid_ring3_mod,
    });
    aid_ring3_exe.image_base = 0x600000000000;
    b.installArtifact(aid_ring3_exe);

    // Ring-3 gopd pilot (same link discipline; pure font/hypertree).
    const gopd_ring3_mod = b.createModule(.{
        .root_source_file = b.path("src/userland/gopd/ring3_main.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    const libmicros_mod_gopd = b.createModule(.{
        .root_source_file = b.path("src/libmicros/libmicros.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    const font_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/font.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    const hypertree_mod = b.createModule(.{
        .root_source_file = b.path("src/userland/gopd/hypertree.zig"),
        .target = ring3_target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    gopd_ring3_mod.addImport("libmicros", libmicros_mod_gopd);
    gopd_ring3_mod.addImport("font", font_mod);
    gopd_ring3_mod.addImport("hypertree", hypertree_mod);
    gopd_ring3_mod.addAssemblyFile(b.path("src/libmicros/start.s"));
    gopd_ring3_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    const gopd_ring3_exe = b.addExecutable(.{
        .name = "gopd-ring3",
        .root_module = gopd_ring3_mod,
    });
    gopd_ring3_exe.image_base = 0x600000000000;
    b.installArtifact(gopd_ring3_exe);

    // Stage 1 UEFI Bootloader (boot.efi)
    const uefi_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .uefi,
    });
    const boot_mod = b.createModule(.{
        .root_source_file = b.path("src/boot.zig"),
        .target = uefi_target,
        .optimize = optimize,
    });
    boot_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    boot_mod.addAssemblyFile(b.path("src/kernel/arch/x86_64/syscall_entry.s"));
    boot_mod.addOptions("config", kernel_options);
    boot_mod.addAnonymousImport("pkgd_ring3_elf", .{
        .root_source_file = pkgd_ring3_exe.getEmittedBin(),
    });
    boot_mod.addAnonymousImport("p2pd_ring3_elf", .{
        .root_source_file = p2pd_ring3_exe.getEmittedBin(),
    });
    boot_mod.addAnonymousImport("storaged_ring3_elf", .{
        .root_source_file = storaged_ring3_exe.getEmittedBin(),
    });
    boot_mod.addAnonymousImport("netd_ring3_elf", .{
        .root_source_file = netd_ring3_exe.getEmittedBin(),
    });
    boot_mod.addAnonymousImport("aid_ring3_elf", .{
        .root_source_file = aid_ring3_exe.getEmittedBin(),
    });
    boot_mod.addAnonymousImport("gopd_ring3_elf", .{
        .root_source_file = gopd_ring3_exe.getEmittedBin(),
    });
    const boot_exe = b.addExecutable(.{
        .name = "boot",
        .root_module = boot_mod,
    });
    b.installArtifact(boot_exe);

    // Bare-Metal Microkernel (kernel.elf)
    const kernel_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
    });
    const kernel_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel.zig"),
        .target = kernel_target,
        .optimize = optimize,
    });
    kernel_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    kernel_mod.addAssemblyFile(b.path("src/kernel/arch/x86_64/syscall_entry.s"));
    kernel_mod.addOptions("config", kernel_options);
    kernel_mod.addAnonymousImport("pkgd_ring3_elf", .{
        .root_source_file = pkgd_ring3_exe.getEmittedBin(),
    });
    kernel_mod.addAnonymousImport("p2pd_ring3_elf", .{
        .root_source_file = p2pd_ring3_exe.getEmittedBin(),
    });
    kernel_mod.addAnonymousImport("storaged_ring3_elf", .{
        .root_source_file = storaged_ring3_exe.getEmittedBin(),
    });
    kernel_mod.addAnonymousImport("netd_ring3_elf", .{
        .root_source_file = netd_ring3_exe.getEmittedBin(),
    });
    kernel_mod.addAnonymousImport("aid_ring3_elf", .{
        .root_source_file = aid_ring3_exe.getEmittedBin(),
    });
    kernel_mod.addAnonymousImport("gopd_ring3_elf", .{
        .root_source_file = gopd_ring3_exe.getEmittedBin(),
    });
    const kernel_exe = b.addExecutable(.{
        .name = "kernel",
        .root_module = kernel_mod,
    });
    b.installArtifact(kernel_exe);

    // Substrate Toolchain
    const ToolDef = struct {
        name: []const u8,
        src: []const u8,
    };
    const tools = [_]ToolDef{
        .{ .name = "micros-audit-minimality", .src = "tools/src/audit_minimality.zig" },
        .{ .name = "micros-bundle", .src = "tools/src/bundle.zig" },
        .{ .name = "micros-fb-verify", .src = "tools/src/fb_verify.zig" },
        .{ .name = "micros-lint", .src = "tools/src/lint.zig" },
        .{ .name = "micros-sym", .src = "tools/src/sym.zig" },
        .{ .name = "micros-telem", .src = "tools/src/telem.zig" },
        .{ .name = "micros-virtio-bench", .src = "tools/src/virtio_bench.zig" },
    };

    const tools_step = b.step("tools", "Build the MicrOS substrate toolchain");

    for (tools) |tool| {
        const exe = b.addExecutable(.{
            .name = tool.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool.src),
                .target = target,
                .optimize = optimize,
            }),
        });

        const install_cmd = b.addInstallArtifact(exe, .{});
        tools_step.dependOn(&install_cmd.step);
    }

    // Tests
    const test_step = b.step("test", "Run unit tests");

    const sys_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/sys.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_sys_test = b.addRunArtifact(sys_test);
    test_step.dependOn(&run_sys_test.step);

    const macros_mod = b.createModule(.{
        .root_source_file = b.path("src/macros.zig"),
        .target = target,
        .optimize = optimize,
    });
    macros_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    const macros_test = b.addTest(.{
        .root_module = macros_mod,
    });
    const run_macros_test = b.addRunArtifact(macros_test);
    test_step.dependOn(&run_macros_test.step);

    const ush_test_mod = b.createModule(.{
        .root_source_file = b.path("src/ush.zig"),
        .target = target,
        .optimize = optimize,
    });
    ush_test_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    const ush_test = b.addTest(.{
        .root_module = ush_test_mod,
    });
    const run_ush_test = b.addRunArtifact(ush_test);
    test_step.dependOn(&run_ush_test.step);

    const kernel_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel.zig"),
        .target = target,
        .optimize = optimize,
    });
    kernel_test_mod.addAssemblyFile(b.path("src/macros/context_switch.s"));
    kernel_test_mod.addAssemblyFile(b.path("src/kernel/arch/x86_64/syscall_entry.s"));
    kernel_test_mod.addOptions("config", kernel_options);
    kernel_test_mod.addAnonymousImport("pkgd_ring3_elf", .{
        .root_source_file = pkgd_ring3_exe.getEmittedBin(),
    });
    kernel_test_mod.addAnonymousImport("p2pd_ring3_elf", .{
        .root_source_file = p2pd_ring3_exe.getEmittedBin(),
    });
    kernel_test_mod.addAnonymousImport("storaged_ring3_elf", .{
        .root_source_file = storaged_ring3_exe.getEmittedBin(),
    });
    kernel_test_mod.addAnonymousImport("netd_ring3_elf", .{
        .root_source_file = netd_ring3_exe.getEmittedBin(),
    });
    kernel_test_mod.addAnonymousImport("aid_ring3_elf", .{
        .root_source_file = aid_ring3_exe.getEmittedBin(),
    });
    kernel_test_mod.addAnonymousImport("gopd_ring3_elf", .{
        .root_source_file = gopd_ring3_exe.getEmittedBin(),
    });
    const kernel_test = b.addTest(.{
        .root_module = kernel_test_mod,
    });
    const run_kernel_test = b.addRunArtifact(kernel_test);
    test_step.dependOn(&run_kernel_test.step);

    // Substrate Microbenchmarks (zig build bench)
    const fiber_bench_mod = b.createModule(.{
        .root_source_file = b.path("tools/src/fiber_bench.zig"),
        .target = target,
        .optimize = optimize,
    });
    fiber_bench_mod.addImport("macros", macros_mod);
    const fiber_bench_exe = b.addExecutable(.{
        .name = "micros-fiber-bench",
        .root_module = fiber_bench_mod,
    });
    b.installArtifact(fiber_bench_exe);

    const bench_step = b.step("bench", "Run substrate microbenchmarks");
    const run_fiber_bench = b.addRunArtifact(fiber_bench_exe);
    bench_step.dependOn(&run_fiber_bench.step);
}
