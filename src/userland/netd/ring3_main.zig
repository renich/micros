// netd Ring-3 pilot (SPEC-TECH-AGENT-001 Step 4).
// Exercises the pure packet core (kernel/net arp/ipv4/udp modules) in
// Ring 3 on libmicros: ARP request build/parse and table lookup, a
// full IPv4+UDP datagram build with checksum computation and
// verification, header parse roundtrips, and rejection of a corrupted
// IP header checksum. Device paths (virtio-net queues, the live stack)
// stay kernel-side until net IPC and device-token strikes. Success
// ends with one genesis IPC message and the final yield syscall the
// sentinel counts.
const std = @import("std");
const lm = @import("libmicros");
const arp = @import("arp");
const ipv4 = @import("ipv4");
const udp = @import("udp");

pub fn panic(msg: []const u8, stack_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = stack_trace;
    _ = ret_addr;
    lm.exitNow();
}

const NetdCtx = struct {
    rounds: usize = 0,
};

const src_mac = [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
const src_ip = [_]u8{ 10, 0, 2, 15 };
const dst_ip = [_]u8{ 10, 0, 2, 2 };

fn arpRoundtrip(pkt: *[64]u8) void {
    const arp_len = arp.buildArpRequest(pkt, src_mac, src_ip, dst_ip) catch lm.exitNow();
    if (arp_len != arp.ARP_PACKET_LEN) lm.exitNow();
    const parsed_arp = arp.parseArp(pkt[0..arp_len]) orelse lm.exitNow();
    if (parsed_arp.opcode != arp.OP_REQUEST) lm.exitNow();
    if (!std.mem.eql(u8, &parsed_arp.target_ip, &dst_ip)) lm.exitNow();
    var table = arp.ArpTable{};
    table.insert(dst_ip, src_mac);
    const found_mac = table.lookup(dst_ip) orelse lm.exitNow();
    if (!std.mem.eql(u8, &found_mac, &src_mac)) lm.exitNow();
}

fn datagramRoundtrip(pkt: *[64]u8) void {
    const payload = "NET3IPC!";
    const ip_written = ipv4.writeHeader(pkt, src_ip, dst_ip, ipv4.PROTO_UDP, 16, 7) catch lm.exitNow();
    if (ip_written != ipv4.IPV4_MIN_HEADER_LEN) lm.exitNow();
    const udp_start = ip_written;
    const udp_written = udp.writeHeader(pkt[udp_start..], 8123, 8123, 8) catch lm.exitNow();
    if (udp_written != udp.UDP_HEADER_LEN) lm.exitNow();
    @memcpy(pkt[udp_start + udp_written ..][0..payload.len], payload);
    const datagram_len = udp_start + udp_written + payload.len;
    const csum = udp.calculateChecksum(src_ip, dst_ip, pkt[udp_start..datagram_len]);
    pkt[udp_start + 6] = @intCast((csum >> 8) & 0xFF);
    pkt[udp_start + 7] = @intCast(csum & 0xFF);
    if (!udp.verifyChecksum(src_ip, dst_ip, pkt[udp_start..datagram_len])) lm.exitNow();
    const parsed_ip = ipv4.parseHeader(pkt[0..datagram_len]) orelse lm.exitNow();
    if (parsed_ip.protocol != ipv4.PROTO_UDP) lm.exitNow();
    if (parsed_ip.total_len != datagram_len) lm.exitNow();
    if (!std.mem.eql(u8, &parsed_ip.src_ip, &src_ip)) lm.exitNow();
    const parsed_udp = udp.parseHeader(pkt[udp_start..datagram_len]) orelse lm.exitNow();
    if (parsed_udp.src_port != 8123 or parsed_udp.dst_port != 8123) lm.exitNow();
    if (parsed_udp.length != udp_written + payload.len) lm.exitNow();
    pkt[1] ^= 0xFF;
    if (ipv4.parseHeader(pkt[0..datagram_len]) != null) lm.exitNow();
}

fn netdTask(arg: ?*anyopaque) void {
    _ = arg;
    var pkt: [64]u8 = undefined;
    arpRoundtrip(&pkt);
    datagramRoundtrip(&pkt);
    for (0..3) |_| lm.yieldNow();
}

fn heartbeatTask(arg: ?*anyopaque) void {
    const ctx: *NetdCtx = @ptrCast(@alignCast(arg.?));
    for (0..3) |_| {
        ctx.rounds += 1;
        lm.yieldNow();
    }
}

export fn micros_main() callconv(.c) void {
    lm.initRuntime();
    const ctx = lm.makeAllocator().create(NetdCtx) catch lm.exitNow();
    ctx.rounds = 0;
    const sched = lm.makeAllocator().create(lm.Scheduler) catch lm.exitNow();
    sched.count = 0;
    sched.saved_rsp = 0;
    sched.addTask(lm.makeAllocator(), netdTask, ctx) catch lm.exitNow();
    sched.addTask(lm.makeAllocator(), heartbeatTask, ctx) catch lm.exitNow();
    sched.run();
    if (ctx.rounds != 3) lm.exitNow();
    if (lm.ipcSend(0, "NET3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    lm.exitNow();
}
