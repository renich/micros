// pkgd serving daemon (SPEC-TECH-AGENT-001 Step 4 excision).
// Phase 1 (pilot proof, retained): register a signed package header
// (Ed25519 sign + verify in Ring 3), round-robin yields, verify the
// actor_count syscall. Phase 2 (excision): report readiness to the
// genesis inbox, announce the 512-byte pilot header over the bulk
// chunk codec, then serve IPC requests forever. Request payload:
// [kind u8][req_id u16 LE][src_actor u16 LE][data...]; reply payload:
// [kind u8][req_id u16 LE][status u8][data...]. Kinds: 1 count,
// 2 query (name -> semver), 3 register (name NUL semver), 4 resolve
// (name -> load-order count). The kernel sentinel counts the ready
// yield plus this daemon's readiness report and liveness.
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
    if (lm.ipcSend(0, "PKD3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    const hdr_bytes: *const [pkg.PACKAGE_HEADER_SIZE]u8 = @ptrCast(&hdr);
    if (lm.sendBulk(0, 0x4711, hdr_bytes) != pkg.PACKAGE_HEADER_SIZE) lm.exitNow();
    serveLoop(ctx);
}

fn le16(bytes: []const u8) u16 {
    return @as(u16, bytes[0]) | (@as(u16, bytes[1]) << 8);
}

fn putStatus(reply: *[48]u8, kind: u8, req_id: u16, status: u8) void {
    reply[0] = kind;
    reply[1] = @truncate(req_id);
    reply[2] = @truncate(req_id >> 8);
    reply[3] = status;
}

fn handleRequest(ctx: *PkgdCtx, req: []const u8) void {
    if (req.len < 5) return;
    const kind = req[0];
    const req_id = le16(req[1..3]);
    const src: u64 = le16(req[3..5]);
    var reply: [48]u8 = undefined;
    var reply_len: usize = 4;
    switch (kind) {
        1 => {
            putStatus(&reply, kind, req_id, 0);
            const count: u32 = @intCast(ctx.daemon.packageCount());
            reply[4] = @truncate(count);
            reply[5] = @truncate(count >> 8);
            reply[6] = @truncate(count >> 16);
            reply[7] = @truncate(count >> 24);
            reply_len = 8;
        },
        2, 4 => reply_len = queryOrResolve(ctx, &reply, kind, req_id, req[5..]),
        3 => reply_len = registerPackage(ctx, &reply, req_id, req[5..]),
        else => putStatus(&reply, kind, req_id, 1),
    }
    _ = lm.ipcSend(src, reply[0..reply_len]);
}

fn queryOrResolve(ctx: *PkgdCtx, reply: *[48]u8, kind: u8, req_id: u16, name: []const u8) usize {
    const found = ctx.daemon.registry.findByName(name) orelse {
        putStatus(reply, kind, req_id, if (kind == 4) 2 else 1);
        return 4;
    };
    putStatus(reply, kind, req_id, 0);
    if (kind == 2) {
        const ver = found.getVersion();
        const n = @min(ver.len, reply.len - 4);
        @memcpy(reply[4..][0..n], ver[0..n]);
        return 4 + n;
    }
    var order: [pkg.MAX_REGISTRY_PACKAGES][32]u8 = undefined;
    const count = ctx.daemon.registry.resolveLoadOrder(&found.manifest_hash, &order) catch {
        putStatus(reply, kind, req_id, 1);
        return 4;
    };
    const c32: u32 = @intCast(count);
    reply[4] = @truncate(c32);
    reply[5] = @truncate(c32 >> 8);
    reply[6] = @truncate(c32 >> 16);
    reply[7] = @truncate(c32 >> 24);
    return 8;
}

fn registerPackage(ctx: *PkgdCtx, reply: *[48]u8, req_id: u16, data: []const u8) usize {
    const sep = std.mem.indexOfScalar(u8, data, 0) orelse {
        putStatus(reply, 3, req_id, 1);
        return 4;
    };
    const name = data[0..sep];
    const semver = data[sep + 1 ..];
    const seed = [_]u8{0x88} ** 32;
    const kp = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed) catch {
        putStatus(reply, 3, req_id, 1);
        return 4;
    };
    var manifest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(name, &manifest, .{});
    var hdr = pkg.PackageHeader.init(name, semver, &kp.public_key.bytes, &manifest, 0, 1000) catch {
        putStatus(reply, 3, req_id, 1);
        return 4;
    };
    hdr.sign(&kp) catch {
        putStatus(reply, 3, req_id, 1);
        return 4;
    };
    ctx.daemon.registry.registerPackage(&hdr) catch {
        putStatus(reply, 3, req_id, 1);
        return 4;
    };
    putStatus(reply, 3, req_id, 0);
    return 4;
}

fn serveLoop(ctx: *PkgdCtx) void {
    var empty_polls: usize = 0;
    while (true) {
        var req_buf: [48]u8 = undefined;
        const n = lm.ipcRecv(&req_buf);
        if (n <= 0) {
            // Ring-3 yields alone never leave this kernel fiber; return
            // to the kernel scheduler periodically or every other
            // actor starves behind the serving daemon.
            empty_polls += 1;
            if (empty_polls >= 16) {
                empty_polls = 0;
                _ = lm.yieldCpu();
            } else {
                lm.yieldNow();
            }
            continue;
        }
        handleRequest(ctx, req_buf[0..@intCast(n)]);
    }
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
    // Never returns: pkgdTask transitions into the serving loop.
    sched.run();
}
