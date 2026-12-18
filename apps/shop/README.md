# apps/shop — 商城 App 版（迁移中，v0.1）

从内置 `src/modules/shop`（7,041 行 / 19 表 / 66 路由）迁出的第一批切片：**content + catalog**。
sidecar 是纯标准库 Python（http.server + sqlite3），数据在 host 注入的 `ZWEQ_APP_DB`（App 私有 SQLite）里。

## 已迁（可用的旧路径，经 `legacy_prefix: /api/v1/shop` 冒名接管）

| module | 旧路径（/api/v1/shop/...） | sidecar 内部路径 |
|---|---|---|
| content | GET articles, GET articles/{id} | /content/articles, /content/articles/{id} |
| content | GET admin/articles, POST admin/articles, DELETE admin/articles/{id} | /content/admin/articles … |
| catalog | GET categories, GET products, GET products/{id} | /catalog/categories, /catalog/products, /catalog/products/{id} |
| catalog | GET admin/products（?status=0/1 过滤） | /catalog/admin/products |

其余旧路由（trade / marketing / outlets / ai / login / webhooks）**还没迁**：
- 这两个 module 没有在 manifest 里声明 → 旧路径 `/api/v1/shop/orders` 之类仍落回宿主 shop（legacy alias 只接管已声明的 module）。
- 但已声明 module 里尚未实现的路径（如 `/api/v1/shop/outlets`、`/api/v1/shop/ai/assistant`、`/api/v1/shop/auth/login`）会落到 sidecar → 回 501。
  所以现在只适合试点租户；要全面切换得把这些也补完（见 README 末）。

## 安装 / 打包

```bash
python3 scripts/pack_app.py apps/shop --app-dir /abs/apps-install/shop --out dist/apps
# 上传安装：POST /api/v1/apps/install  (zip body)
```

安装后自动生效：
- `default_plan: "legacy"` → 安装时自动订阅永久的免费 legacy plan（不需要手工建 plan）
- `legacy_prefix: "/api/v1/shop"` → 旧路径按 §24 的 `RouteMeta.module`（`shop.content` → content）转给 sidecar
- manifest.modules[].permissions 派生 `shop:content:read/write`、`shop:catalog:read/write`；旧 `shop:read` 的授权经 G4b 迁到新码

## 内部结构

```
apps/shop/
  manifest.json        # 2 modules (content, catalog) + legacy_prefix + default_plan + server.cmd
  side.py              # sidecar（HMAC 校验 + route → sqlite）
  migrations/content/001_init.sql   # shop_article, shop_webhook
  migrations/catalog/001_init.sql   # shop_category, shop_product, shop_product_sku, shop_comment, shop_favorite
  migrations/trade/001_init.sql     # 预先建表（尚未有路由）：cart/address/order/order_product/refund/pickup_guard
  migrations/marketing/001_init.sql # 预先建表：outlet/balance_plan/groupon/invite…
```

- 表结构是从旧 zent schema 的 SQLite DDL 导出的（含 2 个 unique index）；未迁 module 的表也先建好，等路由补上。
- 响应信封与旧 shop 一致：`{"code":0,"msg":"ok","data":…}` / 失败 `{"code":<status>,"msg":…,"data":null}`（ruoyi 分页 `data.{list,total,page,pageSize}`）。
- sidecar 校验 app_proxy 的 HMAC 头（`X-Zweq-Signature`，`{tenant}\n{user}\n{slug}\n{ts}`，300s 窗口）；secret 默认与 manifest 一致（`shop-app-secret-dev`），可用 `ZWEQ_APP_SECRET` 覆盖。

## 还没做（下一步）

- trade：cart / address / order / refund / pay（最重，含库存、coupon、distribution 等）
- marketing：outlet / balance_plan / groupon / invite
- content 的 outlets / ai/assistant / auth/login / admin/webhooks
- 旧 `shop_*` 数据导出 → App 私有 SQLite 的迁移脚本（当前 App 库是空的）
- 迁完后：删旧 shop routes/schema（docs/APP_PLATFORM.md §31 清单）
