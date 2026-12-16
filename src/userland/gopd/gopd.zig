// MicrOS (µOS) Graphics Output Protocol Daemon (gopd)
// Isolated userland service actor executing double-buffered vector compositing,
// AABB damage tracking, dynamic window management, and pointer/keyboard input routing.
// Controlled via CSpace capabilities. Freestanding, zero libc.

const std = @import("std");
const cap_mod = @import("../../kernel/cap/capability.zig");
const compositor_mod = @import("../../kernel/compositor.zig");
const boot_info_mod = @import("../../kernel/boot_info.zig");
const fb_mod = @import("../../kernel/fb.zig");
pub const hypertree = @import("hypertree.zig");
pub const vector = @import("vector.zig");

pub const DaemonState = enum(u8) {
    uninitialized = 0,
    offline = 1,
    active = 2,
    suspended = 3,
    faulted = 4,
};

pub const GopIpcCommand = enum(u8) {
    none = 0,
    create_surface = 1,
    destroy_surface = 2,
    commit_surface = 3,
    set_mode = 4,
    handle_input = 5,
    flush_damage = 6,
    status = 7,
};

pub const GopDaemon = struct {
    allocator: std.mem.Allocator,
    fb_cap: cap_mod.Capability,
    canvas: compositor_mod.Canvas,
    wm: compositor_mod.WindowManager,
    pointer: compositor_mod.PointerState,
    mouse_decoder: compositor_mod.Ps2MouseDecoder,
    tree: hypertree.HyperTree,
    glyph_cache: vector.GlyphAtlasCache,
    state: DaemonState,
    frames_presented: u64,
    damage_flushes: u64,
    input_events_processed: u64,

    fn validateInit(fb_info: boot_info_mod.FramebufferInfo, fb_cap: cap_mod.Capability) !void {
        if (fb_cap.cap_type != .framebuffer or !fb_cap.hasRight(cap_mod.Rights.WRITE)) {
            return error.PermissionDenied;
        }
        if (fb_info.base_addr == 0 or fb_info.width == 0 or fb_info.height == 0) {
            return error.InvalidFramebuffer;
        }
    }

    pub fn init(
        allocator: std.mem.Allocator,
        fb_info: boot_info_mod.FramebufferInfo,
        fb_cap: cap_mod.Capability,
    ) !GopDaemon {
        try validateInit(fb_info, fb_cap);

        var canvas = try compositor_mod.Canvas.init(
            allocator,
            fb_info.width,
            fb_info.height,
            fb_info.format,
        );
        errdefer canvas.deinit();
        return finishInit(allocator, fb_info, fb_cap, canvas);
    }

    /// Ring-3 variant: the canvas draws directly into the mapped
    /// GOP scanout slice published by the kernel at spawn. Stride
    /// comes from the boot framebuffer geometry (padded lines).
    pub fn initOnScanout(
        allocator: std.mem.Allocator,
        fb_info: boot_info_mod.FramebufferInfo,
        fb_cap: cap_mod.Capability,
        scanout: []align(4096) u32,
        stride_px: u32,
    ) !GopDaemon {
        try validateInit(fb_info, fb_cap);
        const canvas = compositor_mod.Canvas.initWithPixels(
            allocator,
            scanout,
            fb_info.width,
            fb_info.height,
            stride_px,
            fb_info.format,
        );
        return finishInit(allocator, fb_info, fb_cap, canvas);
    }

    fn finishInit(
        allocator: std.mem.Allocator,
        fb_info: boot_info_mod.FramebufferInfo,
        fb_cap: cap_mod.Capability,
        canvas: compositor_mod.Canvas,
    ) !GopDaemon {
        var wm = compositor_mod.WindowManager.init(allocator, fb_info.width, fb_info.height);
        errdefer wm.deinit();

        const pointer = compositor_mod.PointerState.init(fb_info.width, fb_info.height);
        const mouse_decoder = compositor_mod.Ps2MouseDecoder.init();
        const tree = hypertree.HyperTree.init(allocator);
        const glyph_cache = vector.GlyphAtlasCache.init();

        return GopDaemon{
            .allocator = allocator,
            .fb_cap = fb_cap,
            .canvas = canvas,
            .wm = wm,
            .pointer = pointer,
            .mouse_decoder = mouse_decoder,
            .tree = tree,
            .glyph_cache = glyph_cache,
            .state = .active,
            .frames_presented = 0,
            .damage_flushes = 0,
            .input_events_processed = 0,
        };
    }

    pub fn deinit(self: *GopDaemon) void {
        if (self.state != .uninitialized and self.state != .offline) {
            self.wm.deinit();
            self.canvas.deinit();
            self.state = .offline;
        }
    }

    pub fn createSurface(
        self: *GopDaemon,
        width: u32,
        height: u32,
        actor_id: u32,
    ) !*compositor_mod.Surface {
        if (self.state != .active) return error.DaemonNotActive;
        return compositor_mod.Surface.init(self.allocator, width, height, actor_id);
    }

    pub fn destroySurface(self: *GopDaemon, surf: *compositor_mod.Surface) void {
        surf.deinit(self.allocator);
    }

    pub fn createWindow(
        self: *GopDaemon,
        actor_id: u32,
        title: []const u8,
        w: u32,
        h: u32,
        mode: compositor_mod.WindowMode,
    ) !u32 {
        if (self.state != .active) return error.DaemonNotActive;
        const win = try self.wm.createWindow(actor_id, title, w, h, mode);
        return win.id;
    }

    pub fn commitSurface(self: *GopDaemon, commit: compositor_mod.SurfaceCommit) bool {
        if (self.state != .active) return false;
        var i: usize = 0;
        while (i < self.wm.window_count) : (i += 1) {
            const win = self.wm.windows[i] orelse continue;
            if (win.surface.actor_id == commit.actor_id and win.surface.id == commit.surface_id) {
                if (!commit.damage.isEmpty()) {
                    const wx: u32 = @intCast(@max(0, win.x));
                    const wy: u32 = @intCast(@max(0, win.y));
                    self.canvas.damage.addRect(
                        wx + commit.damage.min_x,
                        wy + commit.damage.min_y,
                        commit.damage.width(),
                        commit.damage.height(),
                        self.canvas.width,
                        self.canvas.height,
                    );
                }
                return true;
            }
        }
        return false;
    }

    pub fn handleMouseByte(self: *GopDaemon, byte: u8) ?compositor_mod.MouseEvent {
        if (self.state != .active) return null;
        const ev = self.mouse_decoder.processByte(byte) orelse return null;
        self.pointer.update(ev, &self.wm, &self.canvas);
        self.input_events_processed += 1;
        return ev;
    }

    pub fn handleMousePacket(
        self: *GopDaemon,
        b0: u8,
        b1: u8,
        b2: u8,
    ) ?compositor_mod.MouseEvent {
        _ = self.handleMouseByte(b0);
        _ = self.handleMouseByte(b1);
        return self.handleMouseByte(b2);
    }

    pub fn handleKeyboardScancode(self: *GopDaemon, scancode: u8) void {
        if (self.state != .active) return;
        self.input_events_processed += 1;
        _ = scancode;
    }

    fn copyRow(
        self: *const GopDaemon,
        vram_slice: []u32,
        y: u32,
        x0: u32,
        x1: u32,
    ) usize {
        const row_offset = @as(usize, y) * self.canvas.stride;
        var copied: usize = 0;
        var x = x0;
        while (x < x1) : (x += 1) {
            const idx = row_offset + x;
            if (idx >= vram_slice.len or idx >= self.canvas.pixels.len) continue;
            vram_slice[idx] = self.canvas.pixels[idx];
            copied += 1;
        }
        return copied;
    }

    pub fn presentFrame(self: *GopDaemon, vram_slice: []u32) usize {
        if (self.state != .active) return 0;
        if (self.canvas.damage.isEmpty()) return 0;

        const dmg = self.canvas.damage;
        const x0 = @min(dmg.min_x, self.canvas.width);
        const x1 = @min(dmg.max_x, self.canvas.width);
        const y0 = @min(dmg.min_y, self.canvas.height);
        const y1 = @min(dmg.max_y, self.canvas.height);

        if (x0 >= x1 or y0 >= y1) {
            self.canvas.damage.reset();
            return 0;
        }

        var pixels_copied: usize = 0;
        var y = y0;
        while (y < y1) : (y += 1) {
            pixels_copied += self.copyRow(vram_slice, y, x0, x1);
        }

        self.canvas.damage.reset();
        self.frames_presented += 1;
        self.damage_flushes += 1;
        return pixels_copied;
    }

    pub fn poll(self: *GopDaemon) void {
        if (self.state != .active) return;
        self.wm.compose(&self.canvas);
    }

    pub fn renderHyperTree(self: *GopDaemon) void {
        if (self.state != .active) return;
        for (0..hypertree.MAX_NODES) |i| {
            if (!self.tree.node_active[i]) continue;
            const node = &self.tree.nodes[i];
            if (!node.isVisible() or !node.isDirty()) continue;

            const nx: u32 = @intCast(@max(0, node.x));
            const ny: u32 = @intCast(@max(0, node.y));
            const nw: u32 = @intCast(node.width);
            const nh: u32 = @intCast(node.height);

            self.canvas.drawRect(nx, ny, nw, nh, node.color_bg);

            if (self.tree.getNodePayload(node.id)) |payload| {
                if (payload.len > 0) {
                    self.canvas.drawString(nx + 4, ny + 4, payload, node.color_fg, node.color_bg);
                }
            }
            self.canvas.damage.addRect(nx, ny, nw, nh, self.canvas.width, self.canvas.height);
        }
        self.tree.clearDirty();
    }

    pub fn dispatchUiEvent(self: *GopDaemon, ev: hypertree.UiEvent) ?u32 {
        if (self.state != .active) return null;
        self.input_events_processed += 1;
        const hit_id = self.tree.hitTest(ev.mouse_x, ev.mouse_y);
        if (ev.event_kind == .click or ev.event_kind == .mouse_down) {
            self.tree.focused_node_id = hit_id;
        }
        return hit_id;
    }
};

test "GopDaemon initialization with valid framebuffer capability" {
    const allocator = std.testing.allocator;
    const fb_info = boot_info_mod.FramebufferInfo{
        .base_addr = 0xE000_0000,
        .size_bytes = 1280 * 800 * 4,
        .width = 1280,
        .height = 800,
        .stride = 1280,
        .format = .rgb_888,
    };
    const valid_cap = cap_mod.Capability{
        .cap_type = .framebuffer,
        .rights = cap_mod.Rights.WRITE | cap_mod.Rights.READ,
        .object_id = 1,
        .data_addr = 0,
        .data_size = 1280 * 800 * 4,
    };

    var daemon = try GopDaemon.init(allocator, fb_info, valid_cap);
    defer daemon.deinit();

    try std.testing.expectEqual(DaemonState.active, daemon.state);
    try std.testing.expectEqual(@as(u32, 1280), daemon.canvas.width);
    try std.testing.expectEqual(@as(u32, 800), daemon.canvas.height);
    try std.testing.expectEqual(@as(u64, 0), daemon.frames_presented);
}

test "GopDaemon rejects unauthorized capability token" {
    const allocator = std.testing.allocator;
    const fb_info = boot_info_mod.FramebufferInfo{
        .base_addr = 0xE000_0000,
        .size_bytes = 1280 * 800 * 4,
        .width = 1280,
        .height = 800,
        .stride = 1280,
        .format = .rgb_888,
    };
    // Unauthorized capability (wrong cap_type and lacking WRITE rights)
    const read_only_cap = cap_mod.Capability{
        .cap_type = .memory_extent,
        .rights = cap_mod.Rights.READ,
        .object_id = 1,
        .data_addr = 0,
        .data_size = 4096,
    };
    try std.testing.expectError(error.PermissionDenied, GopDaemon.init(allocator, fb_info, read_only_cap));
}

test "GopDaemon surface creation and window management" {
    const allocator = std.testing.allocator;
    const fb_info = boot_info_mod.FramebufferInfo{
        .base_addr = 0xE000_0000,
        .size_bytes = 1280 * 800 * 4,
        .width = 1280,
        .height = 800,
        .stride = 1280,
        .format = .rgb_888,
    };
    const valid_cap = cap_mod.Capability{
        .cap_type = .framebuffer,
        .rights = cap_mod.Rights.WRITE,
        .object_id = 1,
        .data_addr = 0,
        .data_size = 1280 * 800 * 4,
    };

    var daemon = try GopDaemon.init(allocator, fb_info, valid_cap);
    defer daemon.deinit();

    const win_id = try daemon.createWindow(10, "Terminal", 400, 300, .tiled);
    try std.testing.expectEqual(@as(u32, 1), win_id);
    try std.testing.expectEqual(@as(usize, 1), daemon.wm.window_count);
}

test "GopDaemon PS/2 mouse packet processing and pointer movement" {
    const allocator = std.testing.allocator;
    const fb_info = boot_info_mod.FramebufferInfo{
        .base_addr = 0xE000_0000,
        .size_bytes = 1280 * 800 * 4,
        .width = 1280,
        .height = 800,
        .stride = 1280,
        .format = .rgb_888,
    };
    const valid_cap = cap_mod.Capability{
        .cap_type = .framebuffer,
        .rights = cap_mod.Rights.WRITE,
        .object_id = 1,
        .data_addr = 0,
        .data_size = 1280 * 800 * 4,
    };

    var daemon = try GopDaemon.init(allocator, fb_info, valid_cap);
    defer daemon.deinit();

    // Standard PS/2 packet: bit 3 set, dx = +15, dy = +10
    const ev = daemon.handleMousePacket(0x08, 15, 10);
    try std.testing.expect(ev != null);
    try std.testing.expectEqual(@as(u64, 1), daemon.input_events_processed);
}

test "GopDaemon double-buffered damage flush to VRAM slice" {
    const allocator = std.testing.allocator;
    const fb_info = boot_info_mod.FramebufferInfo{
        .base_addr = 0xE000_0000,
        .size_bytes = 100 * 100 * 4,
        .width = 100,
        .height = 100,
        .stride = 100,
        .format = .rgb_888,
    };
    const valid_cap = cap_mod.Capability{
        .cap_type = .framebuffer,
        .rights = cap_mod.Rights.WRITE,
        .object_id = 1,
        .data_addr = 0,
        .data_size = 100 * 100 * 4,
    };

    var daemon = try GopDaemon.init(allocator, fb_info, valid_cap);
    defer daemon.deinit();

    // Draw a small 10x10 red square on canvas
    daemon.canvas.drawRect(10, 10, 10, 10, 0x00FF_0000);
    try std.testing.expect(!daemon.canvas.damage.isEmpty());

    var mock_vram: [100 * 100]u32 = [_]u32{0} ** (100 * 100);
    const copied = daemon.presentFrame(&mock_vram);
    try std.testing.expectEqual(@as(usize, 100), copied);
    try std.testing.expect(daemon.canvas.damage.isEmpty());
    try std.testing.expectEqual(@as(u64, 1), daemon.frames_presented);
    try std.testing.expectEqual(@as(u32, 0x00FF_0000), mock_vram[10 * 100 + 10]);
}

test "GopDaemon HyperTree reactive rendering and event hit-testing" {
    const allocator = std.testing.allocator;
    const fb_info = boot_info_mod.FramebufferInfo{
        .base_addr = 0xE000_0000,
        .size_bytes = 200 * 200 * 4,
        .width = 200,
        .height = 200,
        .stride = 200,
        .format = .rgb_888,
    };
    const valid_cap = cap_mod.Capability{
        .cap_type = .framebuffer,
        .rights = cap_mod.Rights.WRITE,
        .object_id = 1,
        .data_addr = 0,
        .data_size = 200 * 200 * 4,
    };

    var daemon = try GopDaemon.init(allocator, fb_info, valid_cap);
    defer daemon.deinit();

    const btn_id = try daemon.tree.insertNode(hypertree.HyperNode{
        .id = 0,
        .parent_id = 0,
        .node_type = .button,
        .flags = hypertree.NodeFlags.VISIBLE | hypertree.NodeFlags.CLICKABLE,
        .layout_dir = 0,
        .reserved = 0,
        .x = 20,
        .y = 20,
        .width = 80,
        .height = 30,
        .color_fg = 0xFFFFFF,
        .color_bg = 0x0000_FF00,
        .payload_len = 0,
        .payload_offset = 0,
    }, "Submit");

    daemon.renderHyperTree();
    try std.testing.expect(!daemon.canvas.damage.isEmpty());

    const ev = hypertree.UiEvent{
        .target_node_id = 0,
        .event_kind = .click,
        .modifier_keys = 0,
        .char_code = 0,
        .mouse_x = 40,
        .mouse_y = 30,
        .delta = 0,
        .reserved = 0,
        .timestamp_ticks = 1000,
    };
    const hit = daemon.dispatchUiEvent(ev);
    try std.testing.expectEqual(@as(?u32, btn_id), hit);
    try std.testing.expectEqual(@as(?u32, btn_id), daemon.tree.focused_node_id);
}

test "GopDaemon surface commit propagates damage to canvas" {
    const allocator = std.testing.allocator;
    const fb_info = boot_info_mod.FramebufferInfo{
        .base_addr = 0xE000_0000,
        .size_bytes = 400 * 300 * 4,
        .width = 400,
        .height = 300,
        .stride = 400,
        .format = .rgb_888,
    };
    const cap = cap_mod.Capability{
        .cap_type = .framebuffer,
        .rights = cap_mod.Rights.WRITE,
        .object_id = 1,
        .data_addr = 0,
        .data_size = 400 * 300 * 4,
    };
    var daemon = try GopDaemon.init(allocator, fb_info, cap);
    defer daemon.deinit();

    _ = try daemon.createWindow(1, "Test Window", 100, 100, .floating);
    const win = daemon.wm.windows[0].?;
    daemon.canvas.damage.reset();

    var dmg = compositor_mod.DamageRect.empty();
    dmg.addPoint(10, 10);
    const commit = compositor_mod.SurfaceCommit{
        .surface_id = win.surface.id,
        .actor_id = win.surface.actor_id,
        .damage = dmg,
        .timestamp = 500,
    };

    try std.testing.expect(daemon.commitSurface(commit));
    try std.testing.expect(!daemon.canvas.damage.isEmpty());
}
