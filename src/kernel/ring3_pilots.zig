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

pub fn allDone() bool {
    return actorDone(pkgd_id) and actorDone(p2pd_id) and
        actorDone(storaged_id) and actorDone(netd_id) and
        actorDone(aid_id) and actorDone(gopd_id);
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

/// Spawn every pilot in boot order, stopping at the first failure so
/// the sentinel can never fire on a partial set.
pub fn spawnAll(alloc: std.mem.Allocator) void {
    pkgd_id = spawnPilot("pkgd-ring3", pkgd_ring3_elf, alloc);
    if (pkgd_id == null) return;
    p2pd_id = spawnPilot("p2pd-ring3", p2pd_ring3_elf, alloc);
    if (p2pd_id == null) return;
    storaged_id = spawnPilot("storaged-ring3", storaged_ring3_elf, alloc);
    if (storaged_id == null) return;
    netd_id = spawnPilot("netd-ring3", netd_ring3_elf, alloc);
    if (netd_id == null) return;
    aid_id = spawnPilot("aid-ring3", aid_ring3_elf, alloc);
    if (aid_id == null) return;
    gopd_id = spawnPilot("gopd-ring3", gopd_ring3_elf, alloc);
}

/// Drain the genesis supervisor inbox (bounded per call for WCET).
pub fn drainGenesisIpc() void {
    var frame: syscall.ipc_mod.MessageFrame = undefined;
    var drained: usize = 0;
    while (drained < 8 and syscall.popActorIpc(actor_mod.GENESIS_ACTOR_ID, &frame)) {
        drained += 1;
        const n: usize = @min(frame.payload_len, frame.payload.len);
        serial.writeString("[kernel] IPC genesis inbox: ");
        serial.writeString(frame.payload[0..n]);
        serial.writeString("\n");
    }
}
