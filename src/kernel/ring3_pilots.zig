// Ring-3 pilot actors: embedded daemon-proof ELFs spawned at boot and
// supervised to contained completion (SPEC-TECH-AGENT-001 Step 4).
// Each pilot proves one subsystem's pure logic in Ring 3 on libmicros.
// The boot sentinel in main.zig requires every pilot's final yield
// syscall plus its contained termination.
const std = @import("std");
const serial = @import("serial.zig");
const actor_lifecycle = @import("actor_lifecycle.zig");
const actor_mod = @import("actor.zig");
const syscall = @import("arch/x86_64/syscall.zig");
const bulk = @import("../libmicros/bulk.zig");
const provider_mod = @import("ai/provider.zig");
const elf_loader = @import("elf_loader.zig");
const window_abi_mod = @import("compositor/window_abi.zig");
const boot_info_mod = @import("boot_info.zig");
const ipc_ring = @import("ipc/ring.zig");

const pkgd_ring3_elf = @embedFile("pkgd_ring3_elf");
const p2pd_ring3_elf = @embedFile("p2pd_ring3_elf");
const storaged_ring3_elf = @embedFile("storaged_ring3_elf");
const netd_ring3_elf = @embedFile("netd_ring3_elf");
const aid_ring3_elf = @embedFile("aid_ring3_elf");
const gopd_ring3_elf = @embedFile("gopd_ring3_elf");

var pkgd_id: ?u32 = null;
var p2pd_id: ?u32 = null;
var storaged_id: ?u32 = null;
var netd_id: ?u32 = null;
var aid_id: ?u32 = null;
var gopd_id: ?u32 = null;
var pkgd_ready: bool = false;
var p2pd_ready: bool = false;
var storaged_ready: bool = false;
var netd_ready: bool = false;
var aid_ready: bool = false;
var gopd_ready: bool = false;
var bulk_done: bool = false;
var bulk_rx = bulk.Reassembler{};
var bulk_buf: [512]u8 = undefined;

fn actorDone(id: ?u32) bool {
    const aid = id orelse return false;
    // Termination clears the registry slot and frees the Actor, so a
    // missing slot after a successful spawn means the actor finished
    // (contained exit). A live slot in faulted state also counts.
    const reg = actor_mod.active_registry orelse return false;
    const act = reg.get(aid) orelse return true;
    defer act.release();
    return act.state == .faulted or act.state == .terminated;
}

pub fn pkgdActorId() ?u32 {
    return pkgd_id;
}

pub fn pkgdReady() bool {
    return pkgd_ready;
}

pub fn bulkDone() bool {
    return bulk_done;
}

fn pkgdDone() bool {
    // pkgd is a long-lived serving daemon after its pilot proof: done
    // means it reported readiness and is still registered alive.
    if (!pkgd_ready) return false;
    const aid = pkgd_id orelse return false;
    const reg = actor_mod.active_registry orelse return false;
    const act = reg.get(aid) orelse return false;
    defer act.release();
    return true;
}

fn p2pdDone() bool {
    if (!p2pd_ready) return false;
    const aid = p2pd_id orelse return false;
    const reg = actor_mod.active_registry orelse return false;
    const act = reg.get(aid) orelse return false;
    defer act.release();
    return true;
}

pub fn p2pdReady() bool {
    return p2pd_ready;
}

pub fn storagedReady() bool {
    return storaged_ready;
}

pub fn netdReady() bool {
    return netd_ready;
}

pub fn aidReady() bool {
    return aid_ready;
}

pub fn gopdReady() bool {
    return gopd_ready;
}

/// Hook for complete bulk messages arriving at the genesis inbox
/// (e.g. netd UDP beacon forwards). Set once by kernel main.
pub var bulk_hook: ?*const fn (payload: []const u8) void = null;

pub fn setBulkHook(hook: ?*const fn (payload: []const u8) void) void {
    bulk_hook = hook;
}

fn gopdDone() bool {
    // gopd is a long-lived serving daemon after its pilot proof:
    // done means it reported readiness and is still registered alive.
    if (!gopd_ready) return false;
    const aid = gopd_id orelse return false;
    const reg = actor_mod.active_registry orelse return false;
    const act = reg.get(aid) orelse return false;
    defer act.release();
    return true;
}

fn aidDone() bool {
    // aid is a long-lived serving daemon after its pilot proof:
    // done means it reported readiness and is still registered alive.
    if (!aid_ready) return false;
    const aid = aid_id orelse return false;
    const reg = actor_mod.active_registry orelse return false;
    const act = reg.get(aid) orelse return false;
    defer act.release();
    return true;
}

fn netdDone() bool {
    // netd is a long-lived serving daemon after its pilot proof:
    // done means it reported readiness and is still registered alive.
    if (!netd_ready) return false;
    const aid = netd_id orelse return false;
    const reg = actor_mod.active_registry orelse return false;
    const act = reg.get(aid) orelse return false;
    defer act.release();
    return true;
}

fn storagedDone() bool {
    // storaged is a long-lived serving daemon after its pilot proof:
    // done means it reported readiness and is still registered alive.
    if (!storaged_ready) return false;
    const aid = storaged_id orelse return false;
    const reg = actor_mod.active_registry orelse return false;
    const act = reg.get(aid) orelse return false;
    defer act.release();
    return true;
}

pub fn allDone() bool {
    return pkgdDone() and p2pdDone() and storagedDone() and netdDone() and aidDone() and gopdDone();
}

fn spawnPilot(name: []const u8, elf: []const u8, alloc: std.mem.Allocator) ?u32 {
    const pid = actor_lifecycle.spawnRing3Actor(alloc, name, elf) catch |err| {
        serial.writeString("[kernel] Ring-3 pilot spawn failed: ");
        serial.writeString(name);
        serial.writeString(": ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return null;
    };
    serial.writeString("[kernel] Ring-3 ");
    serial.writeString(name);
    serial.writeString(" actor spawned id=");
    serial.writeDec(pid);
    serial.writeString("\n");
    return pid;
}

fn spawnGopdPilot(name: []const u8, elf: []const u8, alloc: std.mem.Allocator) ?u32 {
    const fb = window_abi_mod.getStoredFbInfo();
    const pid = if (fb) |info| blk: {
        break :blk actor_lifecycle.spawnRing3GopdActor(alloc, name, elf, info.base_addr, info.size_bytes) catch |err| {
            serial.writeString("[kernel] Ring-3 pilot spawn failed: ");
            serial.writeString(name);
            serial.writeString(": ");
            serial.writeString(@errorName(err));
            serial.writeString("\n");
            return null;
        };
    } else actor_lifecycle.spawnRing3Actor(alloc, name, elf) catch |err| {
        serial.writeString("[kernel] Ring-3 pilot spawn failed: ");
        serial.writeString(name);
        serial.writeString(": ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return null;
    };
    serial.writeString("[kernel] Ring-3 ");
    serial.writeString(name);
    serial.writeString(" actor spawned id=");
    serial.writeDec(pid);
    serial.writeString("\n");
    return pid;
}

fn spawnNetdPilot(name: []const u8, elf: []const u8, alloc: std.mem.Allocator) ?u32 {
    const pid = actor_lifecycle.spawnRing3NetdActor(alloc, name, elf) catch |err| {
        serial.writeString("[kernel] Ring-3 pilot spawn failed: ");
        serial.writeString(name);
        serial.writeString(": ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return null;
    };
    serial.writeString("[kernel] Ring-3 ");
    serial.writeString(name);
    serial.writeString(" actor spawned id=");
    serial.writeDec(pid);
    serial.writeString("\n");
    return pid;
}

fn spawnStoragedPilot(name: []const u8, elf: []const u8, alloc: std.mem.Allocator) ?u32 {
    const pid = actor_lifecycle.spawnRing3StoragedActor(alloc, name, elf) catch |err| {
        serial.writeString("[kernel] Ring-3 pilot spawn failed: ");
        serial.writeString(name);
        serial.writeString(": ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return null;
    };
    serial.writeString("[kernel] Ring-3 ");
    serial.writeString(name);
    serial.writeString(" actor spawned id=");
    serial.writeDec(pid);
    serial.writeString("\n");
    return pid;
}

pub fn spawnProofActor(alloc: std.mem.Allocator) bool {
    // endbr64; mov eax,14; syscall (yield 1); mov eax,1; syscall
    // (actor_count); cmpq $1,%rax; jge ok; ud2 (fail: return clobbered);
    // ok: push %rax; pop %rcx (exercise user stack); mov eax,14;
    // syscall (yield 2); ud2 (contained by supervisor trap).
    const code = [_]u8{ 0xF3, 0x0F, 0x1E, 0xFA, 0xB8, 0x0E, 0, 0, 0, 0x0F, 0x05, 0xB8, 0x01, 0, 0, 0, 0x0F, 0x05, 0x48, 0x83, 0xF8, 0x01, 0x7D, 0x02, 0x0F, 0x0B, 0x50, 0x59, 0xB8, 0x0E, 0, 0, 0, 0x0F, 0x05, 0x0F, 0x0B };
    var elf_buf: [4096]u8 = undefined;
    // Load address sits far above the UEFI identity RAM window: mapping
    // over a cloned supervisor leaf is rejected as a collision.
    const elf = elf_loader.buildMinimalElf(&elf_buf, &code, 0x0000_6000_0000_0000) catch return false;
    const id = actor_lifecycle.spawnRing3Actor(alloc, "ring3proof", elf) catch |err| {
        serial.writeString("[kernel] Ring-3 proof spawn failed: ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return false;
    };
    serial.writeString("[kernel] Ring-3 ELF actor spawned id=");
    serial.writeDec(id);
    serial.writeString("\n");
    return true;
}

/// Spawn every pilot in boot order, stopping at the first failure so
/// the sentinel can never fire on a partial set.
pub fn spawnAll(alloc: std.mem.Allocator) void {
    const reg = actor_mod.active_registry orelse return;
    const bridge_actor = reg.spawn(alloc, 0, "bridge", 16, 0) catch return;
    ipc_ring.bridge_actor_id = bridge_actor.id;
    pkgd_id = spawnPilot("pkgd-ring3", pkgd_ring3_elf, alloc);
    if (pkgd_id == null) return;
    ipc_ring.pkgd_daemon_id = pkgd_id;
    p2pd_id = spawnPilot("p2pd-ring3", p2pd_ring3_elf, alloc);
    if (p2pd_id == null) return;
    ipc_ring.p2pd_daemon_id = p2pd_id;
    storaged_id = spawnStoragedPilot("storaged-ring3", storaged_ring3_elf, alloc);
    if (storaged_id == null) return;
    ipc_ring.storaged_daemon_id = storaged_id;
    netd_id = spawnNetdPilot("netd-ring3", netd_ring3_elf, alloc);
    if (netd_id == null) return;
    ipc_ring.netd_daemon_id = netd_id;
    aid_id = spawnPilot("aid-ring3", aid_ring3_elf, alloc);
    if (aid_id == null) return;
    ipc_ring.aid_daemon_id = aid_id;
    gopd_id = spawnGopdPilot("gopd-ring3", gopd_ring3_elf, alloc);
    if (gopd_id == null) return;
    ipc_ring.gopd_daemon_id = gopd_id;
}

/// Returns true when the completed bulk frame was consumed by the
/// registered hook (netd beacon forwards tagged 'B').
fn handleBulkComplete() bool {
    if (bulk_rx.total == 0 or bulk_buf[0] != 'B') return false;
    const hook = bulk_hook orelse return false;
    hook(bulk_buf[0..bulk_rx.total]);
    return true;
}

var aid_cfg_buf: [4104]u8 = undefined;

/// Publish the build-time provider config (plus netd/aid actor ids)
/// to the freshly spawned aid daemon as one bulk frame. Called by
/// kernel main right after spawnAll.
pub fn sendAidConfig(cfg: *const provider_mod.ProviderConfig) void {
    const aid = aid_id orelse return;
    const netd = netd_id orelse return;
    var off: usize = 0;
    aid_cfg_buf[off] = 'C';
    off += 1;
    off = putU32(off, netd);
    off = putU32(off, aid);
    off = putU16(off, cfg.port);
    aid_cfg_buf[off] = if (cfg.use_tls) 1 else 0;
    off += 1;
    const ptype_name = @tagName(cfg.provider_type);
    aid_cfg_buf[off] = @intCast(ptype_name.len);
    off += 1;
    @memcpy(aid_cfg_buf[off..][0..ptype_name.len], ptype_name);
    off += ptype_name.len;
    off = putField(off, cfg.endpoint);
    off = putField(off, cfg.model);
    off = putField(off, cfg.api_key);
    off = putField(off, cfg.thinking_level);
    sendBulkFrame(aid, 0xA1D0, aid_cfg_buf[0..off]);
}

/// Publish boot framebuffer geometry to the Ring-3 gopd daemon
/// (scanout already mapped at GOP_USER_VA by the spawn path).
pub fn sendGopConfig(info: boot_info_mod.FramebufferInfo) void {
    const gid = gopd_id orelse return;
    var buf: [17]u8 = undefined;
    buf[0] = 'C';
    std.mem.writeInt(u32, buf[1..5], info.width, .little);
    std.mem.writeInt(u32, buf[5..9], info.height, .little);
    std.mem.writeInt(u32, buf[9..13], info.stride, .little);
    std.mem.writeInt(u32, buf[13..17], @intFromEnum(info.format), .little);
    sendBulkFrame(gid, 0x60D0, &buf);
}

fn putU16(off: usize, v: u16) usize {
    std.mem.writeInt(u16, aid_cfg_buf[off..][0..2], v, .little);
    return off + 2;
}

fn putU32(off: usize, v: u32) usize {
    std.mem.writeInt(u32, aid_cfg_buf[off..][0..4], v, .little);
    return off + 4;
}

fn putField(off: usize, data: []const u8) usize {
    const n = @min(data.len, 65535);
    const next = putU16(off, @intCast(n));
    @memcpy(aid_cfg_buf[next..][0..n], data[0..n]);
    return next + n;
}

fn sendBulkFrame(dest: u32, msg_id: u16, payload: []const u8) void {
    var offset: usize = 0;
    while (offset < payload.len) {
        const end = @min(offset + bulk.CHUNK_DATA_MAX, payload.len);
        var frame: [bulk.FRAME_PAYLOAD_MAX]u8 = undefined;
        const flen = bulk.encodeChunk(
            &frame,
            msg_id,
            @intCast(offset),
            @intCast(payload.len),
            payload[offset..end],
        );
        if (!ipc_ring.sendToActor(dest, frame[0..flen])) return;
        offset = end;
    }
}

/// Drain the genesis supervisor inbox (bounded per call for WCET).
pub fn drainGenesisIpc() void {
    var frame: syscall.ipc_mod.MessageFrame = undefined;
    var drained: usize = 0;
    while (drained < 8 and syscall.popActorIpc(actor_mod.GENESIS_ACTOR_ID, &frame)) {
        drained += 1;
        const n: usize = @min(frame.payload_len, frame.payload.len);
        const payload = frame.payload[0..n];
        if (n > 0 and payload[0] == bulk.BULK_KIND) {
            if (bulk_rx.feed(payload, &bulk_buf) == .complete) {
                if (handleBulkComplete()) continue;
                bulk_done = true;
                serial.writeString("[kernel] IPC bulk genesis: ");
                serial.writeDec(bulk_rx.total);
                serial.writeString(" bytes id=");
                serial.writeHex(bulk_rx.msg_id);
                serial.writeString("\n");
            }
            continue;
        }
        if (std.mem.eql(u8, payload, "PKD3IPC!")) pkgd_ready = true;
        if (std.mem.eql(u8, payload, "P2D3IPC!")) p2pd_ready = true;
        if (std.mem.eql(u8, payload, "STO3IPC!")) storaged_ready = true;
        if (std.mem.eql(u8, payload, "NET3IPC!")) netd_ready = true;
        if (std.mem.eql(u8, payload, "AID3IPC!")) aid_ready = true;
        if (std.mem.eql(u8, payload, "GOP3IPC!")) gopd_ready = true;
        serial.writeString("[kernel] IPC genesis inbox: ");
        serial.writeString(payload);
        serial.writeString("\n");
    }
}
