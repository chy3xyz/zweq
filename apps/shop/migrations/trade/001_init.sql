-- apps/shop migrations/trade — 从内置 shop 的 zent schema 导出的表结构（6 张）

CREATE TABLE "shop_cart" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "openid" TEXT NOT NULL,
  "product_id" INTEGER NOT NULL,
  "sku_id" INTEGER NOT NULL,
  "quantity" INTEGER NOT NULL DEFAULT 1,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_address" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "openid" TEXT NOT NULL,
  "name" TEXT NOT NULL,
  "mobile" TEXT NOT NULL,
  "region" TEXT NOT NULL,
  "detail" TEXT NOT NULL,
  "is_default" INTEGER NOT NULL DEFAULT 0,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_order" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "order_no" TEXT NOT NULL,
  "client_trade_no" TEXT NOT NULL DEFAULT '',
  "openid" TEXT NOT NULL,
  "total_amount" TEXT NOT NULL DEFAULT '0',
  "pay_amount" TEXT NOT NULL DEFAULT '0',
  "status" INTEGER NOT NULL DEFAULT 0,
  "address_json" TEXT NOT NULL DEFAULT '{}',
  "express_company" TEXT NOT NULL DEFAULT '',
  "express_no" TEXT NOT NULL DEFAULT '',
  "paid_at" INTEGER NOT NULL DEFAULT 0,
  "pickup_type" TEXT NOT NULL DEFAULT 'delivery',
  "pickup_code" TEXT NOT NULL DEFAULT '',
  "store_id" INTEGER NOT NULL DEFAULT 0,
  "groupon_team_id" INTEGER NOT NULL DEFAULT 0,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_order_product" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "order_id" INTEGER NOT NULL,
  "product_id" INTEGER NOT NULL,
  "sku_id" INTEGER NOT NULL,
  "name" TEXT NOT NULL,
  "image" TEXT NOT NULL DEFAULT '',
  "spec_json" TEXT NOT NULL DEFAULT '[]',
  "price" TEXT NOT NULL DEFAULT '0',
  "quantity" INTEGER NOT NULL DEFAULT 1,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_refund" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "order_id" INTEGER NOT NULL,
  "openid" TEXT NOT NULL,
  "reason" TEXT NOT NULL,
  "amount" TEXT NOT NULL DEFAULT '0',
  "status" INTEGER NOT NULL DEFAULT 0,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_pickup_guard" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "order_id" INTEGER NOT NULL,
  "fails" INTEGER NOT NULL DEFAULT 0,
  "locked_until" INTEGER NOT NULL DEFAULT 0,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE UNIQUE INDEX "ShopPickupGuard_order_id" ON "shop_pickup_guard" ("order_id");
