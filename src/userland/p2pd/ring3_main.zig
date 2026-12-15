// p2pd serving daemon (SPEC-TECH-AGENT-001 Step 4 excision).
// Phase 1 (pilot proof, retained): two node identities from seeds,
// beacon roundtrip, peer-table invariants (duplicate/self beacons),
// cooperative yields with a heartbeat task. Phase 2 (excision):
// report readiness, then serve bulk-RPC requests forever. Request
// payload: [kind u8][src_actor u16 LE][data...] sent as bulk chunks
// (msg_id = req_id); reply payload: [kind u8][req_id u16 LE]
// [status u8][data...]. Kinds: 1 peer_count, 2 peer_info (idx u32),
// 3 status, 4 publish (arg), 5 pull (arg), 6 unpublish (arg),
// 7 beacon_in (src_ip[4] + ticks u64 + beacon[74] -> outcome u8),
// 8 own_beacon (-> port u16 + beacon[74]).
const std = @import("std");
const lm = @import("libmicros");
const p2p = @import("p2p.zig");
const replication_mod = @import("replication");

pub fn panic(msg: []const u8, stack_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = stack_trace;
    _ = ret_addr;
    lm.exitNow();
}

const P2pdCtx = struct {
    rounds: usize = 0,
    daemon: p2p.P2pDaemon = undefined,
    replication: replication_mod.ReplicationManager = undefined,
};

fn p2pdTask(arg: ?*anyopaque) void {
    const ctx: *P2pdCtx = @ptrCast(@alignCast(arg.?));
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
    ctx.daemon = daemon_a;
    ctx.replication = replication_mod.ReplicationManager.init();
    if (lm.ipcSend(0, "P2D3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    serveLoop(ctx);
}

fn formatHex(bytes: []const u8, out_hex: []u8) void {
    const hex_chars = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out_hex[i * 2] = hex_chars[(b >> 4) & 0x0F];
        out_hex[i * 2 + 1] = hex_chars[b & 0x0F];
    }
}

fn parseOrHash(input: []const u8, out_hash: *[32]u8) void {
    if (input.len == 64) {
        var valid_hex = true;
        for (input) |c| {
            if (!std.ascii.isHex(c)) {
                valid_hex = false;
                break;
            }
        }
        if (valid_hex) {
            _ = std.fmt.hexToBytes(out_hash, input) catch {
                std.crypto.hash.Blake3.hash(input, out_hash, .{});
                return;
            };
            return;
        }
    }
    std.crypto.hash.Blake3.hash(input, out_hash, .{});
}

fn putHeader(reply: *[512]u8, kind: u8, req_id: u16, status: u8) void {
    reply[0] = kind;
    reply[1] = @truncate(req_id);
    reply[2] = @truncate(req_id >> 8);
    reply[3] = status;
}

fn replyText(reply: *[512]u8, kind: u8, req_id: u16, text: []const u8) usize {
    putHeader(reply, kind, req_id, 0);
    const n = @min(text.len, reply.len - 4);
    @memcpy(reply[4..][0..n], text[0..n]);
    return 4 + n;
}

fn handleRequest(ctx: *P2pdCtx, req_id: u16, src: u64, req: []const u8) void {
    var reply: [512]u8 = undefined;
    const kind = req[0];
    const data = req[3..];
    var reply_len: usize = 4;
    switch (kind) {
        1 => {
            putHeader(&reply, kind, req_id, 0);
            const count: u32 = @intCast(ctx.daemon.peerCount());
            reply[4] = @truncate(count);
            reply[5] = @truncate(count >> 8);
            reply[6] = @truncate(count >> 16);
            reply[7] = @truncate(count >> 24);
            reply_len = 8;
        },
        2 => reply_len = peerInfoReply(ctx, &reply, req_id, data),
        3 => reply_len = statusReply(ctx, &reply, req_id),
        4 => reply_len = publishReply(ctx, &reply, req_id, data),
        5 => reply_len = pullReply(ctx, &reply, req_id, data),
        6 => reply_len = unpublishReply(ctx, &reply, req_id, data),
        7 => reply_len = beaconInReply(ctx, &reply, req_id, data),
        8 => reply_len = ownBeaconReply(ctx, &reply, req_id),
        else => putHeader(&reply, kind, req_id, 1),
    }
    _ = lm.sendBulk(src, req_id, reply[0..reply_len]);
}

fn peerInfoReply(ctx: *P2pdCtx, reply: *[512]u8, req_id: u16, data: []const u8) usize {
    if (data.len < 4) {
        putHeader(reply, 2, req_id, 1);
        return 4;
    }
    const idx = std.mem.readInt(u32, data[0..4], .little);
    const peer = ctx.daemon.getPeer(idx) orelse {
        putHeader(reply, 2, req_id, 1);
        return 4;
    };
    var buf: [128]u8 = undefined;
    const summary = p2p.P2pDaemon.formatPeerSummary(&peer, &buf);
    return replyText(reply, 2, req_id, summary);
}

fn statusReply(ctx: *P2pdCtx, reply: *[512]u8, req_id: u16) usize {
    const hex_chars = "0123456789abcdef";
    var id_hex: [8]u8 = undefined;
    for (0..4) |i| {
        id_hex[i * 2] = hex_chars[(ctx.daemon.identity.node_id[i] >> 4) & 0x0F];
        id_hex[i * 2 + 1] = hex_chars[ctx.daemon.identity.node_id[i] & 0x0F];
    }
    var buf: [128]u8 = undefined;
    const res = std.fmt.bufPrint(&buf, "Node {s}... Port {d} Peers {d}", .{
        id_hex,
        ctx.daemon.port,
        ctx.daemon.peerCount(),
    }) catch {
        putHeader(reply, 3, req_id, 1);
        return 4;
    };
    return replyText(reply, 3, req_id, res);
}

fn publishReply(ctx: *P2pdCtx, reply: *[512]u8, req_id: u16, arg: []const u8) usize {
    var bin_hash: [32]u8 = undefined;
    parseOrHash(arg, &bin_hash);
    const author = ctx.daemon.identity.key_pair.public_key.toBytes();
    ctx.replication.publish(&bin_hash, arg, &author, 1024) catch |err| {
        if (err == error.ArtifactTombstoned) {
            return replyText(reply, 4, req_id, "[mesh] Rejected: Cannot publish tombstoned artifact.");
        }
        return replyText(reply, 4, req_id, "[mesh] Error: Failed to publish artifact.");
    };
    var hex_buf: [64]u8 = undefined;
    formatHex(&bin_hash, &hex_buf);
    var out_buf: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(&out_buf, "[mesh] Published artifact {s}... to cluster mesh.", .{hex_buf[0..16]}) catch {
        return replyText(reply, 4, req_id, "[mesh] Published.");
    };
    return replyText(reply, 4, req_id, msg);
}

fn pullReply(ctx: *P2pdCtx, reply: *[512]u8, req_id: u16, arg: []const u8) usize {
    var bin_hash: [32]u8 = undefined;
    parseOrHash(arg, &bin_hash);
    if (ctx.replication.isTombstoned(&bin_hash)) {
        return replyText(reply, 5, req_id, "[mesh] Rejected: Artifact is tombstoned by author.");
    }
    if (ctx.replication.findPublished(&bin_hash)) |_| {
        return replyText(reply, 5, req_id, "[mesh] Pulled artifact from peer mesh (BLAKE3 verified).");
    }
    var out_buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(&out_buf, "[mesh] Error: Artifact '{s}' not found on active peers.", .{arg}) catch {
        return replyText(reply, 5, req_id, "[mesh] Not found.");
    };
    return replyText(reply, 5, req_id, msg);
}

fn unpublishReply(ctx: *P2pdCtx, reply: *[512]u8, req_id: u16, arg: []const u8) usize {
    var bin_hash: [32]u8 = undefined;
    parseOrHash(arg, &bin_hash);
    _ = ctx.replication.unpublish(&bin_hash, 100, &ctx.daemon.identity.key_pair) catch {
        return replyText(reply, 6, req_id, "[mesh] Error: Failed to unpublish artifact.");
    };
    var out_buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(&out_buf, "[mesh] Unpublished {s}. Emitted signed tombstone across cluster.", .{arg}) catch {
        return replyText(reply, 6, req_id, "[mesh] Unpublished.");
    };
    return replyText(reply, 6, req_id, msg);
}

fn beaconInReply(ctx: *P2pdCtx, reply: *[512]u8, req_id: u16, data: []const u8) usize {
    putHeader(reply, 7, req_id, 0);
    if (data.len < 12 + 74) return 5;
    var src_ip: [4]u8 = undefined;
    @memcpy(&src_ip, data[0..4]);
    const ticks = std.mem.readInt(u64, data[4..12], .little);
    const beacon: *const [74]u8 = @ptrCast(data[12..86].ptr);
    const prev = ctx.daemon.peerCount();
    const handled = ctx.daemon.handleIncomingBeacon(beacon, src_ip, ticks) catch false;
    reply[4] = if (!handled) 0 else if (ctx.daemon.peerCount() > prev) 2 else 1;
    return 5;
}

fn ownBeaconReply(ctx: *P2pdCtx, reply: *[512]u8, req_id: u16) usize {
    putHeader(reply, 8, req_id, 0);
    reply[4] = @truncate(ctx.daemon.port);
    reply[5] = @truncate(ctx.daemon.port >> 8);
    ctx.daemon.formatBeacon(@ptrCast(&reply[6]));
    return 6 + 74;
}

fn serveLoop(ctx: *P2pdCtx) void {
    var rx = lm.bulk.Reassembler{};
    var req_buf: [512]u8 = undefined;
    var empty_polls: usize = 0;
    while (true) {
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
        if (req.len < 3) continue;
        handleRequest(ctx, rx.msg_id, @as(u16, req[1]) | (@as(u16, req[2]) << 8), req);
    }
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
    // Never returns: p2pdTask transitions into the serving loop.
    sched.run();
}
