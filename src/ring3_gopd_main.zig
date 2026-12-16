// gopd serving daemon (SPEC-TECH-AGENT-001 Step 4 excision).
// Phase 1 (pilot proof, retained): 8x8 font glyph lookup and the
// hypertree UI model in Ring 3.
// Phase 2 (excision): own the GopDaemon (window manager, canvas,
// hypertree, input mux) in Ring 3. The kernel maps the boot GOP
// scanout into this daemon at a fixed VA (framebuffer token) at
// spawn and publishes the geometry as one bulk frame; the canvas
// draws directly into the mapped scanout. Window/fb RPC kinds:
// 1 create, 2 close, 3 focus, 4 draw_rect, 5 draw_string, 6 commit,
// 7 pointer_read, 8 fb_clear, 9 fb_draw_string, 10 fb_draw_rect.
// This file lives at src/ root so its module path spans kernel/ and
// userland/ (relative imports into both trees stay inside the module).
const std = @import("std");
const lm = @import("libmicros");
const font = @import("kernel/font.zig");
const tree_mod = @import("userland/gopd/hypertree.zig");
const gopd_mod = @import("userland/gopd/gopd.zig");
const boot_info_mod = @import("kernel/boot_info.zig");
const cap_mod = @import("kernel/cap/capability.zig");
const compositor_mod = @import("kernel/compositor.zig");

pub fn panic(msg: []const u8, stack_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = stack_trace;
    _ = ret_addr;
    lm.exitNow();
}

const GopdCtx = struct {
    rounds: usize = 0,
    daemon: gopd_mod.GopDaemon = undefined,
    scanout: []align(4096) u32 = &.{},
};

fn pilotPhase() void {
    const glyph_a = font.getGlyph('A') orelse lm.exitNow();
    if (!std.mem.eql(u8, &glyph_a, &font.FONT_8X8['A' - 32])) lm.exitNow();
    if (font.getGlyph(0xF1) == null) lm.exitNow();
    if (font.getGlyph(0) != null) lm.exitNow();
    if (font.getGlyph(127) != null) lm.exitNow();
    var ink: usize = 0;
    for (glyph_a) |row| ink += @popCount(row);
    if (ink <= 10) lm.exitNow();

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
    for (0..3) |_| lm.yieldNow();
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

fn handleRequest(ctx: *GopdCtx, req_id: u16, src: u64, req: []const u8) void {
    var reply: [REQ_MAX]u8 = undefined;
    const kind = req[0];
    const caller = readU32(req, 3);
    const data = req[7..];
    const reply_len: usize = switch (kind) {
        1 => createReply(ctx, &reply, req_id, caller, data),
        2 => idReply(ctx, &reply, req_id, kind, data, .close),
        3 => idReply(ctx, &reply, req_id, kind, data, .focus),
        4 => drawRectReply(ctx, &reply, req_id, data),
        5 => drawStringReply(ctx, &reply, req_id, data),
        6 => commitReply(ctx, &reply, req_id),
        7 => pointerReply(ctx, &reply, req_id),
        8 => fbClearReply(ctx, &reply, req_id, data),
        9 => fbDrawStringReply(ctx, &reply, req_id, data),
        10 => fbDrawRectReply(ctx, &reply, req_id, data),
        else => blk: {
            putHeader(&reply, kind, req_id, 1);
            break :blk @as(usize, 4);
        },
    };
    _ = lm.sendBulk(src, req_id, reply[0..reply_len]);
}

fn createReply(ctx: *GopdCtx, reply: *[REQ_MAX]u8, req_id: u16, caller: u32, data: []const u8) usize {
    if (data.len < 14) {
        putHeader(reply, 1, req_id, 1);
        return 4;
    }
    const title_len: usize = std.mem.readInt(u16, data[0..2], .little);
    if (2 + title_len + 12 > data.len) {
        putHeader(reply, 1, req_id, 1);
        return 4;
    }
    const title = data[2 .. 2 + title_len];
    const off = 2 + title_len;
    const mode: compositor_mod.WindowMode = if (readU32(data, off + 8) == 1) .floating else .tiled;
    const win = ctx.daemon.wm.createWindow(caller, title, readU32(data, off), readU32(data, off + 4), mode) catch {
        putHeader(reply, 1, req_id, 1);
        return 4;
    };
    putHeader(reply, 1, req_id, 0);
    writeU32(reply, 4, win.id);
    return 8;
}

const IdOp = enum { close, focus };

fn idReply(ctx: *GopdCtx, reply: *[REQ_MAX]u8, req_id: u16, kind: u8, data: []const u8, op: IdOp) usize {
    const id = readU32(data, 0);
    switch (op) {
        .close => ctx.daemon.wm.closeWindow(id),
        .focus => ctx.daemon.wm.focusWindow(id),
    }
    putHeader(reply, kind, req_id, 0);
    return 4;
}

fn drawRectReply(ctx: *GopdCtx, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    putHeader(reply, 4, req_id, 0);
    if (data.len < 24) return 4;
    const idx = ctx.daemon.wm.findWindowIndex(readU32(data, 0)) orelse return 4;
    const win = ctx.daemon.wm.windows[idx] orelse return 4;
    win.surface.drawRect(readU32(data, 4), readU32(data, 8), readU32(data, 12), readU32(data, 16), readU32(data, 20));
    return 4;
}

fn drawStringReply(ctx: *GopdCtx, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    putHeader(reply, 5, req_id, 0);
    if (data.len < 20) return 4;
    const idx = ctx.daemon.wm.findWindowIndex(readU32(data, 0)) orelse return 4;
    const win = ctx.daemon.wm.windows[idx] orelse return 4;
    win.surface.drawString(readU32(data, 4), readU32(data, 8), data[20..], readU32(data, 12), readU32(data, 16));
    return 4;
}

fn commitReply(ctx: *GopdCtx, reply: *[REQ_MAX]u8, req_id: u16) usize {
    ctx.daemon.poll();
    _ = ctx.daemon.presentFrame(ctx.scanout);
    putHeader(reply, 6, req_id, 0);
    reply[4] = 1;
    return 5;
}

fn pointerReply(ctx: *GopdCtx, reply: *[REQ_MAX]u8, req_id: u16) usize {
    const ptr = &ctx.daemon.pointer;
    const px: u32 = @as(u16, @bitCast(@as(i16, @truncate(ptr.x))));
    const py: u32 = @as(u16, @bitCast(@as(i16, @truncate(ptr.y))));
    putHeader(reply, 7, req_id, 0);
    writeU32(reply, 4, px | (py << 16));
    return 8;
}

fn fbClearReply(ctx: *GopdCtx, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    ctx.daemon.canvas.clear(readU32(data, 0));
    putHeader(reply, 8, req_id, 0);
    return 4;
}

fn fbDrawStringReply(ctx: *GopdCtx, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    putHeader(reply, 9, req_id, 0);
    if (data.len < 16) return 4;
    ctx.daemon.canvas.drawString(readU32(data, 0), readU32(data, 4), data[16..], readU32(data, 8), readU32(data, 12));
    return 4;
}

fn fbDrawRectReply(ctx: *GopdCtx, reply: *[REQ_MAX]u8, req_id: u16, data: []const u8) usize {
    putHeader(reply, 10, req_id, 0);
    if (data.len < 20) return 4;
    ctx.daemon.canvas.drawRect(readU32(data, 0), readU32(data, 4), readU32(data, 8), readU32(data, 12), readU32(data, 16));
    return 4;
}

fn initDaemon(ctx: *GopdCtx, alloc: std.mem.Allocator, p: []const u8) void {
    const width = readU32(p, 1);
    const height = readU32(p, 5);
    const stride = readU32(p, 9);
    const format_raw = readU32(p, 13);
    if (width == 0 or height == 0 or stride == 0) lm.exitNow();
    const format: boot_info_mod.PixelFormat = @enumFromInt(format_raw);
    const total_px: usize = @as(usize, stride) * height;
    const scanout: []align(4096) u32 = @as([*]align(4096) u32, @ptrFromInt(boot_info_mod.GOP_USER_VA))[0..total_px];
    ctx.scanout = scanout;
    const fb_info = boot_info_mod.FramebufferInfo{
        .base_addr = boot_info_mod.GOP_USER_VA,
        .size_bytes = total_px * 4,
        .width = width,
        .height = height,
        .stride = stride,
        .format = format,
    };
    const fb_cap = cap_mod.Capability{
        .cap_type = .framebuffer,
        .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE,
        .object_id = 1,
        .data_addr = boot_info_mod.GOP_USER_VA,
        .data_size = total_px * 4,
    };
    ctx.daemon = gopd_mod.GopDaemon.initOnScanout(alloc, fb_info, fb_cap, scanout, stride) catch lm.exitNow();
}

fn awaitConfig(ctx: *GopdCtx, alloc: std.mem.Allocator) void {
    var rx = lm.bulk.Reassembler{};
    var buf: [512]u8 = undefined;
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
        initDaemon(ctx, alloc, msg);
        return;
    }
    lm.exitNow();
}

fn serveLoop(ctx: *GopdCtx) void {
    var rx = lm.bulk.Reassembler{};
    var req_buf: [REQ_MAX]u8 = undefined;
    var empty_polls: usize = 0;
    while (true) {
        if (!ctx.daemon.canvas.damage.isEmpty()) {
            ctx.daemon.poll();
            ctx.daemon.renderHyperTree();
        }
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

fn gopdTask(arg: ?*anyopaque) void {
    const ctx: *GopdCtx = @ptrCast(@alignCast(arg.?));
    pilotPhase();
    awaitConfig(ctx, lm.makeAllocator());
    if (lm.ipcSend(0, "GOP3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    serveLoop(ctx);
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
    // Never returns: gopdTask transitions into the serving loop.
    sched.run();
}
