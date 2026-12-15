// pkgd Ring-3 pilot (SPEC-TECH-AGENT-001 Step 4 proof).
// Runs the pure package registry logic in Ring 3 on libmicros: registers a
// signed package header (Ed25519 sign + verify inside registerPackage),
// round-robins with a heartbeat task through cooperative yields, verifies
// the kernel actor_count syscall returns sane values, then issues one
// final yield_cpu syscall before exiting via the contained-fault path.
// That last syscall is the success signal: the kernel sentinel requires
// the global Ring-3 yield counter to reach 3 (2 from ring3proof + 1 here)
// together with this actor's contained termination, so an early trap
// inside any check above cannot satisfy the gate.
const std = @import("std");
const lm = @import("libmicros");
const pkg = @import("package.zig");

pub fn panic(msg: []const u8, stack_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = stack_trace;
    _ = ret_addr;
    lm.exitNow();
}

const PkgdCtx = struct {
    daemon: pkg.PackageDaemon,
    heartbeat_rounds: usize = 0,
};

fn pkgdTask(arg: ?*anyopaque) void {
    const ctx: *PkgdCtx = @ptrCast(@alignCast(arg.?));
    const kp = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(
        [_]u8{0x42} ** 32,
    ) catch lm.exitNow();
    const manifest_hash = [_]u8{0x33} ** 32;
    var hdr = pkg.PackageHeader.init(
        "evalinux/http_tools",
        "1.0.0",
        &kp.public_key.bytes,
        &manifest_hash,
        0x07,
        1720000000,
    ) catch lm.exitNow();
    hdr.sign(&kp) catch lm.exitNow();
    ctx.daemon.registry.registerPackage(&hdr) catch lm.exitNow();
    if (ctx.daemon.packageCount() != 1) lm.exitNow();
    if (ctx.daemon.registry.findByName("evalinux/http_tools") == null) lm.exitNow();
    for (0..3) |_| lm.yieldNow();
}

fn heartbeatTask(arg: ?*anyopaque) void {
    const ctx: *PkgdCtx = @ptrCast(@alignCast(arg.?));
    for (0..3) |_| {
        ctx.heartbeat_rounds += 1;
        lm.yieldNow();
    }
}

export fn micros_main() callconv(.c) void {
    lm.initRuntime();
    const ctx = lm.makeAllocator().create(PkgdCtx) catch lm.exitNow();
    // Field-wise init only: whole-struct literals of PkgdCtx/Scheduler
    // materialize large stack temporaries (the registry array alone is
    // 32 KiB) and blow the 64 KiB Ring-3 stack during Debug probing.
    ctx.daemon.registry.count = 0;
    ctx.daemon.active = true;
    ctx.heartbeat_rounds = 0;
    const sched = lm.makeAllocator().create(lm.Scheduler) catch lm.exitNow();
    sched.count = 0;
    sched.saved_rsp = 0;
    sched.addTask(lm.makeAllocator(), pkgdTask, ctx) catch lm.exitNow();
    sched.addTask(lm.makeAllocator(), heartbeatTask, ctx) catch lm.exitNow();
    sched.run();
    if (ctx.heartbeat_rounds != 3) lm.exitNow();
    if (lm.actorCount() < 1) lm.exitNow();
    if (lm.ipcSend(0, "PKD3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    lm.exitNow();
}
