-- apps/shop migrations/catalog — 从内置 shop 的 zent schema 导出的表结构（5 张）

CREATE TABLE "shop_category" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "name" TEXT NOT NULL,
  "parent_id" INTEGER NOT NULL DEFAULT 0,
  "sort" INTEGER NOT NULL DEFAULT 0,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_product" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "category_id" INTEGER NOT NULL DEFAULT 0,
  "name" TEXT NOT NULL,
  "image" TEXT NOT NULL DEFAULT '',
  "images" TEXT NOT NULL DEFAULT '[]',
  "content" TEXT NOT NULL DEFAULT '',
  "price" TEXT NOT NULL DEFAULT '0',
  "original_price" TEXT NOT NULL DEFAULT '0',
  "stock" INTEGER NOT NULL DEFAULT 0,
  "sales" INTEGER NOT NULL DEFAULT 0,
  "status" INTEGER NOT NULL DEFAULT 1,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_product_sku" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "product_id" INTEGER NOT NULL,
  "spec_json" TEXT NOT NULL DEFAULT '[]',
  "image" TEXT NOT NULL DEFAULT '',
  "price" TEXT NOT NULL DEFAULT '0',
  "stock" INTEGER NOT NULL DEFAULT 0,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_comment" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "order_product_id" INTEGER NOT NULL,
  "product_id" INTEGER NOT NULL,
  "openid" TEXT NOT NULL,
  "star" INTEGER NOT NULL DEFAULT 5,
  "content" TEXT NOT NULL DEFAULT '',
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_favorite" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "openid" TEXT NOT NULL,
  "product_id" INTEGER NOT NULL,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);
