// MicrOS (µOS) Window Manager and Compositor Native ABI Bindings
// SPEC-TECH-COMP-001: Provides safe, capability-checked window and surface management to Macros.
// Zero libc, freestanding, bounds-checked arithmetic.

const std = @import("std");
const eval = @import("../../macros/eval.zig");
const Value = eval.Value;
const compositor_mod = @import("../compositor.zig");
const WindowManager = compositor_mod.WindowManager;
const WindowMode = compositor_mod.WindowMode;
const Canvas = compositor_mod.Canvas;
const PointerState = compositor_mod.PointerState;
const cap_mod = @import("../cap/capability.zig");
const fb_mod = @import("../fb.zig");
const gopd_mod = @import("../../userland/gopd/gopd.zig");
const boot_info_mod = @import("../boot_info.zig");

pub const WindowContext = struct {
    wm: ?*WindowManager = null,
    canvas: ?*Canvas = null,
    pointer: ?*PointerState = null,
    framebuffer: ?*fb_mod.Framebuffer = null,
    supervisor_id: u32 = 0,
    check_auth_fn: ?*const fn (cap_type: cap_mod.CapType, rights: u16) bool = null,
};

var owned_daemon: ?gopd_mod.GopDaemon = null;
var owned_fb: ?fb_mod.Framebuffer = null;

/// Genesis CSpace object id for the framebuffer (assigned in kernel main).
pub const FB_OBJECT_ID: u32 = 1;

pub fn initDisplay(allocator: std.mem.Allocator, fb_info: boot_info_mod.FramebufferInfo) !void {
    if (fb_info.base_addr == 0) return error.InvalidFramebuffer;
    if (owned_daemon != null) return error.AlreadyInitialized;
    const fb_cap = cap_mod.Capability{
        .cap_type = .framebuffer,
        .rights = cap_mod.Rights.WRITE | cap_mod.Rights.READ,
        .object_id = FB_OBJECT_ID,
        .data_addr = fb_info.base_addr,
        .data_size = fb_info.size_bytes,
    };
    // Publish neither field until the daemon constructs successfully, so
    // a failed init leaves no half-owned framebuffer behind.
    const daemon = try gopd_mod.GopDaemon.init(allocator, fb_info, fb_cap);
    owned_fb = fb_mod.Framebuffer.init(fb_info);
    owned_daemon = daemon;
}

pub fn deinitDisplay() void {
    if (owned_daemon) |*daemon| daemon.deinit();
    owned_daemon = null;
    owned_fb = null;
}

pub fn getFramebuffer() ?*fb_mod.Framebuffer {
    if (owned_fb) |*fb| return fb;
    return null;
}

pub fn getWindowManager() ?*WindowManager {
    if (owned_daemon) |*daemon| return &daemon.wm;
    return null;
}

pub fn getCanvas() ?*Canvas {
    if (owned_daemon) |*daemon| return &daemon.canvas;
    return null;
}

pub fn getPointer() ?*PointerState {
    if (owned_daemon) |*daemon| return &daemon.pointer;
    return null;
}

pub fn pollDisplayed() usize {
    var daemon = &(owned_daemon orelse return 0);
    if (!daemon.canvas.damage.isEmpty()) {
        daemon.poll();
        daemon.renderHyperTree();
        return 1;
    }
    return 0;
}

var active_win_ctx: ?*WindowContext = null;

pub fn setWindowContext(ctx: *WindowContext) void {
    active_win_ctx = ctx;
}

pub fn clearWindowContext() void {
    active_win_ctx = null;
}

fn checkAuth(cap_type: cap_mod.CapType, rights: u16) bool {
    const ctx = active_win_ctx orelse return false;
    const auth_fn = ctx.check_auth_fn orelse return false;
    return auth_fn(cap_type, rights);
}

fn castToU32(val: i64) ?u32 {
    if (val < 0 or val > std.math.maxInt(u32)) return null;
    return @intCast(val);
}

pub fn nativeSysWindowCreate(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 4 or args[0] != .string or args[1] != .integer or
        args[2] != .integer or args[3] != .integer)
    {
        return error.InvalidArgs;
    }
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    const ctx = active_win_ctx orelse return Value{ .integer = -1 };
    const wm = ctx.wm orelse return Value{ .integer = -1 };

    const w = castToU32(args[1].integer) orelse return error.InvalidArgs;
    const h = castToU32(args[2].integer) orelse return error.InvalidArgs;
    const mode: WindowMode = if (args[3].integer == 1) .floating else .tiled;

    const win = wm.createWindow(ctx.supervisor_id, args[0].string, w, h, mode) catch {
        return Value{ .integer = -1 };
    };
    return Value{ .integer = @intCast(win.id) };
}

pub fn nativeSysWindowClose(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    const ctx = active_win_ctx orelse return Value{ .boolean = false };
    const wm = ctx.wm orelse return Value{ .boolean = false };
    const win_id = castToU32(args[0].integer) orelse return error.InvalidArgs;

    wm.closeWindow(win_id);
    return Value{ .boolean = true };
}

pub fn nativeSysWindowFocus(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    const ctx = active_win_ctx orelse return Value{ .boolean = false };
    const wm = ctx.wm orelse return Value{ .boolean = false };
    const win_id = castToU32(args[0].integer) orelse return error.InvalidArgs;

    wm.focusWindow(win_id);
    return Value{ .boolean = true };
}

pub fn nativeSysWindowDrawRect(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 6 or args[0] != .integer or args[1] != .integer or
        args[2] != .integer or args[3] != .integer or args[4] != .integer or
        args[5] != .integer)
    {
        return error.InvalidArgs;
    }
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    const ctx = active_win_ctx orelse return Value{ .nil = {} };
    const wm = ctx.wm orelse return Value{ .nil = {} };

    const win_id = castToU32(args[0].integer) orelse return error.InvalidArgs;
    const idx = wm.findWindowIndex(win_id) orelse return Value{ .nil = {} };
    const win = wm.windows[idx] orelse return Value{ .nil = {} };

    const x = castToU32(args[1].integer) orelse return error.InvalidArgs;
    const y = castToU32(args[2].integer) orelse return error.InvalidArgs;
    const w = castToU32(args[3].integer) orelse return error.InvalidArgs;
    const h = castToU32(args[4].integer) orelse return error.InvalidArgs;
    const color = castToU32(args[5].integer) orelse return error.InvalidArgs;

    win.surface.drawRect(x, y, w, h, color);
    return Value{ .nil = {} };
}

pub fn nativeSysWindowDrawString(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 6 or args[0] != .integer or args[1] != .integer or
        args[2] != .integer or args[3] != .string or args[4] != .integer or
        args[5] != .integer)
    {
        return error.InvalidArgs;
    }
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    const ctx = active_win_ctx orelse return Value{ .nil = {} };
    const wm = ctx.wm orelse return Value{ .nil = {} };

    const win_id = castToU32(args[0].integer) orelse return error.InvalidArgs;
    const idx = wm.findWindowIndex(win_id) orelse return Value{ .nil = {} };
    const win = wm.windows[idx] orelse return Value{ .nil = {} };

    const x = castToU32(args[1].integer) orelse return error.InvalidArgs;
    const y = castToU32(args[2].integer) orelse return error.InvalidArgs;
    const fg = castToU32(args[4].integer) orelse return error.InvalidArgs;
    const bg = castToU32(args[5].integer) orelse return error.InvalidArgs;

    win.surface.drawString(x, y, args[3].string, fg, bg);
    return Value{ .nil = {} };
}

pub fn nativeSysWindowCommit(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    _ = args;
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    const ctx = active_win_ctx orelse return Value{ .boolean = false };
    const wm = ctx.wm orelse return Value{ .boolean = false };
    const canvas = ctx.canvas orelse return Value{ .boolean = false };

    wm.compose(canvas);
    if (ctx.framebuffer) |fb| {
        canvas.flush(fb);
    }
    return Value{ .boolean = true };
}

pub fn nativeSysCompositorFlush(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    return nativeSysWindowCommit(vm_ptr, args);
}

pub fn nativeSysPointerRead(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    _ = args;
    if (!checkAuth(.framebuffer, cap_mod.Rights.READ)) return error.PermissionDenied;
    const ctx = active_win_ctx orelse return Value{ .integer = -1 };
    const ptr = ctx.pointer orelse return Value{ .integer = -1 };
    const px: i64 = @as(u16, @bitCast(@as(i16, @truncate(ptr.x))));
    const py: i64 = @as(u16, @bitCast(@as(i16, @truncate(ptr.y))));
    const packed_coords = px | (py << 16);
    return Value{ .integer = packed_coords };
}

test "window abi display ownership fails closed offline" {
    defer deinitDisplay();

    try std.testing.expectEqual(@as(?*WindowManager, null), getWindowManager());
    try std.testing.expectEqual(@as(?*Canvas, null), getCanvas());
    try std.testing.expectEqual(@as(?*PointerState, null), getPointer());
    try std.testing.expectEqual(@as(usize, 0), pollDisplayed());

    const zero_info = std.mem.zeroes(boot_info_mod.FramebufferInfo);
    try std.testing.expectError(error.InvalidFramebuffer, initDisplay(std.testing.allocator, zero_info));
    try std.testing.expectEqual(@as(?*fb_mod.Framebuffer, null), getFramebuffer());
    try std.testing.expectEqual(@as(?*WindowManager, null), getWindowManager());
    try std.testing.expectEqual(@as(usize, 0), pollDisplayed());
}
