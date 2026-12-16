// aid serving daemon (SPEC-TECH-AGENT-001 Step 4 excision).
// Phase 1 (pilot proof, retained): provider-type parsing, JSON
// escape/unescape roundtrip, tool-name roundtrip, deterministic
// mock synthesis — pure kernel/ai support modules in Ring 3.
// Phase 2 (excision): own the AiDaemon (provider clients, TLS 1.3
// transport, prompt dispatch) in Ring 3. The kernel publishes the
// build-time ProviderConfig plus both actor ids as one bulk frame
// at spawn; TCP client connections ride the netd daemon bridge
// (kinds 8/9/10 plus client-conn recv/send/close). The TLS adapter
// runs over a bridge-backed Transport. Prompt RPC: kind 1.
// This file lives at src/ root so its module path spans kernel/ and
// userland/ (relative imports into both trees stay inside the module).
const std = @import("std");
const lm = @import("libmicros");
const provider = @import("kernel/ai/provider.zig");
const tools = @import("kernel/ai/tools.zig");
const mock = @import("kernel/ai/mock.zig");
const aid_mod = @import("userland/aid/aid.zig");
const tls_stream = @import("kernel/net/tls_stream.zig");
const cap_mod = @import("kernel/cap/capability.zig");

pub fn panic(msg: []const u8, stack_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = stack_trace;
    _ = ret_addr;
    lm.exitNow();
}

const CLIENT_CONN: u32 = 0xFFFFFFFE;
const BRIDGE_MAX: usize = 16392;

const AidCtx = struct {
    rounds: usize = 0,
    daemon: aid_mod.AiDaemon = undefined,
    bridge: Bridge = .{},
    transport: BridgeTransport = .{},
    stream: BridgeStream = .{},
    stream_iface: tls_stream.StreamIface = undefined,
    adapter: *tls_stream.TcpStreamAdapter = undefined,
};

const Bridge = struct {
    netd_actor: u32 = 0,
    self_actor: u32 = 0,
    counter: u16 = 0xA1D0,
    rx: lm.bulk.Reassembler = .{},
    reply_buf: [BRIDGE_MAX]u8 = undefined,
    req_buf: [BRIDGE_MAX]u8 = undefined,

    fn call(self: *Bridge, kind: u8, data: []const u8, out: []u8) ?usize {
        if (data.len + 7 > BRIDGE_MAX) return null;
        const req_id = self.counter;
        self.counter +%= 1;
        self.req_buf[0] = kind;
        self.req_buf[1] = @truncate(self.self_actor);
        self.req_buf[2] = @truncate(self.self_actor >> 8);
        std.mem.writeInt(u32, self.req_buf[3..7], 0, .little);
        @memcpy(self.req_buf[7..][0..data.len], data);
        if (lm.sendBulk(self.netd_actor, req_id, self.req_buf[0 .. 7 + data.len]) < 0) return null;
        self.rx = lm.bulk.Reassembler{};
        var polls: usize = 0;
        while (polls < 2_000) : (polls += 1) {
            var frame: [48]u8 = undefined;
            const n = lm.ipcRecv(&frame);
            if (n <= 0) {
                if ((polls & 15) == 15) {
                    _ = lm.yieldCpu();
                } else {
                    lm.yieldNow();
                }
                continue;
            }
            const got = frame[0..@intCast(n)];
            if (got.len == 0 or got[0] != lm.bulk.BULK_KIND) continue;
            if (self.rx.feed(got, &self.reply_buf) != .complete) continue;
            const reply = self.reply_buf[0..self.rx.total];
            const done_id = self.rx.msg_id;
            self.rx = lm.bulk.Reassembler{};
            if (done_id != req_id) continue;
            if (reply.len < 4 or reply[0] != kind or reply[3] != 0) return null;
            const dn = @min(reply.len - 4, out.len);
            @memcpy(out[0..dn], reply[4..][0..dn]);
            return dn;
        }
        return null;
    }
};

const BridgeTransport = struct {
    bridge: *Bridge = undefined,
    buf: [4100]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    closed: bool = false,
    empty_fills: usize = 0,
    gave_up: bool = false,

    fn fill(self: *BridgeTransport) void {
        if (self.start < self.end or self.closed or self.gave_up) return;
        var data: [8]u8 = undefined;
        std.mem.writeInt(u32, data[0..4], CLIENT_CONN, .little);
        std.mem.writeInt(u32, data[4..8], @as(u32, @intCast(self.buf.len)), .little);
        const n = self.bridge.call(3, &data, &self.buf) orelse {
            self.gave_up = true;
            return;
        };
        self.start = 0;
        self.end = n;
        if (n == 0) {
            self.empty_fills += 1;
            if (self.empty_fills >= 50) self.gave_up = true;
        } else {
            self.empty_fills = 0;
        }
    }
};

fn transportSendAll(ctx: *anyopaque, data: []const u8) anyerror!void {
    const self: *BridgeTransport = @ptrCast(@alignCast(ctx));
    var done: usize = 0;
    while (done < data.len) {
        const chunk = @min(data.len - done, BRIDGE_MAX - 11);
        var req: [BRIDGE_MAX]u8 = undefined;
        std.mem.writeInt(u32, req[0..4], CLIENT_CONN, .little);
        @memcpy(req[4..][0..chunk], data[done..][0..chunk]);
        var out: [4]u8 = undefined;
        const n = self.bridge.call(4, req[0 .. 4 + chunk], &out) orelse return error.IoError;
        if (n != 4 or std.mem.readInt(u32, &out, .little) != chunk) return error.IoError;
        done += chunk;
    }
}

fn transportRecvSome(ctx: *anyopaque, buf: []u8) anyerror!usize {
    const self: *BridgeTransport = @ptrCast(@alignCast(ctx));
    self.fill();
    const avail = self.end - self.start;
    const n = @min(avail, buf.len);
    @memcpy(buf[0..n], self.buf[self.start..][0..n]);
    self.start += n;
    return n;
}

fn transportPending(ctx: *anyopaque) usize {
    const self: *BridgeTransport = @ptrCast(@alignCast(ctx));
    self.fill();
    return self.end - self.start;
}

fn transportPollOnce(_: *anyopaque) void {}

fn transportWaitYield(_: *anyopaque) void {
    lm.yieldNow();
}

fn transportIsEof(ctx: *anyopaque) bool {
    const self: *BridgeTransport = @ptrCast(@alignCast(ctx));
    return self.closed or self.gave_up;
}

fn transportClose(ctx: *anyopaque) void {
    const self: *BridgeTransport = @ptrCast(@alignCast(ctx));
    if (self.closed) return;
    self.closed = true;
    self.start = 0;
    self.end = 0;
    var data: [4]u8 = undefined;
    std.mem.writeInt(u32, &data, CLIENT_CONN, .little);
    var out: [4]u8 = undefined;
    _ = self.bridge.call(5, &data, &out);
}

var bridge_transport_vtable = tls_stream.Transport.VTable{
    .sendAll = transportSendAll,
    .recvSome = transportRecvSome,
    .pending = transportPending,
    .pollOnce = transportPollOnce,
    .waitYield = transportWaitYield,
    .isEof = transportIsEof,
    .close = transportClose,
};

const BridgeStream = struct {
    bridge: *Bridge = undefined,
    transport: *BridgeTransport = undefined,
    adapter: *tls_stream.TcpStreamAdapter = undefined,

    fn iface(self: *BridgeStream) tls_stream.StreamIface {
        return .{ .ptr = self, .vtable = &bridge_stream_vtable };
    }

    fn connectImpl(ctx: *anyopaque, endpoint: []const u8, port: u16) anyerror!void {
        const self: *BridgeStream = @ptrCast(@alignCast(ctx));
        var out1: [1]u8 = undefined;
        _ = self.bridge.call(10, "", &out1);
        var ip: [4]u8 = [_]u8{0} ** 4;
        const rn = self.bridge.call(9, endpoint, &ip) orelse return error.DnsFailed;
        if (rn != 4) return error.DnsFailed;
        var data: [8]u8 = undefined;
        @memcpy(data[0..4], &ip);
        std.mem.writeInt(u32, data[4..8], port, .little);
        var out: [4]u8 = undefined;
        const cn = self.bridge.call(8, &data, &out) orelse return error.ConnectFailed;
        if (cn != 4 or std.mem.readInt(u32, &out, .little) != CLIENT_CONN) return error.ConnectFailed;
        self.transport.closed = false;
        self.transport.gave_up = false;
        self.transport.empty_fills = 0;
        try self.adapter.handshake(endpoint);
    }

    fn isConnectedImpl(ctx: *anyopaque) bool {
        const self: *BridgeStream = @ptrCast(@alignCast(ctx));
        return self.adapter.connected and !self.transport.closed;
    }

    fn writeAllImpl(ctx: *anyopaque, data: []const u8) anyerror!void {
        const self: *BridgeStream = @ptrCast(@alignCast(ctx));
        return self.adapter.writeAll(data);
    }

    fn readSliceImpl(ctx: *anyopaque, buf: []u8) anyerror!usize {
        const self: *BridgeStream = @ptrCast(@alignCast(ctx));
        return self.adapter.readSlice(buf);
    }

    fn closeImpl(ctx: *anyopaque) void {
        const self: *BridgeStream = @ptrCast(@alignCast(ctx));
        self.adapter.close();
    }
};

var bridge_stream_vtable = tls_stream.StreamIface.VTable{
    .connect = BridgeStream.connectImpl,
    .isConnected = BridgeStream.isConnectedImpl,
    .writeAll = BridgeStream.writeAllImpl,
    .readSlice = BridgeStream.readSliceImpl,
    .close = BridgeStream.closeImpl,
};

fn pilotPhase() void {
    if (provider.parseProviderType("openai") != .openai) lm.exitNow();
    if (provider.parseProviderType("anthropic") != .anthropic) lm.exitNow();
    if (provider.parseProviderType("local_http") != .local_http) lm.exitNow();
    if (provider.parseProviderType("mock") != .mock) lm.exitNow();
    if (provider.parseProviderType("unknown") != .gemini) lm.exitNow();
    if (provider.parseProviderType("OPENAI") != .gemini) lm.exitNow();

    const original = "say \"hi\"\npath C:\\tmp\ttabbed";
    var esc: [128]u8 = undefined;
    const esc_len = provider.escapeJsonString(&esc, 0, original) catch lm.exitNow();
    var unesc: [128]u8 = undefined;
    const unesc_len = provider.unescapeJsonString(esc[0..esc_len], &unesc);
    if (!std.mem.eql(u8, unesc[0..unesc_len], original)) lm.exitNow();

    const all_tools = [_]tools.ToolType{
        .run_command,   .view_file,    .write_to_file,   .replace_file_content,
        .list_dir,      .grep_search,  .spawn_actor,     .grant_capability,
        .write_storage, .read_storage, .query_telemetry,
    };
    for (all_tools) |tt| {
        const name = tools.toolTypeName(tt);
        const back = tools.parseToolType(name) orelse lm.exitNow();
        if (back != tt) lm.exitNow();
    }
    if (tools.parseToolType("no_such_tool") != null) lm.exitNow();

    var resp: [512]u8 = undefined;
    const written = mock.generateResponse("status", &resp) catch lm.exitNow();
    if (written == 0) lm.exitNow();
    if (std.mem.indexOf(u8, resp[0..written], "MOCK-0001") == null) lm.exitNow();
    for (0..3) |_| lm.yieldNow();
}

fn readU16(data: []const u8, off: usize) u16 {
    if (data.len < off + 2) return 0;
    return std.mem.readInt(u16, data[off..][0..2], .little);
}

fn readU32(data: []const u8, off: usize) u32 {
    if (data.len < off + 4) return 0;
    return std.mem.readInt(u32, data[off..][0..4], .little);
}

fn parseConfig(ctx: *AidCtx, alloc: std.mem.Allocator, p: []const u8) void {
    var off: usize = 1;
    ctx.bridge.netd_actor = readU32(p, off);
    off += 4;
    ctx.bridge.self_actor = readU32(p, off);
    off += 4;
    const port = readU16(p, off);
    off += 2;
    const use_tls = off < p.len and p[off] == 1;
    off += 1;
    const name_len: usize = if (off < p.len) p[off] else 0;
    off += 1;
    if (off + name_len > p.len) lm.exitNow();
    const ptype = provider.parseProviderType(p[off .. off + name_len]);
    off += name_len;
    const endpoint = takeField(alloc, p, &off);
    const model = takeField(alloc, p, &off);
    const api_key = takeField(alloc, p, &off);
    const thinking = takeField(alloc, p, &off);
    const cfg = provider.ProviderConfig{
        .provider_type = ptype,
        .endpoint = endpoint,
        .port = port,
        .use_tls = use_tls,
        .model = model,
        .api_key = api_key,
        .thinking_level = thinking,
    };
    initDaemon(ctx, alloc, cfg);
}

fn takeField(alloc: std.mem.Allocator, p: []const u8, off: *usize) []const u8 {
    const len: usize = readU16(p, off.*);
    off.* += 2;
    if (off.* + len > p.len) lm.exitNow();
    const slice = alloc.dupe(u8, p[off.* .. off.* + len]) catch lm.exitNow();
    off.* += len;
    return slice;
}

fn initDaemon(ctx: *AidCtx, alloc: std.mem.Allocator, cfg: provider.ProviderConfig) void {
    ctx.transport.bridge = &ctx.bridge;
    ctx.adapter = alloc.create(tls_stream.TcpStreamAdapter) catch lm.exitNow();
    ctx.adapter.initTransport(.{ .ptr = &ctx.transport, .vtable = &bridge_transport_vtable });
    ctx.stream.bridge = &ctx.bridge;
    ctx.stream.transport = &ctx.transport;
    ctx.stream.adapter = ctx.adapter;
    ctx.stream_iface = ctx.stream.iface();
    const ipc_cap = cap_mod.Capability{
        .cap_type = .ipc_ring,
        .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE,
        .object_id = 1,
        .data_addr = 0,
        .data_size = 0,
    };
    ctx.daemon = aid_mod.AiDaemon.init(alloc, cfg, &ctx.stream_iface, ipc_cap);
}

/// Block (cooperatively) until the kernel publishes the spawn
/// config bulk frame, then initialize the daemon from it.
fn awaitConfig(ctx: *AidCtx, alloc: std.mem.Allocator) void {
    var rx = lm.bulk.Reassembler{};
    var buf: [BRIDGE_MAX]u8 = undefined;
    var polls: usize = 0;
    while (polls < 1_000_000) : (polls += 1) {
        var frame: [48]u8 = undefined;
        const n = lm.ipcRecv(&frame);
        if (n <= 0) {
            lm.yieldNow();
            continue;
        }
        const got = frame[0..@intCast(n)];
        if (got.len == 0 or got[0] != lm.bulk.BULK_KIND) continue;
        if (rx.feed(got, &buf) != .complete) continue;
        const msg = buf[0..rx.total];
        if (msg.len == 0 or msg[0] != 'C') continue;
        parseConfig(ctx, alloc, msg);
        return;
    }
    lm.exitNow();
}

fn serveLoop(ctx: *AidCtx) void {
    var rx = lm.bulk.Reassembler{};
    var req_buf: [BRIDGE_MAX]u8 = undefined;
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
        if (req.len < 3 or req[0] != 1) continue;
        const src: u64 = @as(u16, req[1]) | (@as(u16, req[2]) << 8);
        var reply: [BRIDGE_MAX]u8 = undefined;
        const written = ctx.daemon.dispatchPrompt(req[3..], reply[4..]);
        reply[0] = 1;
        reply[1] = @truncate(rx.msg_id);
        reply[2] = @truncate(rx.msg_id >> 8);
        reply[3] = 0;
        _ = lm.sendBulk(src, rx.msg_id, reply[0 .. 4 + written]);
    }
}

fn aidTask(arg: ?*anyopaque) void {
    const ctx: *AidCtx = @ptrCast(@alignCast(arg.?));
    pilotPhase();
    awaitConfig(ctx, lm.makeAllocator());
    if (lm.ipcSend(0, "AID3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    serveLoop(ctx);
}

fn heartbeatTask(arg: ?*anyopaque) void {
    const ctx: *AidCtx = @ptrCast(@alignCast(arg.?));
    for (0..3) |_| {
        ctx.rounds += 1;
        lm.yieldNow();
    }
}

export fn micros_main() callconv(.c) void {
    lm.initRuntime();
    const ctx = lm.makeAllocator().create(AidCtx) catch lm.exitNow();
    ctx.rounds = 0;
    const sched = lm.makeAllocator().create(lm.Scheduler) catch lm.exitNow();
    sched.count = 0;
    sched.saved_rsp = 0;
    sched.addTask(lm.makeAllocator(), aidTask, ctx) catch lm.exitNow();
    sched.addTask(lm.makeAllocator(), heartbeatTask, ctx) catch lm.exitNow();
    // Never returns: aidTask transitions into the serving loop.
    sched.run();
}
