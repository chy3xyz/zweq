-- apps/shop migrations/content — 从内置 shop 的 zent schema 导出的表结构（2 张）

CREATE TABLE "shop_article" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "title" TEXT NOT NULL,
  "content" TEXT NOT NULL DEFAULT '',
  "status" INTEGER NOT NULL DEFAULT 1,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_webhook" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "url" TEXT NOT NULL,
  "events" TEXT NOT NULL DEFAULT 'order.paid',
  "status" INTEGER NOT NULL DEFAULT 1,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);
