// p2pd Ring-3 pilot (SPEC-TECH-AGENT-001 Step 4).
// Runs the pure p2p daemon logic in Ring 3 on libmicros: two node
// identities from seeds, beacon serialize/deserialize roundtrip, peer
// table insert via handleIncomingBeacon (duplicate and self-beacons
// must not grow the table), round-robin yields with a heartbeat task,
// one genesis IPC message, then the final yield syscall the kernel
// sentinel counts as this actor's success signal before its contained
// exit. Any mismatch traps early and the sentinel cannot fire.
const std = @import("std");
const lm = @import("libmicros");
const p2p = @import("p2p.zig");

pub fn panic(msg: []const u8, stack_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = stack_trace;
    _ = ret_addr;
    lm.exitNow();
}

const P2pdCtx = struct {
    rounds: usize = 0,
};

fn p2pdTask(arg: ?*anyopaque) void {
    _ = arg;
    const alloc = lm.makeAllocator();
    var daemon_a = p2p.P2pDaemon.init(alloc, [_]u8{0xA1} ** 32, 8123) catch lm.exitNow();
    var daemon_b = p2p.P2pDaemon.init(alloc, [_]u8{0xB2} ** 32, 8123) catch lm.exitNow();
    var wire: [74]u8 = undefined;
    daemon_b.formatBeacon(&wire);
    const roundtrip = p2p.DiscoveryBeacon.deserialize(&wire) orelse lm.exitNow();
    if (!std.mem.eql(u8, &roundtrip.node_id, &daemon_b.identity.node_id)) lm.exitNow();
    const src_ip = [4]u8{ 10, 0, 2, 9 };
    const handled = daemon_a.handleIncomingBeacon(&wire, src_ip, 100) catch lm.exitNow();
    if (!handled or daemon_a.peerCount() != 1) lm.exitNow();
    _ = daemon_a.handleIncomingBeacon(&wire, src_ip, 200) catch lm.exitNow();
    if (daemon_a.peerCount() != 1) lm.exitNow();
    var own_wire: [74]u8 = undefined;
    daemon_a.formatBeacon(&own_wire);
    const self_handled = daemon_a.handleIncomingBeacon(&own_wire, src_ip, 300) catch lm.exitNow();
    if (self_handled or daemon_a.peerCount() != 1) lm.exitNow();
    for (0..3) |_| lm.yieldNow();
}

fn heartbeatTask(arg: ?*anyopaque) void {
    const ctx: *P2pdCtx = @ptrCast(@alignCast(arg.?));
    for (0..3) |_| {
        ctx.rounds += 1;
        lm.yieldNow();
    }
}

export fn micros_main() callconv(.c) void {
    lm.initRuntime();
    const ctx = lm.makeAllocator().create(P2pdCtx) catch lm.exitNow();
    ctx.rounds = 0;
    const sched = lm.makeAllocator().create(lm.Scheduler) catch lm.exitNow();
    sched.count = 0;
    sched.saved_rsp = 0;
    sched.addTask(lm.makeAllocator(), p2pdTask, ctx) catch lm.exitNow();
    sched.addTask(lm.makeAllocator(), heartbeatTask, ctx) catch lm.exitNow();
    sched.run();
    if (ctx.rounds != 3) lm.exitNow();
    if (lm.ipcSend(0, "P2D3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    lm.exitNow();
}
