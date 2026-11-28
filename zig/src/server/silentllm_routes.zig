//! SilentLLM PoC control routes: GET /silentllm/status, GET+POST /silentllm/budget.
//! Read-only GETs are open like /health; POST (the control write) follows the flush route's rule:
//! an admin API key, or a direct loopback caller when no keys are configured.
const std = @import("std");
const api = @import("engine_api");
const json = @import("json");
const routes = @import("routes.zig");
const Server = @import("server.zig").Server;
const Conn = @import("http_conn.zig").Conn;
const Allocator = std.mem.Allocator;
const http_body = @import("http_body.zig");
const cancel_ids = @import("cancel_ids.zig");

pub const status_path = "/silentllm/status";
pub const budget_path = "/silentllm/budget";

fn failure(a: Allocator, message: []const u8, kind: []const u8, code: []const u8) !json.Value {
    const err = try json.newObject(a);
    try err.put(a, "message", .{ .string = message });
    try err.put(a, "type", .{ .string = kind });
    try err.put(a, "code", .{ .string = code });
    const o = try json.newObject(a);
    try o.put(a, "error", .{ .object = err });
    return .{ .object = o };
}

/// The budget block shared by the replies: budget_pct, rounds, last_round_ms, gpu_seconds_total.
fn putBudget(a: Allocator, o: *json.Object, pct: u32, bs: *const api.BudgetStatus) !void {
    try o.put(a, "budget_pct", try json.intValue(a, pct));
    try o.put(a, "rounds", try json.intValue(a, bs.rounds));
    try o.put(a, "last_round_ms", .{ .float = @as(f64, @floatFromInt(bs.round_ns)) / 1e6 });
    if (bs.gpu_seconds) |g| try o.put(a, "gpu_seconds_total", .{ .float = g });
}

/// GET /silentllm/status — throttle state plus the engine's live counts (streams, tokens, decode rate).
pub fn getStatus(srv: *Server, conn: *Conn, a: Allocator) void {
    var bs: api.BudgetStatus = .{};
    const pct = srv.engine.budget(null, &bs);
    var st: api.Status = .{};
    srv.engine.status(&st, &.{});
    const o = json.newObject(a) catch return;
    if (pct) |p| {
        putBudget(a, o, p, &bs) catch return;
    } else {
        o.put(a, "budget_pct", .null) catch return; // this engine has no runtime budget
    }
    o.put(a, "live_streams", json.intValue(a, st.streams) catch return) catch return;
    o.put(a, "generation_tokens", json.intValue(a, st.generation_tokens) catch return) catch return;
    o.put(a, "decode_tokens_per_second", .{ .float = st.decode_tokens_per_second }) catch return;
    o.put(a, "running", json.intValue(a, st.running) catch return) catch return;
    o.put(a, "waiting", json.intValue(a, st.waiting) catch return) catch return;
    routes.sendValue(conn, a, 200, .{ .object = o });
}

/// GET /silentllm/budget — the runtime GPU budget in percent (100 = full speed).
pub fn getBudget(srv: *Server, conn: *Conn, a: Allocator) void {
    var bs: api.BudgetStatus = .{};
    const pct = srv.engine.budget(null, &bs) orelse
        return routes.sendValue(conn, a, 501, failure(a, "this engine has no runtime budget", "not_supported", "no_budget") catch return);
    const o = json.newObject(a) catch return;
    o.put(a, "budget_pct", json.intValue(a, pct) catch return) catch return;
    routes.sendValue(conn, a, 200, .{ .object = o });
}

/// POST /silentllm/budget with JSON {"pct": 0..100} — set the budget live; the model and KV cache stay put.
pub fn postBudget(srv: *Server, conn: *Conn, a: Allocator) void {
    const raw: []const u8 = if (http_body.read(conn, a, http_body.limit)) |body| switch (body) {
        .ok => |b| b,
        .refused => "",
    } else |_| "";
    const keyed = if (srv.keys) |k| k.enabled() else false;
    if (!cancel_ids.allowed(keyed, conn)) {
        if (keyed) return @import("auth_scope_reply.zig").deny(conn, false, .route);
        return routes.sendValue(conn, a, 403, failure(a, "without API keys, only a direct loopback caller may set the budget", "permission_error", "loopback_only") catch return);
    }
    const bad = struct {
        fn send(c: *Conn, al: Allocator, msg: []const u8) void {
            routes.sendValue(c, al, 400, failure(al, msg, "invalid_request_error", "invalid_request_error") catch return);
        }
    };
    if (raw.len == 0) return bad.send(conn, a, "expected a JSON body like {\"pct\": 60}");
    const parsed = json.parse(a, raw) catch return bad.send(conn, a, "unreadable JSON body");
    const v = switch (parsed) {
        .ok => |x| x,
        .err => return bad.send(conn, a, "unreadable JSON body"),
    };
    const field = v.field("pct") orelse return bad.send(conn, a, "missing \"pct\" (0..100)");
    if (field != .int) return bad.send(conn, a, "\"pct\" must be an integer 0..100");
    const n = field.int64() orelse return bad.send(conn, a, "\"pct\" must be an integer 0..100");
    if (n < 0 or n > 100) return bad.send(conn, a, "\"pct\" must be 0..100");
    var bs: api.BudgetStatus = .{};
    const pct = srv.engine.budget(@intCast(n), &bs) orelse
        return routes.sendValue(conn, a, 501, failure(a, "this engine has no runtime budget", "not_supported", "no_budget") catch return);
    const o = json.newObject(a) catch return;
    putBudget(a, o, pct, &bs) catch return;
    routes.sendValue(conn, a, 200, .{ .object = o });
}
