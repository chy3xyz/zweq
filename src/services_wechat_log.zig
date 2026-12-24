//! 微信接口失败的诊断落点。
//!
//! 背景：zwechat 的公开方法在 `errcode != 0` 时只返回粗粒度的
//! `WechatError.ApiError` —— `errcode`（40001 token 失效 / 45009 超频 / 40003 openid
//! 非法 / 48001 未授权 …）在 API 边界就被丢掉了，我们此前只能看到"微信接口调用失败"，
//! 线上排障无从下手。
//!
//! v0.4.5 起 `lastErrorDetail()` 把 `errcode`/`errmsg`/`api_name` 记在线程局部零分配
//! 缓冲里，供 catch 分支读取。**必须在失败点立刻读**：缓冲只保留"本线程最近一次失败"，
//! 且成功的调用不会自动清空（这是刻意的——token 失效重试成功后仍能查到首次 40001 的原因）。
//!
//! 用法（服务层，紧跟失败的 zwechat 调用）：
//!
//!     const resp = client.get(uri) catch |err| {
//!         wechat_log.logApiError("menu.fetchMenu");
//!         return err;
//!     };

const std = @import("std");
const zwechat = @import("zwechat");

const util_error = zwechat.util.error_mod;

/// 在**调用微信接口之前**调用：清掉本线程上一次失败的详情槽。
///
/// 为什么必须有这一步：`lastErrorDetail()` 只告诉你"本线程最近一次失败"，而成功的
/// 调用**不会**清空槽位（上游刻意如此，便于 token 强刷重试后仍能查到首次 40001）。
/// 于是不加这一步就直接在 catch 里读，可能把**上一次调用的 errcode 挂到当前 label 上**
/// ——错误比没有日志更糟。上游文档给出的这个用法就是为这种场景准备的。
pub fn beginCall() void {
    util_error.clearErrorDetail();
}

/// 记录一次微信接口失败：有详情就打 errcode/errmsg/api_name，没有就说明"无详情"
/// （网络失败、解码失败这类本来就没有 errcode）。级别用 warn——外部依赖出错不该
/// 按 err 处理（仓库里 `log.err` 的语义是"服务端自身故障"）。
///
/// 调用点要求：本次调用前已 `beginCall()`，否则可能打印上一次失败的陈旧详情。
pub fn logApiError(label: []const u8) void {
    const detail = util_error.lastErrorDetail() orelse {
        last_failure_class = .transport;
        countFailure(.transport);
        std.log.warn("[wechat] {s} 失败（无 errcode 详情：传输/解码类错误）", .{label});
        return;
    };
    last_failure_class = .api;
    countFailure(.api);
    std.log.warn("[wechat] {s} 失败 api={s} errcode={d} errmsg={s}", .{ label, detail.api_name, detail.errcode, detail.errmsg });
}

/// 记录一次已知分类的失败（调用方自己捕获错误名时使用；与 logApiError 二选一）。
pub fn logFailure(label: []const u8, err: anyerror) void {
    const detail = util_error.lastErrorDetail();
    const class = classify(err, detail != null);
    last_failure_class = class;
    countFailure(class);
    if (detail) |d| {
        std.log.warn("[wechat] {s} 失败 class={s} api={s} errcode={d} errmsg={s}", .{ label, classLabel(class), d.api_name, d.errcode, d.errmsg });
    } else {
        std.log.warn("[wechat] {s} 失败 class={s} err={s}", .{ label, classLabel(class), @errorName(err) });
    }
}

/// 记录我们自己解析出来的 errcode（不走 zwechat 详情通道的那些路径）。
///
/// 适用场景：调用方自己 `parseFromSlice` 后判 `errcode != 0`——此时 errcode/errmsg
/// **就在手边**，无需（也不该）去读线程局部槽位（那些路径上游压根不写槽）。
pub fn logErrcode(label: []const u8, errcode: i64, errmsg: []const u8) void {
    last_failure_class = .api;
    countFailure(.api);
    std.log.warn("[wechat] {s} 失败 errcode={d} errmsg={s}", .{ label, errcode, errmsg });
}

/// 取最近一次失败的 errcode（无详情返回 null）。给需要按错误码分支的调用方用。
pub fn lastErrcode() ?i64 {
    const detail = util_error.lastErrorDetail() orelse return null;
    return detail.errcode;
}

/// 微信外呼失败分类：用于 `/metrics` 的 `zweq_wechat_errors_total{class=…}` 与
/// 调用方把失败映射成合适的 HTTP 状态（上游超时/不可达 → 503，微信业务错误 → 502，
/// 响应解码异常 → 502）。所有出口统一走 `logApiError` / `logErrcode`，
/// 所以计数在这里累加一次即可——不依赖各调用点重复计数。
pub const FailureClass = enum {
    /// 传输层错误：连接被拒 / 超时 / 读失败（对端或网络问题，可重试 → 503）。
    transport,
    /// 上游返回了非 2xx 的 HTTP 状态（例如 502/503/504 → 502）。
    http_status,
    /// 响应体不是合法 JSON，或缺少必要字段（协议不匹配 → 502）。
    decode,
    /// 微信返回了 errcode != 0 的业务错误（如 40003 openid 非法、45009 超频）。
    api,
    /// 微信接口调用本身的其它失败（默认归 api）。
    other,
};

threadlocal var last_failure_class: FailureClass = .api;

/// 最近一次 `logFailure` 的分类（同一线程内紧跟 catch 读取；跨线程无效）。
pub fn lastFailureClass() FailureClass {
    return last_failure_class;
}

pub fn classLabel(class: FailureClass) []const u8 {
    return switch (class) {
        .transport => "transport",
        .http_status => "http_status",
        .decode => "decode",
        .api => "api",
        .other => "other",
    };
}

/// 各类失败计数（进程级原子，Prometheus sum 口径）。下标顺序与 FailureClass 一致。
pub var failure_totals = [_]std.atomic.Value(u64){
    std.atomic.Value(u64).init(0),
    std.atomic.Value(u64).init(0),
    std.atomic.Value(u64).init(0),
    std.atomic.Value(u64).init(0),
    std.atomic.Value(u64).init(0),
};

pub fn classIndex(class: FailureClass) usize {
    return @backingInt(class);
}

pub fn countFailure(class: FailureClass) void {
    _ = failure_totals[classIndex(class)].fetchAdd(1, .monotonic);
}

/// HTTP 状态映射：上游超时/不可达/连接类错误 → 503（可重试，带 Retry-After），
/// 其它（上游业务 errcode / 解码 / HTTP 状态）→ 502。
pub fn failureStatus(class: FailureClass) u16 {
    return switch (class) {
        .transport => 503,
        else => 502,
    };
}

/// 把 service 层折叠后的 `WechatApiError` 映射成 HTTP 状态：读取本线程最近一次
/// `logFailure` 的分类（handler 与 service 在同一线程同步执行）。
pub fn statusForLastFailure() u16 {
    return failureStatus(lastFailureClass());
}

/// 把 `wechat_log` 记录的错误映射到 FailureClass。
///
/// `err` 是 zwechat 调用抛出的错误名；`has_detail` 表示线程局部 errcode 详情槽
/// 有记录（即 errcode != 0 的业务错误）。`timeout` / `refused` / `http` 是
/// 传输层与 HTTP 状态层可识别的错误名（大小写不敏感的子串匹配，兼容 std / zwechat 的命名差异）。
pub fn classify(err: anyerror, has_detail: bool) FailureClass {
    if (has_detail) return .api;
    const name = @errorName(err);
    if (std.mem.eql(u8, name, "HttpStatusNotOk") or
        std.mem.indexOf(u8, name, "HttpStatus") != null or
        std.mem.indexOf(u8, name, "StatusCode") != null) return .http_status;
    // CredentialError.HttpError：DefaultAccessToken 把 client.get 的任何失败（含超时/拒连）
    // 压成 HttpError —— 语义是「取 access_token 的 HTTP/网络失败」，按可重试的传输类计。
    if (std.mem.eql(u8, name, "HttpError") or
        std.mem.indexOf(u8, name, "Timeout") != null or
        std.mem.indexOf(u8, name, "ReadFailed") != null or
        std.mem.indexOf(u8, name, "Connect") != null or
        std.mem.indexOf(u8, name, "Connection") != null or
        std.mem.indexOf(u8, name, "Network") != null or
        std.mem.indexOf(u8, name, "Refused") != null or
        std.mem.indexOf(u8, name, "NotConnected") != null) return .transport;
    if (std.mem.indexOf(u8, name, "Json") != null or
        std.mem.indexOf(u8, name, "Decode") != null or
        std.mem.indexOf(u8, name, "Parse") != null or
        std.mem.indexOf(u8, name, "Unexpected") != null or
        std.mem.indexOf(u8, name, "MissingField") != null or
        std.mem.indexOf(u8, name, "InvalidNumber") != null or
        std.mem.indexOf(u8, name, "InvalidEnumTag") != null or
        std.mem.indexOf(u8, name, "DuplicateField") != null or
        std.mem.indexOf(u8, name, "UnknownField") != null or
        std.mem.indexOf(u8, name, "LengthMismatch") != null or
        std.mem.indexOf(u8, name, "SyntaxError") != null) return .decode;
    return .other;
}

/// 把微信接口域名重写到 `wechat_api_base`（仅本机/测试：`ZWEQ_WECHAT_API_BASE`）。
/// `UriModifier` 只接受一个函数指针，所以这里用全局静态缓冲保存 base 与输出。
var g_uri_base_buf: [256]u8 = undefined;
var g_uri_base_len: usize = 0;
var g_uri_out_buf: [512]u8 = undefined;

fn rewriteWechatUri(uri: []const u8) []const u8 {
    if (g_uri_base_len == 0) return uri;
    const base = g_uri_base_buf[0..g_uri_base_len];
    const orig = "https://api.weixin.qq.com";
    if (std.mem.startsWith(u8, uri, orig)) {
        const rest = uri[orig.len..];
        const copy_len = @min(rest.len, g_uri_out_buf.len - base.len);
        @memcpy(g_uri_out_buf[0..base.len], base);
        @memcpy(g_uri_out_buf[base.len..][0..copy_len], rest[0..copy_len]);
        return g_uri_out_buf[0 .. base.len + copy_len];
    }
    return uri;
}

/// 在 main 启动时调用一次：`wechat_api_base` 非官方默认值时安装 URI 重写器。
pub fn installUriModifier(base: []const u8) void {
    if (base.len == 0 or std.mem.eql(u8, base, "https://api.weixin.qq.com")) {
        g_uri_base_len = 0;
        zwechat.util.http.setUriModifier(null);
        return;
    }
    var trimmed = base;
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
    const n = @min(trimmed.len, g_uri_base_buf.len);
    @memcpy(g_uri_base_buf[0..n], trimmed[0..n]);
    g_uri_base_len = n;
    zwechat.util.http.setUriModifier(rewriteWechatUri);
}
