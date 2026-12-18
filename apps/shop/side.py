#!/usr/bin/env python3
"""apps/shop — 商城 App sidecar (v0.1).

从内置 src/modules/shop 迁出的第一批切片（content / catalog）：

  content : GET  /content/articles            文章列表（C 端，只出 status=1）
            GET  /content/articles/{id}       文章详情
            GET  /content/admin/articles      后台文章列表（全部状态）
            POST /content/admin/articles      新建文章 {account_id,title,content} -> {id}
            DELETE /content/admin/articles/{id}
  catalog : GET  /catalog/categories          分类列表（data 是数组）
            GET  /catalog/products            商品列表（C 端，status=1）
            GET  /catalog/products/{id}       {product, skus}
            GET  /catalog/admin/products      后台商品列表（status 可选）

其余旧路由（trade / marketing / outlets / ai / login / webhooks）未迁：回 501 JSON。

契约（app proxy 注入）：
  ZWEQ_APP_DB    本 App 私有 sqlite 文件；表结构来自 migrations/<module>/001_init.sql
  ZWEQ_APP_SLUG  = shop
  X-Zweq-Tenant / X-Zweq-User / X-Zweq-Slug / X-Zweq-Ts / X-Zweq-Signature
                 (HMAC-SHA256(app.secret, "{tenant}\n{user}\n{slug}\n{ts}")，300s 窗口)

响应信封与旧 shop 的 ruoyi 风格一致：
  {"code":0,"msg":"ok","data":...}  成功
  {"code":<http status>,"msg":...,"data":null}  失败
"""

import hashlib
import hmac
import json
import os
import re
import sqlite3
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 39010
APP_SECRET = os.environ.get("ZWEQ_APP_SECRET") or "shop-app-secret-dev"
DB_PATH = os.environ.get("ZWEQ_APP_DB", "")
TS_WINDOW = 300


class ApiError(Exception):
    def __init__(self, status, msg):
        super().__init__(msg)
        self.status = status
        self.msg = msg


def now_ts():
    return int(time.time())


def as_int(v, default=0):
    try:
        return int(v)
    except (TypeError, ValueError):
        return default


def dto_article(r):
    return {
        "id": r["id"],
        "account_id": r["account_id"],
        "title": r["title"],
        "content": r["content"],
        "status": r["status"],
        "created_at": r["created_at"] or 0,
    }


def dto_product(r):
    return {
        "id": r["id"],
        "account_id": r["account_id"],
        "category_id": r["category_id"],
        "name": r["name"],
        "image": r["image"],
        "images": r["images"],
        "content": r["content"],
        "price": as_int(r["price"], 0),
        "original_price": as_int(r["original_price"], 0),
        "stock": r["stock"],
        "sales": r["sales"],
        "status": r["status"],
        "created_at": r["created_at"] or 0,
    }


def dto_sku(r):
    return {
        "id": r["id"],
        "product_id": r["product_id"],
        "spec_json": r["spec_json"],
        "image": r["image"],
        "price": as_int(r["price"], 0),
        "stock": r["stock"],
    }


def escape_like(s):
    return s.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


class Handler(BaseHTTPRequestHandler):
    server_version = "zweq-shop-app/0.1"

    # ---- plumbing ------------------------------------------------------

    def reply(self, status, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def ok(self, data):
        self.reply(200, {"code": 0, "msg": "ok", "data": data})

    def fail(self, status, msg):
        self.reply(status, {"code": status, "msg": msg, "data": None})

    def log_message(self, *args):
        pass

    def _json_body(self):
        n = as_int(self.headers.get("Content-Length"), 0)
        raw = self.rfile.read(n) if n > 0 else b""
        if not raw:
            return {}
        try:
            v = json.loads(raw)
        except Exception:
            raise ApiError(400, "请求体格式错误")
        if not isinstance(v, dict):
            raise ApiError(400, "请求体格式错误")
        return v

    def _signature_ok(self):
        if not APP_SECRET:
            return True
        sig = self.headers.get("X-Zweq-Signature") or ""
        if len(sig) != 64:
            return False
        tenant = self.headers.get("X-Zweq-Tenant") or ""
        user = self.headers.get("X-Zweq-User") or ""
        slug = self.headers.get("X-Zweq-Slug") or ""
        ts = self.headers.get("X-Zweq-Ts") or ""
        msg = "%s\n%s\n%s\n%s" % (tenant, user, slug, ts)
        expect = hmac.new(APP_SECRET.encode(), msg.encode(), hashlib.sha256).hexdigest()
        if not hmac.compare_digest(expect, sig):
            return False
        return abs(now_ts() - as_int(ts, 0)) <= TS_WINDOW

    def _db(self):
        if not DB_PATH:
            raise ApiError(503, "ZWEQ_APP_DB 未设置（app 数据面未注入）")
        con = sqlite3.connect(DB_PATH, timeout=5)
        con.row_factory = sqlite3.Row
        return con

    # ---- dispatch ------------------------------------------------------

    def do_GET(self):
        self.dispatch("GET")

    def do_POST(self):
        self.dispatch("POST")

    def do_DELETE(self):
        self.dispatch("DELETE")

    def dispatch(self, method):
        p = urlparse(self.path)
        path = p.path.rstrip("/") or "/"
        q = {k: v[0] for k, v in parse_qs(p.query).items()}
        try:
            if path == "/healthz":
                return self.reply(200, {"ok": True})
            if not self._signature_ok():
                return self.fail(401, "app sidecar signature 校验失败")
            tenant = as_int(self.headers.get("X-Zweq-Tenant"), 1)

            # ---------- content ----------
            if path == "/content/articles":
                if method != "GET":
                    raise ApiError(405, "method not allowed")
                return self.article_list(tenant, q, public=True)
            m = re.fullmatch(r"/content/articles/(\d+)", path)
            if m:
                if method != "GET":
                    raise ApiError(405, "method not allowed")
                return self.article_detail(tenant, int(m.group(1)))
            if path == "/content/admin/articles":
                if method == "GET":
                    return self.article_list(tenant, q, public=False)
                if method == "POST":
                    return self.article_create(tenant)
                raise ApiError(405, "method not allowed")
            m = re.fullmatch(r"/content/admin/articles/(\d+)", path)
            if m:
                if method != "DELETE":
                    raise ApiError(405, "method not allowed")
                return self.article_delete(tenant, int(m.group(1)))

            # ---------- catalog ----------
            if path == "/catalog/categories":
                if method != "GET":
                    raise ApiError(405, "method not allowed")
                return self.category_list(tenant, q)
            if path == "/catalog/products":
                if method != "GET":
                    raise ApiError(405, "method not allowed")
                return self.product_list(tenant, q, public=True)
            if path == "/catalog/admin/products":
                if method != "GET":
                    raise ApiError(405, "method not allowed")
                return self.product_list(tenant, q, public=False)
            m = re.fullmatch(r"/catalog/products/(\d+)", path)
            if m:
                if method != "GET":
                    raise ApiError(405, "method not allowed")
                return self.product_detail(tenant, int(m.group(1)))

            raise ApiError(501, "apps/shop: 该路径尚未迁移到 App 版: " + method + " " + path)
        except ApiError as e:
            return self.fail(e.status, e.msg)
        except Exception as e:  # noqa: BLE001
            return self.fail(500, "apps/shop sidecar error: %s" % e)

    # ---- content -------------------------------------------------------

    def _page(self, q, default_size, max_size):
        page = max(1, as_int(q.get("page"), 1))
        size = as_int(q.get("page_size"), default_size)
        size = min(max(size, 1), max_size)
        return page, size

    def article_list(self, tenant, q, public):
        page, size = self._page(q, 20, 50 if public else 100)
        account_id = as_int(q.get("account_id"), 0)
        where = ["tenant_id = ?"]
        args = [tenant]
        if account_id > 0:
            where.append("account_id = ?")
            args.append(account_id)
        if public:
            where.append("status = 1")
        cond = " and ".join(where)
        con = self._db()
        try:
            total = con.execute("select count(*) from shop_article where " + cond, args).fetchone()[0]
            rows = con.execute(
                "select id, account_id, title, content, status, created_at from shop_article where "
                + cond
                + " order by created_at desc, id desc limit ? offset ?",
                args + [size, (page - 1) * size],
            ).fetchall()
        finally:
            con.close()
        self.ok({"list": [dto_article(r) for r in rows], "total": total, "page": page, "pageSize": size})

    def article_detail(self, tenant, aid):
        con = self._db()
        try:
            r = con.execute(
                "select id, account_id, title, content, status, created_at from shop_article where id = ? and tenant_id = ?",
                (aid, tenant),
            ).fetchone()
        finally:
            con.close()
        if r is None:
            raise ApiError(404, "文章不存在")
        self.ok(dto_article(r))

    def article_create(self, tenant):
        b = self._json_body()
        account_id = as_int(b.get("account_id"), 0)
        title = str(b.get("title") or "").strip()
        content = str(b.get("content") or "")
        if not title:
            raise ApiError(400, "title 不能为空")
        ts = now_ts()
        con = self._db()
        try:
            cur = con.execute(
                "insert into shop_article (tenant_id, account_id, title, content, status, created_at, updated_at) values (?,?,?,?,1,?,?)",
                (tenant, account_id, title, content, ts, ts),
            )
            con.commit()
            new_id = cur.lastrowid
        finally:
            con.close()
        self.ok({"id": new_id})

    def article_delete(self, tenant, aid):
        con = self._db()
        try:
            con.execute("delete from shop_article where id = ? and tenant_id = ?", (aid, tenant))
            con.commit()
        finally:
            con.close()
        self.ok(None)

    # ---- catalog -------------------------------------------------------

    def category_list(self, tenant, q):
        account_id = as_int(q.get("account_id"), 0)
        where = ["tenant_id = ?"]
        args = [tenant]
        if account_id > 0:
            where.append("account_id = ?")
            args.append(account_id)
        con = self._db()
        try:
            rows = con.execute(
                "select id, account_id, name, parent_id, sort from shop_category where "
                + " and ".join(where)
                + " order by sort asc, id asc",
                args,
            ).fetchall()
        finally:
            con.close()
        self.ok([
            {"id": r["id"], "account_id": r["account_id"], "name": r["name"], "parent_id": r["parent_id"], "sort": r["sort"]}
            for r in rows
        ])

    def product_list(self, tenant, q, public):
        page, size = self._page(q, 20, 50 if public else 100)
        account_id = as_int(q.get("account_id"), 0)
        category_id = as_int(q.get("category_id"), 0)
        keyword = (q.get("keyword") or "").strip()
        where = ["tenant_id = ?"]
        args = [tenant]
        if account_id > 0:
            where.append("account_id = ?")
            args.append(account_id)
        if category_id > 0:
            where.append("category_id = ?")
            args.append(category_id)
        if public:
            where.append("status = ?")
            args.append(1)
        else:
            status = as_int(q.get("status"), -1)
            if status >= 0:
                where.append("status = ?")
                args.append(status)
        if keyword:
            where.append("name like ? escape '\\'")
            args.append("%" + escape_like(keyword) + "%")
        cond = " and ".join(where)
        con = self._db()
        try:
            total = con.execute("select count(*) from shop_product where " + cond, args).fetchone()[0]
            rows = con.execute(
                "select id, account_id, category_id, name, image, images, content, price, original_price, stock, sales, status, created_at from shop_product where "
                + cond
                + " order by created_at desc, id desc limit ? offset ?",
                args + [size, (page - 1) * size],
            ).fetchall()
        finally:
            con.close()
        self.ok({"list": [dto_product(r) for r in rows], "total": total, "page": page, "pageSize": size})

    def product_detail(self, tenant, pid):
        con = self._db()
        try:
            r = con.execute(
                "select id, account_id, category_id, name, image, images, content, price, original_price, stock, sales, status, created_at from shop_product where id = ? and tenant_id = ?",
                (pid, tenant),
            ).fetchone()
            if r is None:
                raise ApiError(404, "商品不存在")
            skus = con.execute(
                "select id, product_id, spec_json, image, price, stock from shop_product_sku where product_id = ?",
                (pid,),
            ).fetchall()
        finally:
            con.close()
        self.ok({"product": dto_product(r), "skus": [dto_sku(s) for s in skus]})


def main():
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    srv.serve_forever()


if __name__ == "__main__":
    main()
