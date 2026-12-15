// aid Ring-3 pilot (SPEC-TECH-AGENT-001 Step 4).
// Exercises the pure AI support core (kernel/ai provider/tools/mock
// modules) in Ring 3 on libmicros: provider-type parsing, JSON
// string escape/unescape roundtrip, tool-type name roundtrip for
// every variant, and deterministic mock response generation including
// the too-small-buffer rejection. Live provider transports (TLS
// streams to external APIs) stay kernel-side until net IPC bridges
// land. Success ends with one genesis IPC message and the final
// yield syscall the sentinel counts.
const std = @import("std");
const lm = @import("libmicros");
const provider = @import("provider");
const tools = @import("tools");
const mock = @import("mock");

pub fn panic(msg: []const u8, stack_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = stack_trace;
    _ = ret_addr;
    lm.exitNow();
}

const AidCtx = struct {
    rounds: usize = 0,
};

fn providerRoundtrip() void {
    if (provider.parseProviderType("openai") != .openai) lm.exitNow();
    if (provider.parseProviderType("anthropic") != .anthropic) lm.exitNow();
    if (provider.parseProviderType("ollama") != .local_http) lm.exitNow();
    if (provider.parseProviderType("mock") != .mock) lm.exitNow();
    if (provider.parseProviderType("bogus") != .gemini) lm.exitNow();

    const original = "say \"hi\"\npath C:\\tmp\ttabbed";
    var escaped: [128]u8 = undefined;
    const esc_len = provider.escapeJsonString(&escaped, 0, original) catch lm.exitNow();
    var restored: [128]u8 = undefined;
    const got_len = provider.unescapeJsonString(escaped[0..esc_len], &restored);
    if (got_len != original.len) lm.exitNow();
    if (!std.mem.eql(u8, restored[0..got_len], original)) lm.exitNow();
}

fn toolsRoundtrip() void {
    const all = [_]tools.ToolType{
        .run_command,   .view_file,    .write_to_file,   .replace_file_content,
        .list_dir,      .grep_search,  .spawn_actor,     .grant_capability,
        .write_storage, .read_storage, .query_telemetry,
    };
    for (all) |tt| {
        const name = tools.toolTypeName(tt);
        const back = tools.parseToolType(name) orelse lm.exitNow();
        if (back != tt) lm.exitNow();
    }
    if (tools.parseToolType("no_such_tool") != null) lm.exitNow();
}

fn mockRoundtrip() void {
    var buf: [512]u8 = undefined;
    const status_len = mock.generateResponse("status", &buf) catch lm.exitNow();
    if (std.mem.indexOf(u8, buf[0..status_len], "MOCK-0001") == null) lm.exitNow();
    const rebuild_len = mock.generateResponse("rebuild the system", &buf) catch lm.exitNow();
    if (std.mem.indexOf(u8, buf[0..rebuild_len], "run_command") == null) lm.exitNow();
    var tiny: [4]u8 = undefined;
    var rejected = false;
    _ = mock.generateResponse("status", &tiny) catch {
        rejected = true;
    };
    if (!rejected) lm.exitNow();
}

fn aidTask(arg: ?*anyopaque) void {
    _ = arg;
    providerRoundtrip();
    toolsRoundtrip();
    mockRoundtrip();
    for (0..3) |_| lm.yieldNow();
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
    sched.run();
    if (ctx.rounds != 3) lm.exitNow();
    if (lm.ipcSend(0, "AID3IPC!") != 8) lm.exitNow();
    _ = lm.yieldCpu();
    lm.exitNow();
}
