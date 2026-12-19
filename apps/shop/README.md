# apps/shop — 商城 App 版（迁移中，v0.2 · Zig zmodu modulith）

从内置 `src/modules/shop`（7,041 行 / 19 表 / 66 路由）迁出：**content 13/13 · catalog 9/9 = 22/66**（trade 0/31、marketing 0/13 待迁）。
sidecar 是 **Zig + zmodu modulith** 程序（自有 `build.zig` / `build.zig.zon`，不 import 主仓 `src/modules`），
数据在宿主注入的 `ZWEQ_APP_DB`（App 私有 SQLite，zent sqlite driver）里。

## 已迁（可用的旧路径，经 `legacy_prefix: /api/v1/shop` 冒名接管）

| module | 旧路径（/api/v1/shop/...） | sidecar 内部路径 |
|---|---|---|
| content | GET articles, GET articles/{id} | /content/articles, /content/articles/{id} |
| content | GET admin/articles, POST admin/articles, DELETE admin/articles/{id} | /content/admin/articles … |
| content | GET outlets, POST admin/outlets, DELETE admin/outlets/{id} | /content/outlets, /content/admin/outlets … |
| content | POST admin/webhooks, GET admin/webhooks, DELETE admin/webhooks/{id} | /content/admin/webhooks … |
| content | POST ai/assistant | /content/ai/assistant |
| content | POST auth/login | /content/auth/login |
| catalog | GET categories, POST categories, DELETE categories/{id} | /catalog/categories, /catalog/categories/{id} |
| catalog | GET products, GET products/{id}, POST products, PUT products/{id}, DELETE products/{id} | /catalog/products, /catalog/products/{id} |
| catalog | GET admin/products（?status=0/1 过滤） | /catalog/admin/products |

共 **22 条**：content 13（articles 5 + outlets 3 + webhooks 3 + ai/assistant 1 + auth/login 1）+ catalog 9（categories 3 + products 5 + admin/products 1）。
content 已 13/13 全迁；`/api/v1/shop/ai/assistant`、`/api/v1/shop/auth/login` 不再是 501。

还没迁的旧路由：
- trade / marketing 的 module 没有在 manifest 里声明 → 旧路径 `/api/v1/shop/orders` 之类仍落回宿主 shop（legacy alias 只接管已声明的 module）。

## 构建 / 运行 / 打包

```bash
cd apps/shop && zig build          # → apps/shop/zig-out/bin/shop-sidecar（Zig 0.17.1）
cd apps/shop && zig build test     # 21 tests
ZWEQ_APP_DB=/abs/shop.db ./apps/shop/zig-out/bin/shop-sidecar 39010
python3 scripts/pack_app.py apps/shop --app-dir /abs/apps-install/shop --out dist/apps
# 上传安装：POST /api/v1/apps/install  (zip body)
```

- port 优先级：argv[1] > env `ZWEQ_APP_PORT` > 39010。
- env：`ZWEQ_APP_DB`（sqlite 路径）、`ZWEQ_APP_SLUG`；HMAC secret 默认与 manifest 一致（`shop-app-secret-dev`），可用 `ZWEQ_APP_SECRET` 覆盖。
  supervisor 另注入 `ZWEQ_APP_TOKEN`（安装 token，调宿主 bridge）与 `ZWEQ_APP_HOST_BASE`（宿主 loopback 入口，如 `http://127.0.0.1:8000`；
  app_proxy 还给 sidecar 透传 `X-Zweq-Host` 只在没 env 时兜底）。
- manifest `server.cmd` = `{{APP_DIR}}/zig-out/bin/shop-sidecar 39010`；`pack_app.py` 打 zip 时把 `{{APP_DIR}}` 换成实际安装目录。
- zip 只带 `manifest.json / README / migrations / zig-out/bin/shop-sidecar`（`.appignore` 排除 src、build 文件、zig-pkg、.zig-cache）。
- 宿主 installer 解 zip 后会给 `server.cmd` 的 App 目录内可执行文件补 chmod +x（`std.zip.extract` 不保留 unix 执行位）。

安装后自动生效：
- `default_plan: "legacy"` → 安装时自动订阅永久的免费 legacy plan（不需要手工建 plan）
- `legacy_prefix: "/api/v1/shop"` → 旧路径按 `24` 的 `RouteMeta.module`（`shop.content` → content）转给 sidecar
- manifest.modules[].permissions 派生 `shop:content:read/write`、`shop:catalog:read/write`；旧 `shop:read` 的授权经 G4b 迁到新码

## 内部结构（zmodu modulith）

```
apps/shop/
  build.zig / build.zig.zon        # 独立 exe（zmodu 0.43.17 + zent 0.99.3，同主仓 pin）
  manifest.json                    # content + catalog modules + legacy_prefix + default_plan + server.cmd + bridge(member.fan.login)
  src/main.zig                     # zmodu.builder(...).withName("shop").build(.{content, catalog}) → http server
  src/auth.zig                     # HmacSha256 验签（X-Zweq-Signature，±300s）
  src/db.zig                       # ZWEQ_APP_DB → zent.sql_sqlite.SQLiteDriver
  src/envelope.zig params.zig routes.zig state.zig
  src/modules/content/{model,persistence,service,api,module}.zig   # 文章 5 + 门店 3 + webhook 3 + ai/assistant + auth/login = 13 路由
  src/modules/catalog/{model,persistence,service,api,module}.zig   # 分类/商品 9 路由
  src/url_guard.zig                 # 出站 URL SSRF 基线（webhook 创建用，搬自主仓 src/http/url_guard.zig）
  src/host_bridge.zig               # sidecar → 宿主 bridge 客户端（content/auth/login 的 member.fan.login）
  src/tests.zig
  migrations/content/001_init.sql   # shop_article, shop_webhook
  migrations/catalog/001_init.sql   # shop_category, shop_product, shop_product_sku, shop_comment, shop_favorite
  migrations/trade/001_init.sql     # 预先建表（尚未有路由）：cart/address/order/order_product/refund/pickup_guard
  migrations/marketing/001_init.sql # 预先建表：outlet/balance_plan/groupon/invite…
```

- 表结构是从旧 zent schema 的 SQLite DDL 导出的（含 2 个 unique index）；未迁 module 的表也先建好，等路由补上。
- 新增写路由照旧 host handler/service 语义：name trim 空 / 商品 price<0 或 stock<0 → 400 `InvalidInput`；
  商品 skus 为空 → 建默认 SKU（spec_json `[]`）；update 删旧 SKU 重建；delete 连带删 SKU；
  webhook 先过 `url_guard.isAcceptableOutboundUrl` → 400 `Webhook 地址不允许（需 http(s) 且非内网地址）`；
  非法 `{id}` 段 → 400 中文消息（无效的分类/商品/门店/Webhook ID）。
- **tenant 硬化**：旧 updateProduct / deleteCategory / deleteProduct / deleteOutlet / deleteWebhook 只按 id，
  sidecar 一律加 `and tenant_id = ?`（SKU 重建/清理同）。
- `POST /content/ai/assistant`（旧 host `aiAssistant`）：`{account_id, openid, question}` → `{reply}`；关键词顺序
  订单|order → 物流|快递 → 支付|付款 → 收藏 → 默认引导（与旧 `ShopService.assistant` 文案/过滤/金额小数格式一致，
  含旧语义：支付统计只按 tenant+account_id、不带 openid；收藏只按 tenant+openid；订单按 created_at desc 取前 3）。
- `POST /content/auth/login`（旧 host `cLogin`）：`{account_id, openid}` → `{token}`。sidecar 不直接摸 fan 表：调宿主
  App Bridge `POST {ZWEQ_APP_HOST_BASE}/api/v1/apps/shop/bridge/member.fan.login`（`Authorization: Bearer $ZWEQ_APP_TOKEN`，
  该能力在 `manifest.bridge` 声明）：宿主 fan get-or-create（nickname `小程序用户` / subscribed=true）后签 fan JWT
  （roles=["fan"]，aud "0"）。宿主 bridge 失败一律 502 `host bridge …` 信封，配置缺失 503。
- 响应信封与旧 shop 一致：`{"code":0,"msg":"ok","data":…}` / 失败 `{"code":<status>,"msg":…,"data":null}`（ruoyi 分页 `data.{list,total,page,pageSize}`）。
- sidecar 校验 app_proxy 的 HMAC 头（`X-Zweq-Signature`，`{tenant}\n{user}\n{slug}\n{ts}`，300s 窗口）。
- zmodu http server 绑定 0.0.0.0（zmodu 0.43.17 无 host 配置）；只有 `/healthz` 不验签。
- 旧 Python `side.py` 已删除（git 历史里还在）。

## 还没做（下一步）

- trade：cart / address / order / refund / pay（最重，含库存、coupon、distribution 等；0/31）
- marketing：balance_plan / groupon / invite（0/13）
- 旧 `shop_*` 数据导出 → App 私有 SQLite 的迁移脚本（当前 App 库是空的）
- 迁完后：删旧 shop routes/schema（docs/APP_PLATFORM.md `31 清单）
