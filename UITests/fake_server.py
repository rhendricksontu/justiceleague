#!/usr/bin/env python3
"""A tiny in-memory stand-in for the app's Supabase project, for UI tests.

Speaks just enough of the REST, RPC, auth and storage APIs for the forms: rows that
are inserted, updated or deleted are kept in memory and read back. All people are
made up. Listens on this Mac only.   python3 UITests/fake_server.py [port]
GET /_dump returns every table; POST /_reset starts over.
"""
import base64, json, re, sys, threading, time, uuid
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qsl, unquote, urlsplit

ME = "07ec4c2c-0000-4000-8000-000000000001"
PEOPLE = [(ME, "Lauren Price"), ("07ec4c2c-0000-4000-8000-000000000002", "Megan Cole"),
          ("07ec4c2c-0000-4000-8000-000000000003", "Tara Quinn")]
EVENT = "11111111-2222-4333-8444-555555555555"
LOCK = threading.RLock()
DB = {}
LOG = []
DELAY = [0.0]   # seconds added to every answer (POST or GET /_delay?ms=700)


def iso(d):
    return d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S+00:00")


def reset():
    now = datetime.now(timezone.utc)
    DB.clear(); LOG.clear(); DELAY[0] = 0.0
    DB["members"] = [dict(id=i, phone="+1555555%04d" % (1234 + n), display_name=name, is_admin=n == 0,
                          is_trivia_master=n == 0, is_bookie=n == 0, is_active=True, avatar=None, venmo=None)
                     for n, (i, name) in enumerate(PEOPLE)]
    DB["events"] = [dict(id=EVENT, created_by=ME, title="Form Test Trip", description=None, location="Austin, TX",
                         starts_at=iso(now + timedelta(days=20)), ends_at=iso(now + timedelta(days=22)),
                         recurrence="none", recurrence_until=None)]


def b64(o):
    return base64.urlsafe_b64encode(json.dumps(o).encode()).decode().rstrip("=")


def user():
    t = iso(datetime.now(timezone.utc))
    return dict(id=ME, aud="authenticated", role="authenticated", email="", phone="",
                app_metadata={"member_id": ME}, user_metadata={}, created_at=t, updated_at=t, identities=[])


def token():
    exp = int(time.time()) + 86400
    return b64({"alg": "HS256", "typ": "JWT"}) + "." + b64(
        dict(sub=ME, exp=exp, aud="authenticated", role="authenticated", app_metadata={"member_id": ME})) + ".x"


def person(i):
    m = next((m for m in DB["members"] if m["id"] == str(i).lower()), None)
    return m and {"display_name": m["display_name"], "avatar": m["avatar"]}


def lower(v):   # ids arrive in upper case from Swift; Postgres would normalize them
    if isinstance(v, str) and re.fullmatch(r"[0-9A-Fa-f-]{36}", v): return v.lower()
    if isinstance(v, list): return [lower(x) for x in v]
    if isinstance(v, dict): return {k: lower(x) for k, x in v.items()}
    return v


def joined(table, r):
    r = dict(r)
    if "member_id" in r: r["member"] = person(r["member_id"])
    if table == "events": r["creator"] = person(r.get("created_by"))
    if table == "event_trip_items":
        r["travelers"] = [joined("t", t) for t in DB.get("event_trip_travelers", []) if t["item_id"] == r["id"]]
        r["files"] = [f for f in DB.get("event_trip_files", []) if f["item_id"] == r["id"]]
    if table == "event_trip_expenses":
        r["shares"] = [s for s in DB.get("event_trip_expense_shares", []) if s["expense_id"] == r["id"]]
    return r


def match(r, params):
    for k, v in params:
        if k in ("select", "order", "limit", "offset", "on_conflict", "columns", "or"): continue
        op, _, want = v.partition(".")
        have = r.get(k)
        have = "null" if have is None else str(have).lower()
        if op == "eq" and have != want.lower(): return False
        if op == "is" and have != want.lower(): return False
        if op == "in" and have not in [w.strip('"').lower() for w in want.strip("()").split(",")]: return False
    return True


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a): pass

    def out(self, body, code=200):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self):
        u = urlsplit(self.path); path = unquote(u.path); params = parse_qsl(u.query, keep_blank_values=True)
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        try: body = lower(json.loads(raw)) if raw else None
        except ValueError: body = None
        if DELAY[0] and not path.startswith("/_"): time.sleep(DELAY[0])
        with LOCK: self.route(path, params, body)

    do_GET = do_POST = do_PATCH = do_DELETE = do_PUT = do_HEAD = handle_any

    def route(self, path, params, body):
        m = self.command
        if path == "/_reset": reset(); return self.out({})
        if path == "/_delay": DELAY[0] = int(dict(params)["ms"]) / 1000; return self.out({})
        if path == "/_dump": return self.out({"db": DB, "log": LOG})
        if path.startswith("/functions/"):
            return self.out(dict(access_token=token(), refresh_token="r", member=DB["members"][0]))
        if path.startswith("/auth/v1/user"): return self.out(user())
        if path.startswith("/auth/"):
            return self.out(dict(access_token=token(), refresh_token="r", token_type="bearer", expires_in=86400,
                                 expires_at=int(time.time()) + 86400, user=user()))
        if path.startswith("/storage/"):
            if m != "GET": LOG.append(dict(op="storage " + m, path=path))
            return self.out(dict(Key=path, Id=str(uuid.uuid4()), path=path))
        if path.startswith("/rest/v1/rpc/"): return self.rpc(path.rsplit("/", 1)[1], body or {})
        if path.startswith("/rest/v1/"): return self.table(path.rsplit("/", 1)[1], params, body)
        self.out({"message": "not found"}, 404)

    def rpc(self, name, p):
        if name.endswith("_count"): return self.out(0)
        LOG.append(dict(op="rpc " + name, body=p))
        if name == "save_trip_expense":
            e = dict(id=p.get("p_id") or str(uuid.uuid4()), event_id=p["p_event"], member_id=ME, paid_by=p["p_paid_by"],
                     description=p["p_description"], amount_cents=p["p_amount_cents"], created_at=iso(datetime.now(timezone.utc)))
            for t, k in (("event_trip_expenses", "id"), ("event_trip_expense_shares", "expense_id")):
                DB[t] = [r for r in DB.get(t, []) if r[k] != e["id"]]
            DB["event_trip_expenses"].append(e)
            n = len(p["p_members"]); each, extra = divmod(e["amount_cents"], n)
            DB["event_trip_expense_shares"] += [dict(expense_id=e["id"], member_id=x, share_cents=each + (i < extra))
                                                for i, x in enumerate(p["p_members"])]
            return self.out(e["id"])
        if name == "set_my_avatar":
            DB["members"][0]["avatar"] = p.get("new_avatar"); return self.out(None, 204)
        if name == "save_signup_sheet":
            DB.setdefault("_signups", []).append(p); return self.out(str(uuid.uuid4()))
        self.out(None, 204)

    def table(self, t, params, body):
        rows = DB.setdefault(t, []); m = self.command; prefer = self.headers.get("Prefer", "")
        single = "pgrst.object" in self.headers.get("Accept", "")
        if m in ("GET", "HEAD"):
            found = [joined(t, r) for r in rows if match(r, params)]
            q = dict(params); start = int(q.get("offset", 0))
            return self.out(found[start:start + int(q.get("limit", 1000))])
        LOG.append(dict(op=m + " " + t, query=dict(params), body=body))
        if m == "POST":
            made = []
            for b in body if isinstance(body, list) else [body]:
                keys = (dict(params).get("on_conflict") or "").split(",")
                old = next((r for r in rows if keys != [""] and all(r.get(k) == b.get(k) for k in keys)), None)
                if old: old.update(b); made.append(old); continue
                r = dict(id=str(uuid.uuid4()), created_at=iso(datetime.now(timezone.utc))); r.update(b)
                rows.append(r); made.append(r)
        else:
            made = [r for r in rows if match(r, params)]
            if m == "PATCH":
                for r in made: r.update(body)
            else: DB[t] = [r for r in rows if r not in made]
        made = [joined(t, r) for r in made]
        if "representation" not in prefer: return self.out(None, 201 if m == "POST" else 204)
        self.out(made[0] if single and made else made, 201 if m == "POST" else 200)


if __name__ == "__main__":
    reset()
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 54999), H).serve_forever()
