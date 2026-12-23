# 热插拔 App 平台（热插拔的应用 + 租户订阅计费）

> 对应「新增一个三源疗愈应用，对 SaaS 租户收费，包含 API / 后台 / 小程序」的方案落地。
> 内建模块（src/modules 下 31 个）仍是**编译期**的；「App」是**运行期**可装可卸的一层。

## 1. 两层模型

| | 内建模块（module） | App（本文） |
|---|---|---|
| 形态 | Zig 源码，编译进二进制 | 登记在数据库里的 slug + 一个 sidecar HTTP 服务 |
| 组合方式 | `module.zig` 的 dependencies + lint 强制 | `App` 表 + `base_url`（宿主反向代理） |
| 启停 | `AppModule.status`（**租户级**，本轮的 module gate 真的会拦路由） | `App.status` + `AppSubscription`（**租户级**，过期/未订阅 → 402） |
| 收费 | 无（站点自带） | `AppPlan` → `AppSubscription` → `AppReceipt` |
| 迁移 | schema-as-code，启动时自动迁移 | 由 App 自己管理（宿主不碰它的表） |

## 2. 生命周期

```
POST /api/v1/apps                登记 App（slug / name / base_url / secret / trial_days）
POST /api/v1/apps/{slug}/plans   配置套餐（code / price_cents / days）
POST /api/v1/apps/{slug}/trial   首开试用（trial_days 天，仅当前无有效订阅时）
POST /api/v1/apps/{slug}/subscribe  开通/续费 {plan_code} → 写 AppSubscription + AppReceipt
POST /api/v1/apps/{slug}/cancel  取消（订阅 status → cancelled，立即失效）
POST /api/v1/apps/{slug}/status  停用 / 启用整个 App（active|disabled）
DELETE /api/v1/apps/{slug}       删除注册表（凭证保留）
GET  /api/v1/apps                列表（含各 App 的订阅状态）
GET  /api/v1/apps/{slug}         详情（manifest / plans / subscription）
GET  /api/v1/apps/{slug}/plans | /subscription | /receipts
```

## 3. 调用 App（反向代理）

```
ANY /api/v1/apps/{slug}/x/{rest}  →  {base_url}/{rest}
```

宿主用一个**全局中间件**（`src/middleware_app_proxy.zig`）兜住这条「任意尾巴」：
ComptimeRouter 的 `{param}` 只匹配单段，无法表达尾路径，而未匹配路由同样会跑全局
中间件链。

中间件按顺序做四件事：

1. 解析 slug → 查 `App`（不存在 → 404；disabled → 404；base_url 空 → 503）；
2. **订阅闸门**：`AppSubscription` 有效（status=active 且 (expires_at=0 或未过期)），
   否则 **402**「未订阅该 App 或订阅已过期，请先开通」；
3. 权限：`ctx.permissionMatches("apps:use")`，无 → 403；
4. 转发：附上身份头，把状态码 / body / content-type 透传回来；上游不可达 → 502。

### 传给 sidecar 的头

| 头 | 含义 |
|---|---|
| `X-Zweq-Tenant` | 租户 id（来自 JWT 的 aud） |
| `X-Zweq-User` | 用户 id |
| `X-Zweq-Slug` | App 的 slug |
| `X-Zweq-Ts` | 当前 Unix 秒（防重放基准） |
| `X-Zweq-Signature` | `HMAC-SHA256(app.secret, "{tenant}\\n{user}\\n{slug}\\n{ts}")` 的 hex（secret 为空则不签） |

JWT 验签、限流、审计、错误分类都留在宿主；sidecar 只需要信任这几个头（并且**只监听
127.0.0.1**）。

### 写一个 sidecar（任何语言都行）

```python
# sanyuan_healing.py —— 三源疗愈的最小 sidecar（3500 端口）
from http.server import HTTPServer, BaseHTTPRequestHandler

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        tenant = self.headers.get("X-Zweq-Tenant")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(f'{{"ok":true,"app":"sanyuan-healing","tenant":"{tenant}"}}'.encode())

HTTPServer(("127.0.0.1", 3500), H).serve_forever()
```

## 4. 收费模型

- **单位**：`tenant × slug`（一租户一 App 一行订阅，续期原地延长 expires_at）。
- `subscribe(plan_code)`：已有有效订阅则从旧 `expires_at` 起加 `plan.days` 天；
  否则从 `now` 起算。写一张 `AppReceipt`（金额 / 天数 / 备注）作为记账凭证。
- **试用**：`trial_days > 0` 且当前没有有效订阅 → 一次试用；重复试用返回 409。
- **过期**：`expires_at <= now` 时 `isActive` 为 false → 代理 402（数据不动）。
- **取消**：status 改 cancelled，立即失效。
- **支付接入**：当前 `subscribe` 直接记账（管理员权限 `apps:write`）。接在线支付时，
  在录 `AppReceipt` 之前走 `payment` 的微信支付 v3 下单/回调即可；数据模型不用动。

## 5. 与 module gate 的关系

本轮另补了**租户级 module gate**（`src/middleware_module_gate.zig`）：

- 路由目录 `RouteCatalog.moduleFor(ctx.path)` 给出 module 名（`RouteMeta.module` 或
  `module_name` 默认值）；
- 查 `AppModule`（tenant × name）行：`disabled` → **403「模块未启用」**；
  没有行 / active → 放行（未登记默认启用 → 向后兼容、老租户不会一夜全 403）；
- **核心模块不能停用**（auth/user/permission/tenant/module/setting/audit/system →
  `error.ModuleProtected` / HTTP 400）——否则管理员会被锁在门外；
- 读库失败 fail-open（告警日志），真正的 DB 错误仍由后续 handler 分类 503。

## 6. 已知边界 / 下一步

- sidecar 的**进程托管**已接：`server.cmd` 起停 / 崩了重拉 / 停机清理（见 §8）。
  还缺：子进程 stdout 日志采集（当前 inherit 宿主 stdout）、重启退避上限。
- 配置 / 健康探针 / 审计已接：见 §9。
- manifest 已类型化并校验（`src/modules/app_platform/kernel/manifest.zig`，见 §7）：register 时解析，坏 manifest → 400。
- App 菜单已并入 `GET /api/v1/admin/nav`：只列「租户有有效订阅」的 App，按菜单 permission 过滤
  （admin 超级用户放行）；未订阅时菜单不出现。
- 小程序：unimp 的 web-view 容器页还没加（页面是构建期生成，无法运行期加页面）。
- 支付：见上，`subscribe` 现为记账式。

## 7. manifest 字段（类型化 + 校验）

`src/modules/app_platform/kernel/manifest.zig` 把 manifest JSON 解析成 `Manifest` 并在 register 时校验：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `description` | string | 说明 |
| `permissions` | string[] | `module:action` 权限码（每项必须含 `:`） |
| `menus` | array | 管理端菜单：`{group, subgroup, label, href, permission, order}`。`label` 必填、`href` 必须以 `/` 开头 |
| `settings` | array | `{key, label, type}` 配置项声明（`key` 必填），供后续设置界面 |
| `events` | string[] | 订阅的宿主事件名 |
| `server` | object | `{cmd, health}`：sidecar 启动命令与健康检查路径（`health` 必须以 `/` 开头） |

- 未知字段忽略（向前兼容）；空字符串 manifest 视为 `{}`。
- 校验失败 → `error.InvalidManifest` → HTTP **400**。
- **App 菜单进侧栏**：`GET /api/v1/admin/nav` 在静态 catalog 之后追加
  「租户有有效订阅」的 App 的 `manifest.menus`；菜单带 `permission` 时要求用户有该权限码
  （admin 超级用户放行）；未订阅 / 已过期 → 菜单不出现。
  （`ModuleApi.withApps(&apps_svc)` 注入；module → apps 的依赖边由 lint 强制。）

## 8. sidecar 进程托管（Supervisor）

`src/modules/app_runtime/supervisor.zig`：App 的 manifest 声明了 `server.cmd` 时，宿主可以
自己起这个 sidecar（不用外部 systemd/docker）。

| 接口 | 说明 |
| --- | --- |
| `POST /api/v1/apps/{slug}/start` | 启动 sidecar（已在跑 → no-op；无 `server.cmd` → 400） |
| `POST /api/v1/apps/{slug}/stop` | SIGTERM + join 线程，摘掉 entry（之后可以再 start） |
| `GET  /api/v1/apps/{slug}/runtime` | `{running, pid, restarts, cmd}` |

行为：

- **每个 App 一条线程**：`spawn → child.wait(io) → 退出 → 等 3s → 再 spawn`；
  `restarts` 计数可观测；主线程通过 atomic 的 `stop` 标志 + SIGTERM 停机。
- **启动期自动拉起**（default tenant）：`main.zig` 对 `status=active` 且 `server.cmd`
  非空的 App 调 `supervisor.start()`。
- **停机**：`defer supervisor.deinit()` → `stopAll()`（SIGTERM + join），不遗留子进程
  （端到端闸门验证：停机后没有残留的 side.py 进程）。
- `server.cmd` 按空格 tokenize（不支持引号/参数转义 —— 需要复杂参数就包一层脚本）。
- 安全边界：能登记 App 的人本身有 `apps:write`（管理员），`cmd` 以服务进程身份执行；
  生产部署若要更严可改成只允许绝对路径 / 白名单二进制。
- 还没有做的：`server.health` 探活（现在只解析）、stdout 日志采集、重启退避上限。

端到端闸门新增（`scripts/check_app_platform.sh`）：host `start` → `runtime.running=true`
→ `kill -9 <pid>` → 5s 后 `runtime.running=true` 且 `restarts >= 1` → `stop` →
`running=false` → 再 `start` → 代理 200。

## 9. 配置 / 健康探针 / 审计

**配置**（`AppConfig` 表：tenant × slug × config_key → config_value）

| 接口 | 说明 |
| --- | --- |
| `GET  /api/v1/apps/{slug}/config` | `{settings: manifest.settings 声明, values: [{key, value}]}` |
| `PUT  /api/v1/apps/{slug}/config` | `{key, value}`；key 必须在 manifest.settings 白名单里（未声明 → 400），否则可任意 key |

**健康探针**

`GET /api/v1/apps/{slug}/health` → 宿主去探 `{base_url}{manifest.server.health}`（默认 `/healthz`）
→ `{ok, status, url}`；网络错误 → `{ok:false, status:0, err}`。

**审计**

apps 的写操作（register / plan / subscribe / trial / cancel / set_status / remove / start / stop / config）
都写 `audit_logs`（action = `apps.*`，target_type = `app`），可在 `/api/v1/audit-logs` 查到。

## 10. 在线订阅收款（微信支付 v3 JSAPI）

`subscribe` 仍是管理员记账式（写 AppReceipt）。在线收款用 AppOrder：

| 接口 | 说明 |
| --- | --- |
| `POST /api/v1/apps/{slug}/subscribe/v3` `{plan_code, openid}` | 创建 AppOrder（pending）。配了 `wechat_pay_mchid` 等 v3 配置 → 调 `fetchJsapiPayParams` 返回 `{mode:"wxpay_v3", order_no, amount_cents, payment:{timeStamp,nonceStr,package,signType,paySign}}`；未配 → `{mode:"mock", order_no}` |
| `POST /api/v1/apps/{slug}/orders/{order_no}/complete` | mock 完成支付（权限 apps:write）→ pending → paid → 激活订阅 + 写 receipt（`note=online:<order_no>`）。重复 → 409 |
| `GET  /api/v1/apps/{slug}/orders` | 订单列表 |

真实回调：`/api/pay/v3/notify` 解密后 `PaymentService.processV3Plaintext` 先查充值订单，
查不到则调用 `extra_order_hook`（main 里注入 `apps_svc.completeOrderFromNotify`）——按
`out_trade_no` 找到 AppOrder → `completeOrder`（CAS pending→paid，幂等）→ `subscribe()`。
订单号前缀 `A<unix>_<hex>`（充值订单是 `R…`），不会互相撞。

## 11. 小程序 web-view 容器

- `manifest.webview_url`（http(s) 开头）声明 App 的 H5 地址。
- `GET /api/v1/apps/{slug}/webview`（`.auth = .optional`）：返回 `{slug,name,title,url}`；
  未订阅 → 402；未配 webview_url → 400。
- `GET /api/v1/app-webviews`（`.auth = .optional`）：当前租户已订阅且有 webview_url 的 App 列表。
- unimp：`src/pages-sub/app/webview.vue`（web-view 容器，接受 `slug` 或 `url` 参数）、
  `src/pages-sub/app/list.vue`（我的应用列表）、`src/api/app-webview.ts`；
  「我的」页新增「我的应用」入口。

## 12. sidecar 日志与重启退避

- 子进程 stdout/stderr 追加到 `logs/apps/<slug>.log`（每次 spawn 以 O_APPEND 打开）。
- `GET /api/v1/apps/{slug}/logs?bytes=4096` 读日志尾部（最多 64KB）。
- 重启退避：1s → 2s → 4s … 封顶 60s；稳定运行 ≥60s 后重置为 1s。

## 13. 管理端界面

- 新增页面 `/apps`（`web/src/pages/Apps.tsx`，侧栏「平台 → 应用 → 应用管理」）。
- 列表：slug / 名称 / 版本 / 状态 / 订阅 / 到期时间；注册 App（含 manifest 文本）。
- 详情（五个页签）：订阅（试用 / 订阅 / 取消）、套餐（列表 + 新增）、配置
  （manifest.settings 输入框 + 保存）、运行（启动 / 停止 / 健康检查）、日志（尾部日志）。
- API 封装：`web/src/api/apps/{types,path,query}.ts`（`#ui/api` 导出）。

## 14. 硬化（P0）：secret 掩码 / SSRF 校验 / 代理限流 / 权限补种 / 订单过期

| 项 | 行为 |
| --- | --- |
| secret 配置掩码 | `GET /api/v1/apps/{slug}/config` 对 `type:"secret"` 的 settings 只返回占位符 `********`（不回明文）；`PUT` 传回 `********` = 不修改（否则照常写入）。AppConfig 仍为明文存库 |
| base_url SSRF 基线 | `POST/PUT /api/v1/apps` 校验 `base_url`：必须 http(s) 且默认拒绝字面内网/回环地址（复用 `http/url_guard.zig`）。本机 sidecar 场景需设 `ZWEQ_APPS_ALLOW_PRIVATE_BASE_URL=true`（此时只校验 http(s) 形状）。`app_proxy` 转发前复核一次（防存量数据绕过） |
| app proxy 限流 | `app_proxy` 是全局中间件、不走 v1 scope 的 limiter → 现在自带 per-IP 限流：**120 次/分**（registry 令牌桶 refill 2/s；Redis 后端时固定窗口）。超限 429，内部错误 fail-open |
| manifest.permissions → RBAC | 注册 App 时把 manifest 里声明的权限码（`module:action`，如 `sanyuan:session:read`）写入 `permission` 表并绑给 founder/admin 角色（`permission/seed/service.zig` 的 `ensureAppPermissions`，幂等）。否则非 admin 的 App 菜单永远不显示（`hasCode` 恒 false） |
| AppOrder 过期 / 取消 | 订单带 `expires_at`（创建时 = now + 2h，与微信 JSAPI 默认有效期一致）；过期后 `complete` → **410**；`POST /api/v1/apps/{slug}/orders/{order_no}/close`（pending → closed，CAS；已处理 → 409）。closed 订单 complete → 409 |

环境变量：`ZWEQ_APPS_ALLOW_PRIVATE_BASE_URL`（默认 false）。

## 15. manifest.events 投递 + supervisor 加固

**manifest.events → task 队列**

- `AppsService.emitEvent(tenant, slug, event, data_json)`：只投递 manifest.events 里声明过的事件；
  构造 `{base_url}/hooks/{event}`，入队 `apps.event.deliver`（task 队列）。
- 触发点：`subscribe` / `startTrial` → `subscription.changed`；`cancel` → `subscription.cancelled`；
  `completeOrder` → `order.paid`。
- 任务处理器 `jobs.appsEventDeliver`：POST JSON 到 endpoint，头 `X-Zweq-Event: <event>` 与
  `X-Zweq-Signature: HMAC-SHA256(secret, body)`（secret = app.secret，空则不签）；2xx 成功、
  5xx/网络错误重试、4xx 终态（与 webhook.deliver 同语义）。
- 入队失败只打日志，不影响订阅/支付主流程。

**Supervisor 加固**

- sidecar 以进程组启动（`pgid=0` → `setpgid(0,0)`），stop 时 `kill(-pid, SIGTERM)` 连子进程一起收。
- 日志简易轮转：`logs/apps/<slug>.log` 超过 4MB 在下次 spawn 前截断。
- 健康探针：monitor 线程每 `ZWEQ_APPS_HEALTH_INTERVAL_MS`（默认 15000）GET `{base_url}{server.health}`；连续 3 次失败 → SIGTERM 杀 sidecar（进程组）→ threadMain 走正常重启（带退避）。


## 16. 卸载 / 停用语义 + 安装前检查（preflight）

**停用 / 卸载**

- `POST /api/v1/apps/{slug}/status` `{status:"disabled"}` → **停 sidecar**（不再只是代理 404）。
  改回 `active` → 解除「手动 stop 抑制」→ scheduled tick 自动拉起。
- `DELETE /api/v1/apps/{slug}` → 停 sidecar + 连带清除从属数据（`app_plan` / `app_subscription` /
  `app_receipt` / `app_config` / `app_order`，租户维度 `purgeAppData`）。
- 重新注册同一 slug → `clearSuppression`（否则 scheduled autoStart 会一直跳过它）。

**安装前检查（preflight）**

- `GET /api/v1/apps/{slug}/preflight` → `{ok: bool, checks: [{name, ok, detail}]}`，5 项：
  `manifest`、`server.cmd`、`base_url`（SSRF 策略）、`health`（2s 超时 GET `{base_url}{server.health}`）、
  `subscription`（当前是否有效订阅）。
- 管理端「运行」页加「安装检查」按钮，展示逐项 ✓/✗。


## 17. App 包安装（zip → 解压 → 迁移 → install_state 状态机）

**接口**：`POST /api/v1/apps/install`，body = zip 原始字节（`Content-Type: application/zip`），权限 `apps:write`。

**包结构**

```
manifest.json            # 同 register 的 manifest，另加包级字段：slug / name / version / description / trial_days / base_url / secret
migrations/001_init.sql  # 可选：按文件名序执行，已执行的记在 AppMigration，不重复跑
side.py ...              # sidecar 文件
```

**流程**

1. 校验 zip 条目名：绝对路径 / `..` / 反斜杠 → 400；解压后总大小 >128MB 或 >20000 条目 → 413。
2. 解压到 `<install_dir>/.tmp/<rand>/` → 读 `manifest.json` → 校验 slug / name / manifest 结构。
3. 已 installed 的 slug → 409（升级暂未支持）。失败状态（install_state=failed）可重新上传重试。
4. 挪到 `<install_dir>/<slug>/` → upsert App 行（`install_state=installing`, `status=disabled`）。
5. 按文件名序跑 `migrations/*.sql`（`;` 拆语句，跳过引号内 `;`；执行记录在 `AppMigration` 表）。
6. 成功：`install_state=installed`, `status=active` → 权限补种 + 起 sidecar。
   失败：`install_state=failed` + `install_error`（错误名），status 保持 disabled。

**其他**：`ZWEQ_APPS_INSTALL_DIR`（默认 `data/apps`）；zip body 受 server `max_body_size`（默认 10MB）限制；
管理端「应用」页顶部可上传 zip；「注册 App」弹窗可从 `manifest.json` 文件读取自动填表。


## 18. App 升级（新版本 zip）

`POST /api/v1/apps/{slug}/upgrade`（zip body，`apps:write`）—— 升级已安装（`install_state=installed`）的 App：

1. 同 install 的 zip 校验 / 解压 / manifest 解析；`manifest.slug` 必须等于 URL 的 `slug`（否则 400）。
2. 未安装 / 安装未完成 → 409；不存在 → 404。
3. 目录切换：`<root>/<slug>` → `<root>/<slug>.old-<now>-<rand>` 备份，新目录 → `<root>/<slug>`。
4. 跑 `migrations/*.sql`（`AppMigration` 已记录的文件跳过 → 只跑新增的）。
   失败：删新目录、旧目录换回、`install_state` 恢复 installed（`install_error` 记错误名）→ 500。
5. 成功：`upsertApp` 更新 name/version/description/base_url/secret/trial_days/manifest → setInstallState installed → status active
   → 权限补种 → `supervisor.stop` + `start` 重启 sidecar 让新代码生效 → 删备份目录。
6. 审计 `apps.upgrade`；管理端「运行」页有「升级」zip 上传。

### 升级的版本约束

- 数字段比较（semver 风格，缺段视为 0，前缀 v 忽略）——`package.compareVersions`。
- 新版本 < 当前版本 → 400 `VersionDowngrade`（不允许降级）。
- 新版本 == 当前版本 → 409 `SameVersion`（重装请带 `?force=1`）。
- `DELETE /api/v1/apps/{slug}` 现在也删除安装目录 `<install_dir>/<slug>/` 与 `AppMigration` 行。


## 19. App 市场（列表 / 搜索 / 安装量 / 评分）

**表**：`AppMarketItem`（平台全局目录，tenant_id=0；slug/name/summary/description/category/author/version/icon/homepage/price_cents/installs/rating_sum/rating_count/published）、`AppMarketRating`（tenant_id+slug 唯一，stars 1–5，comment）。

**API**

- `GET /api/v1/app-market?q=&category=&sort=&page=&page_size=` → `{items,total,page,page_size,categories}`。
  q = name/summary/description/slug 子串（忽略大小写）；sort = `installs` | `rating` | `newest` | `name`（in-memory 排序，市场条目小）。
- `GET /api/v1/app-market/{slug}` → `{item, ratings, my_rating}`。
- `POST /api/v1/app-market`（apps:write）→ 上架/改条目（按 slug upsert，不动 installs/rating）。
- `POST /api/v1/app-market/{slug}/rate` `{stars:1–5, comment}` → upsert（一租户一条，可改）；维护 item 的 `rating_sum/rating_count`。

**安装量**：`install` 成功后 `bumpMarketInstall(slug)`（市场里有该 slug 才计）→ `installs` +1。

**管理端**：`/app-market` 页面 —— 搜索框 / 分类下拉 / 排序 / 真分页 / 「详情 · 评分」弹窗（我的评分 + 提交 + 最近评分）。


## 20. 市场一键安装 + 上架

- `POST /api/v1/app-market/{slug}/package`（zip body，apps:write）→ 上架者上传安装包，存 `<install_dir>/.market/<slug>.zip`。
- `POST /api/v1/app-market/{slug}/install`（apps:write）→ 读该 zip → 走 `installer.install`（校验/解压/迁移/状态机）→ 权限补种 + 起 sidecar → `installs +1`。
  未上传包 → 400；已安装 → 409；其余错误与 `/apps/install` 一致。
- 市场列表/详情条目的 DTO 加 `installed`（当前租户是否已安装：`app.install_state == installed`）。
- 管理端：市场页「上架 App」表单（slug/名称/分类/作者/版本/简介/描述 → POST app-market）；
  详情弹窗加「安装」按钮 + 「上传 / 替换安装包（zip）」文件选择。


## 21. 市场条目编辑/下架 + 评分审核/回复

- `POST /api/v1/app-market/{slug}/status` `{published: bool}` → 上架 / 下架。
  `GET /api/v1/app-market?include_unpublished=1`（需 apps:write）可看未上架条目。
- 评分表加 `reply / reply_at / hidden` 字段：
  - `DELETE /api/v1/app-market/{slug}/rate` → 删除「我的评分」（同步扣 rating_sum/rating_count）。
  - `POST /api/v1/app-market/{slug}/ratings/{id}/reply` `{reply}` → 管理员回复。
  - `POST /api/v1/app-market/{slug}/ratings/{id}/hidden` `{hidden}` → 审核屏蔽/恢复（屏蔽的分数不计入平均分）。
- 管理端市场页：状态列 + 「上架/下架」「编辑」（复用上架表单，预填）按钮；
  详情弹窗：删除我的评分、每条评分的回复输入框 + 「回复」「屏蔽/恢复」。


## 22. App 内多 module（manifest.modules[]）

**两层边界**：App = 发行/计费/进程边界（slug、zip、sidecar、订阅、install_state）；
module = 能力边界（菜单 / 权限 / settings / events / 启停）。

### manifest

```json
{
  "slug": "sanyuan-healing",
  "modules": [
    {"name": "session", "title": "疗程",
     "menus": [{"label": "疗程管理", "href": "/apps/sanyuan-healing/session", "permission": "read"}],
     "permissions": ["read", "write"],
     "settings": [{"key": "api_key", "type": "secret"}],
     "events": ["session.created"]},
    {"name": "course", "title": "课程"}
  ],
  "server": {"cmd": "python3 …", "health": "/healthz"}
}
```

- module 名 `^[a-z][a-z0-9_-]{0,31}$`、唯一、≤32 个；`title` 必填。
- 顶层 menus/settings/events/permissions 与 `modules` **只能二选一**（混写 → 400）。
- **归一化**（`manifest.parse(allocator, json, slug)`）：modules → 顶层扁平视图，旧代码照旧读：
  - `menus` 合并，`menu.module` 填归属；`menu.permission` 是不含 `:` 的**动作名**时展开为
    `{slug}:{module}:{action}`（含 `:` 的按绝对码原样）；
  - `permissions` = `{slug}:{module}:{action}`（来自 `module.permissions` 的动作名）；
  - `settings` / `events` 合并。
- 没有 `modules` 的老 manifest 原样通过（隐式单 module，**不做 module gate**）。

### 状态表 + API

- `AppModuleState(tenant_id, slug, module, status)` —— 无行 = 默认启用。
- `GET /api/v1/apps/{slug}/modules`（apps:read）→ `{items:[{name,title,enabled}], modular}`
- `POST /api/v1/apps/{slug}/modules/{module}` `{enabled: bool}`（apps:write）→ 启停（未声明 → 404，legacy 无 modules → 400 `NoModules`）

### 代理 gate（app_proxy）

manifest 声明了 `modules` 时，代理尾部第一段 = module 名（`/x/{module}/…`）：

- 第一段不是已声明 module → **404 未知模块**
- module 被停用（`AppModuleState.status = disabled`）→ **403 模块未启用**（fail-open 读库失败）
- legacy manifest（无 modules）→ 跳过 gate

### 实施状态

- Phase 1 manifest 归一化 + 校验 ✅
- Phase 2 `AppModuleState` + module gate + modules API ✅
- Phase 3 权限码派生 `{slug}:{module}:{action}` ✅（归一化时生成，install 时 seed 进 permission 表）
- Phase 4 迁移归属 / Phase 5 plan 按 module 授权 / Phase 6 web 模块页 —— 待做


## 23. 多 module 的迁移归属 / 套餐授权 / 管理端

**迁移按 module**：包内可以放 §migrations/<module>/*.sql§（按 module 目录名归属）；
顶层 §migrations/*.sql§ 仍是 module="" 的 legacy 形式。§AppMigration§ 加 §module§ 列；
迁移文件名 = §<module>/<file>.sql§（AppMigration.name 去重键，旧格式不变）。

**套餐按 module 授权**：§AppPlan.modules§（逗号分隔，空 = 全部）。
- §POST /api/v1/apps/{slug}/plans§ 新增 §modules§ 字段（可选，字符串）
- app_proxy module gate 在「已启用」后再查订阅的 plan：§plan.modules§ 非空且不含该 module
  → **403 当前套餐未包含该模块**（找不到 plan，如 trial → 放行）
- §plan.modules§ 为空 / 未设置 → 全部 module 可用

**管理端**：App 详情新增「模块」页签（列表 + 启用/停用按钮，legacy manifest 提示未声明 modules）；
套餐表单加 §modules§ 输入框。


### 多 module 补充

- **升级 reconcile**：install/upgrade 成功后把 manifest 已不存在的 module 的 AppModuleState 行删掉
  （新 module 无行 = 默认启用；已 disabled 的保留）。
- 管理端「套餐」表新增 modules 列（空显示「全部」）与「编辑」按钮（回填表单：code/title/price/days/modules → 保存）。

### module 依赖（depends_on）

- manifest.modules[].depends_on: ["beta"] —— 必须引用已声明的 module、不能自依赖、不能成环（否则 400）。
- app_proxy gate：目标 module 已启用后，再查其直接依赖的 AppModuleState —— 任一依赖被停用 → 403 依赖的模块未启用。
- 套餐授权不做依赖展开（plan.modules 直接写要放行的 module）。

### module 级 webview_url + 卸载清理

- manifest.modules[].webview_url：`GET /api/v1/apps/{slug}/webview?module=alpha` → 该 module 的 URL
  （module 未声明 → 404，未配置 → 400，module 停用 → 403）。
- 不带 `?module` → 顶层 webview_url（归一化时若顶层为空，回退第一个有 webview_url 的 module）。
- `GET /api/v1/app-webviews`：modular App 每个启用的、带 webview_url 的 module 一条（WebAppDto.module 字段）。
- `purgeAppData`（删 App）现在也清 `app_module_state` 行。

### 小程序侧（unimp）module 入口

- 后端 `/api/v1/app-webviews` 的每条带 `module` 字段 → 小程序「我的应用」列表按 (slug, module) 去重 key，
  点击跳 `pages-sub/app/webview?slug=…&module=…`。
- `getAppWebview(slug, module?)` → `/api/v1/apps/{slug}/webview?module=…`。
- 管理端 App 详情「模块」页签也显示每个 module 的 webview_url。


## 24. 内置模块的 sub-module 试点（shop）

App 的 manifest.modules[] 机制（AppModuleState / 套餐 / 迁移 / webview）是运行期 App 专用；
编译期的 zmodu 模块（shop：19 张表、66 条路由、4 个 handler 子域）**不能**直接套 App module 那套。
但可以复用同一层「module gate」，按子域把 shop 的路由标上 RouteMeta.module：

- `shop.catalog`（商品/分类/评价/收藏，9 条）
- `shop.trade`（购物车/地址/订单/退款/统计，31 条）
- `shop.marketing`（门店/储值/拼团/邀请，13 条）
- `shop.content`（文章/AI 导购/商城登录，13 条）

用法（不新增表，复用 AppModule 行）：

    POST /api/v1/modules  {"name":"shop.catalog","title":"商城-商品","version":"1.0.0"}
    PUT  /api/v1/modules/{id}  {"status":"disabled"}
    → GET /api/v1/shop/products 403；/api/v1/shop/articles 仍 200
    → 停用名字为 "shop" 的父 module → 所有 shop 子模块 403（module_gate 逐级查前缀）

- 无行 = 放行（和原 module gate 语义一致，向后兼容）。
- 命名约定 `<module>.<sub>`：module_gate 对 `mod` 依次查 `mod`、`mod.substring`…直到无 `.`。
- 本轮未做：子模块级权限码（shop 仍只有 shop:read / shop:write）、子模块菜单绑定、套餐授权。
- 没有把 shop 变成 App：它没有 slug/manifest/sidecar，也不该有。


## 25. App 源码放哪里（apps/，与框架分开）

App 源码**不**放 `src/modules/`（那是编译期 zmodu 模块：编进二进制、计入 module 依赖图）。
运行时 App 是独立包，源码放顶层 `apps/<slug>/`：

```
apps/<slug>/
  manifest.json            # 打包入口：slug/name/version/base_url/secret/trial_days + manifest 字段（modules[]…）
  side.py | server/        # sidecar 源码（任何语言）
  migrations/<module>/*.sql
  web/                     # 可选 H5
  tests/
  .appignore
```

- 打包：`python3 scripts/pack_app.py apps/<slug> [--app-dir <install dir>] [--out dist/apps]`
  → `dist/apps/<slug>-<version>.zip`（`manifest.json` 在 zip 根；`{{APP_DIR}}` 占位符替换；
  排除 `.git`/`__pycache__`/`node_modules`/`.venv`/`.appignore`）
- 上传：`POST /api/v1/apps/install`（zip body）；上市场：`POST /api/v1/app-market/{slug}/package`
- 不进 `zig build`、不进发布二进制；第三方 App 建议放独立仓库（`zweq-app-<slug>`）
- 示例 `apps/hello`：`modules[0].name = greet` → `GET /api/v1/apps/hello/x/greet/hi`；
  闸门会 `pack → install → migrations/greet 落表 → 订阅 → 代理 200 → 停用 greet 403`


## 26. 把 shop 拆进 apps/ 的可行性评估

问：内置的 shop 商城（编译期 zmodu module）能不能整个搬到 apps/shop，变成 App 包？

**结论：不能直接搬（等于重写）；可以按子域渐进拆。先补 3 个底座缺口，再拿最独立的 articles（文章，5 条路由）做切片。**

### 家底（shop 现状）

| 项 | 数 |
|---|---|
| 源码 | 20 个 .zig / 7,041 行 |
| zent schema | 19（ShopCategory … ShopPickupGuard） |
| 路由 | 66（41 条 `.auth = .public`；20 条 `shop:write`；6 条 `shop:read`） |
| 子域 | handlers/{catalog,trade,marketing,content}（已 sub-module 化：shop.catalog 等，`24） |
| 跨模块 import | audit / coupon / distribution / member / member_card / payment / setting / task / user（9 个） |
| 前端 | web 3 页（Shop、ShopAdmin、ShopOrders）；unimp 19 个文件调 `/api/v1/shop/*` |

### 硬缺口（不补 = 搬不了）

1. **数据访问**：app 侧只有 `migrations/*.sql`（在宿主 DB 里建表）；sidecar 没有 zent / ORM / 查询契约。
   shop 的 19 张表 + 全部 store 代码在宿主进程内。
   缺：app 数据契约（per-app DB / scoped DB API / host 查询 API 三选一）。
2. **宿主服务**：payment（8 处）、member（14）、user（16）、coupon（7）、task（6）、setting（8）、
   audit（8）、distribution、member_card 全是进程内函数调用 → app 只有 HTTP。
   缺：给 app 的宿主服务 API（最麻烦的是 payment v3 JSAPI、member 的 fan/openid）。
3. **访问模型**：app_proxy 只认「租户 JWT + apps:use 权限 + 有效订阅」；
   shop 的 66 条里 41 条是 `.auth = .public`（C 端匿名/粉丝 token）→ 经 app 代理会 403。
   缺：app 路由的 public / optional auth 模式。
4. **前端路径**：`/api/v1/shop/...` → `/api/v1/apps/shop/x/{module}/...`；
   web 3 页 + unimp 19 文件要改；权限码 `shop:read/shop:write` → apps 派生的 `{slug}:{module}:{action}`。
5. **订阅语义**：现在 shop 是 module gate（无行 = 可用，所有租户默认有）；变 App 后每租户要
   AppPlan + AppSubscription（默认免费订阅迁移 / 或全员 402）。
6. 小项：`account_id`（多公众号）维度、订单超时 task/timer、支付回调、audit entity、老的 shop:read/write 授权数据。

### 建议路径

| 阶段 | 内容 | 规模 |
|---|---|---|
| P0 | 底座：app 数据契约 + app public auth 模式 + 宿主服务 API（先 payment） | 大 |
| P1 | 切片试点 articles（文章）：1 张表 shop_article、5 条路由、只依赖 audit → 独立 apps/shop-article | 小 |
| P2 | `shop.catalog`（分类/商品/评论/收藏） | 中 |
| P3 | `shop.marketing` | 中 |
| P4 | `shop.trade`（购物车/地址/订单/退款/支付）最重，最后 | 大 |

注意 `shop.content` 域还含 aiAssistant / cLogin / outlets / webhook（依赖 AI、member、payment）→ 不能一并搬；
先把 article 5 条单独拆成 `apps/shop-article` 试点。每步：`apps/shop-<domain>/` 的 manifest module 对应 `24` 的 `shop.<domain>`；过渡期旧路由保留/代理到 app 路径，
前端逐个切；数据先读旧表再迁。

### 当下的取舍

- **暂不搬**：保留 `24` 的 sub-module gate（按租户停 `shop.catalog` 等）已能实现「部分能力开关」，零风险。
- 若要验证，先做 P1 的 articles 切片 spike（`apps/shop-content`）。


## 27. 补齐 5 个硬缺口的方案（思路，未实施）+ zmodu event bus 的用法

按依赖顺序：G1 数据面 → G2 宿主服务 bridge → G3 访问模型 → G4 前端/权限 → G5 订阅。

### G1 数据访问 —— App 数据面

现状：`migrations/*.sql` 经 `store.execRaw` 跑在宿主 DB；sidecar 没有任何 DB 句柄。

**方案 v1：per-app SQLite 文件**
- 位置 `<install_dir>/<slug>/data/app.db`（新 config `ZWEQ_APPS_DATA_DIR`）。
- `installer.runMigrations` 改为在 app 库上跑（不再 `execRaw` 到宿主 DB）；`AppMigration` 不变。
  现有 hello 的 `hello_greet_log` 迁移跟着迁到 app 库。
- spawn 时显式 env：`ZWEQ_APP_DB=<绝对路径>`；**不再继承** `ZWEQ_SQLITE_PATH` 等宿主变量。
- 租户隔离：同一 app 库内 `tenant_id` 列（同现有 shop store 约定）；app 私有库 →
  碰不到宿主表。
- 验收：sidecar `sqlite3 $ZWEQ_APP_DB` 可读写；卸载删库；升级只跑增量迁移。
- 备选（暂不做）：host 通用数据 API（复杂查询/事务表达不了）；共享宿主 DB（拒绝）。

### G2 宿主服务 API —— App Bridge

shop 有 9 个跨模块依赖（payment 8 / member 14 / user 16 / coupon 7 / setting 8 /
task 6 / audit 8 / distribution / member_card），现在全是进程内函数调用。

- 新文件 `src/modules/app_runtime/bridge.zig`（不开新 zmodu module）。路由
  `/api/v1/apps/{slug}/bridge/<capability>` —— app_proxy 只拦 `/x/` 前缀，不冲突。
- 认证（sidecar → host）：`X-Zweq-App-Slug` + `X-Zweq-Tenant` + `X-Zweq-Ts` +
  `X-Zweq-Signature`（HMAC(secret, method+path+ts)，与 host→hook 同一套 secret，反向）。
- 声明式授权：manifest `bridge: ["member.read","payment.create","coupon.consume","setting.read","task.enqueue"]`
  —— 未声明 → 403；安装时 UI 列出权限清单。
- v1 能力（窄语义，**不做通用 SQL 代理**）：
  - `member`: openid/fan ↔ member 查询
  - `payment`: JSAPI 支付参数 / 查单（复用 payment_service）
  - `coupon`: 校验 + 核销（复用已有的「下单核销窄出口」）
  - `setting`: 读/写 setting；`task`: enqueue 延时任务
  - `user` / `audit`: 用户只读 + 写审计
- 统一：租户取自 header；限流；审计 actor = app。
- 验收：shop.trade 的支付调用走 bridge 一轮。

### G3 app public auth

- `manifest.modules[].access`：`tenant`（默认，现状：租户 JWT + `apps:use`）/ `user`（登录即可）/
  `public`（C 端匿名，不查身份）。
- app_proxy 解析 manifest（module gate 那段）时读 `access`：public/user 跳过 `apps:use` 检查；
  **订阅闸门仍然生效**（public 的 tenant 取 default_tenant，同 tenantScope 语义）。
- 对应 shop：66 条里 41 条 `.auth = .public` → module access=public。
- 验收：无 token 调 `/x/{public_module}/…` → 200；tenant module 无权限 → 403。

### G4 前端路径 / 权限码

- **路径 alias**：manifest 顶 `legacy_prefix: "/api/v1/shop"` → app_proxy 前加 alias：
  `/api/v1/shop/*` → 同 app 的 `/x/<module>/*`（module 用 `24` 的 RouteMeta.module 映射表）。
  旧版 unimp（19 文件）不用立刻升级；之后 web 3 页 + unimp 逐步改 `/api/v1/apps/shop/x/{module}/…`。
- **权限码**：现在的 `shop:read` / `shop:write` + 角色绑定要迁。
  - 新码 `{slug}:{module}:{action}` 由 manifest.modules[].permissions 派生（已有）。
  - 迁移：每个租户建新码，把旧码的授权复制到对应 module；旧码做 alias（`modules[].permissions`
    允许写含 `:` 的绝对码，已存在的老码当成绝对码处理）。
  - 验收：老管理员 token 仍能调；新派生码生效。

### G5 订阅语义

- 现在 shop 是 module gate（无行 = 可用，所有租户默认有）；App 要 `AppSubscription`。
- 推荐：**迁移时每个租户建一个永久免费 plan + subscription**：
  - plan：`{code:"legacy", title:"原商城", price_cents:0, modules:""}`（全 module，免费）
  - AppSubscription：`{plan_code:"legacy", status:"active", expires_at:0, trial:false}`（expires_at=0 = 永久）
- 新租户：manifest `default_plan`（自动订阅）或显式选择。
- 现有的 `AppModule.status=disabled` ↔ 新 `AppModuleState` 要映射一次性迁移。
- 长期：`plan.modules` 已能按 module 收费。

---

### zmodu 自身的 event bus 能用吗？

现状：`AppsService.emitEvent()` 手写 —— 在订阅/订单的代码里直接调 → 查 `manifest.events` →
拼 endpoint → `task_svc.enqueueNow("apps.event.deliver")` → worker HTTP POST `{base_url}/hooks/{event}` + HMAC。
散落调用、只服务 App。

zmodu 有的：
- `zmodu.EventRegistry` / `app.eventBus(T)` → `*ThreadSafeEventBus(T)`：typed union，subscribe/publish，
  **同步、进程内、无持久化、无重试**（docs/guide/EVENTS_DI.md）。
- `zmodu.EventStore`：内存 event sourcing（replay）——不适合这儿。
- `zmodu.outbox`（OutboxPublisher / Poller / Consumer）：SQL outbox，sqlite/pg 的 `migrationSql`，可重试。
- `DistributedEventBus`：cluster 内部用；`runtime.HotBus`：高频 in-process。

**结论：可以，但只当「宿主进程内的领域事件分发」这一层；跨进程仍要 durable outbox + HTTP hook。**

   业务模块 ──publish(typed HostEvent)──▶ zmodu ThreadSafeEventBus
                                            │ apps 订阅者
                                            ▼
                                  匹配 manifest.events（+module）
                                            ▼
                                  zmodu.outbox 行（同事务，带 id/version）
                                            ▼ poller
                                  HTTP POST {base_url}/hooks/{event}  (+HMAC, 重试, 幂等 key)
                                            ▼ sidecar

- 建一个 `HostEvent` union(enum)：`subscription_changed` / `order_paid` / `order_created` …
- 业务方不再 import apps service；审计 / 指标 / webhook 也能挂同一个 bus。
- 注意：publish 是同步的（listener 只写 outbox，不做 HTTP）；crash 会丢 → 写 outbox 持久化；
  多实例需要 lease 去重；event 带 `id` + `schema_version`，app 端幂等。
- **不能**拿 event 替代 G2 的 bridge：事件是单向异步，拿不到 result（payment 要返回支付参数）。

**已落地（minimal refactor）**：`src/modules/app_platform/kernel/event_hub.zig` 定义 typed
`HostEvent`（subscription_changed / subscription_cancelled / order_paid）；
`main.zig` 在 `app.start()` 后 `app.eventBus(HostEvent)` 并 attach delivery
listener，向 AppsService 注入 bus；旧 `emitEvent` 手写调用改成
`emitHostEvent` → `bus.publish(...)`。listener 只做 manifest.events 匹配 →
入队 `apps.event.deliver`（HTTP 仍由 task worker 跑），事件名与 data_json /
payload 逐字节不变。

**durable outbox（已落地）**：`AppEventOutbox`（zent schema，`app_event_outbox` 表）
是事件的持久记录。`deliver()` 先 `enqueueOutbox` 写行，同一次调用里再立即
`pollOutbox` 跑快路（保持「subscribe 后 task 立刻可查」）；dispatcher 上的 scheduled
job `apps.event_outbox`（1s；cron_locks 租约 TTL 30s）做恢复轮询。认领是
`claim_owner` + `claimed_until` 的 CAS 租约（同 task queue 的 fencing 模式），多实例
只有一个拿得到；失败按 attempts 指数退避（5s 起，cap 300s，max_attempts=8）→
`failed`；过期租约回收；终态行 7 天后由 `apps.event_outbox_prune` 清理。
outbox 行 id 是稳定 `event_id`：写进 task payload 并作为 `X-Zweq-Event-Id` /
`Idempotency-Key` 发给 app（at-least-once + app 端按 event_id 幂等）。task payload
只多了 `event_id` 字段（旧 handler 接受无该字段的旧 payload）。
**同事务（已落地）**：4 个事件流（subscribe / startTrial / cancel / completeOrder）
在同一个 zent TxClient 事务里写业务行 + `AppEventOutbox` 行（`*On(client, ...)`
与 `event_hub.enqueueOutboxOn(client, ...)`，全部走 `tx.client`）——commit 后
再调 `pollOutbox` 快路（task_svc 非 null 时）。completeOrder 的 order paid CAS +
订阅 upsert + receipt + subscription_changed / order_paid 两条 outbox 行也是
一个事务；不再内部调 subscribe，也不再经 bus 重复入队。任何失败显式 rollback。
**不采用 zmodu.outbox**：它要求独立的 `sqlx.Client`（另开 pool/DSN），poller 只
生成 SQL 字符串、没有 lease/fencing，无法与现有 zent client / task 队列共用。

### 推荐顺序 / 工作量

| | 缺口 | 依赖 | 量 |
|---|---|---|---|
| 1 | G1 数据面（per-app sqlite + env） | — | 小 |
| 2 | G3 access 字段（public/user） | — | 小 |
| 3 | G5 默认订阅迁移 | — | 小 |
| 4 | G4 alias + 权限码迁移 | G1-G3 | 中 |
| 5 | G2 bridge（member/setting/audit 先，payment/coupon 后） | — | 大 |
| 6 | event bus 接入（先替掉 emitEvent 手写） | zmodu.Application | 中 |


## 28. G1 / G3 / G5 已落地（数据面 · access · default_plan）

### G1 — App 私有数据面（per-app SQLite）

- 路径：`<data_dir>/<slug>.db`；`data_dir` = `ZWEQ_APPS_DATA_DIR`，默认 `<install_dir>/.data`。
- `installer.runMigrations` 用 `zent.sql_sqlite.SQLiteDriver` 打开该库执行 SQL（**不再** `store.execRaw` 进宿主 DB）；
  `AppMigration` 记录不变。
- sidecar spawn：clone 父进程 environ（`init.environ_map`）→ **剥掉所有 `ZWEQ_*`** → 注入
  `ZWEQ_APP_DB`（绝对路径）/`ZWEQ_APP_SLUG`/`ZWEQ_APP_TOKEN`（bridge 安装 token，§33）。
- 删 App：`service.remove` 连 `<slug>.db` / `-wal` / `-shm` 一起删。
- 闸门：hello 的 `/x/greet/db` 能读自己的 `hello_greet_log`；sidecar 里没有 `ZWEQ_SQLITE_PATH`。

### G3 — module access（public / user / tenant）

- `manifest.modules[].access`：`tenant`（默认，租户 JWT + `apps:use`）| `user`（登录即可）| `public`（C 端匿名，仍需订阅）。
- public 路径：在 jwt 中间件前包一层 `app_proxy.appPublicJwtBypass`（读 manifest 判断）→ 跳过 JWT；
  app_proxy 里仍查订阅 / module 状态 / depends_on / 套餐。
- tenant / user 照旧走 jwt；`user` 只需 `ctx.userIdInt != null`（不查 `apps:use`）。
- 闸门：gamma（access=public）匿名 200；alpha（access=tenant）匿名 401。

### G5 — default_plan（默认订阅）

- `manifest.default_plan = "auto"`：install 后无有效订阅 → 自动订阅该 plan（不存在则建
  `price 0 / days 0` 的免费 plan）。
- `plan.days == 0` → 订阅 `expires_at = 0`（永久）；`upsertPlan` 允许 `days = 0`。
- 闸门：hello 安装后 detail.subscription.active=true / plan_code=auto / expires_at=0
  （原先的「手动建 plan + subscribe」两条已删）。
- 迁移用（手工）：对老租户跑一次 subscribe 等价操作即可（或 SQL 插 AppSubscription expires_at=0）。


## 29. G4 / G2 / event bus 已落地

### G4 — legacy_prefix 旧路径 alias

- manifest 顶层 `legacy_prefix`（如 `"/api/v1/shop"`；必须 `/` 开头、不能以 `/` 结尾、≤128）。
- `app_proxy`：非 `/api/v1/apps/{slug}/x/…` 路径时查 alias 表（每租户 5s TTL 缓存，来自
  【active app 的 legacy_prefix】）→ 前半段匹配 → `<prefix>/<rest>` 变 `/x/<module>/<rest>`。
- `module` 由旧路由的 RouteMeta.module 反推（`module_gate.catalogModuleFor(path)`，如
  `shop.catalog` → `catalog`）；**只有该 app 的 manifest 声明了这个 module 才 alias**。
- 旧路由是 `.auth = .public` 时 jwt 没验身份 → 按 `public` 走（`catalogAuthIsPublic`）。
- 闸门：装 legacyapp（legacy_prefix=/api/v1/shop, module catalog）→ `GET /api/v1/shop/products`
  → app `/catalog/products`；`/api/v1/shop/articles`（module content 未声明）→ 走宿主 shop；
  DELETE app + TTL → 回宿主。
- **未做**：权限码迁移（旧 `shop:read/write` → 新 `{slug}:{module}:{action}` 的 aliasing/迁移脚本）——下一轮。

### G2 — App Bridge

- 新文件 `src/modules/app_runtime/bridge.zig`；路由 `/api/v1/apps/{slug}/bridge/<capability>`
  （`routes = api_routes ++ bridge.Bridge(Self).routes`，api.zig 仍 1800 行）。
- manifest 顶层 `bridge: ["audit.log","setting.get"]` 白名单（未声明 → 403）。
- sidecar → host 认证：`X-Zweq-App-Slug` + `X-Zweq-Tenant` + `X-Zweq-Ts` + `X-Zweq-Signature`
  签名 = hex(HMAC-SHA256(app.secret, "{METHOD}\n{path}\n{ts}\n{tenant}"))，±300s 窗口 → 401。
- 能力 v1：`audit.log`（POST {action,detail} → audit 行）、`setting.get`（?key= → 值；
  secret-ish key → 403）。
- 能力 v2（同 HMAC 路径、仍须 manifest.bridge 声明）：
  - `user.get`（GET ?id= → `{id,name,email,admin}`；不存在 / 跨租户 → 404）。
  - `member.fan`（GET ?account_id=&openid= → `{id,openid,nickname,subscribed,points}`；不存在 → 404）。
  - `task.enqueue`（POST {name,payload,delay_seconds?}，payload ≤4096、delay 0..604800s）。
    name 仅允许调用方自己的命名空间 `app.<slug>.<action>`，宿主内部任务名
    （如 `apps.event.deliver` / `mail.send`）→ 400。注意：宿主当前没有 `app.*`
    handler，除未来注册的 App 任务 handler 外这些任务会按无 handler 失败标记。
- 能力 v3（只读；同 HMAC 路径、仍须 manifest.bridge 声明，tenant 只取签名头）：
  - `payment.wallet`（GET ?account_id=&fan_id= → `{account_id,fan_id,balance,updated_at}`；
    无钱包行 → balance=0）。
  - `coupon.userlist`（GET ?account_id=&openid=&page=&page_size= →
    `{list,total,page,page_size}`；每项 `{id,coupon_id,code,status,used_at,created_at,title,
    amount,min_amount,end_at,expired}`；page 默认 1，page_size 默认 20 / 最大 100）。
  - `member_card.view`（GET ?account_id=&openid= → `{account_id,openid,level_name,level,
    discount,points,total_points,created_at}`；不存在 → 404）。
  - `distribution.get`（GET ?account_id=&openid= → `{id,account_id,openid,commission_balance,
    total_commission,status,created_at}`；不存在 → 404）。
  - 参数非法 → 400，非 GET → 405，服务未注入 → 503。全部只读（不开放写 / 核销 / 提现）。
  - 服务经 main.zig 的 generic setter 注入（setPaymentService / setCouponService /
    setMemberCardService / setDistributionService）：coupon / member_card / distribution →
    message → module → apps 已连回 apps，bridge 直接 import 会触发 validateModules 的
    CircularDependency，故用 `*anyopaque` + 函数表的 reader 适配层（最小视图，不返回
    tenant_id / secret 列 / 上级 openid）。
- 路由 meta `.auth = .public`（HMAC 是认证，不走 JWT）。
- 闸门：有效 HMAC → 200；错签 401；未声明能力 403；setting.get 200 + value；secret key 403。

### event bus

- `src/modules/app_platform/kernel/event_hub.zig`：typed `HostEvent`（subscription_changed /
  subscription_cancelled / order_paid）。
- `main.zig` `app.start()` 后 `app.eventBus(HostEvent)` → attach listener → 注入 AppsService；
  旧 `emitEvent` 手写改成 `emitHostEvent` → `bus.publish(...)`（EventRegistry / ThreadSafeEventBus）。
- listener 做 manifest.events 匹配 → `apps.event.deliver` task（HTTP 仍由 worker 跑），
  事件名 / data_json 与旧版逐字节一致。
- durable outbox：`AppEventOutbox` 表 + `event_hub.enqueueOutbox/pollOutbox`；
  dispatcher scheduled job `apps.event_outbox`（1s；cron_locks 30s 租约）恢复 poll，
  行级 CAS lease（claim_owner/claimed_until）+ 指数退避（5s→300s，8 次）+ `failed`；
  event_id（outbox 行 id）进 task payload / X-Zweq-Event-Id / Idempotency-Key。
- **已落地（同事务）**：4 个事件流（subscribe / startTrial / cancel / completeOrder）的业务写与 outbox 行同属一个 zent TxClient 事务（`*On` + `enqueueOutboxOn`，全走 `tx.client`）；commit 后再 pollOutbox 快路。

## 30. G4b 已落地：旧权限码授权迁移

- `permission.seed.ensureAppPermissions` 在补种新码后，还会按约定迁移旧授权：
  新码 `{slug}:{module}:{action}` 的旧写法是 `{slug}:{action}`
  （module 段相同 = slug，新码 action 的尾段 = 旧码 action）。
- 若旧权限行存在 → 找到「绑定了旧权限的角色」→ 把它们也绑到新权限（幂等、只加不减）。
  例：旧 `shop:read` → 新 `shop:catalog:read` / `shop:trade:read` / …；旧 `shop:write` 同理。
- 单测：`permission: ensureAppPermissions 迁移旧权限码授权`（operator 角色有 shop:read → 自动获得 shop:catalog:read）。
- 局限：只做「按角色复制」；单独绑给用户的权限（如果有）不做，管理员仍由 ensureAppPermissions 自动绑定全部新码。


> **归档**：§31–§32、§37–§39 是 apps/shop sidecar 时代的记录，已移到 docs/archive/APP_PLATFORM_shop_sidecar.md；现行方案见 §40 起（Caddy 式 builtin App）。

## 33. Bridge 契约单一来源 + discovery

- `src/modules/app_runtime/bridge_contract.zig`：10 个 capability 的（§36 追加 bridge.batch）
  name / version / method / idempotent / description 只定义一份。
- `bridge.zig` 的 dispatch 改成 `contract.indexOf(cap)→ switch(cap_idx)`（不再是一长串 if-else 字符串比较）；
  加能力 = 改 contract 表 + switch 加一个 case。
- `GET /api/v1/apps/{slug}/bridge` → discovery（public，无敏感信息）：
  `{api_version, capabilities:[{name,version,method,idempotent,description}]}`。
- 单测：contract 的 name 唯一 / indexOf / find；闸门：discovery 返回 10 capability + api_version。
- 后续（按业界对标）：安装级 token（ZWEQ_APP_TOKEN Bearer）、outbox replay/DLQ、
  lifecycle events、bridge.batch / cursor / Idempotency-Key。
## 34. App Bridge installation token（ZWEQ_APP_TOKEN）

sidecar 不必每次请求都算 HMAC：宿主 spawn sidecar 时注入 `ZWEQ_APP_TOKEN`，请求带
`Authorization: Bearer <token>` 即可；原来的四个 X-Zweq-* 签名头仍是 fallback。

- 格式：`zqt.<tenant_id>.<slug>.<hex>`
  - `hex = hex(HMAC-SHA256(app.secret, "zqt\n<tenant_id>\n<slug>"))`（tenant_id 十进制、slug 原文）
  - 确定性、无过期；改 secret / 卸载 App（删行）即失效（每次请求按当前 app.secret 重算）。
- 校验（`bridge.zig dispatch`）：`Authorization` 的 Bearer 值以 `zqt.` 开头 → 解析 tenant + slug
  → `svc.get(tenant, slug)` → 用 `app.secret` 重算 hex 并常量时间比较；token 的 slug 必须等于路径 slug。
  - 通过后跳过 `X-Zweq-App-Slug/Tenant/Ts/Signature`（也不再查 ±300s 时间窗）；manifest.bridge
    白名单 / 能力路由 / `status=active` 检查与 HMAC 路径完全相同；tenant 只取自 token。
  - token 无效（坏 hex / 错 slug / 未知 App / 空 secret）→ 401，**不回退** HMAC。
  - 没有 `zqt.` 前缀的 Authorization（例如管理端 JWT）不算安装 token，照旧走 HMAC 四头
    —— `scripts/check_app_platform.sh` 的 `code()` 会给每个请求带 `$AUTH`，必须保留此兼容。
- 注入：`Supervisor.start/autoStart` 新增 `tenant_id` + `secret` 入参 → 生成 token 存进 Entry →
  spawn 时在剥掉父进程全部 `ZWEQ_*` 后设置 `ZWEQ_APP_TOKEN`（与 `ZWEQ_APP_DB`/`ZWEQ_APP_SLUG` 同处）。
  token 是 entry 的 owned 字符串，stop/free 时释放。
- 测试：`apps: bridge install token（zqt.* 解析 / 验签 / 篡改 / 错 slug）` +
  `/tmp/gate_token_block.sh` 闸门块（bridgegate，tenant 1，secret bridge-s3cret）。
## 35. outbox 管理 API + App 生命周期事件

### outbox admin / replay API（`src/modules/app_runtime/outbox_api.zig`）

- `GET /api/v1/apps/{slug}/outbox?status=failed&limit=50&offset=0`（`apps:read`）
  → `{items:[{id,event,status,attempts,max_attempts,last_error,available_at,created_at,updated_at,task_id}],
  total,status,limit,offset}`。`status` 默认 `failed`，可选 pending / claimed / dispatched / skipped / failed；
  `all`（或 `*` / 空串）返回全部，其它值 → 400。只返回该 tenant+slug 的行，id 倒序；
  limit 1..200（默认 50），offset 默认 0。
- `GET /api/v1/apps/{slug}/outbox/stats`（`apps:read`）→ `{pending,claimed,dispatched,skipped,failed,total}`。
- `POST /api/v1/apps/{slug}/outbox/{id}/replay`（`apps:write`）→ `{ok:true,id}`。
  只允许 `failed` / `skipped`（其它状态 → 409）；行不属于本租户 + URL slug → 404。
  重置为 `status=pending, attempts=0, available_at=now, claim_owner='', claimed_until=0,
  last_error='', task_id=0, updated_at=now`，随后立即 `pollEventOutbox()` 快路（定时
  `apps.event_outbox` job 仍兜底）。同一个 outbox id 继续作为稳定 event_id（app 端幂等）。
- 路由在 `outbox_api.zig` 的 `OutboxApi(Self).routes`，追加在 api.zig 的 routes 拼接行上
  （api.zig 仍保持 1800 行）；逻辑在 `event_hub.listOutbox/countOutbox/outboxStats/replayOutbox`。

### App 生命周期事件

- `HostEvent` 新增：`app_installed` → `app.installed`、`app_upgraded` → `app.upgraded`、
  `app_disabled` → `app.disabled`、`app_enabled` → `app.enabled`。
  载荷 `AppLifecycle{tenant_id,slug,version}`，data_json = `{"slug":"<slug>","version":"<version>"}`
  （version 取 App 行；空串 = 取不到）。
- 触发点（迁移成功之后，`AppsService.emitAppLifecycle` → `emitHostEvent` → bus → outbox）：
  `installPackage` / `installFromMarket` → app.installed；`upgradePackage` → app.upgraded；
  `setStatus(active)` → app.enabled；`setStatus(disabled)` → app.disabled。
  与其它事件一样由 `manifest.events` 订阅匹配 gate（未声明 → outbox 行 skipped）。
- **已知边界**：`app.disabled` 在 status 已变 disabled 之后 emit，`buildDeliveryPayload` 的
  active 闸门会让该行 `skipped`（sidecar 也已在停用流程里停掉）——按设计不特判，可在
  outbox 管理列表 `status=skipped` 看到。`app.installed` / `app.upgraded` / `app.enabled`
  在 active 状态下发，可正常投递。
- **未做**：`app.uninstalled` 不 emit —— App 行删除后投递查不到 manifest，无法判断订阅，
  不为此改投递语义。

## 36. Bridge：bridge.batch / Idempotency-Key / coupon.userlist cursor

### bridge.batch（contract 第 10 个 capability，index 9）

- `POST /api/v1/apps/{slug}/bridge/bridge.batch`（同一套 HMAC 四头或 `zqt.` 安装 token；
  `manifest.bridge` 必须声明 `bridge.batch`，否则 403）。
- body：`{"calls":[{"capability":"user.get","query":"id=1"},{"capability":"audit.log","body":{...}}]}`；
  `query` 是原始查询串（不带 `?`）；`body` 只对 POST 能力有效，必须是 JSON 对象（原样转给子调用）。
  最多 20 条（超了整体 400）；`calls` 缺省 → `{"results":[]}`。请求体不是合法 JSON → 整体 400。
- 响应：`{"results":[{"capability":"user.get","status":200,"body":<解析后的 JSON；解析不了是字符串>}, ...]}`，
  顺序 = 请求顺序。子调用任一失败只体现在该条的 `status`（4xx/5xx/本地拒绝），整体仍 200
  （只要 batch 本身合法）。
- 执行：按能力契约里的 method 走本机回环 HTTP `http://<Host>/api/v1/apps/{slug}/bridge/{capability}`，
  用 app.secret 重新计算 HMAC 四头（不是调用方 token）→ 同一个 dispatch 再走一遍认证 / 白名单 / 契约 switch。
- 本地拒绝（per-result，不发 HTTP）：`bridge.batch` 自己（不允许递归，400）、未知 capability（400）、
  未在 manifest.bridge 声明（403）、GET 能力带 body / 非对象 body / query 过长（400）。
- discovery 现在 10 个 capability（bridge.batch 在最后，method POST，idempotent false）。

### Idempotency-Key（写能力）

- 写能力（contract.idempotent == false）：`audit.log`、`task.enqueue` 接受 `Idempotency-Key` 请求头
  （trim 后 1..128 字节，否则 400）；读能力忽略该头。
- 首次成功执行后，把响应 `data` JSON 存进新表 `AppBridgeIdempotency`（tenant_id, slug, capability,
  key, result_json）。同 key 再调 → 不再执行 handler，直接回放同一 `data`，并带响应头
  `X-Idempotency-Replay: 1`。
- 维度 = (tenant, slug, capability, key)；同一个 key 换个 capability / 租户不会串。校验失败 / 未成功的
  调用不存（不会把一次 400 的尝试锁死）。
- 未做：没有 TTL / 清理任务（行一直留着）；并发同 key 两个请求都未命中时会各自执行一次（先查后写，
  无唯一索引）；batch 的调用项没有 Idempotency-Key 字段。

### coupon.userlist cursor（不改旧语义）

- 可选 `cursor` 查询参数（不透明字符串，编码下一页页号 `p<page>`）；带 cursor 时用 cursor 的页号
  （不能同时带 `page` → 400）；`cursor` 非法 → 400。
- 响应总是多一个 `next_cursor`：还有下一页时是下一页的 token，否则 `null`。
- 不带 cursor 时行为完全不变（page/page_size + created_at DESC；response 只是多了 next_cursor 字段）。
- 这是 page-number cursor（稳定性与旧 page 语义一致），不是 id cursor。


## 40. Caddy 式 builtin App 试点：shop content + catalog（订阅 gate）

平台提供的 App 回到「编译进宿主」的 Caddy 式 builtin：代码仍在 `src/apps/shop`（host handlers 原样），
App 只提供商业层（AppPlan / AppSubscription / AppReceipt）+ 订阅闸门。

### builtin 注册表
- 新文件 `src/apps_registry.zig`：`BuiltinModule{ name, host_module, title }`、
  `BuiltinApp{ slug, name, version, description, modules, default_plan = "legacy" }`。
- `builtin.all` 试点只有 `shop`（name 商城 / 1.0.0）：content → `shop.content`（title 内容）、
  catalog → `shop.catalog`（title 商品）。`shop.trade` / `shop.marketing` 不在注册表 → 不走订阅 gate。
- `bySlug(slug)`、`byHostModule(RouteMeta.module)`（如 `shop.catalog` → shop）；root.zig 导出 `builtin`。

### 懒 ensure（`apps service.ensureBuiltinApp`）
- 订阅闸门在 `isActive` 之前调用：`store.getApp` 为空 → 合成 manifest JSON
  `{description, default_plan:"legacy", modules:[{name,title}…]}`（能通过 `manifest.parse`）→
  `upsertApp(..., base_url="", secret="", trial_days=0, manifest)`，新建行 status=active /
  install_state=installed；再 ensure 默认 plan `legacy`（title 默认（内置），price=0，days=0 永久）。
- **不自动订阅**（没有 AppSubscription）：未订阅请求照样 402；租户显式
  `POST /api/v1/apps/shop/subscribe {"plan_code":"legacy"}` 后才放行。
- 已有 App 行不覆写；ensure 是 best-effort（失败只 warn）。

### 订阅闸门中间件 `src/middleware_app_subscription.zig`
- `builtinSubscriptionGate(slot, svc, default_tenant_id)`：`cat.moduleFor(ctx.path)` →
  `builtin.byHostModule` 命中才生效；tid = JWT tenant（`authTenantId`）否则 default_tenant_id。
- `ensureBuiltinApp` → `svc.isActive(tid, slug)`；读库失败 fail-open（warn）；未订阅 →
  `402` + 文案「未订阅该 App 或订阅已过期，请先开通」（与 app_proxy 相同）。
- main.zig 注册在 module gate **之前**（注册顺序=执行顺序）：JWT / permissionGate /
  tokenVersionGuard 之后，sub gate（402）→ module gate（403）→ app_proxy（第三方自己的 402）。
- 覆盖 `shop.content` + `shop.catalog` 的 RouteMeta 路由（含 admin 路由）；cancel 后立刻 402，
  重新 subscribe 后 200。module gate 停用仍 403（既有闸门块顺序：先订阅、再停用/启用模块）。

### 退役 apps/shop sidecar
- `git rm -r apps/shop`（保留在 git 历史）：不再需要 zip 安装、sidecar、legacy_prefix 接管；
  旧 `/api/v1/shop/*` 直接落宿主 shop 路由（先过 builtin 订阅 gate）。
- 闸门脚本：删除 3 个 apps/shop sidecar 块（本体、第二批 CRUD、content 收尾）；
  保留夹在其间的 G2 bridge contract discovery（11 capability）断言。
- 新增闸门块（在「shop 子模块 gate」之前）：未订阅 → products/articles 402；`GET /api/v1/apps/shop`
  → 商城 / installed / 有 legacy plan / subscription=null；subscribe legacy → 200 → products/articles 200。
  末尾（shutdown gate 之前）cancel → 200 → 402 → 重新 subscribe → 200 → detail subscription active 永久。
- 既有 G4 legacy_prefix 块仍在订阅有效期内运行（legacyapp 的 alias 照常生效）。

### 仍然 sidecar-only / 下一步
- 第三方 App 仍是 zip 安装 + sidecar + app_proxy（含 legacy_prefix alias 与自己的 402）。
- 其余 9 个 App 同法登记进 `builtin.all`；`shop.trade` / `shop.marketing` 后续加入 host_module
  映射（并补对应闸门断言）。


## 41. Caddy 式 builtin App 全量 10 个（订阅 gate 全覆盖）

`src/apps_registry.zig` 的 builtin registry 从 1 个试点扩到 **10 个平台内置 App**：

| slug | modules → host_module |
|---|---|
| shop | content→shop.content · catalog→shop.catalog · trade→shop.trade · marketing→shop.marketing |
| coupon | coupon → coupon |
| member_card | member_card → member_card |
| seckill | seckill → seckill |
| lucky_draw | lucky_draw → lucky_draw |
| checkin | checkin → checkin |
| vote | vote → vote |
| points | points → points |
| distribution | distribution → distribution |
| material | material → material |

- 单模块 App 的 host_module 就是该 module 的 `module_name`（路由目录的 RouteMeta.module 默认取它）；
  shop 是 `shop.<domain>` 四个子模块。`app_subscription.builtinSubscriptionGate` 按
  RouteMeta.module 反查 → AppSubscription → 未订阅 402（对所有 10 个 App 生效）。
- **subscribe 也能懒建**：`AppsService.subscribe` 开头——`builtin.bySlug(slug) != null` →
  `ensureBuiltinApp`（App 行 + legacy plan）。所以不用先打一次 402 才能订阅。
- 闸门：早期块对 10 个 slug 依次 `POST /api/v1/apps/{slug}/subscribe {"plan_code":"legacy"}` →
  全部 200（256 PASS）；随后 `/coupons` 等原 module gate 403/200 断言照常（订阅在 module gate 之前）。
- e2e：bootstrap 循环订阅全部 10 个 builtin App（否则 coupon/points/seckill/member_card 等用例 402）。
- 退役/保留：apps/shop sidecar 已删（`40）；sidecar 平台设施仍留给第三方/试验 App。
- 下一步：plan.modules / 按次计费 / 菜单(menus) 与 builtin App 的衔接、其余商业细节。


## 42. builtin 订阅：套餐按 module 授权（plan.modules）+ subscribe 重试

- `middleware_app_subscription.zig` 在 isActive 通过后补上 `plan.modules` 检查（与 app_proxy 同语义）：
  `plan.modules` 逗号分隔、空 = 全部；不在列表 → **403「当前套餐未包含该模块」**。
  比较用的是 builtin 的 manifest module 名（`BuiltinModule.name`：content / catalog / trade / marketing），
  host_module（RouteMeta.module，如 shop.catalog）只用于反查 App。
- 闸门新增：建 `content-only` plan（modules=content）→ 订阅 → `/shop/articles` 200、`/shop/products` 403 →
  换回 legacy（modules 空）→ 200。**262 PASS**（+6）。
- 修了 10-App 扩量后闸门里偶发的 `POST /apps/{slug}/subscribe → 500`：
  SQLite WAL 下 deferred tx「先读后写」遇并发写者（task tick）→ transaction error →
  `toAppsError` 落 `Unexpected`。`AppsService.subscribe` 拆成 `subscribe`（重试壳）+ `subscribeOnce`（原体）：
  Unexpected / Conflict / ServiceUnavailable 最多重试 3 次（tx 已 rollback，重试安全）。
- 单测：`app_subscription` 新增 plan.modules 用例（content-only → catalog 403 → legacy 放行）→ 214/214。
- 仍未做：builtin App 的 menus/nav 接入、按次计费、builtin App 的 AppPlan 定价 UI。


## 43. builtin App 的维护结构：一 App 一描述符 + 不变量检查 + app 日志字段

- `src/apps_registry.zig` 拆成聚合器（`all` / `bySlug` / `byHostModule`）+
  `src/apps/<slug>/app.zig` 每个 App 一个描述符文件（`src/apps/types.zig` 放类型）：
  shop / coupon / member_card / seckill / lucky_draw / checkin / vote / points / distribution / material。
  加新 App = 新建描述符 + 加入 `all`，不再改一坨大表。
- `scripts/check_builtin_apps.py`（CI step「Builtin App invariants」）：
  slug == 文件名 · slug/host_module 唯一 · host_module 必在 `api.zig` 路由目录里能找到
  （`.module` 字面量 或 `module_name`）· 反向：api.zig 的 `.module` 字面量必须属于某个 builtin App。
  当前：10 apps / 13 host_modules covered（literal=4, module_name=33）。
  builtin.zig 的单测也加了唯一性/非空不变量。
- app 身份进请求上下文：`app_subscription` gate 里 `ctx.setAttr("app", slug)` + `app_module`；
  `request_log.zig` 的结构化 JSON 行新增 `"app":"..."` 字段（按 App 过滤访问日志）。
- `docs/NEW_APP.md`：新增 builtin App 的 checklist（代码 → 描述符 → 不变量 → 闸门 → 可选 plan）。
- 未做（下一步）：module 启停两套状态（`app_module_state` / module 服务的 module 表）统一；
  per-app metrics label；menus/nav 接入。


## 44. builtin App 的 module 启停统一（module 表 = 单一事实来源）

- 之前两套：`app_module_state`（sidecar 的 app module 开关）vs module 服务的 `module` 表
  （module gate 读）。builtin App 的 `apps/{slug}/modules` API 只写前者 → 切了不生效。
- 统一（builtin）：`AppsService.isModuleEnabled / setModuleEnabled` 对 builtin slug →
  **改读/写 module 服务的 module 表（key = host_module，如 shop.catalog）**；sidecar App 仍走 `app_module_state`。
- 环依赖处理：zmodu 依赖图里 `module → apps` 已有边，apps 不能静态 import module service →
  `apps.service.ModuleStateOps` 函数表 + `setModuleStateOps` 注入（main.zig 里用 `&module_svc` 两个闭包）；
  `main.zig` 在 apps_svc 初始化后接线。
- 新 `ModuleService.setEnabledByName(tenant_id, name, enabled)`：无 row → upsert；有 → update status
  （core module 保护同 updateModule）。
- 闸门：`POST /api/v1/apps/shop/modules/catalog {"enabled":false}` → 200 → `/shop/products` 403，
  `/shop/articles` 200 → `GET /api/v1/apps/shop/modules` 显示 catalog=false → 重新启用 → 200。
  **270 PASS**（+6）。e2e 71+16。
- 仍未做：per-app metrics label（日志 app 字段已有）、builtin App 的 menus/nav 接入。


## 45. builtin App 维度指标：zweq_builtin_app_requests_total{app="..."}

- `middleware_metrics.zig`：`builtin_app_requests: [builtin.all.len]atomic.Value(u64)`
  （`@splat(init(0))`）；metrics 中间件在请求结束（含 error 路径）读 `ctx.getAttr("app")` →
  按 slug 索引 +1（app_subscription gate 设的 attr）。
- `/metrics` 导出 `zweq_builtin_app_requests_total{app="shop"} N` … 10 个 App 各一条
  （Prometheus counter 语义，进程级）。
- 闸门新增：`zweq_builtin_app_requests_total{app="shop"/"coupon"} ≥ 1` → **271 PASS**（+1）。
- 到这一步：app 维度已有 —— 日志 `request_log` 的 `"app"` 字段 + metrics 的 app 标签。
- 仍未做：builtin App 的 menus/nav 接入（manifest.menus 的合成：label/href/permission）。


## 46. builtin App 的菜单 / 导航接入（admin nav 按订阅过滤）

- `src/nav_admin.zig` `buildAdminNav`：catalog 里的静态菜单项如果 `item.module` 是 builtin App slug
  （`apps_builtin.bySlug(item.module)`：shop / coupon / …）→ 先查 `apps_svc.isActive(tenant_id, slug)`，
  未订阅 / 过期 → 跳过该菜单；非 builtin 的 module → 原样（不变）。
  builtin manifest 不合成 menus（静态 nav catalog 已有菜单），只是把它们按订阅过滤。
- 闸门：订阅 10 个 builtin App 后 `GET /api/v1/admin/nav` 含 优惠券 / 商品管理；
  取消 shop 订阅 → 商品管理消失（优惠券仍在）；重新订阅 → 回来。**274 PASS**（+3）。
- 至此 Caddy 式 builtin App 的闭环：订阅 gate(402) → plan.modules(403) → module gate(403)
  → nav/menus → logs app 字段 → metrics app label。


## 47. shop 索引优化（zent schema .indexes）

原来 shop 19 张表只有 2 个唯一索引（invite_record / pickup_guard）。按热查询补 **30 个命名索引
（18 个 schema）**，走 zent schema 的 `.indexes`（自动迁移建索引；e2e 库验证 30 个都在）：

- shop_order: (tenant,openid,created_at) · (tenant,account,created_at) · (tenant,status) ·
  (tenant,client_trade_no) · (tenant,pickup_code)
- shop_order_product: order_id · product_id ；shop_refund: (tenant,order_id) · (tenant,openid)
- shop_comment: (tenant,product_id) · order_product_id ；shop_favorite: (tenant,openid) · product_id
- shop_cart / shop_address: (tenant,openid) · (tenant,account_id)
- shop_product: (tenant,status,created_at) · (tenant,category_id) · (tenant,account_id) ；sku: product_id
- shop_category / shop_outlet / shop_balance_plan / shop_groupon / shop_invite_gift: (tenant,account_id)
- shop_article: (tenant,status,created_at) ；shop_webhook: (tenant,account_id)
- shop_groupon_team: activity_id ；shop_invite_record: (tenant,inviter_openid)（叠加原 unique）
- EXPLAIN QUERY PLAN 验证：订单列表 → USING INDEX idx_shop_order_tenant_openid_at；
  管理端订单 → idx_shop_order_tenant_acct_at；商品列表 → idx_shop_product_tenant_status_at。
- 闸门 274 PASS、e2e 71+16 不变；单测 214/214。schema 定义按域拆在 `src/apps/shop/{catalog,trade,marketing,content}/model.zig`（§48）。


## 48. shop 模块按域拆分（domain-first 布局）

> 2026-12-22 zmodu 0.43.20→0.43.21 适配后：子域声明在 `src/apps/shop/module.zig` 的 `info.domains`（+ `.aggregate = &.{"trade"}`）；trade 聚合仍是 `trade/{api,service,model}.zig`（`TradeStore` 在 `shop/persistence.zig`，另有共享内核 `src/shop_service.zig` / `src/shop_persistence.zig`）。详见 docs/MODULITH.md；下面保留拆分当时的记录。

`src/apps/shop/` 从按层分目录（`handlers/` · `service/` · `*_store.zig` · `api_dto.zig` · `rows.zig`）
重排为按域目录 + 顶层聚合，纯重构、零行为变更（路由路径 / meta.module / handler 名 / 响应形状 / schema /
持久层方法全部逐字搬运）：

```
src/apps/shop/
  module.zig   root.zig   api.zig   service.zig   model.zig   persistence.zig
  catalog/     model.zig  service.zig  persistence.zig  api.zig
  trade/       model.zig  service.zig  persistence.zig  api.zig   ← 聚合出口（§48.1）
    cart/ address/ refund/ comment/ favorite/   {api,model,service,persistence}.zig
    order/  api.zig（聚合）api_customer.zig api_admin.zig api_pay.zig
            model.zig service.zig query_service.zig
            persistence.zig state_persistence.zig stats_persistence.zig
            stock_persistence.zig pickup_persistence.zig
  marketing/   model.zig  service.zig  persistence.zig  api.zig
  content/     model.zig  service.zig  persistence.zig  api.zig
```

- 每域四件套：`model.zig` = 该域 zent schema + 持久层行类型（Row / ListResult）+ API DTO / toXxxDto；
  `service.zig` = 业务方法（`*ShopService`）；`persistence.zig` = Store；`api.zig` = handler `Mixin(comptime ApiT)`。
- 顶层聚合保持原引用面：`api.zig` 仍是 `ShopApi` 宿主 + 66 条 `routes[]`（`meta.module` 原样
  `shop.catalog` / `shop.trade` / `shop.marketing` / `shop.content`）；`service.zig` 仍是 `ShopService`
  （`init` / 字段 / 全部 delegate 名不变）+ 共享输入与事件类型（`ProductInput` / `SkuInput` /
  `OrderItemInput` / `OrderPaidEvent` / `OrderPaidBus` 等）；`persistence.zig` 仍是 `ShopStore` 门面
  （graph、`infos`、`init` 签名不变，行类型 `persist.ShopXxxRow` 兼容再导出）；`model.zig` 按原顺序
  re-export 19 个 `Shop*` schema（`src/schema.zig` 的 shop graph 不变）。
- 跨域：域 `persistence.zig` 需要的跨域行类型仍走顶层 `../persistence.zig` 的兼容再导出；域 `service.zig`
  以 `@import("../service.zig")` 拿 `ShopService`（Zig 文件级循环 import 由 lazy analysis 处理）；
  shop 原先的 `shared/api_auth.zig` 已提升到共享文件（§50；后续迁至 `src/apps_shared_auth.zig`）；shop 仍由顶层
  `ShopApi` 同名方法转发（`cOpenid` / `tenantScope` / `requireAdmin` / `setAuditActor`），调用面
  `ApiT.xxx` 不变。
- **新增一个域**：建 `<domain>/{model,service,persistence,api}.zig` 四件套；需要建表时在域 `model.zig`
  写 schema，并在顶层 `model.zig` 按 graph 顺序 re-export；`persistence.zig` 的 `graph` 列表加 schema、
  `ShopStore` 加 `<domain>` 字段并挂上域 Store；顶层 `service.zig` 加 `parts_<domain>` 并逐名
  `pub const xxx = parts_<domain>.xxx;` 桥接；顶层 `api.zig` 加 `h_<domain> = @import("<domain>/api.zig").Mixin(Self)`，
  挂上 handler 的 `pub const`，把路由加进 `routes[]`（`meta.module` 写 `shop.<domain>`）。
- 闸门：`zig build`、`zig build test --summary all` 214/214、`zig fmt --check src`、lint-size / lint-deps /
  lint-alloc / check_builtin_apps 全过。
- **trade 子域再拆（§48.1）**：`trade/` 四件套内部按子域拆为
  `trade/{cart,address,order,refund,comment,favorite}/`：每个子域
  `model.zig`（schema + Row + DTO）/ `service.zig`（`*ShopService` 方法）/ `persistence.zig`
  （`Ops(comptime Store: type)` 方法片段）/ `api.zig`（handler `Mixin(comptime ApiT)`）。
  `trade/api.zig` / `trade/model.zig` / `trade/service.zig` 仍是聚合出口（31 个 handler 名 /
  42 个 model 名 / 39 个 service 名不变）；`trade/persistence.zig` 的 `TradeStore`（allocator/client
  字段不变）用 `@import("<sub>/persistence.zig").Ops(@This())` + `pub const xxx = xxx_ops.xxx;`
  桥接 53 个方法原名。因原 4 文件 936 / 1051 / 691 / 538 行，子域内再按职责分片，最大文件 373 行。


## 48.1 trade 子域再拆（trade/{cart,address,order,refund,comment,favorite}/）

`src/apps/shop/trade/` 的四件套（api 936 · persistence 1051 · service 691 · model 538 行）按子域再拆，
纯重构、零行为变更（路由 / meta / handler 名 / SQL / 逻辑逐字搬运）：

```
src/apps/shop/trade/
  api.zig  model.zig  service.zig  persistence.zig   ← 聚合出口（名字/签名/路由全部不变）
  cart/     api.zig  model.zig  service.zig  persistence.zig
  address/  api.zig  model.zig  service.zig  persistence.zig
  order/    api.zig（聚合） api_customer.zig  api_admin.zig  api_pay.zig
            model.zig  service.zig  query_service.zig
            persistence.zig  state_persistence.zig  stats_persistence.zig
            stock_persistence.zig  pickup_persistence.zig
  refund/   api.zig  model.zig  service.zig  persistence.zig
  comment/  api.zig  model.zig  service.zig  persistence.zig
  favorite/ api.zig  model.zig  service.zig  persistence.zig
```

- `api.zig`：`trade/api.zig` 的 `Mixin(ApiT)` 仍是唯一入口，内部
  `const h_cart = @import("cart/api.zig").Mixin(ApiT)` … 再按原名 `pub const xxx = h_domain.xxx;`
  桥接 31 个 handler（`shop/api.zig` 的 `h_trade.xxx` 调用面不变）。order 的 13 个 handler 分 3 个切片：
  `api_customer.zig`（7 个 C 端 handler）、`api_admin.zig`（adminOrders / adminShip / adminStats /
  orderPickup）、`api_pay.zig`（orderPayParams / orderPayComplete）；`order/api.zig` 聚合三者。
- `model.zig`：42 个原名（8 schema + 9 Row/ListResult + 25 DTO/映射器）由 `trade/model.zig` 按子域
  re-export；schema 对象未动（`src/schema.zig` 的 shop graph / 19 schema 顺序不变）。
- `service.zig`：39 个 `*ShopService` 方法原名由 `trade/service.zig` re-export；子域 service 用
  `host = @import("../../service.zig")` 取 `ShopService`（同原来的懒解析循环），方法正文逐字搬运
  （仅内联 `@import` 相对路径 +1 层）。order 的 service 分 `service.zig`（下单 / 状态机 / 超时关单）与
  `query_service.zig`（订单 / 明细 / 汇总 / 概览 / 统计）。
- `persistence.zig`：`TradeStore` 定义不变（`allocator` / `client` 字段）；子域 persistence 提供
  `pub fn Ops(comptime Store: type) type` 方法片段（签名 `*TradeStore` → `*Store`），`TradeStore` 里
  `const cart_ops = @import("cart/persistence.zig").Ops(@This());` 并逐名
  `pub const upsertCart = cart_ops.upsertCart;` 桥接 53 个方法原名。原私有 helper `clearDefaultAddress`
  留在 address 的 Ops 内，调用点改同文件自由函数形式 `clearDefaultAddress(self, ...)`，未新增公开成员。
  order 的 persistence 分 `persistence.zig`（订单/明细读写）/ `state_persistence.zig`
  （状态翻转 / 过期扫单 / 库存回滚）/ `stats_persistence.zig` / `stock_persistence.zig` /
  `pickup_persistence.zig`（核销防暴力）。
- 依赖边不变：`scripts/check_module_deps.py` 115 条；`zig fmt --check src`、lint-size、lint-alloc 全过；
  单测 214/214。


## 49. src/apps/ 目录 + app→core 引用门面

10 个 builtin App 的 zmodu module 从 `src/modules/<slug>/` 搬到 `src/apps/<slug>/`（代码 + 描述符同目录），
core 模块仍住 `src/modules/`（22 个）。纯移动 + import 路径重构，零行为变更。

### 目录
- `src/apps/<slug>/`：原 `src/modules/<slug>/` 的全部文件（`module.zig` / `root.zig` / `api.zig` /
  `service.zig` / `model.zig` / `persistence.zig`；shop 仍保留 `{catalog,trade,marketing,content}/`）
  + `app.zig` = builtin App 描述符（原 `src/modules/apps/builtin/<slug>.zig`）。
- `src/apps/types.zig`（原 `src/modules/apps/builtin/types.zig`）：`BuiltinApp` / `BuiltinModule`。
- `src/apps_registry.zig`（原 `src/modules/app_platform/kernel/builtin.zig`）：`all` / `bySlug` / `byHostModule` + 不变量测试。
- 兼容：`src/modules/app_platform/kernel/builtin.zig` 保留为 thin forwarder（再导出 `BuiltinApp` / `BuiltinModule` /
  `all` / `bySlug` / `byHostModule`），`apps.builtin.*` 的旧引用面（service.zig / app_subscription.zig /
  nav_admin.zig / middleware_metrics.zig / tests）不用改。

### App → core 引用门面 `src/apps_core.zig`
App 代码不再写 `../modules/<name>/…` 深路径，改为门面命名空间：

```zig
const user_svc = @import("../core.zig").user.service;       // src/apps/<slug>/*.zig
const mw = @import("../../core.zig").middleware.auth;       // src/apps/shop/<domain>/*.zig
const db = @import("../core.zig").db;
```

门面导出：core 模块根 `user` / `audit` / `member` / `payment` / `message` / `task` /
`setting` / `module` / `account`；`db` / `schema`；`middleware.{auth,rate_limit,db_error}`；
`http.url_guard`；`services.wechat_log`。

- App → 兄弟 App 仍走相对路径（`../coupon/service.zig`；两边都在 src/apps 下，相对关系不变），
  App 自有模块 coupon / member_card / distribution **不进门面**。
- App 内部本地相对路径不变（`../model.zig` 等）。
- 顶级引用同步：`src/main.zig`、`src/schema.zig`、`src/services_wire.zig`、`src/tests/common.zig` 的
  `modules/<app>` → `apps/<app>`；`src/modules/app_bff/fan_*_api.zig` 的 `../<app>/` → `../../apps/<app>/`。

### 门禁脚本
- `scripts/check_module_deps.py`：扫两根 —— `src/modules` + `src/apps`（以 `module.zig` 认模块目录），
  并把 `@import("…core.zig").<namespace>` 记成对门面导出模块的依赖（namespace → 模块名 从 core.zig 的
  `pub const <ns> = @import("../modules/<mod>/root.zig");` 解析；`db`/`schema`/`middleware` 等非模块导出不算）。
  也兼容 `const core = @import("…core.zig"); core.<namespace>` 别名。结果：**32 个模块（22 core + 10 apps）、
  115 条真实依赖边**（与搬前一致）。
- `scripts/check_builtin_apps.py`：描述符 glob 改为 `src/apps/*/app.zig`（slug == 目录名）；
  route catalog 扫 `src/modules/*/api.zig` + `src/apps/*/api.zig` → 10 apps / 13 host_modules
  （literal=4, module_name=33）。
- `docs/NEW_APP.md` / `docs/ARCHITECTURE.md` 路径同步；新增 `src/apps/README.md` 说明目录与门面约定。

### 闸门
`zig build` · `zig build test --summary all` 214/214 · `zig fmt --check src` · lint-size / lint-deps /
lint-alloc / check_builtin_apps 全过。


## 50. App API 鉴权 / 审计辅助统一（src/apps/shared/api_auth.zig）

> 后续（2026-12-23）：共享辅助已扁平化迁移到 `src/apps_shared_auth.zig`（10 个 builtin App 改 import，`@import("../../apps_shared_auth.zig")`）；本节保留当时记录。

10 个 builtin App 的 `api.zig` 原先各自复制 `setAuditActor` / `requireAdmin` / `tenantScope`（shop 另有
`cOpenid`），现统一到 `src/apps/shared/api_auth.zig`（原 `src/apps/shop/shared/api_auth.zig` 提级）：

- 共享辅助是 comptime 泛型：`setAuditActor(ApiT, ctx, self)` / `requireAdmin(ApiT, ctx, self)` /
  `tenantScope(ApiT, ctx, self)` / `cOpenid(ApiT, ctx, self)`；只依赖 `self.user_svc` / `self.svc` /
  `self.default_tenant_id`。
- 各 App 的 `api.zig` 保留同名薄包裹 `fn`（shop 为 `pub fn`，仍由顶层 `ShopApi` 转发），
  `@import("../shared/api_auth.zig")` 后一行转发；调用点（`setAuditActor(ctx, self)` /
  `tenantScope(ctx, self)` / `requireAdmin(ctx, self)`）与原本地 fn 名全部不变。`shop/shared/` 目录删除。
- 语义逐字保持：`requireAdmin` 的 401「未登录或登录已过期」、403「需要管理员权限」、`tenantScope` 的
  `mw.authTenantIdOrDefault(ctx, self.default_tenant_id)` 都不变；用户行释放统一为
  `self.user_svc.store.allocator`（UserStore 的拥有者分配器，与 vote 原修正一致；其余 App 原来的
  `self.svc.allocator` 与它是同一个 init.gpa）。
- 闸门：`zig build`、`zig build test --summary all` 214/214、`zig fmt --check src`、lint-size / lint-deps /
  lint-alloc / check_builtin_apps 全过。
## 51. src/modules/app_runtime/api.zig 按资源组拆分

`src/modules/app_runtime/api.zig` 原来 1800 行（正好卡在 lint 上限）—— 把 `AppsApi` 的 47 个 handler / helper
按资源组搬到 `api_*.zig`（商业 handler 在 app_platform，api.zig / api_runtime.zig 在 app_runtime）（comptime `Mixin(ApiT)` 模式，与 shop 的 `<domain>/api.zig` 一致），
顶层 `api.zig` 只留宿主字段 / 构造注入 / `api_routes`（41 条，逐字未改）/ routes 拼接 / 同名转发别名。
纯重构，路由 / meta / 响应 / 逻辑零变更。

```
src/modules/app_platform/
  api_apps.zig     431  list / install / upgrade / register / detail / remove / setStatus
  api_market.zig   406  marketList / marketDetail / marketPublish / marketRate / marketUploadPackage /
                        marketInstall / marketStatus / marketRateDelete / marketRatingReply / marketRatingHidden
  api_modules.zig  103  listAppModules / setAppModule (+ AppModuleDto / AppModuleSetReq)
  api_plans.zig    192  listPlans / upsertPlan / subscribe / trial / cancel / subscription / receipts
  api_orders.zig   233  subscribeV3 / completeOrder / closeOrder / listOrders / orderDto / readPayConfig
  api_shared.zig    52  auditDo / tenantScope / slugOf / sendErr
src/modules/app_runtime/
  api.zig          172  AppsApi 宿主：字段 / api_routes(41) / routes / init / with* / 47 个转发别名
  api_runtime.zig  464  startSidecar / stopSidecar / runtime / getConfig / setConfig / isSecretSetting /
                        preflight / health / webview / webviewList / logs
                        (+ ConfigReq / ConfigDto / SettingDto / PreflightCheck / WebAppDto)
```

- 每个 `api_<group>.zig` 导出 `pub fn Mixin(comptime ApiT: type) type`：`const Self = ApiT;`，函数体从
  `api.zig` 逐字搬运（仅 `fn` → `pub fn`）。组内 `const tenantScope = ApiT.tenantScope;`（auditDo /
  slugOf / sendErr 同）4 个本地别名，原函数体里的裸名 helper 调用不变；`self.auditDo(...)` 仍走顶层
  `pub const auditDo` 转发别名。
- 小 DTO / 请求体 struct 随使用它的组走（`AppModuleDto` · `ConfigReq` · `PreflightCheck` · `SubscribeV3Req` ·
  `AppOrderDto` · `WebAppDto` 等）；`SECRET_MASK` 移到 `api_runtime.zig`；顶层新增 `pub const ServiceType = Service`
  供 `api_market.zig` 的 `Service.MarketQuery` 使用。
- 顶层 47 个同名转发别名齐备；`api_routes` / `routes`（bridge + outbox 拼接）逐字未改；`api_dto.zig` /
  `market_dto.zig` 未动。
- 闸门：`zig build`、`zig build test --summary all` 214/214、`zig fmt --check src`、lint-size / lint-deps /
  lint-alloc 全过。


## 52. 维护性收尾：gate 脚本分片 + 大测试文件按 concern 拆

- `scripts/check_app_platform.sh`：1994 行 → **124 行入口** + `scripts/gate/01…18_*.sh` 共 18 片（按原顺序 `source` 进同一个 shell，
  共享 PORT/TMP/BASE/code()/ok()/bad() 等全局）；尾部 shutdown leak gate 仍在入口。`scripts/gate/README.md` 是地图。
  跑完输出与拆分前一致（274 PASS / APP PLATFORM OK，只有 pid/order_no 这类动态值不同）。
- 测试拆文件（纯搬，214/214 不变）：
  - apps_test 1567 → apps_lifecycle_test(305) · apps_manifest_test(236) · apps_bridge_test(256) · apps_events_test(801)
  - shop_ops_test 992 → shop_outlet_test · shop_payment_test · shop_order_ops_test · shop_engagement_test
  - marketing_test 739 → marketing_points_test · marketing_campaign_test · marketing_growth_test
  - `src/tests.zig` 的 import 列表同步更新。
- docs 归档：`31–`32、`37–`39（apps/shop sidecar 时代）→ `docs/archive/APP_PLATFORM_shop_sidecar.md`（正文留指针）。
- 仍未做（下一步可选）：`main.zig` 的 wiring 拆分、`scripts/new_app.py` 脚手架。（原 `src/modules/apps` 的 platform/runtime 拆分已完成，见 §55）


## 53. src/modules/app_runtime/bridge.zig 按关注点拆分

`src/modules/app_runtime/bridge.zig` 原来 1220 行（G2 App Bridge）—— 按关注点拆到同目录 6 个 `bridge_*.zig`，
`bridge.zig` 只留 `Bridge(Self)` 宿主结构 / routes / discovery / dispatch + 全部原公开名的同名 re-export。
纯重构：路由 / meta / 鉴权（HMAC 四头 + 安装 token）/ manifest 白名单 / 响应 / 语义零变更。

```
src/modules/app_runtime/
  bridge.zig            294  Bridge(Self) 宿主：routes(3) / discovery / dispatch + re-export 全部公开名
  bridge_auth.zig       133  mac / signHex / verifySignature / install token（build/parse/verify/bearer）/
                             timestampFresh / hasCapability / MAX_SKEW_SECONDS
  bridge_types.zig      353  Wallet/Coupon/MemberCard/Distributor 视图 + reader + setter/全局注入（访问器）/
                             PageQuery / cursor / parseNonNegativeId / isValidOpenid /
                             isAllowedTaskName / isSecretSettingKey / parseIdempotencyKey / MAX_* 常量
  bridge_caps_read.zig  324  Mixin(Self)：setting.get / user.get / member.fan / payment.wallet /
                             coupon.userlist / member_card.view / distribution.get
  bridge_caps_write.zig 181  Mixin(Self)：audit.log / task.enqueue / member.fan.login
                             (+ finishWrite / AuditLogReq / TaskEnqueueReq / FanLoginReq)
  bridge_batch.zig      140  Mixin(Self)：bridge.batch / runBatchCall (+ BatchCall / BatchReq / BatchResult)
  bridge_shared.zig       8  reject（统一错误信封）
```

- handler 组用 comptime `Mixin(comptime SelfT: type)`（`const Self = SelfT;`）与 `api_*.zig` 同款；
  `bridge.zig` 以 `const auditLog = h_write.auditLog;` 等把 11 个 handler 同名额混入 dispatch，switch 序号
  / 路由 / meta 未改。handler 正文逐字搬运（仅 `fn` → `pub fn`）。
- 原进程级全局（`g_task_svc` / `g_user_svc` / `g_fan_store` / `g_fan_login_security` / 4 个 reader）留
  `bridge_types.zig` 私有，新增 `taskService()` / `userService()` / `fanStore()` / `fanLoginIssuer()` /
  `walletReader()` 等访问器给 mixin 取用；setter 名与语义不变。`reject` 移到 `bridge_shared.zig`。
- `bridge.zig` 对拆分前 44 个顶层公开符号同名 `pub const` re-export（不含 `Bridge` 本身；`MAX_*` / helper /
  view / reader / setter / `InstallToken` / `PageQuery`）；`api.zig` / `main.zig` / `bridge_contract` / 测试的
  import 不变。
- 闸门：`zig build`、`zig build test --summary all` 214/214、`zig fmt --check src`、lint-size / lint-deps /
  lint-alloc 全过。
## 54. apps persistence.zig 按 concern 拆分（Ops(Store) 方法组）

`src/modules/app_platform/kernel/persistence.zig` 1310 行 → 112 行 `AppsStore` 宿主 + 7 个同目录文件。每个
`persistence_<group>.zig` 导出 `pub fn Ops(comptime Store: type) type` 方法组（与 shop/trade 的 Ops
模式一致）：方法里 `self: *Store`，方法体逐字搬运；宿主用 `const <group>_ops = @import(...).Ops(@This());`
+ 56 条同名 `pub const getApp = apps_ops.getApp;` 桥接，public 方法名与签名不变。

```
src/modules/app_platform/
  persistence.zig              112  AppsStore 宿主：allocator/client + init + 桥接别名 + 行类型 re-export
  persistence_rows.zig         209  行类型 / MarketItemInput（AppRow…MarketRatingRow）+ AppPage + IdempotencyRow
  persistence_apps.zig         258  getApp/getAppOn/upsertApp/setAppStatus/setInstallState/isMigrationApplied/
                                    recordMigration/execRaw/deleteApp/purgeAppData/listApps/listAppsPaged
  persistence_plans.zig        270  套餐 / 订阅 / 凭证（getPlan*、upsertPlan、setPlanModules、listPlans、
                                    getSubscription*、upsertSubscription*、insertReceipt*、listReceipts）
  persistence_config.zig       169  租户级 config（listConfigs/setConfig）+ module 启停状态
                                    （getModuleState/isModuleEnabled/setModuleState/deleteModuleState*）
  persistence_orders.zig       138  App 订阅订单（createAppOrder、getAppOrderByNo*、markAppOrderPaid*、
                                    closeAppOrder、listAppOrders）
  persistence_market.zig       271  市场条目 / 评分（listMarketItems、getMarketItem、upsertMarketItem、
                                    bumpMarketInstalls、addMarketRatingSum、市场评分 CRUD / 回复 / 隐藏）
  persistence_idempotency.zig   45  Bridge Idempotency-Key 行缓存（getIdempotency / putIdempotency）
```

- 行类型 / `MarketItemInput` 移到 `persistence_rows.zig`；`persistence.zig` 顶层 re-export 同名类型，
  `AppsStore.AppPage` / `AppsStore.IdempotencyRow` 仍以原名挂在 `AppsStore` 上。
- 私有 helper（`dupApp` / `dupPlan` / `dupSubscription` / `dupReceipt` / `dupConfig` / `dupOrder` /
  `dupMarketItem`）留在各方法组内，组内改裸名调用 `dupX(self, e)`；跨方法调用（`upsertPlan` → `getPlan`、
  `upsertSubscription` → `upsertSubscriptionOn`…）仍走 `self.xxx` → `AppsStore` 桥接。
- 零行为变更：方法体逐字搬运（仅 `*AppsStore` → `*Store`、helper 调用形式），SQL / 错误传播不变（token
  级比对搬前搬后一致）。event outbox 的 SQL 本来就在 `event_hub.zig`，不在 persistence.zig；本目录只有
  `persistence_idempotency.zig` 承接 `AppBridgeIdempotency` 行缓存。
- 闸门：`zig build`、`zig build test --summary all` 214/214、`zig fmt --check src`、
  check_file_size / check_module_deps / check_alloc_owner 全过。

## 55. src/modules/apps → app_platform + app_runtime 模块级拆分

`src/modules/apps` 原来是单个 zmodu module（`module.zig` 的 `info.name = "apps"`），把商业平台层与
sidecar 运行时层混在一起。现拆成两个 zmodu module（各一个 `module.zig` + `root.zig`），`main.zig` 的
module 列表两者都注册。纯重构：HTTP 路由 / meta / handler / 响应 / SQL 零变更。

| 边界 | 模块 | 文件 |
|---|---|---|
| 商业平台层：App 注册表 / 套餐 / 订阅 / 凭证 / 市场 / App module 状态 / builtin App 注册表 / 安装升级包 / manifest / HostEvent 总线 | `app_platform` | `model.zig` `manifest.zig` `package.zig` `installer.zig` `builtin.zig` `persistence*.zig` `service.zig` `event_hub.zig` `api_dto.zig` `market_dto.zig` `api_{apps,market,modules,orders,plans,shared}.zig` |
| sidecar 运行时：进程托管 / G2 bridge 网关 / bridge 契约 / outbox 管理 API / runtime API / 复合路由宿主 | `app_runtime` | `supervisor.zig` `bridge*.zig` `bridge_contract.zig` `outbox_api.zig` `api_runtime.zig` `api.zig` |

**依赖方向（DAG，单向）：`app_runtime → app_platform`**。runtime 用 `@import("../app_platform/…")`
读 manifest / service / event_hub / api_dto；app_platform 不 import app_runtime（`api_apps` / `api_market`
只经 `self.supervisor` 字段访问注入的 supervisor 指针，宿主类型由 comptime `Mixin(Self)` 传入）。
`event_hub.zig` 留在 app_platform：它定义 `HostEvent`，被 service（商业层）与 outbox_api（runtime，
`@import("../app_platform/kernel/event_hub.zig")`）共用，outbox 行 SQL 也仍在 platform 的 persistence。
`module.zig` 的 `.dependencies`：

- `app_platform` → `audit` `payment` `permission` `setting` `task`
- `app_runtime` → `app_platform` `audit` `member` `payment` `permission` `setting` `task` `user`
- `module` 的 `apps` → `app_platform`（它只 import `../app_platform/kernel/service.zig`）。
- `scripts/check_module_deps.py`：**33 个模块（23 core + 10 apps）/ 118 条真实依赖边**（拆分前 32 / 115：+1 模块 +6 边；后去掉 app_platform 未使用的 `setting` 虚边 → 120；2026-12-23 deadcode 清理后去掉 `app_platform.audit`、`shop.task` 两条无直接 import 的声明 → 118）。

**路由挂载变更**：`AppsApi` 宿主（字段 / 41 条 `api_routes` / routes 拼接 / 47 个 handler 同名单别名）
随 `api.zig` 落在 `app_runtime`，以 comptime 混入 app_platform 的 `api_*.zig` 商业 handler mixin：
`api_shared` / `api_apps` / `api_market` / `api_modules` / `api_plans` / `api_orders` 走
`@import("../app_platform/…")`，`api_runtime` 仍在同目录。
`routes = api_routes ++ bridge.Bridge(Self).routes ++ outbox_api.OutboxApi(Self).routes` 不变；`main.zig` 的
挂载点仍是 `v1_scope.mount(app_runtime.api.AppsApi(@TypeOf(apps_svc)), &apps_api)`（只改 import 别名）。
`module_name = "apps"`、HTTP 路径 `/api/v1/apps…`、权限码 `apps:read` / `apps:write`、scheduled job 名
（`apps.supervisor` / `apps.event_outbox` / `apps.event_outbox_prune`）**全部不变**。

- barrel：`app_platform/root.zig` 导出商业命名空间（model / builtin / manifest / package / installer /
  persistence / service / event_hub / api_dto / market_dto / module）；`app_runtime/root.zig` 导出 api /
  api_runtime / bridge / bridge_contract / supervisor / outbox_api / module。
- 外部 import 更新：`main.zig`（`app_platform.*` + `app_runtime.*` 两个 `@import`，~32 处引用）、
  `middleware/{app_proxy,app_subscription,metrics}.zig`、`nav_admin.zig`、`schema.zig`、
  `src/tests/common.zig`（原 `apps` 导出指向 app_platform，新增 `app_runtime` 导出）与 `src/tests/*`
  （`apps_bridge_test.zig` 用 `app_runtime.bridge*`）。`src/apps/**` 未改。
- §1–§54 中残留的 `src/modules/apps/...` 旧路径是拆分前记录，按上表映射；§51 / §53 / §54 的目录块已改名。
- 闸门：`zig build`、`zig build test --summary all` 214/214、`zig fmt --check src`、check_file_size /
  check_module_deps / check_alloc_owner / check_builtin_apps 全过；`check_app_platform.sh` 仍 274 PASS。
## 56. scripts/new_app.py：builtin App 脚手架（草稿模式 + --wire 自动接线）

`scripts/new_app.py`（Python3 标准库，argparse）把 NEW_APP.md 的 checklist 变成可复制的骨架：

```bash
python3 scripts/new_app.py <slug> "<显示名>" [--title ...] [--description ...] [--version ...] [--dry-run]
python3 scripts/new_app.py <slug> "<显示名>" --force   # 只覆盖仍带 .scaffold 的草稿
python3 scripts/new_app.py --selftest
```

`--wire`：生成后自动接线（registry.zig / schema.zig / main.zig / wiring_services.zig / wiring_http.zig / permission/catalog/catalog.zig）并删 `.scaffold`；任一 anchor 不匹配 → 不改任何宿主文件（退出码 3）。`--dry-run --wire` 只校验 anchor。

生成 `src/apps/<slug>/` 7 个文件 + `.scaffold` 草稿标记：

- `app.zig`：`BuiltinApp` 描述符 —— 1 个 module（`name` / `host_module` = `<slug>`，`title` = name）。
- `module.zig`：zmodu `Module.info`（`name = <slug>`；`dependencies = &.{ "audit", "user" }`，
  与 `api.zig` 经 `src/apps_core.zig` 门面的 `user` / `audit` import 对齐，`check_module_deps.py` 通过）。
- `root.zig`：barrel。
- `model.zig`：zent schema `<Pascal>Record`（tenant_id/account_id/title + TimeMixin）。
- `persistence.zig`：`<Pascal>Store`（list / create，按 checkin 的 zent 写法）。
- `service.zig`：`<Pascal>Service`（list / create，错误经 core.db.toServiceError）。
- `api.zig`：`<Pascal>Api(comptime Service: type, comptime UserService: type)`（同 checkin/vote 的 Api 形状）：
  `module_name = "<slug>"`、2 条 route `GET/POST <slug>/items`、`permission = "<slug>:read|write"`、
  `setAuditActor` 走 shared/api_auth。

校验：slug `^[a-z][a-z0-9_]{0,31}$`（另拒 `__` / 尾部 `_`）；保留名 `module` / `apps` / `core` / `registry` /
`types` / `shared`；已存在目录、已被任何 `app.zig` 描述符或 registry.zig 引用的 slug、与 `src/modules/<slug>`
撞名都拒绝。`--dry-run` 只校验+打印不落盘；`--force` 仅允许覆盖带 `.scaffold` 的草稿。失败退出码 2。

**草稿模式（不自动接线）**：生成不改 registry.zig / main.zig / schema.zig / permission / nav，而是在目录里
写 `.scaffold` 标记。`scripts/check_builtin_apps.py` 认这个标记：带标记的目录视为 draft，跳过
builtin 不变量与 10 个计数（OK 行会列出 drafts skipped）。所以刚生成完 `zig build test`、fmt、lint 仍全绿。
脚本最后打印 8 步 checklist：registry.zig imports + all（并同步 registry 测试与 check_builtin_apps.py 的
10→11 计数）、schema.zig graph/types、main.zig StoreEnv + store/service + module 列表 + API mount、
permission catalog read/write、可选 nav、scripts/gate 块（订阅 gate 由 byHostModule 自动生效）、docs/CHANGELOG。
接线完后 `rm src/apps/<slug>/.scaffold`，该目录才重新进入不变量检查。

`check_builtin_apps.py` 同时补：每个 `src/apps/*/`（`shared/` 除外）必须有 app.zig + module.zig。

自测：`python3 scripts/new_app.py --selftest` 在 tempfile 里建假仓库，断言生成的 8 个文件 / 关键内容、
不写 registry/schema/main、dry-run 不落盘、非法与保留 slug、重名、--force 仅限草稿、module 撞名、
registry 占用，以及（PATH 有 zig 时）`zig fmt --check` 生成文件。不污染仓库。
CI 在 check_builtin_apps 之后也跑 `python3 scripts/new_app.py --selftest`（.github/workflows/ci.yml）。

验证：`python3 scripts/new_app.py --selftest`；`zig build`；`zig build test --summary all` 214/214；
`zig fmt --check src`；lint-size / lint-deps / lint-alloc / check_builtin_apps 全过。
另把生成的 `smoke_app` 在临时接线（registry/schema/main/permission + 计数 11）下跑过 `zig build`，
确认骨架接线后可编译；验证后不计入本轮 diff。

## 57. main.zig wiring 拆分（src/wiring/）

> 后续（2026-12-23）：wiring 已扁平化到 composition root：`src/wiring_services.zig` / `wiring_scheduled.zig` / `wiring_http.zig` / `wiring_static.zig`；下表行数与旧目录名为当时记录。

`src/main.zig` 1430 → 378 行：`mainBody` 里成片的装配块按关注点搬到 `src/wiring/` 四个文件，
`main.zig` 现在是 composition root（预检 → `StoreEnv` → `wiring_services.State` → ZigModu 模块
生命周期 → host event bus → `wiring_scheduled.State` → dispatcher → Redis → `wiring_http.State` →
SIGINT/SIGTERM 主循环 + 优雅关闭）。

| 新文件 | 行数 | 内容 |
|---|---:|---|
| `src/wiring_services.zig` | 408 | `State`（~80 个 store/service）+ `init`（Domain services 块原顺序：`setModuleStateOps`、payment `extra_order_hook`、`order_paid_bus` heap bus、WeChat `ReceiverCtx`、`services.WireServices`）+ `deinit`（原 defer 逆序） |
| `src/wiring_scheduled.zig` | 185 | `CleanupCtx` / `AppsSupervisorCtx` / `EventOutboxCtx`、6 个 job 回调、`State.jobs: [6]scheduled.ScheduledJob`（名称 / 间隔 / `lock_ttl_seconds` / 数组顺序不变） |
| `src/wiring_http.zig` | 665 | 限流 registry/limiter、全部 `*Api` state、`Server`、全局中间件链（同序）、`Router` scope 与全部 mount（同序）、OpenAPI/docs/health/metrics/pay-notify、`fan_econ_rules`、`parseCorsOrigins` |
| `src/wiring_static.zig` | 172 | `StaticCtx` / `uploads_dir`、`staticContentType` / `serveStaticFile` / `staticMiddleware` / `uploadsStaticMiddleware`、`install`（仅 `cfg.static_dir` 非空时注册） |

- **生命周期**：`wiring_services.State` / `wiring_http.State` / `wiring_scheduled.State` 都是 `main()` 的栈上值，
  `init` 用 `*State` 原地填字段（不可按值拷贝：mounted `*Api` state、middleware 持有的 `&slot`、
  `Router.app_state`、`ReceiverCtx` 与 scheduled `ctx` 都是这些字段的地址）。
  `defer svc_state.deinit(allocator)` / `defer http_state.deinit(allocator)` 在各自 init 之后注册，
  LIFO 顺序与拆分前的全部 defer 逐项一致：server_handle join → `http_state.deinit`（slot → router →
  app_proxy cache → tracing → access_log → origins → server → fan/apps/shop registry → wx → auth）
  → redis → dispatcher → app.stop → app.deinit → `svc_state.deinit`（ai_svc → token_cache deinit/destroy
  → apps_supervisor → apps_host_base → cache → mailer → jwt_ring）→ store_env.deinit。
  `services.init` / `http.init` 内原来的 `defer` 改为 `errdefer`（只有错误路径触发，LIFO 与原先相同）。
- **顺序不变量**：ZigModu 模块列表顺序不变；HTTP 中间件链顺序（panic → tracing → real_ip → request_log →
  metrics → security_headers → envelope → db_error → request_budget → access_log → cors → license →
  appPublicJwtBypass → permissionGate → tokenVersionGuard → builtinSubscriptionGate → moduleGate → appProxy），
  `v1_scope` / `auth_limited` / `fan_limited` / `shop_limited` / `wx_scope` 的 mount 顺序，scheduled job 名称 /
  间隔，日志文本，静态托管注册顺序，均与拆分前逐条一致。
- **shop**：原 HTTP block 中段的 `shop_store` / `shop_svc` 构造并入 `wiring_services.State`（提前到
  `WireServices` 之后初始化）；字段布线、`OrderPaidBus` 订阅与 heap bus 逐句搬运，停机时 main 仍按原样
  释放 `order_paid_bus`。
- **fan 阈值表** `fan_econ_rules` 与 `parseCorsOrigins` 移入 `wiring_http.zig`。

验证：`zig build`；`zig build test --summary all` 214/214；`zig fmt --check src`；lint-size / lint-deps /
lint-alloc / check_builtin_apps 全过；`scripts/check_app_platform.sh` 274 PASS。



## 58. 项目 skill：`zweq-new-app`（`.agents/skills/zweq-new-app/SKILL.md`）

给以后新 App 开发用的 DeepSeek Harness 项目 skill：放在 `.agents/skills/<name>/SKILL.md`，
DSH 的 local skill provider 扫描 `<projectRoot>/.agents/skills`（rank 200；`.dsh/skills` rank 100 也可）。
frontmatter 要 `name` + `description`（description 里不能有未加引号的 `: `，会被当 YAML 语法错而加载不到）。

SKILL.md 内容：`scripts/new_app.py` 脚手架 → 填 model/service/persistence/api → 8 步接线
（registry / schema / main.zig + wiring / permission / nav / gate / docs / 去 .scaffold）→ 验证命令 → 坑（host_module、deps、file-size、gate 端口等）。
`docs/NEW_APP.md` 的“步骤”顶部有 Agent 提示指向它。已在 DSH skill 目录里确认可加载（`zweq-new-app`）。
