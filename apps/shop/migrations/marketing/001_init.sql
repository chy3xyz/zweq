-- apps/shop migrations/marketing — 从内置 shop 的 zent schema 导出的表结构（6 张）

CREATE TABLE "shop_outlet" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "name" TEXT NOT NULL,
  "address" TEXT NOT NULL DEFAULT '',
  "mobile" TEXT NOT NULL DEFAULT '',
  "status" INTEGER NOT NULL DEFAULT 1,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_balance_plan" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "name" TEXT NOT NULL,
  "amount" TEXT NOT NULL DEFAULT '0',
  "bonus" TEXT NOT NULL DEFAULT '0',
  "status" INTEGER NOT NULL DEFAULT 1,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_groupon" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "product_id" INTEGER NOT NULL,
  "group_price" TEXT NOT NULL DEFAULT '0',
  "group_size" INTEGER NOT NULL DEFAULT 2,
  "start_at" INTEGER NOT NULL DEFAULT 0,
  "end_at" INTEGER NOT NULL DEFAULT 0,
  "status" INTEGER NOT NULL DEFAULT 1,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_groupon_team" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "activity_id" INTEGER NOT NULL,
  "leader_openid" TEXT NOT NULL,
  "current" INTEGER NOT NULL DEFAULT 1,
  "status" INTEGER NOT NULL DEFAULT 0,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_invite_gift" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "target_count" INTEGER NOT NULL DEFAULT 1,
  "reward_type" TEXT NOT NULL DEFAULT 'points',
  "reward_value" INTEGER NOT NULL DEFAULT 0,
  "status" INTEGER NOT NULL DEFAULT 1,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE TABLE "shop_invite_record" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "tenant_id" INTEGER NOT NULL DEFAULT 1,
  "account_id" INTEGER NOT NULL,
  "inviter_openid" TEXT NOT NULL,
  "invitee_openid" TEXT NOT NULL,
  "created_at" BIGINT DEFAULT (unixepoch()),
  "updated_at" BIGINT DEFAULT (unixepoch())
);

CREATE UNIQUE INDEX "ShopInviteRecord_tenant_id_invitee_openid" ON "shop_invite_record" ("tenant_id", "invitee_openid");
