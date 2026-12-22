//! App Bridge bridge.batch：按请求顺序经本机回环 HTTP 调同机子能力（≤20 个）。
//! comptime Mixin(Self) 模式，正文自 bridge.zig 逐字搬运。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const manifest_mod = @import("../../app_platform/kernel/service.zig");
const contract = @import("bridge_contract.zig");
const reject = @import("bridge_shared.zig").reject;
const bridge_auth = @import("bridge_auth.zig");

const signHex = bridge_auth.signHex;
const hasCapability = bridge_auth.hasCapability;

pub const MAX_BATCH_CALLS: usize = 20;

/// bridge.batch 单条调用：capability 必填；query 是原始查询串（不含 '?'）；
/// body 只对 POST 能力有效（JSON 对象，原样转给子调用）。
const BatchCall = struct {
    capability: []const u8 = "",
    query: ?[]const u8 = null,
    body: ?std.json.Value = null,
};

const BatchReq = struct {
    calls: []const BatchCall = &.{},
};

const BatchResult = struct {
    capability: []const u8,
    status: u16,
    body: std.json.Value,
};

pub fn Mixin(comptime SelfT: type) type {
    return struct {
        const Self = SelfT;

        /// bridge.batch：按请求顺序调用同机 bridge 子能力（≤20 个）。
        /// 子调用走本机回环 HTTP（Host 头 + HMAC 四头）→ 同一个 dispatch 的
        /// 认证 / manifest 白名单 / 契约 switch 再走一遍，不复制 handler 逻辑。
        pub fn bridgeBatch(ctx: *http.Context, self: *Self, slug: []const u8, tenant: i64, m: *const manifest_mod.Manifest, secret: []const u8) !void {
            if (ctx.method != .POST) {
                try reject(ctx, 405, "bridge.batch 需要 POST");
                return;
            }
            const body = ctx.body orelse {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            var parsed = std.json.parseFromSlice(BatchReq, ctx.allocator, body, .{ .ignore_unknown_fields = true }) catch {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            defer parsed.deinit();
            if (parsed.value.calls.len > MAX_BATCH_CALLS) {
                try reject(ctx, 400, "calls 不能超过 20 个");
                return;
            }
            const host = ctx.header("host") orelse ctx.header(":authority") orelse ctx.header("authority") orelse {
                try reject(ctx, 400, "缺少 Host");
                return;
            };
            if (host.len == 0 or host.len > 256 or std.mem.indexOfScalar(u8, host, '/') != null) {
                try reject(ctx, 400, "Host 不合法");
                return;
            }

            var results = std.ArrayList(BatchResult).empty;
            defer results.deinit(ctx.allocator);
            for (parsed.value.calls) |call| {
                try results.append(ctx.allocator, try runBatchCall(self, ctx, slug, tenant, m, secret, host, call));
            }
            try ctx.okValue(.{ .results = results.items });
        }

        pub fn runBatchCall(self: *Self, ctx: *http.Context, slug: []const u8, tenant: i64, m: *const manifest_mod.Manifest, secret: []const u8, host: []const u8, call: BatchCall) !BatchResult {
            const capability = call.capability;
            if (capability.len == 0 or capability.len > 128) {
                return .{ .capability = capability, .status = 400, .body = .{ .string = "capability 不合法" } };
            }
            if (std.mem.eql(u8, capability, "bridge.batch")) {
                return .{ .capability = capability, .status = 400, .body = .{ .string = "bridge.batch 不能递归调用" } };
            }
            const cap_idx = contract.indexOf(capability) orelse {
                return .{ .capability = capability, .status = 400, .body = .{ .string = "未知的 bridge 能力" } };
            };
            if (!hasCapability(m.bridge, capability)) {
                return .{ .capability = capability, .status = 403, .body = .{ .string = "bridge 能力未在 manifest.bridge 声明" } };
            }
            const cap = contract.all[cap_idx];
            const is_post = cap.method == .POST;
            if (!is_post and call.body != null) {
                return .{ .capability = capability, .status = 400, .body = .{ .string = "只有 POST 能力可以带 body" } };
            }
            if (call.body) |v| {
                if (v != .object) {
                    return .{ .capability = capability, .status = 400, .body = .{ .string = "body 必须是 JSON 对象" } };
                }
            }
            var query: []const u8 = call.query orelse "";
            if (query.len > 0 and query[0] == '?') query = query[1..];
            if (query.len > 4096) {
                return .{ .capability = capability, .status = 400, .body = .{ .string = "query 过长" } };
            }

            const path = try std.fmt.allocPrint(ctx.allocator, "/api/v1/apps/{s}/bridge/{s}", .{ slug, capability });
            const url = if (query.len > 0)
                try std.fmt.allocPrint(ctx.allocator, "http://{s}{s}?{s}", .{ host, path, query })
            else
                try std.fmt.allocPrint(ctx.allocator, "http://{s}{s}", .{ host, path });
            const ts = try std.fmt.allocPrint(ctx.allocator, "{d}", .{zigmodu.time.wallClockSeconds(self.svc.io)});
            const tenant_text = try std.fmt.allocPrint(ctx.allocator, "{d}", .{tenant});
            const sig = signHex(secret, cap.method.toString(), path, ts, tenant_text);

            var client = zigmodu.http.HttpClient.init(self.svc.allocator, self.svc.io, 4, 10_000);
            defer client.deinit();
            var req = zigmodu.http.HttpClient.HttpRequest.init(ctx.allocator, cap.method.toString(), url);
            defer req.deinit();
            req.setHeader("X-Zweq-App-Slug", slug) catch {}; // audit: ignore b10 — 子请求头写入失败仅可能为 OOM，子调用仍发出并由子端结果体现
            req.setHeader("X-Zweq-Tenant", tenant_text) catch {}; // audit: ignore b10 — 子请求头写入失败仅可能为 OOM，子调用仍发出并由子端结果体现
            req.setHeader("X-Zweq-Ts", ts) catch {}; // audit: ignore b10 — 子请求头写入失败仅可能为 OOM，子调用仍发出并由子端结果体现
            req.setHeader("X-Zweq-Signature", &sig) catch {}; // audit: ignore b10 — 子请求头写入失败仅可能为 OOM，子调用仍发出并由子端结果体现
            if (is_post) {
                if (call.body) |v| {
                    const body_json = try std.json.Stringify.valueAlloc(ctx.allocator, v, .{});
                    req.setHeader("Content-Type", "application/json") catch {}; // audit: ignore b10 — 子请求头写入失败仅可能为 OOM，子调用仍发出并由子端结果体现
                    req.setBody(body_json) catch {}; // audit: ignore b10 — 子请求体写入失败仅可能为 OOM，子调用仍发出并由子端结果体现
                }
            }
            var resp = client.request(req) catch |err| {
                std.log.warn("[bridge.batch] 子调用失败 slug={s} cap={s} err={s}", .{ slug, capability, @errorName(err) });
                return .{ .capability = capability, .status = 502, .body = .{ .string = "子调用请求失败" } };
            };
            defer resp.deinit();
            const value = std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, resp.body, .{}) catch (std.json.Value{ .string = resp.body });
            return .{ .capability = capability, .status = resp.status_code, .body = value };
        }
    };
}
