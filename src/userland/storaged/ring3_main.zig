// storaged Ring-3 pilot (SPEC-TECH-AGENT-001 Step 4).
// Exercises the pure content-addressing core (kernel/storage/chunk.zig)
// in Ring 3 on libmicros: BLAKE3 hashing, hex roundtrip, chunk header
// and sector accounting, and system-manifest validation including the
// rejection path for a corrupted magic. Device paths (block cache,
// CAS engine over BlockDevice) stay in the kernel until storage IPC
// and device-token strikes; this pilot proves the addressing logic
// runs under Ring-3 containment. Success ends with one genesis IPC
// message and the final yield syscall the sentinel counts.
const std = @import("std");
const lm = @import("libmicros");
const chunk = @import("chunk");

pub fn panic(msg: []const u8, stack_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = stack_trace;
    _ = ret_addr;
    lm.exitNow();
}

const StoragedCtx = struct {
    rounds: usize = 0,
};

fn storagedTask(arg: ?*anyopaque) void {
    _ = arg;
    const payload = "MicrOS sovereign content addressed storage";
    const hash = chunk.computeBlake3Hash(payload);
    var hex_buf: [chunk.HEX_HASH_SIZE]u8 = undefined;
    chunk.formatHexHash(&hash, &hex_buf);
    var roundtrip: [chunk.HASH_SIZE]u8 = undefined;
    chunk.parseHexHash(&hex_buf, &roundtrip) catch lm.exitNow();
    if (!std.mem.eql(u8, &hash, &roundtrip)) lm.exitNow();
    const header = chunk.CasChunkHeader{
        .hash = hash,
        .length = @intCast(payload.len),
        .chunk_type = .raw_blob,
    };
    if (header.length != payload.len) lm.exitNow();
    if (chunk.calculateRequiredSectors(payload.len) != 1) lm.exitNow();
    var manifest = chunk.SystemManifest{
        .required_capabilities = 0x7,
        .entry_hash = hash,
        .source_hash = hash,
        .dependency_count = 1,
    };
    manifest.validate() catch lm.exitNow();
    manifest.magic = 0xDEADBEEF;
    var rejected = false;
    manifest.validate() catch {
        rejected = true;
    };
    if (!rejected) lm.exitNow();
    for (0..3) |_| lm.yieldNow();
}

fn heartbeatTask(arg: ?*anyopaque) void {
    const ctx: *StoragedCtx = @ptrCast(@alignCast(arg.?));
    for (0..3) |_| {
        ctx.rounds += 1;
        lm.yieldNow();
    }
}

export fn micros_main() callconv(.c) void {
    lm.initRuntime();
    const ctx = lm.makeAllocator().create(StoragedCtx) catch lm.exitNow();
    ctx.rounds = 0;
    const sched = lm.makeAllocator().create(lm.Scheduler) catch lm.exitNow();
    sched.count = 0;
    sched.saved_rsp = 0;
    sched.addTask(lm.makeAllocator(), storagedTask, ctx) catch lm.exitNow();
    sched.addTask(lm.makeAllocator(), heartbeatTask, ctx) catch lm.exitNow();
    sched.run();
    if (ctx.rounds != 3) lm.exitNow();
    if (lm.ipcSend(0, "STO3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    lm.exitNow();
}
