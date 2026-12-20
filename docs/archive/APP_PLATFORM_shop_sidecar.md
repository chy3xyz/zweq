# APP_PLATFORM 归档：apps/shop sidecar 时代（§31–§32 · §37–§39）

这些章节记录的是 2026-12 上半段的 apps/shop sidecar 方案（Python → Zig zmodu modulith）。
后来改成了 Caddy 式 builtin App（见 docs/APP_PLATFORM.md §40 起），apps/shop sidecar 已删除。
本文件仅作历史记录保留。

## 31. 切换清单：停用旧 shop 路由（待执行 —— 前置还未齐）

> **已作废（superseded）**：Caddy 式 builtin App 方案（`40 起）取代了本节的 sidecar 切换路线：
> apps/shop 已删，旧 /api/v1/shop/* 直接落宿主 shop 路由，前面是 builtin 订阅 gate + plan.modules + module gate。
> 本节仅作为历史记录保留。


前置已就绪：G1/G3/G4/G4b/G5、bridge（audit/setting/user/member.fan/task.enqueue +
payment.wallet/coupon.userlist/member_card.view/distribution.get）、event bus + 同事务 outbox。

**还差**：
1. 真正的 shop App 包（apps/shop：modules catalog/trade/marketing/content，sidecar 实现 66 条旧路由
   的等价逻辑）。当前只有 hello 示例。
2. 写类 bridge 能力：payment 下单/查单、coupon 核销、member_card 开卡/积分、distribution 分佣 …（bridge 目前只读）。
3. 数据：shop_* 19 张表导出 → app 私有 SQLite → 校验。
4. 计费：每租户 legacy 免费 plan + subscription（G5 default_plan 机制已备）。

**切换步骤（建议）**：
1. 打包 apps/shop → 每租户 install（legacy_prefix=/api/v1/shop，default_plan=legacy）→ 旧路径经 app_proxy
   legacy alias 转 app（`29 已实测）。
2. 小流量租户验证 bridge / outbox / module 开关。
3. 客户端（unimp 19 文件 + web 3 页）逐步改 /api/v1/apps/shop/x/<module>/...
4. 关旧路由：删掉 src/apps/shop 的 routes 注册（schema 最后删）。
5. 最后：schema 删除 / 数据归档。

**验收**：/api/v1/shop/* 不再落到旧 handler；shop e2e 在 app 上跑通；旧 shop:read → 新码迁移后 operator
仍可访问；保留回滚开关（卸载 app / 重新启用旧 module）。


## 32. apps/shop 本体（v0.1）—— content + catalog 切片

`apps/shop/`：manifest（2 modules: content, catalog; legacy_prefix=/api/v1/shop; default_plan=legacy）
+ `side.py`（标准库 http.server + sqlite3，校验 app_proxy 的 HMAC）+ 4 个 module 的 migrations
（DDL 从旧 zent schema 导出：19 张 shop_* 表全部先建好）+ README。

已迁（旧路径经 legacy alias 到 sidecar 的 /<module>/…）：
- content: GET /content/articles, GET /content/articles/{id}, GET /content/admin/articles,
  POST /content/admin/articles, DELETE /content/admin/articles/{id}
- catalog: GET /catalog/categories, GET /catalog/products, GET /catalog/products/{id},
  GET /catalog/admin/products

- 未声明 module（trade / marketing）旧路径仍落宿主 shop（legacy alias 只接管已声明的 module）。
- 已声明 module 里未实现的旧路径（outlets / ai / auth/login / webhooks）→ sidecar 501。
- 响应信封同旧 shop：ruoyi {"code":0,"msg":"ok","data":…}（分页 data.{list,total,page,pageSize}）。
- 闸门：pack → install → default_plan 自动订阅 → app 路径建文章 → 旧路径 articles 列表/详情可见
  → catalog 列表/详情/categories → 停 catalog 403 / content 200 → 未声明 trade 仍落宿主。
- 还没做：trade / marketing 路由、content 的 outlets/ai/login/webhooks、旧表数据导出。


## 37. apps/shop sidecar Zig 重写（zmodu modulith，v0.2）

`apps/shop` 的 Python `side.py` 换成 **Zig zmodu modulith** sidecar：独立 `build.zig` / `build.zig.zon`
（zmodu 0.43.17 + zent 0.99.3 同主仓 pin），`zmodu.builder(allocator, io).withName("shop").build(.{content, catalog})`
两个 zmodu module（`name` 与 manifest.modules 同名），`zmodu.http.Server` + Router 挂
`/content/...` `/catalog/...`（app_proxy 转的是无 `/api/v1` 前缀的 tail），`/healthz`。

- src：`main.zig` `auth.zig`（HMAC 验签）`db.zig`（zent.sql_sqlite.SQLiteDriver on `ZWEQ_APP_DB`）
  `envelope.zig` `params.zig` `routes.zig` `state.zig` `tests.zig` + `src/modules/{content,catalog}/{model,persistence,service,api,module}.zig`。
- 路由/JSON 与旧 Python 版 1:1（差分测试 62 ops 0 diff）：文章 5 + 分类/商品 4，ruoyi 信封/分页夹取/LIKE 转义/DTO/错误码一致。
- manifest.version → 0.2.0，`server.cmd` = `{{APP_DIR}}/zig-out/bin/shop-sidecar 39010`；port：argv[1] > `ZWEQ_APP_PORT` > 39010；
  `ZWEQ_APP_SECRET` 可覆盖默认 secret。
- `.appignore` 只打 `manifest.json/README/migrations/zig-out/bin/shop-sidecar`（src/build/zig-pkg/.zig-cache 不进 zip）。
- **installer chmod 修复**：`std.zip.extract` 不保留 unix 执行位（zip 755 → 解出 644）→ spawn `AccessDenied`。
  在 `installer.zig` install/upgrade 的 rename 后、`restoreServerCmdExecBit`：若 `server.cmd` 第一个 token 是 App 目录内的
  绝对路径就补 chmod `| 0o111`（只认 app_dir 前缀 + 不含 `..`）。同源修 upgrade。
- 闸门：`( cd apps/shop && zig build )` + 「zig build → zig-out/bin/shop-sidecar」断言；后面 13 条 shop 断言原样通过。248 PASS。
- `zig build test`（apps/shop）= 13 tests；`zig build test`（主仓）= 209/209。
- 已知：zmodu http.Server 绑 0.0.0.0（不能配 host，只有 /healthz 不验签）；500 的 msg 是 Zig error name（不是 Python 异常文本）；
  `/content//articles` 空段 zmodu trie 会匹配（Python 502）；重复 query key 取第一个。

## 38. apps/shop sidecar：catalog 管理端 CRUD + content outlets / webhooks（20 路由）

在 §37 的 9 条路由上再补 11 条（共 20 = content 11 + catalog 9）：
- catalog：`POST /catalog/categories`、`DELETE /catalog/categories/{id}`、`POST /catalog/products`、
  `PUT /catalog/products/{id}`、`DELETE /catalog/products/{id}`
- content：`GET /content/outlets`、`POST /content/admin/outlets`、`DELETE /content/admin/outlets/{id}`、
  `POST /content/admin/webhooks`、`GET /content/admin/webhooks`、`DELETE /content/admin/webhooks/{id}`

语义照旧 host（src/apps/shop/{catalog,content}/{api,service}.zig，§48 按域拆分后路径）：
name trim 后为空 → 400 `InvalidInput`；商品 price<0 / stock<0 → 400 `InvalidInput`；
create → `{id}`，update / delete → `data:null`；create 未给 skus → 建一条默认 SKU
（spec_json "[]"、image/price/stock 取商品主数据）；update 删旧 SKU 再按 skus 重建（空则默认 SKU）；
delete 连带删 SKU；update 不存在的商品 → 400 `NotFound`。JSON 按旧 ctx.bindJson（缺必填字段 / 坏 body →
400 `请求体格式错误`，未知字段忽略）。`price`/`original_price` 仍是 TEXT 十进制串，DTO 转 int（parseInt fallback 0）。

- **tenant 硬化（有意）**：旧 updateProduct / deleteCategory / deleteProduct（以及 outlet/webhook delete）
  只按 id，sidecar 一律 `where id=? and tenant_id=?`（SKU 重建/清理也带 tenant）；create 用 header tenant + body account_id。
- outlets：list 按 tenant + 可选 account_id（0=all），`ORDER BY id asc`（旧 q.All() 在 sqlite 实际 PK asc），
  DTO `{id,account_id,name,address,mobile,status}`。
- webhooks：list 按 tenant + 可选 account_id + `status=1`，`ORDER BY id asc`；DTO `{id,account_id,url,events,status}`。
  create 先跑搬自主仓 `src/http/url_guard.zig` 的 `isAcceptableOutboundUrl`（apps/shop/src/url_guard.zig）→ 400
  `Webhook 地址不允许（需 http(s) 且非内网地址）`；再 service 校验（trim url 空 / 不含 "http" → 400 `InvalidInput`）。
- 非法 `{id}` 段 → 400 中文消息：`无效的分类 ID` / `无效的商品 ID` / `无效的门店 ID` / `无效的 Webhook ID`
  （旧 host ctx.paramInt 语义；与既有 content 数字 id 路由的 501 约定不同）。
- 测试：`zig build test`（apps/shop）= 17 tests（+url_guard、validation helpers、catalog CRUD、outlet/webhook persistence）。
  闸门块 `/tmp/gate_shopcrud_block.sh`（插在 shutdown gate 之前；主闸门文件未改）。还没做：content 的 ai/assistant、
  auth/login；trade；marketing。

## 39. apps/shop sidecar：content 收尾（ai/assistant + auth/login）+ 宿主 bridge `member.fan.login`

content 最后 2 条路由落地，content = 13/13；全 sidecar 现共 22/66（content 13 · catalog 9；trade 0/31 · marketing 0/13）。

### `POST /content/ai/assistant`（旧 `/api/v1/shop/ai/assistant`，sidecar-only）

- body `{account_id, openid, question}` → `{reply}`。坏 body / 缺字段 → 400 `请求体格式错误`；service 错误 → 400 `@errorName`
  （与旧 host aiAssistant 的 catch 一致）。
- 关键词顺序与旧 `ShopService.assistant` 逐字一致：`订单|order` → `物流|快递` → `支付|付款` → `收藏` → 默认引导。
  q = trim(question, ' \t\n')；匹配是区分大小写的子串（`order` 小写才命中）。
- 订单：`shop_order` where tenant + account_id(>0) + openid(非空) + status>=0，`order by created_at desc` 前 3 条；
  `最近订单：\n` + 每条 `{order_no} · {statusLabel} · {amount} 元\n`（0 待支付 / 1 已支付 / 2 已发货 / 3 已完成 / else 已取消）；
  pay=parseInt(pay_amount)||0；fen=pay%100；fen<10 → `{pay/100}.0{fen} 元`，否则 `{pay/100}.{fen} 元`。空 → `您还没有订单，快去商城逛逛吧～`。
- 物流：status=2 取前 1 条 → `最新物流：{express_company} 单号 {express_no}`；空 → `您没有已发货的订单`。
- 支付：`count(shop_order where tenant + account_id(>0) + status)` 分别 0 / 1 → `待支付 {pending} 单，已支付 {paid} 单`。
  **没有 openid 过滤**——旧 `countOrdersByStatus` 就是这样，照搬（单测覆盖）。
- 收藏：`count(shop_favorite where tenant + openid)` → `您收藏了 {n} 件商品`（无 account_id）。
- 默认：`我可以帮您查询订单、物流、支付状态和收藏。试试问我「我的订单」「物流到哪了」`。

### `POST /content/auth/login`（旧 `/api/v1/shop/auth/login`，sidecar-only）+ App Bridge `member.fan.login`

- 旧 host cLogin 的逻辑（fan get-or-create → `generateTokenWithTenant(openid, ["fan"], "0")`）搬到新 bridge 能力：
  contract 追加第 11 个 capability `member.fan.login`（index 10，POST，idempotent=false；description 同上）。
  **discovery 现在 11 个**；主闸门两处需改（lead）：`scripts/check_app_platform.sh:1505` 与 :1813 的 `assert len(caps) == 10` → 11；
  :1814 的 `assert names[-1] == "bridge.batch"` 不再成立（尾位是 member.fan.login，bridge.batch 在 index 9）→ 改成
  `names[-1] == "member.fan.login"` 或按 index 查。
  `src/tests/apps_test.zig` 的契约单测已同步为 11 + 校验 index 10 / POST / 非幂等。
- bridge 入口 `POST /api/v1/apps/{slug}/bridge/member.fan.login`（同一套 HMAC 四头或 `zqt.` 安装 token；
  manifest.bridge 必须声明，未知/未声明 → 403；写能力支持 `Idempotency-Key`，走 finishWrite）。
  body `{account_id: i64, openid: string}`：坏 JSON / 缺字段 → 400 `请求体格式错误`；account_id<=0 → 400 `account_id 不合法`；
  openid 空或 >128 → 400 `openid 不合法`。成功 → `{token}`。
- 实现：`bridge.zig` 新增 `g_fan_login_security` + `setFanLoginIssuer(sec)`（main.zig 在 setFanStore 旁注入 `&sec`）；
  先 `g_fan_store.getByOpenid(tenant, account_id, openid)`，无则 `upsert(tenant, account_id, openid, "", "小程序用户", "", true, now, now)`
  （now = 宿主 wallClockSeconds）；再 `sec.module.generateTokenWithTenant(openid, &.{"fan"}, "0")`；响应 `{token}`。
- **sidecar 怎么找宿主**：supervisor spawn 时多注入 `ZWEQ_APP_HOST_BASE=http://127.0.0.1:<ZWEQ_HTTP_PORT>`（可信 loopback；
  main.zig 填 `Supervisor.host_base_url`）；app_proxy 同时把入站 Host 头透传为 `X-Zweq-Host`（仅在无 env 时兜底，sidecar 做
  host[:port] 字符校验）。sidecar 用 `ZWEQ_APP_TOKEN` 的 `Authorization: Bearer zqt.*` 调
  `POST {ZWEQ_APP_HOST_BASE}/api/v1/apps/{ZWEQ_APP_SLUG}/bridge/member.fan.login`（zmodu HttpClient，5s 超时）。
  新文件 `apps/shop/src/host_bridge.zig`。
- 失败映射（sidecar 信封）：`host bridge 未配置` → 503；HTTP 非 200 / code!=0 / 响应坏 → 502（`host bridge 调用失败` /
  `host bridge 拒绝请求` / `host bridge 响应格式错误` / `host bridge 响应缺少 token`）；OutOfMemory → 500。
- 安全说明：不用客户端可伪造的 Host 头当唯一地址来源——supervisor 注入的 loopback env 优先（否则攻击者可用 Host 骗走
  安装 token）；`X-Zweq-Host` 只是没有 env 时（手工起 sidecar）的兼容回退。
- manifest：`apps/shop/manifest.json` 顶层加 `"bridge": ["member.fan.login"]`（不 bump version，仍是 0.2.0，闸门 pack 断言）。
- 测试：`zig build test`（apps/shop）= 21 tests（+2 host_bridge、+2 content assistant：关键词/过滤/金额格式/空结果/坏金额）。
  闸门块 `/tmp/gate_shopc2_block.sh`（插 shutdown gate 前；主闸门文件未改）：ai/assistant 200 + reply；auth/login 200 +
  非空三段 token，两次调用；auth/login 坏 body → 400。**lead 还需改**：discovery 10→11 断言。

