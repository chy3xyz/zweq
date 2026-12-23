<div align="center">

# zweq

### 一个 Zig 二进制文件，跑起整套微信运营平台。

公众号 · 小程序 · 粉丝 · 关键词回复 · 素材 · 微信支付 v3 · 电商 · 营销 App · AI 助手

**7.5 MB 单文件可执行。不用 PHP，运行时不用 Node，不用配 Web 服务器。**

[![CI](https://img.shields.io/github/actions/workflow/status/chy3xyz/zweq/ci.yml?branch=main&label=CI)](https://github.com/chy3xyz/zweq/actions/workflows/ci.yml)
[![GitHub stars](https://img.shields.io/github/stars/chy3xyz/zweq?style=social)](https://github.com/chy3xyz/zweq/stargazers)
[![License](https://img.shields.io/github/license/chy3xyz/zweq)](LICENSE)
[![Zig](https://img.shields.io/badge/Zig-0.17.1-orange?logo=zig&logoColor=white)](https://ziglang.org)

[English](README.md) · **简体中文**

[快速开始](#快速开始) · [功能](#里面有什么) · [架构](#架构) · [性能](#性能) · [文档](#文档)

</div>

---

zweq 是一个用 Zig 写的生产级 **多租户微信运营平台**。它用**一个静态编译的二进制**替代了
经典 Nginx + PHP-FPM + MySQL（WE ENGINE / 微擎 式）的整套方案，同时提供 JSON API、
SolidJS 管理后台、微信回调接口和一个持久化的后台任务队列。

## 为什么选择 zweq

- 🪶 **一个二进制，整套技术栈。** Zig 服务器同时提供编译好的 SolidJS 管理后台、API 与
  微信回调，一个 7.5 MB 可执行文件 —— 不用 PHP-FPM、不用 Node 运行时、不用配 Web 服务。
- 💬 **端到端的微信原生。** 回调签名校验 + AES 安全模式、粉丝同步、关键词规则、素材、
  公众号/小程序管理、微信支付 **v3 JSAPI**（请求签名 + 平台证书验签）都是一等公民。
- 🧬 **Schema 即代码。** 80+ 张表用 Zig 声明，启动自动迁移 —— 开发用 SQLite，生产用
  PostgreSQL，一个环境变量切换。
- 🏢 **天生多租户。** 物理 `app_id` 行隔离、JWT `aud` 中的租户、RBAC、按账号的模块
  绑定 —— 从第一天就是为 SaaS 设计。
- 🧩 **内置 App 平台。** 10 个内置 App（shop、coupon、member_card、seckill、lucky_draw、
  checkin、vote、points、distribution、material），以及运行时 App 层：manifest、套餐、
  订阅、反向代理、bridge、outbox。
- 🤖 **AI 原生运营。** 关键词未命中 → LLM 自动回复；provider 密钥静态加密；带人工审批的
  agent 对话；配额与运行审计。
- ⚡ **快且省。** 一台 18 核机器 ~9,000 rps，RSS 18–52 MB（SQLite 或 PostgreSQL 都行）。
  见 [性能](#性能)。
- 🛡️ **默认安全。** 密码/JWT 凭证版本、审计日志、限流、SSRF 校验、密钥打码、
  `/metrics` IP 白名单、生产环境 fail-closed 配置。

> 和 WE ENGINE / 微擎一样的「多站点微信运营」模型 —— 但不用伺候 PHP 那套栈。

## 里面有什么

### 微信运营
- **账号管理** —— 公众号 / 小程序 CRUD，密钥打码，按账号的微信配置
  （`appid` / `token` / `encoding_aes_key`）与验证状态
- **回调引擎** —— `GET/POST /wx/{token}` 签名校验、`echostr` 握手、明文 / AES 消息解析、
  关注/取关粉丝同步、关键词匹配 → 被动文本 / 图文回复（含 AES 安全模式回复）
- **关键词规则**、**粉丝管理**、**素材**（图文、图片/语音/视频，带微信 `media_id`）、
  可审计的**消息日志**

### 电商与支付
- **钱包** —— 用户余额，带流水的余额变更
- **充值** —— 微信支付 v3 JSAPI 统一下单，真实 `signer` 请求头；验签回调幂等入账
- **提现** —— 申请 / 审核流程，微信支付 v3 商户转账
- **商城** —— 分类、购物车、地址、订单、退款、评论、收藏、核销、余额套餐、拼团、邀请有礼
- **营销 App** —— coupon、member_card、seckill、lucky_draw、checkin、vote、points、
  distribution、material
- 在站点设置里配（`mchid` / `appid` / `serial_no` / `private_key` / `notify_url`）；
  缺配置 fail-closed，开发可用 mock

### 多租户与管理
- 物理 `app_id` 行隔离、租户感知 JWT、平台管理员的跨租户筛选
- **RBAC**（角色 / 权限 / 用户角色）、**站点设置**、**模块注册表**、
  **云市场**（授权码 + 套餐包分发）
- 同一个二进制提供的 SolidJS 管理后台

### 平台底座
- 认证：注册 / 登录 / 邮箱验证 / 忘记密码，PBKDF2-HMAC-SHA256（10 万次），登录限流
- 持久化后台任务队列：重试 / 退避、多 worker dispatcher
- 文件上传、通知、邮件模板、审计日志（带保留期）
- 健康探针、Prometheus `/metrics`、`x-trace-id` 追踪（OTLP）、优雅停机

### AI 助手
- OpenAI 兼容的 provider，API key 静态加密
- 带历史的 agent 对话，写操作走人工审批队列
- 关键词规则未命中时回落 LLM 自动回复（`wechat_ai_auto_reply=1`）
- 运行审计、Prometheus agent 指标、每用户 24h 滚动配额

### App 平台（热插拔）
- 注册 App（slug / base_url / manifest）→ 套餐 → 订阅（试用 · 记账订阅 · 微信支付 v3
  JSAPI）→ 经 `ANY /api/v1/apps/{slug}/x/{rest}` 反向代理调用（未订阅 402，套餐不含该
  模块 403）
- manifest 声明 `menus`（侧边栏，按订阅 + 权限过滤）、`settings`（密钥打码）、
  `events`（订阅 / 订单事件 → 持久 outbox）
- 管理页 `/apps`：注册 · 套餐 · 订阅 · 配置 · 运行时（启动 / 停止 / 健康）· 日志；
  本地 sidecar 要 `ZWEQ_APPS_ALLOW_PRIVATE_BASE_URL=true`
- 详见 [docs/APP_PLATFORM.md](docs/APP_PLATFORM.md)

### 技术栈

| 层 | 技术 |
| --- | --- |
| 后端 | [Zig](https://ziglang.org) 0.17.1 · [zmodu](https://github.com/chy3xyz/zmodu)（HTTP、安全、任务队列）· [zent](https://github.com/chy3xyz/zent)（ORM、schema 即代码、迁移） |
| 微信 SDK | [zwechat](https://github.com/chy3xyz/zwechat)（回调、AES、支付 v2/v3） |
| 前端 | [SolidJS](https://www.solidjs.com) · TypeScript · [Rsbuild](https://rsbuild.dev) · Tailwind CSS 4 · DaisyUI |
| 数据库 | SQLite（默认）↔ PostgreSQL（一个环境变量） |

## 架构

```mermaid
flowchart TB
  admin["管理后台 (SolidJS SPA)"] -->|"/api/v1 JSON"| api
  wx["微信 / 小程序"] -->|"/wx/{token} · Pay v3 notify"| api
  subgraph zweq["zweq — 一个 Zig 二进制"]
    api["HTTP server + 中间件 — JWT · RBAC · 订阅闸门 · 模块闸门 · 限流"]
    api --> m["module APIs"]
    m --> s["services"]
    s --> p["zent persistence · schema 即代码"]
    t["task dispatcher — 持久队列"]
    ai["AI assistant"]
  end
  p --> db[("SQLite（开发）· PostgreSQL（生产）")]
```

每个域都是同一套结构 —— `model`（schema）→ `persistence`（查询）→ `service`（业务）
→ `api`（HTTP 处理）→ `module`（生命周期与依赖）。平台模块在 `src/modules/`，10 个
内置 App 在 `src/apps/`。深入阅读：[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

## 快速开始

### 方案 A —— Docker Compose（推荐）

拉起 PostgreSQL 上的主应用、Postgres 以及独立的 zweq-cloud 服务（授权 / App 市场）。

```bash
git clone https://github.com/chy3xyz/zweq.git && cd zweq

cat > .env <<EOF
ZWEQ_JWT_SECRET=$(openssl rand -hex 32)
ZWEQ_CORS_ORIGINS=http://localhost:8000
ZWEQ_CLOUD_ADMIN_TOKEN=$(openssl rand -hex 16)
EOF

docker compose up -d --build
docker compose exec zweq zweq-admin create-admin --email admin@example.com --password 'change-me-now' --name Boss
```

打开 <http://localhost:8000> 登录。

### 方案 B —— 从源码跑

要求：[Zig 0.17.1](https://ziglang.org/download/) 和 Node.js 20+（只给前端用）。
SQLite 已链接进来 —— 开发不需要装数据库。

```bash
zig build
zig-out/bin/zweq-admin create-admin --email admin@example.com --password 'change-me-now' --name Boss
zig build run           # http://localhost:8000，本地 zweq.db（SQLite）

# 管理后台：把 SPA 构建进 web/dist，
cd web && npm install && npm run build
# 或起 dev server：npm run dev → http://localhost:3001（代理 /api 到 :8000）
```

## 性能

一台 18 核 Mac、ReleaseSmall 构建、localhost、`scripts/load_test.py --procs 4` 实测 ——
`GET /api/v1/users`（鉴权 + 一次 DB 读），SQLite / PostgreSQL 18：

| 并发 | SQLite rps (p99) | PostgreSQL rps (p99) |
| ---: | ---: | ---: |
| 8 | **9,247** (2.71 ms) | **8,051–8,883** (1.51–1.92 ms) |
| 32 | 8,378–8,710 (15–20 ms) | 8,055–8,461 (20 ms) |
| 128 | 8,383–8,766 (68–232 ms) | — |

- **~500 rps/核**，**空载 18 MB RSS / 8k rps 时 37–52 MB**
- `/health/live` 也 ~8.9k rps → 瓶颈是 Python 压测器，不是 DB
- 请求级 DB lease：**每请求 ~1 次池借出**（原来 ~5）
- 100k DAU 容量、云成本、Zig vs PHP / Java 对比：[docs/CAPACITY.md](docs/CAPACITY.md)

复现：

```bash
zig build -Doptimize=ReleaseSmall --prefix /tmp/zweq-rel
python3 scripts/load_test.py --stages 8:10,32:10 --procs 4
```

## 文档

| 文档 | 回答什么 |
| --- | --- |
| [ARCHITECTURE.md](docs/ARCHITECTURE.md) | 模块布局、边界、决策 |
| [APP_PLATFORM.md](docs/APP_PLATFORM.md) | App 平台：描述符、套餐、订阅闸门、bridge |
| [CAPACITY.md](docs/CAPACITY.md) | 100k DAU 容量、阿里云成本、Zig vs PHP/Java |
| [LOAD_BASELINE.md](docs/LOAD_BASELINE.md) | 吞吐/延迟基线、混沌门禁 |
| [OBSERVABILITY.md](docs/OBSERVABILITY.md) | 指标、追踪、最小告警集 |
| [TESTING.md](docs/TESTING.md) | 闸门矩阵与怎么跑 |
| [START_NEW_PROJECT.md](docs/START_NEW_PROJECT.md) | fork 清单：改名、裁 App、生产环境、部署 |
| [TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | 常见坑（构建、DB、测试、新 App 接线） |
| [MODULITH.md](docs/MODULITH.md) | 模块 → 子域边界：zmodu 原生 `Module.domains`、公开面、owns、verify |
| [CONFIGURATION.md](docs/CONFIGURATION.md) | 全部环境变量 |
| [NEW_APP.md](docs/NEW_APP.md) | 新增内置 App（或用 `scripts/new_app.py`） |
| [multi-instance.md](docs/multi-instance.md) | 横向扩展：什么是共享的、什么是每进程的 |
| [backup.md](docs/backup.md) | 备份 / 恢复 |

## 测试

```bash
zig build test                          # 220 个单测/集成测试，内存 SQLite
./scripts/run_e2e.sh                    # 真进程 + 真库，管理端 & C 端套件 + 泄漏门禁
createdb zweq_e2e && \
  ZWEQ_E2E_PG_CONNINFO="host=127.0.0.1 port=5432 dbname=zweq_e2e" ./scripts/run_e2e.sh
cd web && npm run typecheck && npm run test -- --run && npm run build
```

另有：`scripts/check_app_platform.sh`（274 条断言的 App 平台闸门）、
`scripts/chaos_test.py --mode pool|pg`（故障注入）、`python3 scripts/new_app.py --selftest`。
每道闸门抓什么见 [docs/TESTING.md](docs/TESTING.md)。

## 部署

- **单产物** —— 构建好 SPA，带上 Zig 二进制；UI、API、回调都走一个端口。TLS 由反向代理
  （Nginx / Caddy / LB）终止。
- **PostgreSQL** —— 设 `ZWEQ_DB_DRIVER=postgres` + `ZWEQ_PG_CONNINFO`；schema 启动自动
  迁移。仓库自带 `Dockerfile` 与 `docker-compose.yml`。
- **密钥** —— 务必覆盖 `ZWEQ_JWT_SECRET`；存 AI provider 密钥前先设 `ZWEQ_AI_KEY_SECRET`。
  生产（postgres 或 `ZWEQ_ENV=production`）没显式 `ZWEQ_JWT_SECRET` 和 `ZWEQ_CORS_ORIGINS`
  会拒绝启动。
- **微信支付** —— 在站点设置里填 v3 凭证；`prepay` 就变为真实 JSAPI，
  `POST /api/v1/pay/v3/notify` 处理验签回调。
- **横向扩展** —— 无状态实例 + 共享 DB；分布式限流要开 Redis —— 见
  [docs/multi-instance.md](docs/multi-instance.md)。

## 配置

所有设置都是 `ZWEQ_` 前缀的环境变量。最常用的几个：

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `ZWEQ_HTTP_PORT` | `8000` | HTTP 监听端口 |
| `ZWEQ_DB_DRIVER` | `sqlite` | `sqlite` 或 `postgres` |
| `ZWEQ_SQLITE_PATH` | `zweq.db` | SQLite 文件路径 |
| `ZWEQ_PG_CONNINFO` | localhost:5432 | PostgreSQL 连接串 |
| `ZWEQ_JWT_SECRET` | 开发默认 | JWT HMAC 密钥（生产必须覆盖） |
| `ZWEQ_CORS_ORIGINS` | `*` | 逗号分隔的允许来源（`*` 仅开发用） |
| `ZWEQ_STATIC_DIR` | `web/dist` | 二进制提供的 SPA 静态目录 |
| `ZWEQ_REDIS_ENABLE` | `false` | 多实例分布式限流 |
| `ZWEQ_AI_KEY_SECRET` | —— | 加密已存 AI provider 密钥的主密钥 |
| `ZWEQ_METRICS_ALLOW_IPS` | —— | `/metrics` IP 白名单（空 = 全部） |

完整列表（含 zent 池参数、OTLP 追踪）：[docs/CONFIGURATION.md](docs/CONFIGURATION.md)。

## 参与贡献

欢迎贡献 —— bug 报告、文档、测试、新 App。先读 [CONTRIBUTING.md](CONTRIBUTING.md)，
然后开 issue 或 PR。请遵守 [Code of Conduct](CODE_OF_CONDUCT.md)，漏洞请按
[SECURITY.md](SECURITY.md) 报告。

**如果 zweq 对你有用，⭐ 给个 star —— 能让更多微信运营者发现它。**

## License

[MIT](LICENSE) © zweq contributors
