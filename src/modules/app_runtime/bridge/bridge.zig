//! App Bridge (G2) —— 宿主服务能力出口，给 App sidecar 调用。
//!
//! 路由 /api/v1/apps/{slug}/bridge/{capability} 是 `.auth = .public`（全局 JWT
//! 跳过），由本文件校验 sidecar → host 的 HMAC：
//!
//!   X-Zweq-App-Slug / X-Zweq-Tenant / X-Zweq-Ts / X-Zweq-Signature
//!   signature = hex(HMAC-SHA256(app.secret, "{METHOD}\n{path}\n{ts}\n{tenant}"))
//!
//! 也接受宿主注入的安装 token（ZWEQ_APP_TOKEN，确定性、无过期）：
//!   Authorization: Bearer zqt.<tenant_id>.<slug>.<hex>
//!   hex = hex(HMAC-SHA256(app.secret, "zqt\n<tenant_id>\n<slug>"))
//! 只有 `zqt.` 前缀的 Bearer 才当 token；其他 Authorization（如管理端 JWT）
//! 照旧走 HMAC 四头。token 认证成功后跳过四头 + 时间窗检查，manifest.bridge
//! 白名单 / 能力 / status 检查保持不变。
//!
//! path 是去掉 query 的请求路径（ctx.path，含 /api/v1 前缀），ts 是 Unix 秒并
//! 允许 ±300s 偏移。capability 必须被 manifest.bridge 声明，否则 403。
//!
//! v1 能力：audit.log（写审计）、setting.get（读站点配置；secret 类 key 不返回）。
//! v2 能力：user.get（按 id 取同租户用户的安全字段）、member.fan（按
//! account_id + openid 取粉丝安全字段）、task.enqueue（只允许入队调用方
//! App 自己命名空间 app.<slug>.* 的任务）。
//! v3 能力（只读）：payment.wallet / coupon.userlist / member_card.view /
//! distribution.get。全部走同一 HMAC + manifest.bridge 白名单，tenant 取
//! 签名头里的 X-Zweq-Tenant（不接受 query 的 tenant）。
//!
//! 文件布局（纯重构拆分）：bridge_auth.zig（HMAC / 安装 token / 时间窗）·
//! bridge_types.zig（只读视图 / reader / 注入 setter / 校验辅助）·
//! bridge_caps_read.zig · bridge_caps_write.zig · bridge_batch.zig（comptime Mixin 的
//! capability handler）· bridge_shared.zig（reject）。本文件保留 Bridge(Self) 宿主结构、
//! routes、discovery 与 dispatch，并按原名 re-export 拆分前 bridge.zig 的全部公开符号。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const manifest_mod = @import("../../app_platform/kernel/manifest.zig");
const contract = @import("bridge_contract.zig");
const db_error = @import("../../../middleware_db_error.zig");

const bridge_auth = @import("bridge_auth.zig");
const bridge_types = @import("bridge_types.zig");
const bridge_shared = @import("bridge_shared.zig");
const bridge_batch_mod = @import("bridge_batch.zig");
const bridge_caps_read = @import("bridge_caps_read.zig");
const bridge_caps_write = @import("bridge_caps_write.zig");

const reject = bridge_shared.reject;

// ── 公开导出（与拆分前 bridge.zig 的同名符号一一对应；调用方 / 测试不用改）──
pub const MAX_SKEW_SECONDS = bridge_auth.MAX_SKEW_SECONDS;
pub const mac = bridge_auth.mac;
pub const signHex = bridge_auth.signHex;
pub const verifySignature = bridge_auth.verifySignature;
pub const INSTALL_TOKEN_PREFIX = bridge_auth.INSTALL_TOKEN_PREFIX;
pub const installTokenMac = bridge_auth.installTokenMac;
pub const buildInstallToken = bridge_auth.buildInstallToken;
pub const InstallToken = bridge_auth.InstallToken;
pub const parseInstallToken = bridge_auth.parseInstallToken;
pub const verifyInstallToken = bridge_auth.verifyInstallToken;
pub const bearerInstallToken = bridge_auth.bearerInstallToken;
pub const timestampFresh = bridge_auth.timestampFresh;
pub const hasCapability = bridge_auth.hasCapability;

pub const MAX_TASK_PAYLOAD_BYTES = bridge_types.MAX_TASK_PAYLOAD_BYTES;
pub const MAX_TASK_DELAY_SECONDS = bridge_types.MAX_TASK_DELAY_SECONDS;
pub const MAX_BRIDGE_PAGE_SIZE = bridge_types.MAX_BRIDGE_PAGE_SIZE;
pub const MAX_IDEMPOTENCY_KEY_BYTES = bridge_types.MAX_IDEMPOTENCY_KEY_BYTES;
pub const MAX_BATCH_CALLS = bridge_batch_mod.MAX_BATCH_CALLS;

pub const setTaskService = bridge_types.setTaskService;
pub const setUserService = bridge_types.setUserService;
pub const setFanStore = bridge_types.setFanStore;
pub const setFanLoginIssuer = bridge_types.setFanLoginIssuer;
pub const setPaymentService = bridge_types.setPaymentService;
pub const setCouponService = bridge_types.setCouponService;
pub const setMemberCardService = bridge_types.setMemberCardService;
pub const setDistributionService = bridge_types.setDistributionService;

pub const WalletView = bridge_types.WalletView;
pub const CouponUserView = bridge_types.CouponUserView;
pub const CouponUserPage = bridge_types.CouponUserPage;
pub const MemberCardView = bridge_types.MemberCardView;
pub const DistributorView = bridge_types.DistributorView;
pub const WalletReader = bridge_types.WalletReader;
pub const CouponUserReader = bridge_types.CouponUserReader;
pub const MemberCardReader = bridge_types.MemberCardReader;
pub const DistributorReader = bridge_types.DistributorReader;

pub const PageQuery = bridge_types.PageQuery;
pub const parseCouponCursor = bridge_types.parseCouponCursor;
pub const encodeCouponCursor = bridge_types.encodeCouponCursor;
pub const parsePageQuery = bridge_types.parsePageQuery;
pub const parseNonNegativeId = bridge_types.parseNonNegativeId;
pub const isValidOpenid = bridge_types.isValidOpenid;
pub const isAllowedTaskName = bridge_types.isAllowedTaskName;
pub const isSecretSettingKey = bridge_types.isSecretSettingKey;
pub const parseIdempotencyKey = bridge_types.parseIdempotencyKey;

pub fn Bridge(comptime Self: type) type {
    return struct {
        pub const routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .POST, .path = "apps/{slug}/bridge/{capability}", .handler = http.wrapHandler(Self, dispatch), .meta = .{ .auth = .public } },
            .{ .method = .GET, .path = "apps/{slug}/bridge/{capability}", .handler = http.wrapHandler(Self, dispatch), .meta = .{ .auth = .public } },
            // 契约 discovery：{api_version, capabilities:[{name,version,method,idempotent,description}]}
            .{ .method = .GET, .path = "apps/{slug}/bridge", .handler = http.wrapHandler(Self, discovery), .meta = .{ .auth = .public } },
        };

        const CapabilityDto = struct {
            name: []const u8,
            version: u16,
            method: []const u8,
            idempotent: bool,
            description: []const u8,
        };

        /// GET /api/v1/apps/{slug}/bridge — 契约 discovery（public，无敏感信息）。
        fn discovery(ctx: *http.Context) !void {
            var list = std.ArrayList(CapabilityDto).empty;
            defer list.deinit(ctx.allocator);
            for (contract.all) |c| {
                try list.append(ctx.allocator, .{
                    .name = c.name,
                    .version = c.version,
                    .method = @tagName(c.method),
                    .idempotent = c.idempotent,
                    .description = c.description,
                });
            }
            try ctx.okValue(.{ .api_version = contract.api_version, .capabilities = list.items });
        }

        fn dispatch(ctx: *http.Context) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = ctx.param("slug") orelse {
                try reject(ctx, 400, "缺少 slug");
                return;
            };
            const capability = ctx.param("capability") orelse {
                try reject(ctx, 400, "缺少 capability");
                return;
            };

            // 认证二选一：
            //   1) `Authorization: Bearer zqt....` —— 宿主注入的安装 token（见 buildInstallToken）。
            //      只认 `zqt.` 前缀：管理端 JWT 等别的 Bearer 不算安装 token，照旧回落 HMAC
            //      四头（闸门 code() 会给每个请求带 $AUTH，必须保持这一兼容）。
            //   2) X-Zweq-App-Slug / X-Zweq-Tenant / X-Zweq-Ts / X-Zweq-Signature（原 HMAC 路径）。
            // 一旦被认作安装 token 就不再回退 HMAC：坏 token → 401。
            const install_token: ?[]const u8 = if (ctx.header("Authorization")) |auth| bearerInstallToken(auth) else null;

            var tenant_text: []const u8 = "";
            var ts_text: []const u8 = "";
            var signature: []const u8 = "";
            var tenant: i64 = 0;

            if (install_token) |tok| {
                const token_parsed = parseInstallToken(tok) orelse {
                    try reject(ctx, 401, "bridge token 认证失败");
                    return;
                };
                if (!std.mem.eql(u8, token_parsed.slug, slug)) {
                    try reject(ctx, 401, "bridge token 认证失败");
                    return;
                }
                tenant = token_parsed.tenant_id;
            } else {
                const hdr_slug = ctx.header("X-Zweq-App-Slug") orelse {
                    try reject(ctx, 401, "缺少 bridge 认证头");
                    return;
                };
                tenant_text = ctx.header("X-Zweq-Tenant") orelse {
                    try reject(ctx, 401, "缺少 bridge 认证头");
                    return;
                };
                ts_text = ctx.header("X-Zweq-Ts") orelse {
                    try reject(ctx, 401, "缺少 bridge 认证头");
                    return;
                };
                signature = ctx.header("X-Zweq-Signature") orelse {
                    try reject(ctx, 401, "缺少 bridge 认证头");
                    return;
                };

                if (!std.mem.eql(u8, hdr_slug, slug)) {
                    try reject(ctx, 401, "bridge 认证失败");
                    return;
                }
                tenant = std.fmt.parseInt(i64, tenant_text, 10) catch {
                    try reject(ctx, 401, "bridge 认证失败");
                    return;
                };
                const now = zigmodu.time.wallClockSeconds(self.svc.io);
                if (!timestampFresh(now, ts_text)) {
                    try reject(ctx, 401, "bridge 时间戳超出允许窗口");
                    return;
                }
            }

            const app_opt = self.svc.get(tenant, slug) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const app = app_opt orelse {
                try reject(ctx, 401, "bridge 认证失败");
                return;
            };
            defer app.free(self.svc.allocator);

            if (install_token) |tok| {
                if (!verifyInstallToken(app.secret, tok, slug)) {
                    try reject(ctx, 401, "bridge token 认证失败");
                    return;
                }
            } else if (!verifySignature(app.secret, ctx.method.toString(), ctx.path, ts_text, tenant_text, signature)) {
                try reject(ctx, 401, "bridge 认证失败");
                return;
            }
            if (!std.mem.eql(u8, app.status, "active")) {
                try reject(ctx, 403, "App 已停用");
                return;
            }

            var parsed = manifest_mod.parse(self.svc.allocator, app.manifest, slug) catch {
                try reject(ctx, 500, "App manifest 无效");
                return;
            };
            defer parsed.deinit();
            if (!hasCapability(parsed.value.bridge, capability)) {
                try reject(ctx, 403, "bridge 能力未在 manifest.bridge 声明");
                return;
            }

            // 契约（bridge_contract.all）是 capability 的唯一事实来源；
            // 这里的 switch 序号必须和 contract.all 的顺序一一对应。
            const cap_idx = contract.indexOf(capability) orelse {
                try reject(ctx, 403, "未知的 bridge 能力");
                return;
            };
            // 写型能力（contract.idempotent == false）的 Idempotency-Key：
            // 命中 (tenant, slug, capability, key) → 原样回放第一次成功响应的 data JSON。
            var idem_key: ?[]const u8 = null;
            if (!contract.all[cap_idx].idempotent) {
                if (ctx.header("Idempotency-Key")) |raw_key| {
                    const key = parseIdempotencyKey(raw_key) orelse {
                        try reject(ctx, 400, "Idempotency-Key 不合法");
                        return;
                    };
                    const hit = self.svc.store.getIdempotency(tenant, slug, capability, key) catch |err| {
                        try db_error.sendDbError(ctx, err);
                        return;
                    };
                    if (hit) |row| {
                        defer row.free(self.svc.store.allocator);
                        ctx.setHeader("X-Idempotency-Replay", "1") catch {};
                        try ctx.ok(row.result_json);
                        return;
                    }
                    idem_key = key;
                }
            }
            switch (cap_idx) {
                0 => try auditLog(ctx, self, app.id, slug, tenant, idem_key),
                1 => try settingGet(ctx, self, &parsed.value, tenant),
                2 => try userGet(ctx, tenant),
                3 => try memberFan(ctx, tenant),
                4 => try taskEnqueue(ctx, self, tenant, slug, idem_key),
                5 => try paymentWallet(ctx, tenant),
                6 => try couponUserlist(ctx, tenant),
                7 => try memberCardView(ctx, tenant),
                8 => try distributionGet(ctx, tenant),
                9 => try bridgeBatch(ctx, self, slug, tenant, &parsed.value, app.secret),
                10 => try memberFanLogin(ctx, self, tenant, slug, idem_key),
                else => try reject(ctx, 403, "未知的 bridge 能力"),
            }
        }

        // ── capability handler 分组混入（comptime Mixin，与 api_*.zig 同款）──
        const h_read = bridge_caps_read.Mixin(Self);
        const h_write = bridge_caps_write.Mixin(Self);
        const h_batch = bridge_batch_mod.Mixin(Self);

        const auditLog = h_write.auditLog;
        const settingGet = h_read.settingGet;
        const userGet = h_read.userGet;
        const memberFan = h_read.memberFan;
        const taskEnqueue = h_write.taskEnqueue;
        const paymentWallet = h_read.paymentWallet;
        const couponUserlist = h_read.couponUserlist;
        const memberCardView = h_read.memberCardView;
        const distributionGet = h_read.distributionGet;
        const bridgeBatch = h_batch.bridgeBatch;
        const memberFanLogin = h_write.memberFanLogin;
    };
}
