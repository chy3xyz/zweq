//! App 持久层 · 市场条目（平台级目录）+ 租户评分：AppsStore 的 Ops(Store) 方法组（方法体逐字搬运）。

const zent = @import("zent");
const crud = zent.crud_helpers;
const rows = @import("persistence_rows.zig");
const MarketItemRow = rows.MarketItemRow;
const MarketItemInput = rows.MarketItemInput;
const MarketRatingRow = rows.MarketRatingRow;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── App 市场（平台级目录 + 租户评分）──────────────────────

        fn dupMarketItem(self: *Store, e: anytype) !MarketItemRow {
            const slug = try self.allocator.dupe(u8, e.slug);
            errdefer self.allocator.free(slug);
            const name = try self.allocator.dupe(u8, e.name);
            errdefer self.allocator.free(name);
            const summary = try self.allocator.dupe(u8, e.summary);
            errdefer self.allocator.free(summary);
            const description = try self.allocator.dupe(u8, e.description);
            errdefer self.allocator.free(description);
            const category = try self.allocator.dupe(u8, e.category);
            errdefer self.allocator.free(category);
            const author = try self.allocator.dupe(u8, e.author);
            errdefer self.allocator.free(author);
            const version = try self.allocator.dupe(u8, e.version);
            errdefer self.allocator.free(version);
            const icon = try self.allocator.dupe(u8, e.icon);
            errdefer self.allocator.free(icon);
            const homepage = try self.allocator.dupe(u8, e.homepage);
            errdefer self.allocator.free(homepage);
            return .{
                .id = e.id,
                .slug = slug,
                .name = name,
                .summary = summary,
                .description = description,
                .category = category,
                .author = author,
                .version = version,
                .icon = icon,
                .homepage = homepage,
                .price_cents = e.price_cents,
                .installs = e.installs,
                .rating_sum = e.rating_sum,
                .rating_count = e.rating_count,
                .published = e.published,
                .created_at = e.created_at orelse 0,
                .updated_at = e.updated_at orelse 0,
            };
        }

        pub fn listMarketItems(self: *Store) ![]MarketItemRow {
            var q = self.client.app_market_item.Query();
            defer q.deinit();
            _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("installs")});
            var paged = try q.paged(1, 500);
            defer paged.deinit();
            var out = try self.allocator.alloc(MarketItemRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = try dupMarketItem(self, e);
                n += 1;
            }
            return out;
        }

        pub fn getMarketItem(self: *Store, slug: []const u8) !?MarketItemRow {
            const preds = self.client.app_market_item.predicates;
            var e = (try crud.first(self.client.app_market_item, .{preds.slugEQ(.{ .string = slug })})) orelse return null;
            defer self.client.app_market_item.deinitRow(&e);
            return try dupMarketItem(self, e);
        }

        pub fn upsertMarketItem(self: *Store, in: MarketItemInput, now: i64) !i64 {
            if (try self.getMarketItem(in.slug)) |row| {
                defer row.free(self.allocator);
                const preds = self.client.app_market_item.predicates;
                _ = try crud.update(self.client.app_market_item, .{
                    .name = in.name,
                    .summary = in.summary,
                    .description = in.description,
                    .category = in.category,
                    .author = in.author,
                    .version = in.version,
                    .icon = in.icon,
                    .homepage = in.homepage,
                    .price_cents = in.price_cents,
                    .published = in.published,
                    .updated_at = now,
                }, .{preds.idEQ(.{ .int = row.id })});
                return row.id;
            }
            var row = try crud.create(self.client.app_market_item, .{
                .tenant_id = 0,
                .slug = in.slug,
                .name = in.name,
                .summary = in.summary,
                .description = in.description,
                .category = in.category,
                .author = in.author,
                .version = in.version,
                .icon = in.icon,
                .homepage = in.homepage,
                .price_cents = in.price_cents,
                .installs = 0,
                .rating_sum = 0,
                .rating_count = 0,
                .published = in.published,
                .created_at = now,
                .updated_at = now,
            });
            defer self.client.app_market_item.deinitRow(&row);
            return row.id;
        }

        /// 安装量 +1（市场里有该 slug 才计）。
        pub fn bumpMarketInstalls(self: *Store, slug: []const u8, now: i64) !void {
            if (try self.getMarketItem(slug)) |row| {
                defer row.free(self.allocator);
                const preds = self.client.app_market_item.predicates;
                _ = try crud.update(self.client.app_market_item, .{
                    .installs = row.installs + 1,
                    .updated_at = now,
                }, .{preds.idEQ(.{ .int = row.id })});
            }
        }

        pub fn addMarketRatingSum(self: *Store, slug: []const u8, sum_delta: i64, count_delta: i64, now: i64) !void {
            if (try self.getMarketItem(slug)) |row| {
                defer row.free(self.allocator);
                const preds = self.client.app_market_item.predicates;
                const new_sum: i64 = if (row.rating_sum + sum_delta < 0) 0 else row.rating_sum + sum_delta;
                const new_count: i64 = if (row.rating_count + count_delta < 0) 0 else row.rating_count + count_delta;
                _ = try crud.update(self.client.app_market_item, .{
                    .rating_sum = new_sum,
                    .rating_count = new_count,
                    .updated_at = now,
                }, .{preds.idEQ(.{ .int = row.id })});
            }
        }

        pub fn getMarketRating(self: *Store, tenant_id: i64, slug: []const u8) !?MarketRatingRow {
            const preds = self.client.app_market_rating.predicates;
            var e = (try crud.first(self.client.app_market_rating, .{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.slugEQ(.{ .string = slug }),
            })) orelse return null;
            defer self.client.app_market_rating.deinitRow(&e);
            return .{
                .id = e.id,
                .tenant_id = e.tenant_id,
                .slug = try self.allocator.dupe(u8, e.slug),
                .stars = e.stars,
                .comment = try self.allocator.dupe(u8, e.comment),
                .reply = try self.allocator.dupe(u8, e.reply),
                .reply_at = e.reply_at,
                .hidden = e.hidden,
                .created_at = e.created_at orelse 0,
                .updated_at = e.updated_at orelse 0,
            };
        }

        pub fn insertMarketRating(self: *Store, tenant_id: i64, slug: []const u8, stars: i64, comment: []const u8, now: i64) !i64 {
            var row = try crud.create(self.client.app_market_rating, .{
                .tenant_id = tenant_id,
                .slug = slug,
                .stars = stars,
                .comment = comment,
                .created_at = now,
                .updated_at = now,
            });
            defer self.client.app_market_rating.deinitRow(&row);
            return row.id;
        }

        pub fn updateMarketRating(self: *Store, id: i64, stars: i64, comment: []const u8, now: i64) !void {
            const preds = self.client.app_market_rating.predicates;
            _ = try crud.update(self.client.app_market_rating, .{
                .stars = stars,
                .comment = comment,
                .updated_at = now,
            }, .{preds.idEQ(.{ .int = id })});
        }

        pub fn listMarketRatings(self: *Store, slug: []const u8, limit: usize) ![]MarketRatingRow {
            var q = self.client.app_market_rating.Query();
            defer q.deinit();
            const preds = self.client.app_market_rating.predicates;
            _ = try q.Where(.{preds.slugEQ(.{ .string = slug })});
            _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("id")});
            var paged = try q.paged(1, limit);
            defer paged.deinit();
            var out = try self.allocator.alloc(MarketRatingRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = .{
                    .id = e.id,
                    .tenant_id = e.tenant_id,
                    .slug = try self.allocator.dupe(u8, e.slug),
                    .stars = e.stars,
                    .comment = try self.allocator.dupe(u8, e.comment),
                    .reply = try self.allocator.dupe(u8, e.reply),
                    .reply_at = e.reply_at,
                    .hidden = e.hidden,
                    .created_at = e.created_at orelse 0,
                    .updated_at = e.updated_at orelse 0,
                };
                n += 1;
            }
            return out;
        }

        pub fn setMarketPublished(self: *Store, slug: []const u8, published: bool, now: i64) !usize {
            const preds = self.client.app_market_item.predicates;
            return crud.update(self.client.app_market_item, .{
                .published = published,
                .updated_at = now,
            }, .{preds.slugEQ(.{ .string = slug })});
        }

        pub fn getMarketRatingById(self: *Store, id: i64) !?MarketRatingRow {
            const preds = self.client.app_market_rating.predicates;
            var e = (try crud.first(self.client.app_market_rating, .{preds.idEQ(.{ .int = id })})) orelse return null;
            defer self.client.app_market_rating.deinitRow(&e);
            return .{
                .id = e.id,
                .tenant_id = e.tenant_id,
                .slug = try self.allocator.dupe(u8, e.slug),
                .stars = e.stars,
                .comment = try self.allocator.dupe(u8, e.comment),
                .reply = try self.allocator.dupe(u8, e.reply),
                .reply_at = e.reply_at,
                .hidden = e.hidden,
                .created_at = e.created_at orelse 0,
                .updated_at = e.updated_at orelse 0,
            };
        }

        pub fn setMarketRatingReply(self: *Store, id: i64, reply: []const u8, now: i64) !void {
            const preds = self.client.app_market_rating.predicates;
            _ = try crud.update(self.client.app_market_rating, .{
                .reply = reply,
                .reply_at = now,
                .updated_at = now,
            }, .{preds.idEQ(.{ .int = id })});
        }

        pub fn setMarketRatingHidden(self: *Store, id: i64, hidden: bool, now: i64) !void {
            const preds = self.client.app_market_rating.predicates;
            _ = try crud.update(self.client.app_market_rating, .{
                .hidden = hidden,
                .updated_at = now,
            }, .{preds.idEQ(.{ .int = id })});
        }

        pub fn deleteMarketRating(self: *Store, id: i64) !void {
            const preds = self.client.app_market_rating.predicates;
            _ = try crud.delete(self.client.app_market_rating, .{preds.idEQ(.{ .int = id })});
        }
    };
}
