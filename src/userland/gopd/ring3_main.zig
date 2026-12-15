// gopd Ring-3 pilot (SPEC-TECH-AGENT-001 Step 4).
// Exercises the pure display core in Ring 3 on libmicros: 8x8 font
// glyph lookup (ASCII + Spanish set, rejection of unmapped bytes,
// ink coverage of a real glyph) and the hypertree UI model (insert
// root/child, hit testing, bogus-parent rejection, damage
// accumulation on bounds update). Live framebuffer presentation
// stays kernel-side until display IPC and device-token strikes.
// Success ends with one genesis IPC message and the final yield
// syscall the sentinel counts.
const std = @import("std");
const lm = @import("libmicros");
const font = @import("font");
const tree_mod = @import("hypertree");

pub fn panic(msg: []const u8, stack_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = stack_trace;
    _ = ret_addr;
    lm.exitNow();
}

const GopdCtx = struct {
    rounds: usize = 0,
};

fn fontRoundtrip() void {
    const glyph_a = font.getGlyph('A') orelse lm.exitNow();
    if (!std.mem.eql(u8, &glyph_a, &font.FONT_8X8['A' - 32])) lm.exitNow();
    if (font.getGlyph(0xF1) == null) lm.exitNow();
    if (font.getGlyph(0) != null) lm.exitNow();
    if (font.getGlyph(127) != null) lm.exitNow();
    var ink: usize = 0;
    for (glyph_a) |row| ink += @popCount(row);
    if (ink <= 10) lm.exitNow();
}

fn mkNode(parent: u32, node_type: tree_mod.NodeType, x: i16, y: i16, w: u16, h: u16) tree_mod.HyperNode {
    return .{
        .id = 0,
        .parent_id = parent,
        .node_type = node_type,
        .flags = 0,
        .layout_dir = 0,
        .reserved = 0,
        .x = x,
        .y = y,
        .width = w,
        .height = h,
        .color_fg = 0xFFFFFF,
        .color_bg = 0x000000,
        .payload_len = 0,
        .payload_offset = 0,
    };
}

fn hypertreeRoundtrip() void {
    var tree = tree_mod.HyperTree.init(lm.makeAllocator());
    const root_id = tree.insertNode(mkNode(0, .container, 10, 10, 100, 50), "root") catch lm.exitNow();
    const child_id = tree.insertNode(mkNode(root_id, .text, 12, 12, 40, 10), "child") catch lm.exitNow();
    const child = tree.getNode(child_id) orelse lm.exitNow();
    if (child.parent_id != root_id) lm.exitNow();
    if (!child.contains(20, 15)) lm.exitNow();
    if (child.contains(0, 0)) lm.exitNow();
    var rejected = false;
    _ = tree.insertNode(mkNode(999, .text, 0, 0, 1, 1), "orphan") catch {
        rejected = true;
    };
    if (!rejected) lm.exitNow();
    tree.updateBounds(child_id, 20, 20, 60, 20) catch lm.exitNow();
    if (tree.accumulated_damage.isEmpty()) lm.exitNow();
}

fn gopdTask(arg: ?*anyopaque) void {
    _ = arg;
    fontRoundtrip();
    hypertreeRoundtrip();
    for (0..3) |_| lm.yieldNow();
}

fn heartbeatTask(arg: ?*anyopaque) void {
    const ctx: *GopdCtx = @ptrCast(@alignCast(arg.?));
    for (0..3) |_| {
        ctx.rounds += 1;
        lm.yieldNow();
    }
}

export fn micros_main() callconv(.c) void {
    lm.initRuntime();
    const ctx = lm.makeAllocator().create(GopdCtx) catch lm.exitNow();
    ctx.rounds = 0;
    const sched = lm.makeAllocator().create(lm.Scheduler) catch lm.exitNow();
    sched.count = 0;
    sched.saved_rsp = 0;
    sched.addTask(lm.makeAllocator(), gopdTask, ctx) catch lm.exitNow();
    sched.addTask(lm.makeAllocator(), heartbeatTask, ctx) catch lm.exitNow();
    sched.run();
    if (ctx.rounds != 3) lm.exitNow();
    if (lm.ipcSend(0, "GOP3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    lm.exitNow();
}
