//! 内容与门店域处理器：门店自提/文章/webhook/AI 助手/C 端登录（拆分自原 ShopApi 巨型单体，处理函数正文逐字搬运）
const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../../apps_core.zig").middleware.auth;
const mw_rate = @import("../../../apps_core.zig").middleware.rate_limit;
const url_guard = @import("../../../apps_core.zig").http.url_guard;
const user_svc = @import("../../../apps_core.zig").user.service;
const audit_svc = @import("../../../apps_core.zig").audit.service;
const member_persist = @import("../../../apps_core.zig").member.persistence;
const setting_store_mod = @import("../../../apps_core.zig").setting.persistence;
const payment_service = @import("../../../apps_core.zig").payment.service;
const service = @import("../../../shop_service.zig");

// DTO / toXxxDto 映射器在本域 model.zig（经 dto 并回同名作用域）。
const dto = @import("model.zig");
const db_error = @import("../../../apps_core.zig").middleware.db_error;
const OutletReq = dto.OutletReq;
const OutletDto = dto.OutletDto;
const toOutletDto = dto.toOutletDto;
const ArticleReq = dto.ArticleReq;
const ArticleDto = dto.ArticleDto;
const toArticleDto = dto.toArticleDto;
const AssistantReq = dto.AssistantReq;
const WebhookReq = dto.WebhookReq;
const WebhookDto = dto.WebhookDto;
const toWebhookDto = dto.toWebhookDto;
const CLoginReq = dto.CLoginReq;

/// 混入宿主：对宿主成员（setAuditActor / requireAdmin / tenantScope /
/// cOpenid）的跨文件调用已改写为 ApiT.xxx 形式。
pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn outletList(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const account_id = ctx.queryInt(i64, "account_id", 0);
            const rows = self.svc.listOutlets(tid, account_id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                if (rows.len > 0) self.svc.allocator.free(rows);
            }
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, rows, OutletDto, toOutletDto);
            try ctx.okValue(dtos);
        }

        pub fn outletCreate(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = ApiT.tenantScope(ctx, self);
            const req = ctx.bindJson(OutletReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.name);
                ctx.allocator.free(req.address);
                ctx.allocator.free(req.mobile);
            }
            const id = self.svc.createOutlet(tid, req.account_id, req.name, req.address, req.mobile) catch |err| {
                try ctx.sendErrorResponse(400, 400, @errorName(err));
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "shop.outlet.create", "shop_outlet", id, "创建门店", zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.okValue(.{ .id = id });
        }

        pub fn outletDelete(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的门店 ID");
                return;
            };
            self.svc.deleteOutlet(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "shop.outlet.delete", "shop_outlet", id, "删除门店", zigmodu.http.RequestUtil.getRealIp(ctx), true, ApiT.tenantScope(ctx, self));
            try ctx.ok("null");
        }

        pub fn articleList(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const account_id = ctx.queryInt(i64, "account_id", 0);
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 50 });
            var result = self.svc.listArticles(params.page, params.page_size, tid, account_id, true) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer result.free(self.svc.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, ArticleDto, toArticleDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        pub fn articleDetail(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的文章 ID");
                return;
            };
            const a_opt = self.svc.getArticle(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            const a = a_opt orelse {
                try ctx.sendErrorResponse(404, 404, "文章不存在");
                return;
            };
            defer a.free(self.svc.allocator);
            try ctx.okValue(toArticleDto(a));
        }

        pub fn articleCreate(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = ApiT.tenantScope(ctx, self);
            const req = ctx.bindJson(ArticleReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.title);
                ctx.allocator.free(req.content);
            }
            const id = self.svc.createArticle(tid, req.account_id, req.title, req.content) catch |err| {
                try ctx.sendErrorResponse(400, 400, @errorName(err));
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "shop.article.create", "shop_article", id, "发布文章", zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.okValue(.{ .id = id });
        }

        pub fn articleDelete(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的文章 ID");
                return;
            };
            self.svc.deleteArticle(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "shop.article.delete", "shop_article", id, "删除文章", zigmodu.http.RequestUtil.getRealIp(ctx), true, ApiT.tenantScope(ctx, self));
            try ctx.ok("null");
        }

        pub fn adminArticles(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);
            const account_id = ctx.queryInt(i64, "account_id", 0);
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            var result = self.svc.listArticles(params.page, params.page_size, tid, account_id, false) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer result.free(self.svc.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, ArticleDto, toArticleDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        pub fn aiAssistant(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const req = ctx.bindJson(AssistantReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.openid);
                ctx.allocator.free(req.question);
            }
            const reply = self.svc.assistant(ctx.allocator, tid, req.account_id, req.openid, req.question) catch |err| {
                try ctx.sendErrorResponse(400, 400, @errorName(err));
                return;
            };
            defer ctx.allocator.free(reply);
            try ctx.okValue(.{ .reply = reply });
        }

        pub fn webhookCreate(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = ApiT.tenantScope(ctx, self);
            const req = ctx.bindJson(WebhookReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.url);
                ctx.allocator.free(req.events);
            }
            // SSRF 基线：该 URL 会被服务端 webhook 推送主动请求，只允许 http(s) 且非字面内网地址。
            if (!url_guard.isAcceptableOutboundUrl(req.url)) {
                try ctx.sendErrorResponse(400, 400, "Webhook 地址不允许（需 http(s) 且非内网地址）");
                return;
            }
            const id = self.svc.createWebhook(tid, req.account_id, req.url, req.events) catch |err| {
                try ctx.sendErrorResponse(400, 400, @errorName(err));
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "shop.webhook.create", "shop_webhook", id, "创建 Webhook", zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.okValue(.{ .id = id });
        }

        pub fn webhookList(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);
            const account_id = ctx.queryInt(i64, "account_id", 0);
            const rows = self.svc.listWebhooks(tid, account_id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                if (rows.len > 0) self.svc.allocator.free(rows);
            }
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, rows, WebhookDto, toWebhookDto);
            try ctx.okValue(dtos);
        }

        pub fn webhookDelete(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的 Webhook ID");
                return;
            };
            self.svc.deleteWebhook(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "shop.webhook.delete", "shop_webhook", id, "删除 Webhook", zigmodu.http.RequestUtil.getRealIp(ctx), true, ApiT.tenantScope(ctx, self));
            try ctx.ok("null");
        }

        /// C 端登录：openid 必须是粉丝 → 签发 C-token（roles=["fan"]）。
        pub fn cLogin(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const req = ctx.bindJson(CLoginReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.openid);
            // 校验 openid 是粉丝（防任意签发）。
            const fan_opt = self.fan_store.getByOpenid(tid, req.account_id, req.openid) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            if (fan_opt == null) {
                const now = zigmodu.time.wallClockSeconds(self.svc.io);
                _ = self.fan_store.upsert(tid, req.account_id, req.openid, "", "小程序用户", "", true, now, now) catch |db_err| {
                    try db_error.sendDbError(ctx, db_err);
                    return;
                };
            } else {
                fan_opt.?.free(self.svc.allocator);
            }
            const token = self.user_svc.sec.module.generateTokenWithTenant(req.openid, &.{"fan"}, "0") catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer self.user_svc.sec.module.allocator.free(token);
            try ctx.okValue(.{ .token = token });
        }
    };
}
