// storaged serving daemon (SPEC-TECH-AGENT-001 Step 4 excision).
// Phase 1 (pilot proof, retained): BLAKE3 addressing, hex roundtrip,
// chunk header and sector accounting, manifest validation including
// rejection — all pure chunk.zig logic in Ring 3.
// Phase 2 (excision): own the runtime StorageDaemon (CAS engine +
// block cache) in Ring 3 over a BlockDevice shim backed by the
// cap-gated dev_read/dev_write syscalls, then serve bulk-RPC forever.
// Request payload: [kind u8][src_actor u16 LE][data...] (bulk chunks,
// msg_id = req_id); reply: [kind u8][req_id u16 LE][status u8][data...].
// Kinds: 1 cas_store (data -> hex64), 2 cas_load (hex64 -> data,
// capped at 4096 bytes), 3 read_sector (lba u32 -> 512B),
// 4 write_sector (lba u32 + 512B -> status).
// This file lives at src/ root so its module path spans kernel/ and
// userland/ (relative imports into both trees stay inside the module).
const std = @import("std");
const lm = @import("libmicros");
const chunk = @import("kernel/storage/chunk.zig");
const storaged_mod = @import("userland/storaged/storaged.zig");
const block_mod = @import("kernel/drivers/block.zig");
const cap_mod = @import("kernel/cap/capability.zig");

pub fn panic(msg: []const u8, stack_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = stack_trace;
    _ = ret_addr;
    lm.exitNow();
}

const StoragedCtx = struct {
    rounds: usize = 0,
    daemon: storaged_mod.StorageDaemon = undefined,
    shim_dev: block_mod.BlockDevice = undefined,
};

var shim_vtable = block_mod.BlockDevice.VTable{
    .readSector = shimReadOne,
    .writeSector = shimWriteOne,
    .readSectors = shimReadMany,
    .writeSectors = shimWriteMany,
    .flush = shimFlush,
};

fn shimReadOne(ctx: *anyopaque, lba: u64, buf: *[block_mod.SECTOR_SIZE]u8) anyerror!void {
    _ = ctx;
    if (lm.devRead(lba, buf) != 1) return error.IoError;
}

fn shimWriteOne(ctx: *anyopaque, lba: u64, buf: *const [block_mod.SECTOR_SIZE]u8) anyerror!void {
    _ = ctx;
    if (lm.devWrite(lba, buf) != 1) return error.IoError;
}

fn shimReadMany(ctx: *anyopaque, lba: u64, count: usize, buf: []u8) anyerror!void {
    _ = ctx;
    var done: usize = 0;
    while (done < count) {
        const n: usize = @min(count - done, 8);
        if (lm.devRead(lba + done, buf[done * 512 ..][0 .. n * 512]) != @as(i64, @intCast(n))) return error.IoError;
        done += n;
    }
}

fn shimWriteMany(ctx: *anyopaque, lba: u64, count: usize, buf: []const u8) anyerror!void {
    _ = ctx;
    var done: usize = 0;
    while (done < count) {
        const n: usize = @min(count - done, 8);
        if (lm.devWrite(lba + done, buf[done * 512 ..][0 .. n * 512]) != @as(i64, @intCast(n))) return error.IoError;
        done += n;
    }
}

fn shimFlush(ctx: *anyopaque) anyerror!void {
    _ = ctx;
}

fn pilotPhase() void {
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

fn initDaemon(ctx: *StoragedCtx) void {
    const total = lm.devSectors();
    if (total <= 0) lm.exitNow();
    ctx.shim_dev = .{
        .ptr = @ptrCast(&ctx.shim_dev),
        .vtable = &shim_vtable,
        .total_sectors = @intCast(total),
    };
    const storage_cap = cap_mod.Capability{
        .cap_type = .storage_device,
        .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE,
        .object_id = 5,
        .data_addr = 0,
        .data_size = 0,
    };
    const irq_cap = cap_mod.Capability{
        .cap_type = .irq_endpoint,
        .rights = cap_mod.Rights.WRITE,
        .object_id = 14,
        .data_addr = 0,
        .data_size = 0,
    };
    ctx.daemon = storaged_mod.StorageDaemon.init(
        lm.makeAllocator(),
        &ctx.shim_dev,
        storage_cap,
        irq_cap,
    ) catch lm.exitNow();
}

const REQ_MAX: usize = 4104;

fn putHeader(reply: *[REQ_MAX]u8, kind: u8, req_id: u16, status: u8) void {
    reply[0] = kind;
    reply[1] = @truncate(req_id);
    reply[2] = @truncate(req_id >> 8);
    reply[3] = status;
}

fn handleRequest(ctx: *StoragedCtx, req_id: u16, src: u64, req: []const u8) void {
    var reply: [REQ_MAX]u8 = undefined;
    const kind = req[0];
    const data = req[3..];
    var reply_len: usize = 4;
    switch (kind) {
        1 => reply_len = casStoreReply(ctx, &reply, req_id, data),
        2 => reply_len = casLoadReply(ctx, &reply, req_id, data),
        3 => reply_len = readSectorReply(ctx, &reply, req_id, data),
        4 => reply_len = writeSectorReply(ctx, &reply, req_id, data),
        5 => reply_len = catalogRootReply(ctx, &reply, req_id, data),
        else => putHeader(&reply, kind, req_id, 1),
    }
    _ = lm.sendBulk(src, req_id, reply[0..reply_len]);
}

fn catalogRootReply(ctx: *StoragedCtx, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    if (data.len != 32) {
        putHeader(reply, 5, req_id, 1);
        return 4;
    }
    const hash: [32]u8 = data[0..32].*;
    ctx.daemon.setCatalogRootHash(&hash) catch {
        putHeader(reply, 5, req_id, 1);
        return 4;
    };
    putHeader(reply, 5, req_id, 0);
    return 4;
}

fn casStoreReply(ctx: *StoragedCtx, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    var hex_buf: [64]u8 = undefined;
    ctx.daemon.casStore(data, &hex_buf) catch {
        putHeader(reply, 1, req_id, 1);
        return 4;
    };
    putHeader(reply, 1, req_id, 0);
    @memcpy(reply[4..68], &hex_buf);
    return 68;
}

fn casLoadReply(ctx: *StoragedCtx, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    if (data.len != 64) {
        putHeader(reply, 2, req_id, 1);
        return 4;
    }
    const n = ctx.daemon.casLoad(data, reply[4..]) catch {
        putHeader(reply, 2, req_id, 1);
        return 4;
    };
    putHeader(reply, 2, req_id, 0);
    return 4 + n;
}

fn readSectorReply(ctx: *StoragedCtx, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    if (data.len < 4) {
        putHeader(reply, 3, req_id, 1);
        return 4;
    }
    const lba = std.mem.readInt(u32, data[0..4], .little);
    var sector: [512]u8 = undefined;
    ctx.daemon.readSector(lba, &sector) catch {
        putHeader(reply, 3, req_id, 1);
        return 4;
    };
    putHeader(reply, 3, req_id, 0);
    @memcpy(reply[4..516], &sector);
    return 516;
}

fn writeSectorReply(ctx: *StoragedCtx, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    putHeader(reply, 4, req_id, 0);
    if (data.len < 4 + 512) {
        putHeader(reply, 4, req_id, 1);
        return 4;
    }
    const lba = std.mem.readInt(u32, data[0..4], .little);
    const sector: *const [512]u8 = @ptrCast(data[4..516].ptr);
    ctx.daemon.writeSector(lba, sector) catch {
        putHeader(reply, 4, req_id, 1);
        return 4;
    };
    return 4;
}

fn serveLoop(ctx: *StoragedCtx) void {
    var rx = lm.bulk.Reassembler{};
    var req_buf: [REQ_MAX]u8 = undefined;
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

fn storagedTask(arg: ?*anyopaque) void {
    const ctx: *StoragedCtx = @ptrCast(@alignCast(arg.?));
    pilotPhase();
    initDaemon(ctx);
    if (lm.ipcSend(0, "STO3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    serveLoop(ctx);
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
    // Never returns: storagedTask transitions into the serving loop.
    sched.run();
}
