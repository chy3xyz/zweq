//! App API — App 市场 list / detail / publish / rate / package / install / status / 评分审核（按资源组拆分自 api.zig 单体；处理函数正文逐字搬运）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../../middleware_auth.zig");
const audit_svc = @import("../../audit/service.zig");
const manifest_mod = @import("../kernel/manifest.zig");
const url_guard = @import("../../../http/url_guard.zig");
const payment_service = @import("../../payment/service.zig");
const permission_seed = @import("../../permission/seed.zig");
const service = @import("../kernel/service.zig");
const market_dto = @import("../kernel/market_dto.zig");
const api_dto = @import("../kernel/api_dto.zig");

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;
        const Service = ApiT.ServiceType;

        // 共享辅助（api_shared.zig 混入）—— 保留原单体中的裸名调用形式。
        const auditDo = ApiT.auditDo;
        const tenantScope = ApiT.tenantScope;
        const slugOf = ApiT.slugOf;
        const sendErr = ApiT.sendErr;

        pub fn marketList(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            const inc_raw = ctx.queryParam("include_unpublished") orelse "";
            const include_unpublished = (std.mem.eql(u8, inc_raw, "1") or std.ascii.eqlIgnoreCase(inc_raw, "true")) and ctx.permissionMatches("apps:write");
            const query = Service.MarketQuery{
                .q = ctx.queryParam("q") orelse "",
                .category = ctx.queryParam("category") orelse "",
                .sort = ctx.queryParam("sort") orelse "installs",
                .page = params.page,
                .page_size = params.page_size,
                .include_unpublished = include_unpublished,
            };
            const page = self.svc.listMarket(query) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                for (page.items) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(page.items);
            }
            var dtos = std.ArrayList(market_dto.MarketItemDto).empty;
            defer dtos.deinit(ctx.allocator);
            for (page.items) |r| {
                var d = market_dto.marketItemDto(r);
                if (self.svc.get(tid, r.slug) catch null) |app| {
                    defer app.free(self.svc.allocator);
                    d.installed = std.mem.eql(u8, app.install_state, "installed");
                }
                try dtos.append(ctx.allocator, d);
            }

            // 分类全集（不受当前 category 过滤影响）供前端筛选下拉用。
            var cats = std.ArrayList([]const u8).empty;
            defer cats.deinit(ctx.allocator);
            if (self.svc.listMarket(.{ .page = 1, .page_size = 100 }) catch null) |all| {
                defer {
                    for (all.items) |r| r.free(self.svc.allocator);
                    self.svc.allocator.free(all.items);
                }
                for (all.items) |r| {
                    var seen = false;
                    for (cats.items) |c| {
                        if (std.mem.eql(u8, c, r.category)) {
                            seen = true;
                            break;
                        }
                    }
                    if (!seen) try cats.append(ctx.allocator, try ctx.allocator.dupe(u8, r.category));
                }
            }

            try ctx.okValue(.{ .items = dtos.items, .total = page.total, .page = params.page, .page_size = params.page_size, .categories = cats.items });
        }

        pub fn marketDetail(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const opt = self.svc.getMarketItem(slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            const item = opt orelse {
                try ctx.sendErrorResponse(404, 404, "市场上没有这个 App");
                return;
            };
            defer item.free(self.svc.allocator);

            const ratings = self.svc.marketRatings(slug, 20) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                for (ratings) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(ratings);
            }
            var rdtos = std.ArrayList(market_dto.MarketRatingDto).empty;
            defer rdtos.deinit(ctx.allocator);
            for (ratings) |r| try rdtos.append(ctx.allocator, .{ .id = r.id, .stars = r.stars, .comment = r.comment, .reply = r.reply, .reply_at = r.reply_at, .hidden = r.hidden, .created_at = r.created_at });

            var my_dto: ?market_dto.MarketRatingDto = null;
            // 注意：free 不能放 if 捕获块里（块结束就执行 → my_dto 的 comment/reply 成悬垂；
            // CI 上表现为 detail 的 JSON stringify 读到非法 UTF-8 直接 panic）。挂到函数作用域。
            const my_opt = self.svc.myMarketRating(tid, slug) catch null;
            defer if (my_opt) |my| my.free(self.svc.allocator);
            if (my_opt) |my| {
                my_dto = .{ .id = my.id, .stars = my.stars, .comment = my.comment, .reply = my.reply, .reply_at = my.reply_at, .hidden = my.hidden, .created_at = my.created_at };
            }

            var idto = market_dto.marketItemDto(item);
            if (self.svc.get(tid, slug) catch null) |app| {
                defer app.free(self.svc.allocator);
                idto.installed = std.mem.eql(u8, app.install_state, "installed");
            }
            try ctx.okValue(.{ .item = idto, .ratings = rdtos.items, .my_rating = my_dto });
        }

        pub fn marketPublish(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const req = ctx.bindJson(market_dto.MarketPublishReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.slug);
                ctx.allocator.free(req.name);
                ctx.allocator.free(req.summary);
                ctx.allocator.free(req.description);
                ctx.allocator.free(req.category);
                ctx.allocator.free(req.author);
                ctx.allocator.free(req.version);
                ctx.allocator.free(req.icon);
                ctx.allocator.free(req.homepage);
            }
            const id = self.svc.publishMarketItem(.{
                .slug = req.slug,
                .name = req.name,
                .summary = req.summary,
                .description = req.description,
                .category = req.category,
                .author = req.author,
                .version = req.version,
                .icon = req.icon,
                .homepage = req.homepage,
                .price_cents = req.price_cents,
                .published = req.published,
            }) catch |err| switch (err) {
                error.InvalidSlug => {
                    try ctx.sendErrorResponse(400, 400, "slug 不合法（小写字母/数字/-/_，≤64）");
                    return;
                },
                error.InvalidName => {
                    try ctx.sendErrorResponse(400, 400, "name 为空");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .id = id, .slug = req.slug });
            self.auditDo(ctx, "apps.market.publish", req.slug);
        }

        pub fn marketRate(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(market_dto.MarketRateReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.comment);
            self.svc.rateMarket(tid, slug, req.stars, req.comment) catch |err| switch (err) {
                error.InvalidRating => {
                    try ctx.sendErrorResponse(400, 400, "stars 必须是 1–5");
                    return;
                },
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "市场上没有这个 App");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .slug = slug, .stars = req.stars });
            self.auditDo(ctx, "apps.market.rate", slug);
        }

        /// POST app-market/{slug}/package — 上架者上传安装包（zip body）。
        pub fn marketUploadPackage(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            const body = ctx.body orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 zip 请求体（Content-Type: application/zip）");
                return;
            };
            self.svc.saveMarketPackage(slug, body) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "市场上没有这个 App");
                    return;
                },
                error.EmptyPackage => {
                    try ctx.sendErrorResponse(400, 400, "zip 为空");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .slug = slug, .size = body.len });
            self.auditDo(ctx, "apps.market.package", slug);
        }

        /// POST app-market/{slug}/install — 从市场上该条目的安装包安装（读 .market/<slug>.zip → install）。
        pub fn marketInstall(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const out = self.svc.installFromMarket(tid, slug) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "市场上没有这个 App");
                    return;
                },
                error.PackageNotFound => {
                    try ctx.sendErrorResponse(400, 400, "市场条目还没有安装包（先 POST /package 上传 zip）");
                    return;
                },
                error.EmptyPackage => {
                    try ctx.sendErrorResponse(400, 400, "zip 为空");
                    return;
                },
                error.PackageBadZip => {
                    try ctx.sendErrorResponse(400, 400, "zip 不合法");
                    return;
                },
                error.PackageUnsafeEntry => {
                    try ctx.sendErrorResponse(400, 400, "zip 含不安全路径（绝对路径 / .. / 反斜杠）");
                    return;
                },
                error.PackageTooLarge => {
                    try ctx.sendErrorResponse(413, 413, "zip 过大（解压后 >128MB 或 >20000 条目）");
                    return;
                },
                error.PackageNoManifest => {
                    try ctx.sendErrorResponse(400, 400, "包内缺 manifest.json");
                    return;
                },
                error.PackageInvalidManifest => {
                    try ctx.sendErrorResponse(400, 400, "manifest.json 不合法");
                    return;
                },
                error.InvalidSlug => {
                    try ctx.sendErrorResponse(400, 400, "manifest.slug 不合法（小写字母/数字/-/_，≤64）");
                    return;
                },
                error.InvalidName => {
                    try ctx.sendErrorResponse(400, 400, "manifest.name 为空");
                    return;
                },
                error.AlreadyInstalled => {
                    try ctx.sendErrorResponse(409, 409, "该 App 已安装");
                    return;
                },
                error.InstallFailed => {
                    try ctx.sendErrorResponse(500, 500, "安装失败（迁移出错，install_state=failed）");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            defer self.svc.allocator.free(out.slug);

            if (self.svc.get(tid, out.slug) catch null) |row| {
                defer row.free(self.svc.allocator);
                if (self.role_store) |rs| {
                    if (manifest_mod.parse(ctx.allocator, row.manifest, out.slug)) |parsed| {
                        defer parsed.deinit();
                        if (parsed.value.permissions.len > 0) {
                            _ = permission_seed.ensureAppPermissions(self.svc.allocator, self.svc.io, rs, tid, parsed.value.permissions) catch |err| {
                                std.log.warn("[apps] market install 权限补种失败 slug={s} err={s}", .{ out.slug, @errorName(err) });
                            };
                        }
                    } else |_| {}
                }
                if (self.supervisor) |sup| {
                    sup.clearSuppression(out.slug);
                    sup.start(out.slug, row.manifest, row.base_url, row.tenant_id, row.secret) catch |err| switch (err) {
                        error.NoServerCmd => {},
                        error.InvalidManifest => {},
                        error.ShuttingDown => {},
                        else => std.log.warn("[apps] market install 后启动 sidecar 失败 slug={s} err={s}", .{ out.slug, @errorName(err) }),
                    };
                }
            }

            self.svc.autoSubscribeDefault(tid, out.slug);
            try ctx.okValue(.{ .slug = out.slug, .files = out.files, .migrations = out.migrations, .install_state = "installed" });
            self.auditDo(ctx, "apps.market.install", out.slug);
        }

        /// POST app-market/{slug}/status — 上架 / 下架。
        pub fn marketStatus(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(market_dto.MarketStatusReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            self.svc.setMarketPublished(slug, req.published) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "市场上没有这个 App");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .slug = slug, .published = req.published });
            self.auditDo(ctx, if (req.published) "apps.market.publish_status" else "apps.market.unpublish", slug);
        }

        /// DELETE app-market/{slug}/rate — 删除「我的评分」。
        pub fn marketRateDelete(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const deleted = self.svc.deleteMyMarketRating(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            if (!deleted) {
                try ctx.sendErrorResponse(404, 404, "你还没有评过分");
                return;
            }
            try ctx.okValue(.{ .slug = slug, .deleted = true });
            self.auditDo(ctx, "apps.market.rate.delete", slug);
        }

        /// POST app-market/{slug}/ratings/{id}/reply — 管理员回复评论。
        pub fn marketRatingReply(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "id 不合法");
                return;
            };
            const req = ctx.bindJson(market_dto.MarketReplyReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.reply);
            self.svc.moderateMarketRating(slug, id, req.reply, null) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "评分不存在");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .id = id, .reply = req.reply });
            self.auditDo(ctx, "apps.market.rating.reply", slug);
        }

        /// POST app-market/{slug}/ratings/{id}/hidden — 审核（屏蔽 / 恢复评分）。
        pub fn marketRatingHidden(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "id 不合法");
                return;
            };
            const req = ctx.bindJson(market_dto.MarketHiddenReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            self.svc.moderateMarketRating(slug, id, null, req.hidden) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "评分不存在");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .id = id, .hidden = req.hidden });
            self.auditDo(ctx, "apps.market.rating.hidden", slug);
        }
    };
}
