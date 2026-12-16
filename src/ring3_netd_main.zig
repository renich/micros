// netd serving daemon (SPEC-TECH-AGENT-001 Step 4 excision).
// Phase 1 (pilot proof, retained): BLAKE3-free pure packet core —
// ARP build/parse/table, IPv4+UDP datagram build with checksum
// verification and corrupted-header rejection — in Ring 3.
// Phase 2 (excision): own the runtime NetDaemon/NetworkStack in
// Ring 3 over a NetDevice shim backed by the cap-gated
// net_tx_frame/net_rx_frame/net_mac syscalls, then serve bulk-RPC
// forever. UDP beacons received by the stack are forwarded as bulk
// frames (['B'][src_ip][payload]) to the genesis supervisor, which
// hands them to the p2pd bridge; the daemon never touches serial.
// Request payload: [kind u8][src_actor u16 LE][caller u32 LE][data...]
// (bulk chunks, msg_id = req_id); reply: [kind u8][req_id u16 LE]
// [status u8][data...]. Kinds: 1 listen, 2 accept, 3 recv, 4 send,
// 5 close, 6 udp_broadcast, 7 dhcp_status.
// This file lives at src/ root so its module path spans kernel/ and
// userland/ (relative imports into both trees stay inside the module).
const std = @import("std");
const lm = @import("libmicros");
const arp = @import("kernel/net/arp.zig");
const ipv4 = @import("kernel/net/ipv4.zig");
const udp = @import("kernel/net/udp.zig");
const device_mod = @import("kernel/boot_info.zig");
const netd_mod = @import("userland/netd/netd.zig");
const stack_mod = @import("kernel/net/stack.zig");
const cap_mod = @import("kernel/cap/capability.zig");

pub fn panic(msg: []const u8, stack_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = stack_trace;
    _ = ret_addr;
    lm.exitNow();
}

/// Virtual connection id for the single stack TCP client slot.
const CLIENT_CONN: u32 = 0xFFFFFFFE;

const NetdCtx = struct {
    rounds: usize = 0,
    daemon: netd_mod.NetDaemon = undefined,
    shim_dev: device_mod.NetDevice = undefined,
    dhcp_outcome: u8 = 0,
    client_owner: ?u16 = null,
};

var shim_vtable = device_mod.NetDevice.VTable{
    .sendPacket = shimSend,
    .pollReceive = shimPoll,
};

fn shimSend(ctx: *anyopaque, frame: []const u8) anyerror!void {
    _ = ctx;
    if (lm.netTx(frame) != @as(i64, @intCast(frame.len))) return error.IoError;
}

fn shimPoll(ctx: *anyopaque, buf: []u8) ?usize {
    _ = ctx;
    const n = lm.netRx(buf);
    if (n <= 0) return null;
    return @intCast(n);
}

fn yieldVoid() void {
    _ = lm.yieldCpu();
}

var beacon_seq: u16 = 0xB000;

fn beaconForward(ctx: ?*anyopaque, src_addr: [4]u8, payload: []const u8) void {
    _ = ctx;
    if (payload.len > 500) return;
    var buf: [512]u8 = undefined;
    buf[0] = 'B';
    @memcpy(buf[1..5], &src_addr);
    @memcpy(buf[5..][0..payload.len], payload);
    beacon_seq +%= 1;
    _ = lm.sendBulk(0, beacon_seq, buf[0 .. 5 + payload.len]);
}

const src_mac = [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
const src_ip = [_]u8{ 10, 0, 2, 15 };
const dst_ip = [_]u8{ 10, 0, 2, 2 };

fn pilotPhase() void {
    var pkt: [64]u8 = undefined;
    const arp_len = arp.buildArpRequest(&pkt, src_mac, src_ip, dst_ip) catch lm.exitNow();
    if (arp_len != arp.ARP_PACKET_LEN) lm.exitNow();
    const parsed_arp = arp.parseArp(pkt[0..arp_len]) orelse lm.exitNow();
    if (parsed_arp.opcode != arp.OP_REQUEST) lm.exitNow();
    if (!std.mem.eql(u8, &parsed_arp.target_ip, &dst_ip)) lm.exitNow();
    var table = arp.ArpTable{};
    table.insert(dst_ip, src_mac);
    const found_mac = table.lookup(dst_ip) orelse lm.exitNow();
    if (!std.mem.eql(u8, &found_mac, &src_mac)) lm.exitNow();

    const payload = "NET3IPC!";
    const ip_written = ipv4.writeHeader(&pkt, src_ip, dst_ip, ipv4.PROTO_UDP, 16, 7) catch lm.exitNow();
    if (ip_written != ipv4.IPV4_MIN_HEADER_LEN) lm.exitNow();
    const udp_start = ip_written;
    const udp_written = udp.writeHeader(pkt[udp_start..], 8123, 8123, 8) catch lm.exitNow();
    if (udp_written != udp.UDP_HEADER_LEN) lm.exitNow();
    @memcpy(pkt[udp_start + udp_written ..][0..payload.len], payload);
    const datagram_len = udp_start + udp_written + payload.len;
    const csum = udp.calculateChecksum(src_ip, dst_ip, pkt[udp_start..datagram_len]);
    pkt[udp_start + 6] = @intCast((csum >> 8) & 0xFF);
    pkt[udp_start + 7] = @intCast((csum & 0xFF));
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
    for (0..3) |_| lm.yieldNow();
}

fn initDaemon(ctx: *NetdCtx) void {
    var mac: [6]u8 = undefined;
    if (lm.netMac(&mac) != 0) lm.exitNow();
    ctx.shim_dev = .{
        .ptr = @ptrCast(&ctx.shim_dev),
        .vtable = &shim_vtable,
        .mac = mac,
    };
    const net_cap = cap_mod.Capability{
        .cap_type = .network_device,
        .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE,
        .object_id = 4,
        .data_addr = 0,
        .data_size = 0,
    };
    const irq_cap = cap_mod.Capability{
        .cap_type = .irq_endpoint,
        .rights = cap_mod.Rights.WRITE,
        .object_id = 11,
        .data_addr = 0,
        .data_size = 0,
    };
    ctx.daemon = netd_mod.NetDaemon.init(lm.makeAllocator(), &ctx.shim_dev, net_cap, irq_cap);
    ctx.daemon.setYieldFn(yieldVoid);
    ctx.daemon.setUdpBeaconHandler(ctx, beaconForward);
    startDhcpWithFallback(ctx, mac);
}

fn startDhcpWithFallback(ctx: *NetdCtx, mac: [6]u8) void {
    if (ctx.daemon.stack == null) {
        ctx.dhcp_outcome = 0;
        return;
    }
    const bound = ctx.daemon.startDhcp() catch false;
    if (bound) {
        ctx.dhcp_outcome = 1;
        return;
    }
    const st = ctx.daemon.stack.?;
    st.dhcp_config = .{
        .ip = [4]u8{ 192, 168, 100, mac[5] },
        .subnet_mask = [4]u8{ 255, 255, 255, 0 },
        .gateway = [4]u8{ 192, 168, 100, 1 },
        .dns_server = [4]u8{ 1, 1, 1, 1 },
        .server_id = [4]u8{ 192, 168, 100, 1 },
        .lease_seconds = 86400,
        .bound = true,
    };
    ctx.dhcp_outcome = 2;
}

const REQ_MAX: usize = 4104;

fn putHeader(reply: *[REQ_MAX]u8, kind: u8, req_id: u16, status: u8) void {
    reply[0] = kind;
    reply[1] = @truncate(req_id);
    reply[2] = @truncate(req_id >> 8);
    reply[3] = status;
}

fn readU32(data: []const u8, off: usize) u32 {
    if (data.len < off + 4) return 0;
    return std.mem.readInt(u32, data[off..][0..4], .little);
}

fn writeU32(reply: *[REQ_MAX]u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, reply[off..][0..4], v, .little);
}

fn handleRequest(ctx: *NetdCtx, req_id: u16, src: u64, req: []const u8) void {
    var reply: [REQ_MAX]u8 = undefined;
    const kind = req[0];
    const caller = readU32(req, 3);
    const data = req[7..];
    var reply_len: usize = 4;
    const st = ctx.daemon.stack;
    switch (kind) {
        1 => reply_len = listenReply(ctx, st, &reply, req_id, caller, data),
        2 => reply_len = acceptReply(ctx, st, &reply, req_id, caller, data),
        3 => reply_len = recvReply(ctx, st, &reply, req_id, src, caller, data),
        4 => reply_len = sendReply(ctx, st, &reply, req_id, src, caller, data),
        5 => reply_len = closeReply(ctx, st, &reply, req_id, src, caller, data),
        6 => reply_len = broadcastReply(ctx, st, &reply, req_id, data),
        7 => reply_len = dhcpStatusReply(ctx, &reply, req_id),
        8 => reply_len = connectReply(ctx, st, &reply, req_id, src, data),
        9 => reply_len = resolveReply(ctx, &reply, req_id, data),
        10 => reply_len = dhcpEnsureReply(ctx, st, &reply, req_id),
        else => putHeader(&reply, kind, req_id, 1),
    }
    _ = lm.sendBulk(src, req_id, reply[0..reply_len]);
}

fn listenReply(_: *NetdCtx, st: ?*stack_mod.NetworkStack, reply: *[REQ_MAX]u8, req_id: u16, caller: u32, data: []const u8) usize {
    const stack = st orelse {
        putHeader(reply, 1, req_id, 1);
        return 4;
    };
    const port = readU32(data, 0);
    if (port == 0 or port > 65535) {
        putHeader(reply, 1, req_id, 1);
        return 4;
    }
    const id = stack.listen(@intCast(port), caller) catch {
        putHeader(reply, 1, req_id, 1);
        return 4;
    };
    putHeader(reply, 1, req_id, 0);
    writeU32(reply, 4, id);
    return 8;
}

fn acceptReply(_: *NetdCtx, st: ?*stack_mod.NetworkStack, reply: *[REQ_MAX]u8, req_id: u16, caller: u32, data: []const u8) usize {
    const stack = st orelse {
        putHeader(reply, 2, req_id, 1);
        return 4;
    };
    const conn_id = stack.accept(readU32(data, 0), caller) orelse {
        putHeader(reply, 2, req_id, 1);
        return 4;
    };
    putHeader(reply, 2, req_id, 0);
    writeU32(reply, 4, conn_id);
    return 8;
}

fn recvReply(ctx: *NetdCtx, st: ?*stack_mod.NetworkStack, reply: *[REQ_MAX]u8, req_id: u16, src: u64, caller: u32, data: []const u8) usize {
    putHeader(reply, 3, req_id, 0);
    const stack = st orelse return 4;
    const conn_id = readU32(data, 0);
    if (conn_id == CLIENT_CONN) {
        if (ctx.client_owner == null or ctx.client_owner.? != @as(u16, @truncate(src))) return 4;
        const cap_len: usize = @intCast(@min(readU32(data, 4), @as(u32, REQ_MAX - 4)));
        if (cap_len == 0) return 4;
        const cn = ctx.daemon.recvTcp(reply[4..][0..cap_len]);
        return 4 + cn;
    }
    const max_len: usize = @intCast(@min(readU32(data, 4), @as(u32, REQ_MAX - 4)));
    if (max_len == 0) return 4;
    const n = stack.recvServer(conn_id, caller, reply[4..][0..max_len]);
    return 4 + n;
}

fn sendReply(ctx: *NetdCtx, st: ?*stack_mod.NetworkStack, reply: *[REQ_MAX]u8, req_id: u16, src: u64, caller: u32, data: []const u8) usize {
    const stack = st orelse {
        putHeader(reply, 4, req_id, 1);
        return 4;
    };
    if (data.len < 4) {
        putHeader(reply, 4, req_id, 1);
        return 4;
    }
    if (readU32(data, 0) == CLIENT_CONN) {
        if (ctx.client_owner == null or ctx.client_owner.? != @as(u16, @truncate(src))) {
            putHeader(reply, 4, req_id, 1);
            return 4;
        }
        const csent = ctx.daemon.sendTcp(data[4..]) catch {
            putHeader(reply, 4, req_id, 1);
            return 4;
        };
        putHeader(reply, 4, req_id, 0);
        writeU32(reply, 4, @intCast(csent));
        return 8;
    }
    const sent = stack.sendServer(readU32(data, 0), caller, data[4..]) catch {
        putHeader(reply, 4, req_id, 1);
        return 4;
    };
    putHeader(reply, 4, req_id, 0);
    writeU32(reply, 4, @intCast(sent));
    return 8;
}

fn closeReply(ctx: *NetdCtx, st: ?*stack_mod.NetworkStack, reply: *[REQ_MAX]u8, req_id: u16, src: u64, caller: u32, data: []const u8) usize {
    const stack = st orelse {
        putHeader(reply, 5, req_id, 1);
        return 4;
    };
    if (readU32(data, 0) == CLIENT_CONN) {
        if (ctx.client_owner == null or ctx.client_owner.? != @as(u16, @truncate(src))) {
            putHeader(reply, 5, req_id, 1);
            return 4;
        }
        ctx.daemon.closeTcp();
        ctx.client_owner = null;
        putHeader(reply, 5, req_id, 0);
        return 4;
    }
    stack.closeServer(readU32(data, 0), caller) catch {
        putHeader(reply, 5, req_id, 1);
        return 4;
    };
    putHeader(reply, 5, req_id, 0);
    return 4;
}

fn broadcastReply(_: *NetdCtx, st: ?*stack_mod.NetworkStack, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    putHeader(reply, 6, req_id, 0);
    reply[4] = 0;
    const stack = st orelse return 5;
    if (data.len < 4) return 5;
    const port: u16 = @intCast(@min(readU32(data, 0), 65535));
    stack.sendUdpBroadcast(port, port, data[4..]) catch return 5;
    reply[4] = 1;
    return 5;
}

fn dhcpStatusReply(ctx: *NetdCtx, reply: *[REQ_MAX]u8, req_id: u16) usize {
    putHeader(reply, 7, req_id, 0);
    reply[4] = ctx.dhcp_outcome;
    return 5;
}

fn connectReply(ctx: *NetdCtx, st: ?*stack_mod.NetworkStack, reply: *[REQ_MAX]u8, req_id: u16, src: u64, data: []const u8) usize {
    const stack = st orelse {
        putHeader(reply, 8, req_id, 1);
        return 4;
    };
    if (data.len < 8) {
        putHeader(reply, 8, req_id, 1);
        return 4;
    }
    const src16: u16 = @truncate(src);
    if (ctx.client_owner) |owner| {
        if (owner != src16) {
            putHeader(reply, 8, req_id, 1);
            return 4;
        }
    }
    const ip: [4]u8 = data[0..4].*;
    const port: u16 = @intCast(@min(readU32(data, 4), 65535));
    stack.connectTcp(ip, port) catch {
        putHeader(reply, 8, req_id, 1);
        return 4;
    };
    ctx.client_owner = src16;
    putHeader(reply, 8, req_id, 0);
    writeU32(reply, 4, CLIENT_CONN);
    return 8;
}

fn resolveReply(ctx: *NetdCtx, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    const ip = ctx.daemon.resolveDns(data) catch {
        putHeader(reply, 9, req_id, 1);
        return 4;
    };
    putHeader(reply, 9, req_id, 0);
    @memcpy(reply[4..8], &ip);
    return 8;
}

fn dhcpEnsureReply(ctx: *NetdCtx, st: ?*stack_mod.NetworkStack, reply: *[REQ_MAX]u8, req_id: u16) usize {
    putHeader(reply, 10, req_id, 0);
    reply[4] = 0;
    const stack = st orelse return 5;
    if (!stack.dhcp_config.bound) {
        _ = ctx.daemon.startDhcp() catch false;
    }
    if (stack.dhcp_config.bound) reply[4] = 1;
    return 5;
}

fn serveLoop(ctx: *NetdCtx) void {
    var rx = lm.bulk.Reassembler{};
    var req_buf: [REQ_MAX]u8 = undefined;
    var empty_polls: usize = 0;
    while (true) {
        _ = ctx.daemon.poll();
        var frame: [48]u8 = undefined;
        const n = lm.ipcRecv(&frame);
        if (n <= 0) {
            empty_polls += 1;
            if (empty_polls >= 16) {
                empty_polls = 0;
                _ = lm.yieldCpu();
            } else {
                lm.yieldNow();
            }
            continue;
        }
        const got = frame[0..@intCast(n)];
        if (got.len == 0 or got[0] != lm.bulk.BULK_KIND) continue;
        if (rx.feed(got, &req_buf) != .complete) continue;
        const req = req_buf[0..rx.total];
        if (req.len < 7) continue;
        handleRequest(ctx, rx.msg_id, @as(u16, req[1]) | (@as(u16, req[2]) << 8), req);
    }
}

fn netdTask(arg: ?*anyopaque) void {
    const ctx: *NetdCtx = @ptrCast(@alignCast(arg.?));
    pilotPhase();
    initDaemon(ctx);
    if (lm.ipcSend(0, "NET3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    serveLoop(ctx);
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
    // Never returns: netdTask transitions into the serving loop.
    sched.run();
}
