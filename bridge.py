#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Claude Desktop LAN Web Bridge.

Lets a phone on the same LAN read and continue Claude Desktop (Code tab) sessions:
  - read:  tails the live session JSONL files under ~/.claude/projects
  - write: drives the running desktop app through Windows UI Automation
           (always the same live sessions as the desktop app, nothing to sync)

Start:  python bridge.py      (Ctrl+C to stop)
LAN URL + token are printed on startup.
"""
import base64
import ctypes
from collections import OrderedDict
import glob
import hashlib
import hmac
import json
import os
import queue
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs, quote, unquote, urlencode

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
HELPER = os.path.join(BASE_DIR, "uia_helper.ps1")
WEB_DIR = os.path.join(BASE_DIR, "web")
WEB_INDEX = os.path.join(WEB_DIR, "index.html")
STATE_FILE = os.path.join(BASE_DIR, "state.json")

PORT = int(os.environ.get("CDW_PORT", "8787"))
LOCALAPPDATA = os.environ.get("LOCALAPPDATA", "")
USERPROFILE = os.path.expanduser("~")
LIVE_DIR = os.path.join(USERPROFILE, ".claude", "sessions")
PROJECTS_DIR = os.path.join(USERPROFILE, ".claude", "projects")


def _session_store_roots():
    roots = []
    for name in ("Claude-3p", "Claude"):
        p = os.path.join(LOCALAPPDATA, name, "claude-code-sessions")
        if os.path.isdir(p):
            roots.append(p)
    return roots


def load_token():
    tok = ""
    key = ""
    try:
        with open(STATE_FILE, encoding="utf-8") as f:
            data = json.load(f)
        tok = data.get("token") or ""
        key = data.get("key") or ""
    except Exception:
        pass
    changed = False
    if not tok:
        tok = str(secrets.randbelow(900000) + 100000)
        changed = True
    if not key:
        key = secrets.token_urlsafe(24)
        changed = True
    if changed:
        try:
            with open(STATE_FILE, "w", encoding="utf-8") as f:
                json.dump({"token": tok, "key": key}, f)
        except Exception:
            pass
    return tok, key


TOKEN, API_KEY = load_token()

# ---------------- 本地调试网页转发 (/web/<port>/...) ----------------
# 手机端用“App 配置的服务器地址” + /web/<port>/ 打开电脑上 127.0.0.1:<port> 的调试网页；
# 首次带两层验证(t/k)访问后下发两个 cookie：cdw_wa(前缀路由授权) / cdw_dev(目标端口)，之后页面里的
# 绝对路径资源(/assets、/@vite/client 等)靠 cookie 自动路由到同一 dev 端口。
DEV_COOKIE = "cdw_dev"
DEV_AUTH_COOKIE = "cdw_wa"


def _dev_secret():
    return (TOKEN + "|" + API_KEY).encode("utf-8")


def _dev_sig(port):
    return hmac.new(_dev_secret(), ("dev|%d" % port).encode("utf-8"), hashlib.sha256).hexdigest()[:24]


def _dev_auth_sig():
    return hmac.new(_dev_secret(), b"webauth", hashlib.sha256).hexdigest()[:24]


def _valid_dev_port(port):
    return 1024 <= port <= 65535 and port != PORT

# Per-client failed-auth limiter: lock out an IP for a while after repeated bad tokens.
_AUTH_LOCK = threading.Lock()
_AUTH_FAILS = {}
_AUTH_BLOCK = {}
AUTH_FAIL_LIMIT = 10
AUTH_FAIL_WINDOW = 300
AUTH_BLOCK_SECONDS = 900


# ---------------------------------------------------------------- UIA helper

class HelperError(Exception):
    pass


class UiaHelper:
    def __init__(self):
        self.lock = threading.Lock()
        self.proc = None
        self.q = None

    def _start(self):
        self.proc = subprocess.Popen(
            ["powershell.exe", "-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-File", HELPER],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        q = queue.Queue()
        self.q = q

        def reader(pipe, out):
            try:
                for line in pipe:
                    out.put(line)
            except Exception:
                pass
            out.put(None)

        threading.Thread(target=reader, args=(self.proc.stdout, q), daemon=True).start()
        deadline = time.time() + 45
        while True:
            remaining = deadline - time.time()
            if remaining <= 0:
                raise HelperError("UIA 助手启动超时")
            try:
                line = q.get(timeout=remaining)
            except queue.Empty:
                raise HelperError("UIA 助手启动超时")
            if line is None:
                raise HelperError("UIA 助手意外退出")
            try:
                obj = json.loads(line)
            except Exception:
                continue
            if obj.get("ready"):
                return

    def _kill(self):
        try:
            if self.proc and self.proc.poll() is None:
                self.proc.kill()
        except Exception:
            pass
        self.proc = None

    def call(self, payload, timeout=45):
        with self.lock:
            for attempt in (0, 1):
                try:
                    if self.proc is None or self.proc.poll() is not None or self.q is None:
                        self._start()
                    self.proc.stdin.write(json.dumps(payload, ensure_ascii=True) + "\n")
                    self.proc.stdin.flush()
                    deadline = time.time() + timeout
                    while True:
                        remaining = deadline - time.time()
                        if remaining <= 0:
                            raise HelperError("UIA 助手响应超时")
                        try:
                            line = self.q.get(timeout=remaining)
                        except queue.Empty:
                            raise HelperError("UIA 助手响应超时")
                        if line is None:
                            raise HelperError("UIA 助手意外退出")
                        line = line.strip()
                        if not line:
                            continue
                        try:
                            obj = json.loads(line)
                        except Exception:
                            continue
                        if "ready" in obj and "ok" not in obj:
                            continue
                        return obj
                except HelperError:
                    self._kill()
                    if attempt == 1:
                        raise
                except Exception:
                    self._kill()
                    if attempt == 1:
                        raise HelperError("UIA 助手调用失败")


helper = UiaHelper()


def b64(s):
    return base64.b64encode((s or "").encode("utf-8")).decode("ascii")


def unb64(s):
    if not s:
        return ""
    try:
        return base64.b64decode(s).decode("utf-8")
    except Exception:
        return ""


# ---------------------------------------------------------------- sessions

def _pid_alive(pid):
    try:
        pid = int(pid)
    except Exception:
        return False
    PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
    STILL_ACTIVE = 259
    k = ctypes.windll.kernel32
    h = k.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
    if not h:
        return False
    try:
        code = ctypes.c_ulong()
        if k.GetExitCodeProcess(h, ctypes.byref(code)):
            return code.value == STILL_ACTIVE
        return False
    finally:
        k.CloseHandle(h)


def _load_live():
    live = {}
    try:
        for path in glob.glob(os.path.join(LIVE_DIR, "*.json")):
            try:
                with open(path, encoding="utf-8") as f:
                    o = json.load(f)
            except Exception:
                continue
            if not _pid_alive(o.get("pid")):
                continue
            key = o.get("hostSessionId") or o.get("sessionId")
            if key:
                live[key] = o
    except Exception:
        pass
    return live


def _subdirs(path):
    try:
        return [os.path.join(path, n) for n in os.listdir(path) if os.path.isdir(os.path.join(path, n))]
    except Exception:
        return []


def _ws_name(path):
    p = (path or "").rstrip("\\/")
    if not p:
        return "(未知工作区)"
    leaf = re.split(r"[\\/]", p)[-1]
    return leaf or p


def _load_prefs():
    for name in ("Claude-3p", "Claude"):
        cfg = os.path.join(LOCALAPPDATA, name, "claude_desktop_config.json")
        try:
            with open(cfg, encoding="utf-8") as f:
                return ((json.load(f).get("preferences") or {}).get("epitaxyPrefs") or {})
        except Exception:
            continue
    return {}


_records_lock = threading.Lock()
_records_cache = {"at": 0.0, "recs": None}


def _all_records():
    now = time.time()
    with _records_lock:
        if _records_cache["recs"] is not None and now - _records_cache["at"] < 1.0:
            return _records_cache["recs"]
    recs = _load_records_uncached()
    with _records_lock:
        _records_cache["at"] = time.time()
        _records_cache["recs"] = recs
    return recs


def _bust_records():
    with _records_lock:
        _records_cache["at"] = 0.0
        _records_cache["recs"] = None


def _load_records_uncached():
    """Flat dict id -> session record (active + archived)."""
    live = _load_live()
    recs = {}
    for root in _session_store_roots():
        for acct in _subdirs(root):
            for ws in _subdirs(acct):
                for path in glob.glob(os.path.join(ws, "local_*.json")):
                    try:
                        with open(path, encoding="utf-8") as f:
                            o = json.load(f)
                    except Exception:
                        continue
                    sid = o.get("sessionId")
                    if not sid:
                        continue
                    sf = o.get("spawnedFrom")
                    pid = sf.get("sessionId") if isinstance(sf, dict) else None
                    lv = live.get(sid)
                    status = "offline"
                    if lv is not None:
                        status = "working" if lv.get("status") == "busy" else "online"
                    origin = o.get("originCwd") or o.get("cwd") or ""
                    last_act = int(o.get("lastActivityAt") or o.get("createdAt") or 0)
                    last_focus = int(o.get("lastFocusedAt") or 0)
                    recs[sid] = {
                        "id": sid,
                        "cliSessionId": o.get("cliSessionId"),
                        "title": o.get("title") or "(未命名会话)",
                        "cwd": o.get("cwd") or "",
                        "originCwd": origin,
                        "workspace": _ws_name(origin),
                        "lastActivityAt": last_act,
                        "sortAt": max(last_act, last_focus, int(o.get("createdAt") or 0)),
                        "archived": bool(o.get("isArchived")),
                        "parentId": pid,
                        "status": status,
                        "busySince": (int(lv.get("statusUpdatedAt") or lv.get("promptedAt") or 0)
                                      if (lv is not None and status == "working") else 0),
                        "model": o.get("model"),
                        "permissionMode": o.get("permissionMode"),
                        "scheduledTaskId": o.get("scheduledTaskId") or "",
                        "_turnSummary": ((o.get("postTurnSummary") or {}).get("status_detail") or "").strip(),
                        "_awaiting": bool(o.get("interruptedAwaitingPerson")),
                        "_createdAt": int(o.get("createdAt") or 0),
                        "_scope": "%s/%s" % (os.path.basename(acct), os.path.basename(ws)),
                    }
    # 子会话（spawnedFrom）在跑时父会话同样算进行中：桌面端父会话结束当前回合后等待子会话回报，
    # 整条任务链并未结束，只按自身 live 状态会误判为已结束
    for rec in list(recs.values()):
        if rec["status"] != "working":
            continue
        cur = rec
        seen_ids = {rec["id"]}
        while True:
            pid = cur.get("parentId")
            if not pid or pid in seen_ids or pid not in recs:
                break
            seen_ids.add(pid)
            cur = recs[pid]
            if cur["status"] != "working":
                cur["status"] = "working"
    return recs


def _public(rec):
    return {k: v for k, v in rec.items() if not k.startswith("_") and k != "parentId"}


def list_sessions():
    out = [_public(r) for r in _all_records().values()]
    out.sort(key=lambda s: -s["sortAt"])
    return out


def build_layout():
    """Mirror the desktop sidebar: configured sections -> manual groups -> workspaces -> nested sessions."""
    recs = _all_records()
    prefs = _load_prefs()
    code_sections = prefs.get("dframe-code-sections") or {}
    group_scopes = prefs.get("dframe-group-scopes") or {}
    slice_prefs = prefs.get("dframe-local-slice") or {}

    scope_key = None
    scopes = {r["_scope"] for r in recs.values()}
    for k in code_sections:
        if k in scopes:
            scope_key = k
            break
    if scope_key is None and code_sections:
        scope_key = next(iter(code_sections))
    sec_list = ((code_sections.get(scope_key) or {}).get("sections") or []) if scope_key else []
    gs = (group_scopes.get(scope_key) or {}) if scope_key else {}

    active = {sid: r for sid, r in recs.items() if not r["archived"]}
    children = {}
    for r in active.values():
        pid = r.get("parentId")
        if pid and pid in active and pid != r["id"]:
            children.setdefault(pid, []).append(r["id"])

    def sort_ids(ids):
        return sorted(ids, key=lambda s: -active[s]["sortAt"])

    def node(sid):
        n = _public(active[sid])
        n["children"] = [node(c) for c in sort_ids(children.get(sid, []))]
        return n

    def has_active_parent(sid):
        pid = active[sid].get("parentId")
        return bool(pid and pid in active and pid != sid)

    def strip_prefix(item):
        return item.split(":", 1)[1] if isinstance(item, str) and ":" in item else item

    assigned = {}
    for k, gid in (gs.get("assignments") or {}).items():
        sid = strip_prefix(k)
        if sid in active:
            assigned.setdefault(sid, gid)

    sections_cfg = [s for s in sec_list if s.get("shown", True)]
    sections_cfg.sort(key=lambda s: s.get("order", 0))
    if not any(s.get("kind") in ("pinned", "manual", "sessions") for s in sections_cfg):
        sections_cfg = [{"id": "sessions", "kind": "sessions", "name": "", "order": 0, "shown": True}]

    manual_ids = {s.get("id") for s in sections_cfg if s.get("kind") == "manual"}
    assigned = {sid: g for sid, g in assigned.items() if g in manual_ids}

    layout = []
    for sec in sections_cfg:
        kind = sec.get("kind")
        if kind == "pinned":
            ids = []
            for it in (slice_prefs.get("pinnedOrder") or []):
                sid = strip_prefix(it)
                if sid in active and sid not in ids:
                    ids.append(sid)
            if not ids:
                continue
            layout.append({
                "kind": "pinned",
                "id": "pinned",
                "name": sec.get("name") or "已置顶",
                "sessions": [node(s) for s in sort_ids(ids)],
            })
        elif kind == "manual":
            gid = sec.get("id")
            members = [sid for sid, g in assigned.items() if g == gid]
            if not members:
                continue
            top = [sid for sid in members if active[sid].get("parentId") not in members]
            ordered = []
            for it in ((gs.get("order") or {}).get(gid) or []):
                sid = strip_prefix(it)
                if sid in top and sid not in ordered:
                    ordered.append(sid)
            for sid in sort_ids(top):
                if sid not in ordered:
                    ordered.append(sid)
            layout.append({
                "kind": "manual",
                "id": gid,
                "name": sec.get("name") or "分组",
                "sessions": [node(s) for s in ordered],
            })
        elif kind == "sessions":
            roots = [sid for sid in active if not has_active_parent(sid) and sid not in assigned]
            ws_map = {}
            for sid in roots:
                key = active[sid]["originCwd"] or active[sid]["cwd"] or ""
                ws_map.setdefault(key, []).append(sid)
            workspaces = []
            for path, sids in ws_map.items():
                workspaces.append({
                    "path": path,
                    "name": _ws_name(path),
                    "sessions": [node(s) for s in sort_ids(sids)],
                })
            workspaces.sort(key=lambda w: w["name"].lower())
            layout.append({"kind": "sessions", "id": sec.get("id") or "sessions", "workspaces": workspaces})

    archived = []
    for r in sorted((r for r in recs.values() if r["archived"]), key=lambda r: -r["sortAt"]):
        n = _public(r)
        n["children"] = []
        archived.append(n)
    return {"ok": True, "layout": layout, "archived": archived}


def find_session(sid):
    for s in list_sessions():
        if s["id"] == sid:
            return s
    return None


def transcript_path(sess):
    cid = sess.get("cliSessionId")
    if not cid:
        return None
    cand = os.path.join(PROJECTS_DIR, re.sub(r"[^A-Za-z0-9]", "-", sess.get("cwd") or ""), cid + ".jsonl")
    if os.path.exists(cand):
        return cand
    hits = glob.glob(os.path.join(PROJECTS_DIR, "*", cid + ".jsonl"))
    return hits[0] if hits else None


# ---------------------------------------------------------------- 定时任务（桌面 scheduled-tasks）

_CRON_MONTHS = {"jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
                "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12}
_CRON_DOWS = {"sun": 0, "mon": 1, "tue": 2, "wed": 3, "thu": 4, "fri": 5, "sat": 6}


def _cron_atom(s):
    s = (s or "").strip().lower()
    if s in _CRON_MONTHS:
        return _CRON_MONTHS[s]
    if s in _CRON_DOWS:
        return _CRON_DOWS[s]
    try:
        return int(s)
    except ValueError:
        return None


def _cron_vals(part, lo, hi):
    vals = set()
    for piece in part.split(","):
        piece = piece.strip()
        if not piece:
            return None
        step = 1
        has_step = "/" in piece
        if has_step:
            base, st = piece.split("/", 1)
            try:
                step = int(st)
            except ValueError:
                return None
            if step <= 0:
                return None
        else:
            base = piece
        if base == "*":
            a, b = lo, hi
        elif "-" in base:
            x, y = base.split("-", 1)
            a, b = _cron_atom(x), _cron_atom(y)
            if a is None or b is None:
                return None
        else:
            a = _cron_atom(base)
            if a is None:
                return None
            b = hi if has_step else a
        for v in range(a, b + 1, step):
            if lo <= v <= hi:
                vals.add(v)
    return vals or None


def _cron_next_ms(cron, after=None):
    """5 字段 cron（本地时间）的下一次触发时间（毫秒时间戳）；无法解析返回 0。"""
    parts = (cron or "").split()
    if len(parts) != 5:
        return 0
    mins = _cron_vals(parts[0], 0, 59)
    hours = _cron_vals(parts[1], 0, 23)
    doms = _cron_vals(parts[2], 1, 31)
    mons = _cron_vals(parts[3], 1, 12)
    dows = _cron_vals(parts[4], 0, 7)
    if not (mins and hours and doms and mons and dows):
        return 0
    dows = {0 if d == 7 else d for d in dows}
    dom_restricted = parts[2].strip() != "*"
    dow_restricted = parts[4].strip() != "*"
    if after is None:
        after = datetime.now()
    dt = after.replace(second=0, microsecond=0) + timedelta(minutes=1)
    limit = dt + timedelta(days=370)
    while dt < limit:
        if dt.month not in mons:
            if dt.month == 12:
                dt = dt.replace(year=dt.year + 1, month=1, day=1, hour=0, minute=0)
            else:
                dt = dt.replace(month=dt.month + 1, day=1, hour=0, minute=0)
            continue
        dow = (dt.weekday() + 1) % 7
        dm = dt.day in doms
        dw = dow in dows
        if dom_restricted and dow_restricted:
            day_ok = dm or dw
        elif dom_restricted:
            day_ok = dm
        elif dow_restricted:
            day_ok = dw
        else:
            day_ok = True
        if not day_ok:
            dt = (dt + timedelta(days=1)).replace(hour=0, minute=0)
            continue
        if dt.hour not in hours:
            dt = (dt + timedelta(hours=1)).replace(minute=0)
            continue
        if dt.minute not in mins:
            dt = dt + timedelta(minutes=1)
            continue
        return int(dt.timestamp() * 1000)
    return 0


def _iso_ms(s):
    if not isinstance(s, str) or not s:
        return 0
    try:
        return int(datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp() * 1000)
    except Exception:
        return 0


def _skill_description(path):
    if not isinstance(path, str) or not path:
        return ""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            txt = f.read(4000)
    except Exception:
        return ""
    if txt.startswith("---"):
        end = txt.find("\n---", 3)
        if end > 0:
            m = re.search(r"^description:\s*(.+)$", txt[3:end], re.M)
            if m:
                return m.group(1).strip().strip('"\'')
    return ""


def _run_public(r):
    st = r.get("status") or "offline"
    if st == "working":
        status = "running"
    elif r.get("_awaiting"):
        status = "needs_input"
    else:
        status = "succeeded"
    summary = (r.get("_turnSummary") or "").strip()
    if len(summary) > 300:
        summary = summary[:300]
    return {
        "session": r["id"],
        "title": r.get("title") or "定时任务",
        "status": status,
        "startedAt": int(r.get("_createdAt") or 0),
        "lastActivityAt": int(r.get("lastActivityAt") or 0),
        "summary": summary,
        "archived": bool(r.get("archived")),
    }


def build_schedules():
    """桌面端定时任务列表（scheduled-tasks.json）+ 每个任务的运行会话（session 记录带 scheduledTaskId）。"""
    recs = _all_records()
    runs_by_task = {}
    for r in recs.values():
        tid = r.get("scheduledTaskId") or ""
        if tid:
            runs_by_task.setdefault(tid, []).append(r)
    tasks = []
    seen_files = set()
    for root in _session_store_roots():
        for p in glob.glob(os.path.join(root, "*", "*", "scheduled-tasks.json")):
            rp = os.path.realpath(p)
            if rp in seen_files:
                continue
            seen_files.add(rp)
            try:
                with open(p, encoding="utf-8") as f:
                    o = json.load(f)
            except Exception:
                continue
            for t in (o.get("scheduledTasks") or []):
                if not isinstance(t, dict) or not t.get("id"):
                    continue
                tid = t["id"]
                cron = t.get("cronExpression") or ""
                fire_raw = t.get("fireAt")
                fire_ms = 0
                if isinstance(fire_raw, (int, float)) and fire_raw > 0:
                    fire_ms = int(fire_raw)
                elif isinstance(fire_raw, str) and fire_raw:
                    fire_ms = _iso_ms(fire_raw)
                enabled = bool(t.get("enabled", True))
                next_ms = 0
                if enabled:
                    if cron:
                        next_ms = _cron_next_ms(cron)
                    elif fire_ms > int(time.time() * 1000):
                        next_ms = fire_ms
                runs = [_run_public(r) for r in runs_by_task.get(tid, [])]
                runs.sort(key=lambda x: -(x.get("startedAt") or 0))
                tasks.append({
                    "id": tid,
                    "title": t.get("displayName") or tid,
                    "description": _skill_description(t.get("filePath")),
                    "enabled": enabled,
                    "cron": cron,
                    "fireAt": fire_ms,
                    "nextRunAt": next_ms,
                    "lastRunAt": _iso_ms(t.get("lastRunAt")),
                    "createdAt": int(t.get("createdAt") or 0),
                    "cwd": t.get("cwd") or "",
                    "workspace": _ws_name(t.get("cwd") or ""),
                    "runs": runs[:8],
                })
    tasks.sort(key=lambda x: (-(x.get("nextRunAt") or 0), -(x.get("createdAt") or 0), x.get("id") or ""))
    return tasks


SCHED_HELPER_FILE = os.path.join(BASE_DIR, "schedules_helper.json")
_sched_mut_lock = threading.Lock()


def _sched_helper_sid():
    try:
        with open(SCHED_HELPER_FILE, encoding="utf-8") as f:
            sid = (json.load(f) or {}).get("sid") or ""
    except Exception:
        sid = ""
    if sid and find_session(sid):
        return sid
    return ""


def _sched_helper_save(sid):
    try:
        with open(SCHED_HELPER_FILE, "w", encoding="utf-8") as f:
            json.dump({"sid": sid}, f)
    except Exception:
        pass


def _sched_helper_send(text):
    """把操作指令发给桌面端的「手机定时任务助手」会话（没有就新建），返回 (sid, err)。"""
    sid = _sched_helper_sid()
    if sid:
        # 上一轮还没收尾时稍等，避免消息排队/发送失败
        for _ in range(15):
            s = find_session(sid)
            if not s or s.get("status") != "working":
                break
            time.sleep(1.0)
        try:
            res = send_to_session(sid, text)
        except HelperError as e:
            return "", "发送给定时助手失败: %s" % e
        if res.get("ok"):
            return sid, ""
        return "", res.get("error") or "发送给定时助手失败"
    ws = "aaa"
    try:
        lay = build_layout().get("layout") or []
        names = []
        for sec in lay:
            if sec.get("kind") == "sessions":
                for w in (sec.get("workspaces") or []):
                    names.append(w.get("name") or "")
            else:
                for s in (sec.get("sessions") or []):
                    names.append(s.get("workspace") or "")
        if "aaa" in names:
            ws = "aaa"
        elif names:
            ws = names[0]
    except Exception:
        pass
    try:
        st = helper.call({"cmd": "sid"}, timeout=25)
    except HelperError as e:
        return "", "桌面端未运行: %s" % e
    if not st.get("ok"):
        return "", "桌面端未运行"
    prev = st.get("active_sid") or ""
    r = helper.call({"cmd": "new", "ws_b64": b64(ws), "prev_sid": prev}, timeout=40)
    if not r.get("ok"):
        msg = {"workspace_button_not_found": "桌面侧栏里找不到工作区的新建按钮",
               "no_new_session": "新建会话超时"}.get(r.get("err"), "新建助手会话失败: %s" % r.get("err"))
        return "", msg
    try:
        _send_via_helper(text, [], [])
    except HelperError as e:
        return "", "发送给定时助手失败: %s" % e
    sid2 = r.get("sid") or ""
    if not sid2:
        for _ in range(40):
            time.sleep(0.3)
            try:
                st2 = helper.call({"cmd": "sid"}, timeout=20)
            except HelperError:
                continue
            s2 = st2.get("active_sid") or ""
            if s2 and s2 != prev:
                sid2 = s2
                break
    if not sid2:
        return "", "未能获取助手会话 ID"
    _sched_helper_save(sid2)
    _bust_records()
    return sid2, ""


def _sched_file_ids():
    ids = {}
    for root in _session_store_roots():
        for p in glob.glob(os.path.join(root, "*", "*", "scheduled-tasks.json")):
            try:
                with open(p, encoding="utf-8") as f:
                    o = json.load(f)
            except Exception:
                continue
            for t in (o.get("scheduledTasks") or []):
                if isinstance(t, dict) and t.get("id"):
                    ids[t["id"]] = t
    return ids


def _sched_wait(check, timeout=90):
    deadline = time.time() + timeout
    while time.time() < deadline:
        _bust_records()
        try:
            if check():
                return True
        except Exception:
            pass
        # 助手会话若弹出审批按钮（Allow 等），自动点允许
        try:
            r = helper.call({"cmd": "actions"}, timeout=15)
            for a in (r.get("actions") or []):
                if re.search(r"allow|approve|允许|批准|yes", a, re.I):
                    helper.call({"cmd": "click_action", "name_b64": b64(a)}, timeout=15)
                    break
        except Exception:
            pass
        time.sleep(1.2)
    return False


def _schedule_create_natural(text):
    """自然语言建定时任务：把用户原话交给桌面端助手会话，由 Claude 理解后调用官方工具创建。"""
    now = datetime.now().astimezone()
    weekday_cn = "一二三四五六日"[now.weekday()]
    base_id = "phone-" + format(int(time.time() * 1000), "x")
    with _sched_mut_lock:
        before = set(_sched_file_ids().keys())
        tid = base_id
        n = 2
        while tid in before:
            tid = "%s-%d" % (base_id, n)
            n += 1
        msg = (
            "现在时间：%s（周%s，UTC%s）。请根据下面用户的要求，立即使用 mcp__scheduled-tasks__create_scheduled_task "
            "工具创建定时任务（若该工具尚未加载，先用 ToolSearch 加载它；不要询问用户，按最合理的理解直接创建）。\n"
            "用户要求：%s\n"
            '参数建议：taskId 用 "%s"；title 用简短中文标题；description 用一句话描述；'
            "prompt 写成完整、自包含的执行指令（每次运行都是全新会话，要包含用户希望做什么、输出什么）；"
            'cronExpression 用 5 字段本地时间（如每天 9 点 "0 9 * * *"，工作日 "0 9 * * 1-5"），'
            "一次性任务用带时区的 fireAt ISO 时间；用户没指定时间则用合理时间或仅手动（不设 cron/fireAt）。"
            "工具调用成功后只回复「已创建」。"
        ) % (now.strftime("%Y-%m-%d %H:%M"), weekday_cn, now.strftime("%z")[:3], text, tid)
        sid, err = _sched_helper_send(msg)
        if err:
            return {"ok": False, "error": err}
        new_id = {"id": ""}

        def _check():
            cur = _sched_file_ids()
            added = [k for k in cur.keys() if k not in before]
            if added:
                new_id["id"] = added[-1]
                return True
            return False

        ok = _sched_wait(_check, timeout=120)
        if not ok:
            return {"ok": False, "error": "等待桌面端创建超时（请到桌面端查看「手机定时任务助手」会话）"}
    _bust_records()
    return {"ok": True, "id": new_id["id"]}


def schedule_create(req):
    natural = str(req.get("text") or "").strip()
    if natural:
        return _schedule_create_natural(natural)
    # 结构化参数模式：让桌面端助手会话调用官方 create_scheduled_task 工具
    title = str(req.get("title") or "").strip()
    prompt = str(req.get("prompt") or "").strip()
    if not title or not prompt:
        return {"ok": False, "error": "标题和提示词不能为空"}
    kind = str(req.get("kind") or "manual").strip()
    cron = ""
    fire_at = ""
    hh = mm = ""
    if kind in ("daily", "weekday", "weekly", "once"):
        tm = str(req.get("time") or "09:00").strip()
        m = re.match(r"^(\d{1,2}):(\d{2})$", tm)
        if not m or int(m.group(1)) > 23 or int(m.group(2)) > 59:
            return {"ok": False, "error": "时间格式应为 HH:mm"}
        hh = str(int(m.group(1)))
        mm = str(int(m.group(2)))
    if kind == "daily":
        cron = "%s %s * * *" % (mm, hh)
    elif kind == "weekday":
        cron = "%s %s * * 1-5" % (mm, hh)
    elif kind == "weekly":
        try:
            dow = int(req.get("dow", 1))
        except Exception:
            dow = 1
        if not 0 <= dow <= 6:
            return {"ok": False, "error": "星期取值错误"}
        cron = "%s %s * * %d" % (mm, hh, dow)
    elif kind == "once":
        ds = str(req.get("date") or "").strip()
        md = re.match(r"^(\d{4})-(\d{1,2})-(\d{1,2})$", ds)
        if not md:
            return {"ok": False, "error": "日期格式应为 YYYY-MM-DD"}
        try:
            dt = datetime(int(md.group(1)), int(md.group(2)), int(md.group(3)), int(hh), int(mm))
        except ValueError:
            return {"ok": False, "error": "日期无效"}
        if int(dt.timestamp() * 1000) <= int(time.time() * 1000) + 30000:
            return {"ok": False, "error": "一次性任务时间必须在未来"}
        fire_at = dt.astimezone().isoformat(timespec="seconds")
    elif kind != "manual":
        return {"ok": False, "error": "不支持的重复类型"}
    tid = re.sub(r"[^a-z0-9-]", "", str(req.get("id") or "").strip().lower())
    if len(tid) < 2:
        tid = "phone-" + format(int(time.time() * 1000), "x")
    desc = str(req.get("desc") or "").strip()
    if not desc:
        desc = (prompt.splitlines()[0] if prompt else title)[:60]
    lines = [
        "请立即使用 mcp__scheduled-tasks__create_scheduled_task 工具创建定时任务（若该工具尚未加载，"
        "先用 ToolSearch 加载它；不要询问用户，直接调用）：",
        'taskId: "%s"' % tid,
        "title: %s" % json.dumps(title, ensure_ascii=False),
        "description: %s" % json.dumps(desc, ensure_ascii=False),
        "prompt: %s" % json.dumps(prompt, ensure_ascii=False),
    ]
    if cron:
        lines.append('cronExpression: "%s"（本地时间）' % cron)
    elif fire_at:
        lines.append('fireAt: "%s"' % fire_at)
    else:
        lines.append("不设置 cronExpression 和 fireAt（仅手动运行）。")
    lines.append("工具调用成功后只回复「已创建」。")
    text = "\n".join(lines)
    with _sched_mut_lock:
        ids = _sched_file_ids()
        base_id = tid
        n = 2
        while tid in ids:
            tid = "%s-%d" % (base_id, n)
            n += 1
        text = text.replace('taskId: "%s"' % base_id, 'taskId: "%s"' % tid, 1)
        before = set(ids.keys())
        sid, err = _sched_helper_send(text)
        if err:
            return {"ok": False, "error": err}
        actual = {"id": tid}

        def _check_created():
            cur = _sched_file_ids()
            added = [k for k in cur.keys() if k not in before]
            if added:
                # 桌面端在 taskId 目录已存在时可能自动改名（如末尾加 -2），以实际新增的 id 为准
                actual["id"] = added[-1]
                return True
            return False

        ok = _sched_wait(_check_created, timeout=90)
        if not ok:
            return {"ok": False, "error": "等待桌面端创建超时（请到桌面端查看「手机定时任务助手」会话）"}
        tid = actual["id"]
    _bust_records()
    return {"ok": True, "id": tid, "session": sid}


def schedule_delete(req):
    """手机端删除定时任务：让桌面端助手会话调用官方 delete_scheduled_task 工具。"""
    tid = str(req.get("id") or "").strip()
    if not tid:
        return {"ok": False, "error": "缺少任务 id"}
    with _sched_mut_lock:
        ids = _sched_file_ids()
        if tid not in ids:
            return {"ok": True, "id": tid, "already": True}
        title = ids[tid].get("displayName") or tid
        text = ("请立即使用 mcp__scheduled-tasks__delete_scheduled_task 工具删除定时任务 taskId=\"%s\"（%s）"
                "（若工具尚未加载先用 ToolSearch 加载；不要询问用户，直接调用）。删除成功后只回复「已删除」。" % (
                    tid, title))
        sid, err = _sched_helper_send(text)
        if err:
            return {"ok": False, "error": err}
        ok = _sched_wait(lambda: tid not in _sched_file_ids(), timeout=90)
        if not ok:
            return {"ok": False, "error": "等待桌面端删除超时（请到桌面端查看「手机定时任务助手」会话）"}
    _bust_records()
    return {"ok": True, "id": tid}


# ---------------------------------------------------------------- transcript

TRANSCRIPT_WINDOW = 60      # first-screen window (after=0) and before/limit default
TRANSCRIPT_MAX_LIMIT = 200
TRANSCRIPT_MAX_GAP = 400    # after= gap larger than this is clamped to the latest window
MAX_THINKING_CHARS = 3000   # each assistant turn's merged thinking block is capped (head + tail)
MAX_PLAN_CHARS = 12000      # ExitPlanMode plan text cap (head + tail)
PLAN_SEEN_PREFIX = "__plan__:"
TURN_THINK_KEY = "__turn_thinking__"
TURN_THINK_RAW = "__turn_thinking_raw__"
LAST_TODO_KEY = "__last_todo__"   # 最近一张任务清单卡片在 items 中的下标（原地更新用）

_cache_lock = threading.Lock()
_cache = OrderedDict()  # path -> {"ident", "offset", "items", "seen", "rev", "chars", "dirty_from"}
_cache_locks = {}  # path -> Lock serializing incremental parses (HTTP threads + push watcher)
CACHE_MAX_PATHS = 60
CACHE_MAX_CHARS = 40_000_000


def _cache_touch(path):
    """Move path to MRU end and evict least-recently-used transcripts beyond the budget."""
    with _cache_lock:
        ent = _cache.get(path)
        if ent is None:
            return
        try:
            _cache.move_to_end(path)
        except Exception:
            pass
        total = sum(e.get("chars", 0) for e in _cache.values())
        while len(_cache) > CACHE_MAX_PATHS or (total > CACHE_MAX_CHARS and len(_cache) > 1):
            old_path, old_ent = next(iter(_cache.items()))
            if old_path == path:
                break
            _cache.pop(old_path, None)
            total -= old_ent.get("chars", 0)


def _transcript_lock(path):
    with _cache_lock:
        lk = _cache_locks.get(path)
        if lk is None:
            lk = _cache_locks[path] = threading.Lock()
            if len(_cache_locks) > 240:
                for k in list(_cache_locks.keys()):
                    if k != path and k not in _cache:
                        _cache_locks.pop(k, None)
        return lk


def clean_ws(s):
    return re.sub(r"[\u200b\ufeff\u200d]", "", s or "").strip()


def _cap_text(s, limit=MAX_THINKING_CHARS):
    """Cap long text keeping head + tail. Returns (text, truncated)."""
    if len(s) <= limit:
        return s, False
    head = limit * 3 // 4
    tail = limit - head
    omitted = len(s) - head - tail
    return (s[:head].rstrip() + "\n…（中间省略 %d 字）…\n" % omitted + s[-tail:].lstrip()), True


IMAGE_EXT_RE = re.compile(r"\.(png|jpe?g|gif|webp|bmp)$", re.I)
MIME_BY_EXT = {
    ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".gif": "image/gif",
    ".webp": "image/webp", ".bmp": "image/bmp", ".svg": "image/svg+xml",
    ".pdf": "application/pdf", ".txt": "text/plain; charset=utf-8", ".md": "text/plain; charset=utf-8",
    ".csv": "text/csv; charset=utf-8", ".json": "application/json", ".zip": "application/zip",
    ".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    ".xls": "application/vnd.ms-excel",
    ".docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ".pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    ".mp4": "video/mp4", ".webm": "video/webm",
}

_embed_lock = threading.Lock()
_embed_store = {}  # ref -> (media_type, base64_data)


def _remember_embed(media, data):
    ref = hashlib.sha1((media + "|" + data).encode("ascii", "ignore")).hexdigest()[:20]
    with _embed_lock:
        if len(_embed_store) > 300:
            for k in list(_embed_store.keys())[:80]:
                _embed_store.pop(k, None)
        _embed_store[ref] = (media, data)
    return ref


def _embed_get(ref):
    with _embed_lock:
        return _embed_store.get(ref)


def _track(track, idx):
    if track is not None and idx < track[0]:
        track[0] = idx


# 桌面端注入到 user 记录里的内部块（不是用户输入的内容）：显示时应剥离/整条隐藏
_INJECTED_TAGS = (
    "system-reminder", "task-notification", "local-command-caveat", "local-command-stdout",
    "side-sessions-event", "cross-session-message", "user-prompt-submit-hook",
)
_INJECTED_RES = [re.compile(r"<%s>.*?</%s>" % (tag, tag), re.S) for tag in _INJECTED_TAGS]


def _strip_injected(s):
    out = s or ""
    for rx in _INJECTED_RES:
        out = rx.sub("", out)
    return out


def _xml_tag(s, name):
    m = re.search(r"<%s>(.*?)</%s>" % (name, name), s or "", re.S)
    return m.group(1).strip() if m else ""


TURN_ACTS_KEY = "__turn_acts__"
DOC_ART_EXT = (".md", ".markdown", ".txt", ".pdf", ".docx", ".xlsx", ".pptx", ".csv")


def _reset_turn(seen):
    seen.pop(TURN_THINK_KEY, None)
    seen.pop(TURN_THINK_RAW, None)
    seen.pop(TURN_ACTS_KEY, None)
    for k in [k for k in list(seen.keys()) if isinstance(k, str) and k.startswith("__pending__:")]:
        seen.pop(k, None)


def _acts_state(seen):
    st = seen.get(TURN_ACTS_KEY)
    if not isinstance(st, dict):
        st = {"edited": [], "created": [], "commands": 0, "stuck": 0, "other": 0,
              "added": 0, "removed": 0, "text_idx": None, "actions_idx": None}
        seen[TURN_ACTS_KEY] = st
    return st


def _acts_payload(st):
    return {
        "edited": len(st["edited"]),
        "created": len(st["created"]),
        "commands": st["commands"],
        "stuck": st["stuck"],
        "other": st["other"],
        "added": st["added"],
        "removed": st["removed"],
    }


def _acts_apply(items, seen, track, ts, changed_ref):
    """把本轮工具操作汇总挂到最后一条助手文本消息下面（没有文本时用单独的 actions 条目）。"""
    st = seen.get(TURN_ACTS_KEY)
    if not isinstance(st, dict):
        return
    pl = _acts_payload(st)
    if not any(pl.values()):
        return
    tidx = st.get("text_idx")
    aidx = st.get("actions_idx")
    target = None
    if isinstance(tidx, int) and 0 <= tidx < len(items) and items[tidx].get("kind") == "text":
        target = tidx
        if isinstance(aidx, int) and aidx != tidx and 0 <= aidx < len(items) and items[aidx].get("kind") == "actions":
            if items[aidx].get("acts") is not None:
                items[aidx].pop("acts", None)
                _track(track, aidx)
                changed_ref[0] = True
    else:
        if isinstance(aidx, int) and 0 <= aidx < len(items) and items[aidx].get("kind") == "actions":
            target = aidx
        else:
            target = len(items)
            items.append({"role": "assistant", "kind": "actions", "ts": ts})
            st["actions_idx"] = target
            _track(track, target)
            changed_ref[0] = True
    it = items[target]
    if it.get("acts") != pl:
        it["acts"] = pl
        _track(track, target)
        changed_ref[0] = True


def _acts_on_tool_use(items, seen, track, ts, b):
    tname = b.get("name") or ""
    tid = b.get("id") or ""
    inp = b.get("input") if isinstance(b.get("input"), dict) else {}
    if tid:
        tpath = inp.get("file_path") or inp.get("path") or ""
        tdet = _tool_detail(tname, inp)
        seen["__toolinfo__:" + tid] = {"name": tname, "path": tpath}
        seen["__pending__:" + tid] = {"name": tname, "path": tpath, "detail": tdet, "started": _iso_ms(ts)}
    st = _acts_state(seen)
    if tname in ("Bash", "PowerShell", "bash"):
        st["commands"] += 1
    elif tname not in ("Edit", "Write", "MultiEdit", "NotebookEdit"):
        st["other"] += 1
    if not any((st["edited"], st["created"], st["commands"], st["other"], st["stuck"], st["added"], st["removed"])):
        return False
    ch = [False]
    _acts_apply(items, seen, track, ts, ch)
    return ch[0]


def _acts_on_tool_result(items, seen, track, ts, tname, tur):
    if tname not in ("Edit", "Write", "MultiEdit", "NotebookEdit", "Bash", "PowerShell", "bash"):
        return False
    st = _acts_state(seen)
    art_added = False
    if tname in ("Edit", "Write", "MultiEdit", "NotebookEdit"):
        fp = tur.get("filePath") or ""
        if not fp:
            fp = ts or tname
        # 文档类产物（.md/.pdf/.docx 等）：在聊天里生成可点开的文件卡片（每轮每个文件一次）
        if isinstance(fp, str) and os.path.splitext(fp)[1].lower() in DOC_ART_EXT and os.path.isfile(fp):
            arts = st.get("artifacts")
            if not isinstance(arts, list):
                arts = []
                st["artifacts"] = arts
            if fp not in arts:
                arts.append(fp)
                normp = fp.replace("\\", "/")
                _track(track, len(items))
                items.append({
                    "role": "assistant",
                    "kind": "files",
                    "caption": "",
                    "files": [{"path": normp, "name": os.path.basename(fp),
                               "image": bool(IMAGE_EXT_RE.search(normp))}],
                    "ts": ts,
                })
                art_added = True
        is_create = False
        if tname == "Write":
            typ = str(tur.get("type") or "")
            is_create = (typ == "create") or (tur.get("originalFile") is None and typ != "update")
        if is_create:
            if fp not in st["created"]:
                st["created"].append(fp)
        else:
            if fp not in st["edited"] and fp not in st["created"]:
                st["edited"].append(fp)
        sp = tur.get("structuredPatch")
        if isinstance(sp, list):
            for h in sp:
                if not isinstance(h, dict):
                    continue
                for ln in (h.get("lines") or []):
                    if not isinstance(ln, str) or not ln:
                        continue
                    if ln.startswith("+"):
                        st["added"] += 1
                    elif ln.startswith("-"):
                        st["removed"] += 1
        elif tname == "Write" and is_create:
            content = tur.get("content") or ""
            if isinstance(content, str) and content:
                st["added"] += content.count("\n") + 1
    elif tur.get("interrupted"):
        st["stuck"] += 1
    ch = [False]
    _acts_apply(items, seen, track, ts, ch)
    return ch[0] or art_added


def _tool_result_images(b, tur):
    out = []
    c = b.get("content")
    if isinstance(c, list):
        for x in c:
            if isinstance(x, dict) and x.get("type") == "image":
                src = x.get("source") or {}
                if src.get("type") == "base64" and src.get("data"):
                    media = src.get("media_type") or "image/png"
                    data = src.get("data") or ""
                    if len(data) <= 12_000_000:
                        out.append({"media_type": media, "ref": _remember_embed(media, data)})
    if not out and isinstance(tur, dict) and tur.get("type") == "image":
        f = tur.get("file") or {}
        data = f.get("base64") or ""
        if isinstance(data, str) and data and len(data) <= 12_000_000:
            media = f.get("mimeType") or "image/png"
            out.append({"media_type": media, "ref": _remember_embed(media, data)})
    return out


def _base_name(p):
    p = (p or "").replace("\\", "/").rstrip("/")
    return p.rsplit("/", 1)[-1] if p else ""


_MD_LINK_RE = re.compile(r"\]\(\s*<?([^)\n>]+)>?\s*\)")


def _norm_link_path(raw):
    """把文案里 markdown 链接的目标解析成本机文件路径（支持 D:/x、file:///D:/x、相对路径）；非文件链接返回空。"""
    s0 = (raw or "").strip().strip("<>").strip()
    if not s0:
        return ""
    low = s0.lower()
    if low.startswith("http://") or low.startswith("https://") or low.startswith("mailto:") or s0.startswith("#"):
        return ""
    if low.startswith("devweb://"):
        return ""
    s1 = s0
    if low.startswith("file:///"):
        s1 = unquote(s0[8:])
        if s1.startswith("/") and len(s1) > 3 and s1[2] == ":":
            s1 = s1[1:]
    elif "://" in s0:
        return ""
    else:
        s1 = unquote(s0)
    s1 = s1.split("#", 1)[0].split("?", 1)[0].strip()
    if s1.startswith("/") and len(s1) > 3 and s1[2] == ":":
        s1 = s1[1:]
    if not s1:
        return ""
    return s1


def _short(s, n=48):
    s = " ".join(str(s or "").split())
    if len(s) > n:
        s = s[:n - 1] + "…"
    return s


def _tool_detail(name, inp):
    """从工具入参里提取用于动作条的细节（命令首行/搜索词/URL/子代理描述等）。"""
    if not isinstance(inp, dict):
        return ""
    if name in ("Bash", "PowerShell", "bash"):
        # 桌面端显示的是这次调用的原始描述（description），没有才退回通用文案
        desc = inp.get("description")
        if isinstance(desc, str) and desc.strip():
            return " ".join(desc.strip().split())[:200]
        return ""
    if name in ("Grep", "Glob"):
        return _short(inp.get("pattern") or "", 36)
    if name == "WebFetch":
        return _short(inp.get("url") or "", 56)
    if name == "WebSearch":
        return _short(inp.get("query") or "", 36)
    if name in ("Task", "Agent"):
        return _short(inp.get("description") or inp.get("subagent_type") or "", 36)
    if name == "Skill":
        return _short(inp.get("skill") or inp.get("name") or "", 30)
    if name == "SendUserFile":
        fs = inp.get("files") or []
        if isinstance(fs, list) and fs:
            return _base_name(fs[0])
    if name == "ExitPlanMode":
        return "计划"
    return ""


def _activity_label(name, path="", detail=""):
    """与桌面端一致的英文动作描述（不做翻译，细节用原始命令/文件名/搜索词）。"""
    base = _base_name(path)
    d = detail or ""
    if name in ("Bash", "PowerShell", "bash"):
        return d if d else "Running a command"
    if name == "Read":
        return ("Reading " + (base or d)) if (base or d) else "Reading a file"
    if name in ("Edit", "MultiEdit", "NotebookEdit"):
        return ("Editing " + base) if base else "Editing a file"
    if name == "Write":
        return ("Writing " + base) if base else "Writing a file"
    if name == "Grep":
        return ("Searching " + d) if d else "Searching files"
    if name == "Glob":
        return ("Finding " + d) if d else "Finding files"
    if name == "WebFetch":
        return ("Fetching " + d) if d else "Fetching a web page"
    if name == "WebSearch":
        return ("Searching the web for " + d) if d else "Searching the web"
    if name in ("Task", "Agent"):
        return d if d else "Running an agent"
    if name == "Skill":
        return ("Running skill " + d) if d else "Running a skill"
    if name == "SendUserFile":
        return ("Sending " + d) if d else "Sending files"
    if name == "ExitPlanMode":
        return "Presenting a plan"
    if name == "mcp__ccd_turn__update_plan":
        return "Updating the task list"
    if name == "mcp__ccd_turn__wrap_up":
        return "Wrapping up"
    if name.startswith("mcp__"):
        return "Running tool " + name.split("__")[-1]
    return ("Running " + name) if name else "Working"


def _current_activity(seen, status, busy_since=0):
    """当前动作（未完成 tool_use 的详细描述）；计时从整轮进入 busy 的时间累计，不随动作切换归零。"""
    if status != "working":
        return None
    seen = seen or {}
    best = None
    for k, v in seen.items():
        if isinstance(k, str) and k.startswith("__pending__:") and isinstance(v, dict):
            if best is None or int(v.get("started") or 0) < int(best.get("started") or 0):
                best = v
    start = int(busy_since or 0)
    if start <= 0:
        start = int(seen.get("__last_ts__") or 0)
    if not isinstance(best, dict):
        return {"tool": "", "label": "Thinking", "startedAt": start}
    name = best.get("name") or ""
    return {
        "tool": name,
        "label": _activity_label(name, best.get("path") or "", best.get("detail") or ""),
        "startedAt": start,
        "toolStartedAt": int(best.get("started") or 0),
    }


def _activity_for_path(path, status, busy_since=0):
    if not path or status != "working":
        return None
    with _cache_lock:
        ent = _cache.get(path)
    if ent is None:
        return None
    try:
        return _current_activity(ent.get("seen") or {}, status, busy_since)
    except Exception:
        return None


def _consume_record(o, items, seen, track=None):
    """Consume one JSONL record. Returns True if items was appended to or updated.
    track (optional [int]) receives the lowest item index appended/updated."""
    if o.get("isSidechain"):
        return False
    t = o.get("type")
    ts = o.get("timestamp")
    if ts:
        _tsms = _iso_ms(ts)
        if _tsms > 0:
            seen["__last_ts__"] = _tsms
    if t == "attachment":
        # 用户在 Claude 工作期间发来的中途消息（桌面端 absorbed_mid_turn）：transcript 里没有普通
        # user 记录，只有 queued_command attachment，这里还原成用户消息显示
        att = o.get("attachment")
        if isinstance(att, dict) and att.get("type") == "queued_command" and att.get("humanTurn") is True:
            raw = att.get("prompt")
            qtxt = ""
            if isinstance(raw, str):
                qtxt = raw
            elif isinstance(raw, list):
                qtxt = "\n".join((b.get("text") or "") for b in raw
                                 if isinstance(b, dict) and b.get("type") == "text")
            qtxt = _strip_injected(qtxt).strip()
            qkey = ("__queued__", o.get("uuid") or att.get("delivery_id") or ts or "")
            if qtxt and qkey not in seen:
                seen[qkey] = len(items)
                _track(track, len(items))
                items.append({"role": "user", "kind": "text", "text": qtxt, "ts": ts})
                _reset_turn(seen)
                return True
        return False
    if t == "user":
        if o.get("isMeta"):
            return False
        msg = o.get("message") or {}
        content = msg.get("content")
        texts = []
        images = []
        plan_changed = False
        shots_changed = False
        acts_changed = False
        if isinstance(content, str):
            if content.strip():
                texts = [content]
        elif isinstance(content, list):
            for b in content:
                if not isinstance(b, dict):
                    continue
                if b.get("type") == "text" and clean_ws(b.get("text")):
                    texts.append(b.get("text"))
                elif b.get("type") == "image":
                    src = b.get("source") or {}
                    if src.get("type") == "base64" and src.get("data"):
                        media = src.get("media_type") or "image/png"
                        data = src.get("data") or ""
                        if len(data) <= 12_000_000:
                            images.append({
                                "media_type": media,
                                "ref": _remember_embed(media, data),
                            })
                elif b.get("type") == "tool_result":
                    tid = b.get("tool_use_id") or ""
                    if tid:
                        seen.pop("__pending__:" + tid, None)
                    # ExitPlanMode 的结果：更新对应计划卡片状态（待确认 → 已批准/未采纳）
                    pidx = seen.get(PLAN_SEEN_PREFIX + tid) if tid else None
                    if isinstance(pidx, int) and 0 <= pidx < len(items) and items[pidx].get("kind") == "plan":
                        rtxt = b.get("content")
                        if isinstance(rtxt, list):
                            rtxt = "\n".join((x.get("text") or "") for x in rtxt if isinstance(x, dict))
                        low = str(rtxt or "")[:300].lower()
                        if "approved your plan" in low:
                            st = "approved"
                        elif (b.get("is_error") or "doesn't want to proceed" in low or "rejected" in low or
                              "keep planning" in low or "hasn't approved" in low):
                            st = "rejected"
                        else:
                            st = "closed"
                        if items[pidx].get("status") != st:
                            items[pidx]["status"] = st
                            _track(track, pidx)
                            plan_changed = True
                    # 工具结果：Read 图片/截图 → 作为图片消息展示；Edit/Write/Bash → 操作汇总
                    ti = seen.get("__toolinfo__:" + tid) if tid else None
                    tname = ti.get("name") if isinstance(ti, dict) else ""
                    tpath = ti.get("path") if isinstance(ti, dict) else ""
                    tur = o.get("toolUseResult")
                    if isinstance(tur, dict) and tname:
                        if _acts_on_tool_result(items, seen, track, ts, tname, tur):
                            acts_changed = True
                    if tid and ("__imgtr__:" + tid) not in seen:
                        pics = _tool_result_images(b, tur)
                        if pics:
                            seen["__imgtr__:" + tid] = True
                            cap = _base_name(tpath)
                            if (items and items[-1].get("kind") == "image" and
                                    len(items[-1].get("images") or []) < 24):
                                # 同一轮连续查看的截图合并成一条图片消息（手机上排成一排小缩略图）
                                items[-1]["images"].extend(pics)
                                if cap and not items[-1].get("caption"):
                                    items[-1]["caption"] = cap
                                _track(track, len(items) - 1)
                            else:
                                _track(track, len(items))
                                items.append({
                                    "role": "assistant",
                                    "kind": "image",
                                    "images": pics,
                                    "caption": cap,
                                    "ts": ts,
                                })
                            shots_changed = True
        if texts and not images:
            raw_txt = "\n".join(texts)
            stripped = raw_txt.strip()
            if stripped.startswith("<scheduled-task ") and "</scheduled-task>" in stripped:
                # 定时任务运行会话的首条消息：去掉内部说明样板，只保留任务提示词
                sm = re.match(r'<scheduled-task\s+name="([^"]*)"[^>]*>(.*?)</scheduled-task>', stripped, re.S)
                sname = sm.group(1) if sm else ""
                sbody = sm.group(2).strip() if sm else stripped
                marker = "correct output."
                if marker in sbody:
                    sbody = sbody.split(marker, 1)[1].strip()
                _track(track, len(items))
                items.append({"role": "assistant", "kind": "trigger", "name": sname, "text": sbody, "ts": ts})
                return True
            if o.get("isCompactSummary"):
                # /compact 后自动生成的续接摘要：单独卡片展示，去掉夹带的 system-reminder 块
                cleaned = _strip_injected(raw_txt).strip()
                if cleaned:
                    _track(track, len(items))
                    items.append({
                        "role": "assistant",
                        "kind": "summary",
                        "text": cleaned,
                        "ts": ts,
                    })
                    return True
                return plan_changed
            if stripped.startswith("<command-name>") or stripped.startswith("<command-message>"):
                cname = _xml_tag(stripped, "command-name") or _xml_tag(stripped, "command-message")
                if cname:
                    if not cname.startswith("/"):
                        cname = "/" + cname
                    cargs = _strip_injected(_xml_tag(stripped, "command-args")).strip()
                    cmd_text = (cname + (" " + cargs if cargs else "")).strip()
                    _track(track, len(items))
                    items.append({"role": "user", "kind": "text", "text": cmd_text, "ts": ts})
                    _reset_turn(seen)
                    return True
                return plan_changed
            cleaned = _strip_injected(raw_txt).strip()
            texts = [cleaned] if cleaned else []
        elif texts:
            cleaned = _strip_injected("\n".join(texts)).strip()
            texts = [cleaned] if cleaned else []
        if not texts and not images:
            return plan_changed or shots_changed or acts_changed
        item = {
            "role": "user",
            "kind": "text",
            "text": "\n".join(texts),
            "ts": ts,
        }
        if images:
            item["images"] = images
        _track(track, len(items))
        items.append(item)
        # a visible user message starts a new turn: stop merging thinking into the previous block
        _reset_turn(seen)
        return True
    if t != "assistant":
        return False
    msg = o.get("message") or {}
    mid = msg.get("id") or o.get("uuid") or ""
    bidx = o.get("apiBlockIndex", 0)
    content = msg.get("content")
    if not isinstance(content, list):
        return False
    changed = False
    for b in content:
        if not isinstance(b, dict):
            continue
        bt = b.get("type")
        if bt == "tool_use":
            if _acts_on_tool_use(items, seen, track, ts, b):
                changed = True
        if bt == "text":
            txt = b.get("text") or ""
            if not clean_ws(txt):
                continue
            if txt.startswith("<routine_summary>"):
                rm = re.match(r"<routine_summary>(.*?)</routine_summary>\s*(.*)", txt, re.S)
                if rm:
                    inner = rm.group(1).strip()
                    rest = rm.group(2).strip()
                    txt = rest if rest else inner
            key = (mid, bidx, "text")
            if key in seen:
                idx = seen[key]
                if items[idx].get("text") != txt:
                    items[idx]["text"] = txt
                    _track(track, idx)
                    changed = True
            else:
                idx = len(items)
                seen[key] = idx
                _track(track, idx)
                items.append({
                    "role": "assistant",
                    "kind": "text",
                    "text": txt,
                    "ts": ts,
                })
                changed = True
            st = seen.get(TURN_ACTS_KEY)
            if isinstance(st, dict):
                old_idx = st.get("text_idx")
                if (isinstance(old_idx, int) and old_idx != idx and 0 <= old_idx < len(items) and
                        items[old_idx].get("kind") == "text" and items[old_idx].get("acts") is not None):
                    items[old_idx].pop("acts", None)
                    _track(track, old_idx)
                    changed = True
                st["text_idx"] = idx
                ch = [False]
                _acts_apply(items, seen, track, ts, ch)
                if ch[0]:
                    changed = True
        # thinking 块不解析也不展示（手机端只显示实时动作条），省掉合并/截断的开销
        elif bt == "tool_use" and b.get("name") == "SendUserFile":
            key = (mid, bidx, "files", b.get("id") or "")
            if key in seen:
                continue
            seen[key] = len(items)
            inp = b.get("input") or {}
            files = []
            for fp in (inp.get("files") or []):
                if not isinstance(fp, str) or not fp.strip():
                    continue
                norm = fp.replace("\\", "/")
                files.append({
                    "path": norm,
                    "name": norm.rsplit("/", 1)[-1],
                    "image": bool(IMAGE_EXT_RE.search(norm)),
                })
            if files:
                _track(track, len(items))
                items.append({
                    "role": "assistant",
                    "kind": "files",
                    "caption": inp.get("caption") or "",
                    "files": files,
                    "ts": ts,
                })
                changed = True
        elif bt == "tool_use" and b.get("name") == "ExitPlanMode":
            inp = b.get("input") or {}
            plan = inp.get("plan")
            if not isinstance(plan, str) or not clean_ws(plan):
                # 旧格式/缺 plan 字段时尝试读 planFilePath 指向的计划文件
                pf = inp.get("planFilePath")
                plan = ""
                if isinstance(pf, str) and pf.lower().endswith(".md"):
                    try:
                        with open(pf, encoding="utf-8", errors="replace") as pfh:
                            plan = pfh.read()
                    except Exception:
                        plan = ""
            if isinstance(plan, str) and clean_ws(plan):
                tid = b.get("id") or ""
                key = (mid, bidx, "plan", tid)
                shown, truncated = _cap_text(plan.strip(), MAX_PLAN_CHARS)
                if key in seen:
                    idx = seen[key]
                    if items[idx].get("text") != shown:
                        items[idx]["text"] = shown
                        items[idx]["chars"] = len(plan)
                        if truncated:
                            items[idx]["truncated"] = True
                        else:
                            items[idx].pop("truncated", None)
                        _track(track, idx)
                        changed = True
                else:
                    idx = len(items)
                    seen[key] = idx
                    if tid:
                        seen[PLAN_SEEN_PREFIX + tid] = idx
                    _track(track, idx)
                    it = {
                        "role": "assistant",
                        "kind": "plan",
                        "text": shown,
                        "ts": ts,
                        "status": "pending",
                        "chars": len(plan),
                    }
                    if truncated:
                        it["truncated"] = True
                    items.append(it)
                    changed = True
        elif bt == "tool_use" and b.get("name") in ("mcp__ccd_turn__update_plan", "TodoWrite"):
            # 桌面端「任务清单」（ccd update_plan / TodoWrite）：渲染成勾选进度卡片；
            # 同一份清单的后续更新（仅状态变化）原地替换最近一张卡片，不刷屏
            inp = b.get("input") or {}
            raw = inp.get("todos") if b.get("name") == "TodoWrite" else inp.get("items")
            todos = []
            if isinstance(raw, list):
                for t in raw:
                    if not isinstance(t, dict):
                        continue
                    c = t.get("content") or t.get("activeForm") or ""
                    if not isinstance(c, str) or not clean_ws(c):
                        continue
                    st = t.get("status") or "pending"
                    if st not in ("pending", "in_progress", "completed"):
                        st = "pending"
                    todos.append({"content": c.strip(), "status": st})
            tid = b.get("id") or ""
            key = (mid, bidx, "todo", tid)
            if todos and key not in seen:
                seen[key] = len(items)
                last_idx = seen.get(LAST_TODO_KEY)
                same = False
                if (isinstance(last_idx, int) and 0 <= last_idx < len(items) and
                        items[last_idx].get("kind") == "todo"):
                    prev = items[last_idx].get("todos") or []
                    same = ([x.get("content") for x in prev] == [x.get("content") for x in todos])
                if same:
                    prev = items[last_idx].get("todos") or []
                    if ([x.get("status") for x in prev] != [x.get("status") for x in todos]) or len(prev) != len(todos):
                        items[last_idx]["todos"] = todos
                        _track(track, last_idx)
                        changed = True
                else:
                    idx = len(items)
                    seen[LAST_TODO_KEY] = idx
                    _track(track, idx)
                    items.append({
                        "role": "assistant",
                        "kind": "todo",
                        "todos": todos,
                        "ts": ts,
                    })
                    changed = True
        elif bt == "tool_use" and b.get("name") == "mcp__ccd_turn__wrap_up":
            # 桌面端每轮结束的「下一步」推荐框（recap + ask + 可点按钮）
            inp = b.get("input") or {}
            recap = inp.get("recap") if isinstance(inp.get("recap"), str) else ""
            ask = inp.get("ask") if isinstance(inp.get("ask"), str) else ""
            acts = []
            for a in (inp.get("actions") or []):
                if isinstance(a, dict) and isinstance(a.get("label"), str) and clean_ws(a.get("label")):
                    acts.append({"label": a.get("label").strip(), "action": a.get("action") or ""})
            tid = b.get("id") or ""
            key = (mid, bidx, "wrapup", tid)
            if (clean_ws(recap) or clean_ws(ask) or acts) and key not in seen:
                seen[key] = len(items)
                _track(track, len(items))
                it = {
                    "role": "assistant",
                    "kind": "wrapup",
                    "recap": recap.strip(),
                    "actions": acts,
                    "ts": ts,
                }
                if clean_ws(ask):
                    it["ask"] = ask.strip()
                items.append(it)
                changed = True
        # other tool_use / tool_result / redacted_thinking blocks are not shown on the phone
    return changed


def parse_transcript(path):
    items = []
    seen = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                _consume_record(o, items, seen)
    except FileNotFoundError:
        return []
    return items


def _items_chars(items):
    n = 0
    for it in items:
        n += len(it.get("text") or "") + len(it.get("caption") or "")
    return n


def get_transcript(path):
    """Incremental parse: only lines appended since the last call are processed."""
    with _transcript_lock(path):
        items = _get_transcript_locked(path)
    _cache_touch(path)
    return items


def _get_transcript_locked(path):
    try:
        st = os.stat(path)
    except OSError:
        return []
    ident = (st.st_dev, st.st_ino)
    with _cache_lock:
        ent = _cache.get(path)
    if ent is not None and ent["ident"] == ident and st.st_size >= ent["offset"]:
        if st.st_size == ent["offset"]:
            return ent["items"]
        try:
            with open(path, "rb") as f:
                f.seek(ent["offset"])
                raw = f.read()
        except OSError:
            return ent["items"]
        last_nl = raw.rfind(b"\n")
        if last_nl < 0:
            return ent["items"]
        consumed = last_nl + 1
        track = [1 << 30]
        changed = False
        for line in raw[:consumed].decode("utf-8", "replace").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                o = json.loads(line)
            except Exception:
                continue
            if _consume_record(o, ent["items"], ent["seen"], track):
                changed = True
        ent["offset"] += consumed
        if changed:
            ent["rev"] = ent.get("rev", 0) + 1
            prev_dirty = ent.get("dirty_from")
            ent["dirty_from"] = track[0] if prev_dirty is None else min(prev_dirty, track[0])
            ent["chars"] = _items_chars(ent["items"])
        return ent["items"]
    items = []
    seen = {}
    offset = 0
    changed = False
    try:
        with open(path, "rb") as f:
            while True:
                line = f.readline()
                if not line or not line.endswith(b"\n"):
                    break
                offset += len(line)
                line = line.strip()
                if not line:
                    continue
                try:
                    o = json.loads(line.decode("utf-8", "replace"))
                except Exception:
                    continue
                if _consume_record(o, items, seen):
                    changed = True
    except OSError:
        return []
    ent = {"ident": ident, "offset": offset, "items": items, "seen": seen,
           "rev": 1 if changed else 0, "chars": _items_chars(items), "dirty_from": None}
    with _cache_lock:
        _cache[path] = ent
        try:
            _cache.move_to_end(path)
        except Exception:
            pass
    return items


# ---------------------------------------------------------------- push (SSE)
# GET /api/events[?session=<sid>][&sessions=0]  (t/k via query or X-Token/X-Key headers)
# Server-sent events:
#   hello      first frame: {seq, epoch, sessionsVersion, session?, total?, status?, title?}
#   transcript new/updated transcript slice for a subscribed session:
#              {seq, session, start, total, messages, status, title, reset?}
#              (client tracks base+len == total; on reconnect it re-syncs via /api/transcript?after=)
#   sessions   layout changed: {seq, version, layout, archived}
#   resync     subscriber fell behind (slow consumer): refetch current state
# A comment heartbeat (": hb") is sent every PUSH_HEARTBEAT seconds so reverse proxies
# (nginx proxy_read_timeout 300s) keep the stream open.

PUSH_HEARTBEAT = 10.0
PUSH_TICK = 0.15
PUSH_MAX_SUBS = 64
PUSH_MAX_SUBS_PER_CLIENT = 8

_push_lock = threading.Lock()
_push_state = {
    "seq": 0,
    "version": 0,
    "epoch": "%d" % int(time.time()),
    "subs": {},
    "next_id": 1,
}
_push_watch_lock = threading.Lock()
_push_watch = {}  # sid -> {"total", "rev", "status", "title", "path", "gone"}


class _PushSub:
    def __init__(self, sid, want_sessions, peer):
        self.sid = sid
        self.want_sessions = want_sessions
        self.peer = peer
        self.q = queue.Queue(maxsize=256)


def _push_frame(ev, eid, obj):
    return ("event: %s\nid: %s\ndata: %s\n\n" % (
        ev, eid, json.dumps(obj, ensure_ascii=False, separators=(",", ":")))).encode("utf-8")


def _push_broadcast(ev, obj, sid=None, sessions_event=False, bump_version=False):
    with _push_lock:
        _push_state["seq"] += 1
        seq = _push_state["seq"]
        if bump_version:
            _push_state["version"] += 1
            obj["version"] = _push_state["version"]
        obj["seq"] = seq
        eid = "%s-%d" % (_push_state["epoch"], seq)
        frame = _push_frame(ev, eid, obj)
        subs = list(_push_state["subs"].values())
    resync_frame = None
    for sub in subs:
        if sessions_event:
            if not sub.want_sessions:
                continue
        elif sid is None or sub.sid != sid:
            continue
        try:
            sub.q.put_nowait(frame)
        except queue.Full:
            try:
                while True:
                    sub.q.get_nowait()
            except queue.Empty:
                pass
            if resync_frame is None:
                resync_frame = _push_frame("resync", eid, {"seq": seq, "reason": "overflow"})
            try:
                sub.q.put_nowait(resync_frame)
            except queue.Full:
                pass


def _watch_snapshot(sid):
    """Resolve a session's transcript state for a new SSE subscriber (hello frame)."""
    sess = find_session(sid)
    if not sess:
        return {"total": 0, "rev": 0, "status": "offline", "title": "", "path": None, "gone": True}, []
    tp = transcript_path(sess)
    items = get_transcript(tp) if tp else []
    with _cache_lock:
        ent = _cache.get(tp) if tp else None
        rev = ent.get("rev", 0) if ent else 0
        total = len(ent["items"]) if ent else 0
    st = sess.get("status", "offline")
    return {
        "total": total,
        "rev": rev,
        "status": st,
        "title": sess.get("title") or "",
        "path": tp,
        "gone": False,
        "activity": _activity_for_path(tp, st, int(sess.get("busySince") or 0)),
    }, items


def _watch_take(path):
    """Parse pending lines for a watched transcript and return
    (items, total, rev, dirty_from). dirty_from = lowest item index appended/updated
    since the previous take (cleared here); None when unknown."""
    if not path:
        return [], 0, 0, None
    with _transcript_lock(path):
        _get_transcript_locked(path)
        with _cache_lock:
            ent = _cache.get(path)
            if ent is None:
                return [], 0, 0, None
            dirty = ent.get("dirty_from")
            ent["dirty_from"] = None
            return ent["items"], len(ent["items"]), ent.get("rev", 0), dirty


def _watch_prime(sid, snap):
    with _push_watch_lock:
        if sid not in _push_watch:
            _push_watch[sid] = dict(snap)


def _scan_session_store():
    out = []
    for root in _session_store_roots():
        try:
            with os.scandir(root) as it:
                accts = [e.path for e in it if e.is_dir()]
        except OSError:
            continue
        for acct in accts:
            try:
                with os.scandir(acct) as it:
                    wss = [e.path for e in it if e.is_dir()]
            except OSError:
                continue
            for ws in wss:
                try:
                    with os.scandir(ws) as it:
                        for e in it:
                            if not (e.name.startswith("local_") and e.name.endswith(".json")):
                                continue
                            try:
                                st = e.stat()
                                out.append((e.path, st.st_mtime_ns, st.st_size))
                            except OSError:
                                pass
                except OSError:
                    pass
    out.sort()
    return tuple(out)


def _sessions_fingerprint():
    files = _scan_session_store()
    live = []
    try:
        with os.scandir(LIVE_DIR) as it:
            for e in it:
                if not e.name.endswith(".json"):
                    continue
                try:
                    st = e.stat()
                    alive = False
                    try:
                        with open(e.path, encoding="utf-8") as f:
                            alive = _pid_alive((json.load(f) or {}).get("pid"))
                    except Exception:
                        alive = False
                    live.append((e.path, st.st_mtime_ns, st.st_size, alive))
                except OSError:
                    pass
    except OSError:
        pass
    live.sort()
    prefs = []
    for name in ("Claude-3p", "Claude"):
        cfg = os.path.join(LOCALAPPDATA, name, "claude_desktop_config.json")
        try:
            st = os.stat(cfg)
            prefs.append((cfg, st.st_mtime_ns, st.st_size))
        except OSError:
            pass
    return (files, tuple(live), tuple(prefs))


def _push_watch_transcripts():
    with _push_lock:
        watched = sorted({s.sid for s in _push_state["subs"].values() if s.sid})
    with _push_watch_lock:
        for sid in [k for k in _push_watch if k not in watched]:
            _push_watch.pop(sid, None)
    for sid in watched:
        sess = find_session(sid)
        if not sess:
            snap = {"total": 0, "rev": 0, "status": "offline", "title": "", "path": None, "gone": True,
                    "activity": None}
            items = []
            total = 0
            rev = 0
            dirty = None
        else:
            tp = transcript_path(sess)
            items, total, rev, dirty = _watch_take(tp)
            st = sess.get("status", "offline")
            snap = {
                "total": total,
                "rev": rev,
                "status": st,
                "title": sess.get("title") or "",
                "path": tp,
                "gone": False,
                "activity": _activity_for_path(tp, st, int(sess.get("busySince") or 0)),
            }
        with _push_watch_lock:
            prev = _push_watch.get(sid)
            if prev is None:
                _push_watch[sid] = dict(snap)
                continue
            if (snap["total"] == prev["total"] and snap["rev"] == prev["rev"] and
                    snap["path"] == prev["path"] and snap["status"] == prev["status"] and
                    snap["title"] == prev["title"] and snap["gone"] == prev["gone"] and
                    snap.get("activity") == prev.get("activity")):
                continue
            _push_watch[sid] = dict(snap)
        if snap["gone"]:
            _push_broadcast("transcript", {
                "session": sid, "start": 0, "total": 0, "messages": [],
                "status": "offline", "title": prev.get("title") or "", "gone": True,
                "activity": None,
            }, sid=sid)
            continue
        msgs = []
        start = total
        reset = False
        if snap["path"] != prev["path"] or total < prev["total"]:
            reset = True
            start = max(0, total - TRANSCRIPT_WINDOW)
        elif total > prev["total"]:
            start = prev["total"]
            if dirty is not None and dirty < start:
                start = max(0, dirty)
        elif rev != prev["rev"]:
            # in-place update (e.g. the turn's merged thinking block grew, or streamed text)
            start = total - 1 if total > 0 else 0
            if dirty is not None and dirty < start:
                start = max(0, dirty)
        if start < total or reset:
            msgs = items[start:total]
        _push_broadcast("transcript", {
            "session": sid, "start": start, "total": total, "messages": msgs,
            "status": snap["status"], "title": snap["title"], "reset": reset,
            "activity": snap.get("activity"),
        }, sid=sid)


def _push_watch_sessions(prev_fp, prev_layout):
    """Returns (fp, layout_json). Broadcasts a sessions event when the layout changed."""
    fp = _sessions_fingerprint()
    if fp == prev_fp:
        return prev_fp, prev_layout
    _bust_records()
    lay = build_layout()
    cur = json.dumps(lay, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    if prev_layout is not None and cur != prev_layout:
        _push_broadcast("sessions", {
            "type": "sessions",
            "layout": lay.get("layout") or [],
            "archived": lay.get("archived") or [],
        }, sessions_event=True, bump_version=True)
    return fp, cur


def _push_watch_schedules(prev):
    """定时任务/运行状态变化时给列表订阅者广播 schedules 事件。"""
    tasks = build_schedules()
    cur = json.dumps(tasks, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    if prev is not None and cur != prev:
        _push_broadcast("schedules", {"tasks": tasks}, sessions_event=True)
    return cur


def _push_watcher():
    last_fp = None
    last_layout = None
    last_sched = None
    tick = 0
    while True:
        tick += 1
        try:
            if tick == 1 or tick % 4 == 0:
                last_fp, last_layout = _push_watch_sessions(last_fp, last_layout)
            if tick == 1 or tick % 8 == 0:
                last_sched = _push_watch_schedules(last_sched)
            _push_watch_transcripts()
        except Exception as e:
            sys.stderr.write("[%s] push watcher error: %r\n" % (time.strftime("%H:%M:%S"), e))
        time.sleep(PUSH_TICK)


# ---------------------------------------------------------------- send path

def deep_link_open(sid):
    try:
        os.startfile("claude://claude.ai/epitaxy/%s" % sid)
        return True
    except Exception:
        return False


def wait_active(sid, title, timeout=12.0):
    deadline = time.time() + timeout
    last = {}
    while time.time() < deadline:
        try:
            st = helper.call({"cmd": "sid"}, timeout=20)
        except HelperError as e:
            raise HelperError(str(e))
        last = st
        if st.get("active_sid") == sid:
            return True, st
        if not st.get("active_sid") and unb64(st.get("active_title_b64")) == title:
            return True, st
        time.sleep(0.15)
    return False, last


def ensure_active(sess):
    """Make the desktop app show sess. Returns (ok, info)."""
    sid = sess["id"]
    title = sess["title"]
    try:
        st = helper.call({"cmd": "sid"}, timeout=25)
    except HelperError as e:
        raise HelperError(str(e))
    if st.get("active_sid") == sid:
        return True, "already"
    if st.get("ok"):
        r = helper.call({"cmd": "open", "title_b64": b64(title), "sid": sid}, timeout=30)
        if r.get("ok"):
            return True, "sidebar"
        if r.get("err") == "no_window":
            pass
        else:
            deep_link_open(sid)
            ok, _ = wait_active(sid, title, timeout=12)
            if ok:
                return True, "deeplink"
            return False, "打开会话失败（侧栏点击与深链接都未生效）"
    # app window not available -> try deep link (starts the app in 3p installs)
    deep_link_open(sid)
    deadline = time.time() + 45
    while time.time() < deadline:
        time.sleep(0.4)
        try:
            st = helper.call({"cmd": "sid"}, timeout=20)
        except HelperError:
            continue
        if st.get("ok") and st.get("active_sid") == sid:
            return True, "deeplink-launch"
    return False, "桌面端未运行，且深链接启动失败"


MAX_IMAGES = 6
MAX_FILES = 6
MAX_FILE_B64 = 28_000_000      # 单个附件 base64 上限（原始约 20MB）
MAX_SEND_BODY = 55_000_000     # /api/send 请求体上限（nginx client_max_body_size 60m）
UPLOAD_DIR = os.path.join(tempfile.gettempdir(), "claude-desktop-web-uploads")


def _clean_images(images):
    out = []
    if not isinstance(images, list):
        return out
    for im in images[:MAX_IMAGES]:
        if not isinstance(im, dict):
            continue
        data = im.get("data_b64") or ""
        if not isinstance(data, str):
            continue
        if data.startswith("data:"):
            data = data.split(",", 1)[-1]
        data = re.sub(r"\s+", "", data)
        if not data or len(data) > 12_000_000:
            continue
        if not re.match(r"^[A-Za-z0-9+/=]+$", data[:200]):
            continue
        out.append(data)
    return out


def _clean_files(files):
    """[{'name','data_b64'}] -> 校验并清洗文件名后的列表。"""
    out = []
    if not isinstance(files, list):
        return out
    for f in files[:MAX_FILES]:
        if not isinstance(f, dict):
            continue
        data = f.get("data_b64") or ""
        if not isinstance(data, str):
            continue
        if data.startswith("data:"):
            data = data.split(",", 1)[-1]
        data = re.sub(r"\s+", "", data)
        if not data or len(data) > MAX_FILE_B64:
            continue
        if not re.match(r"^[A-Za-z0-9+/=]+$", data[:200]):
            continue
        name = f.get("name") or "file"
        if not isinstance(name, str):
            name = "file"
        name = name.replace("\\", "/").rsplit("/", 1)[-1]
        name = re.sub(r'[\x00-\x1f<>:"/\\|?*]', "_", name).strip(" .")
        if not name:
            name = "file"
        if len(name) > 100:
            base, dot, ext = name.rpartition(".")
            if dot and len(ext) <= 16:
                name = base[:100 - len(ext) - 1] + "." + ext
            else:
                name = name[:100]
        out.append({"name": name, "data_b64": data})
    return out


def _save_uploads(files):
    """把附件写入本机临时目录，返回完整路径列表（供桌面端“Add files or photos”对话框挂载）。"""
    paths = []
    if not files:
        return paths
    try:
        os.makedirs(UPLOAD_DIR, exist_ok=True)
        cutoff = time.time() - 3 * 86400
        for fn in os.listdir(UPLOAD_DIR):
            fp = os.path.join(UPLOAD_DIR, fn)
            try:
                if os.path.isfile(fp) and os.path.getmtime(fp) < cutoff:
                    os.remove(fp)
            except OSError:
                pass
    except OSError:
        pass
    stamp = time.strftime("%Y%m%d-%H%M%S")
    for i, f in enumerate(files):
        try:
            raw = base64.b64decode(f["data_b64"])
        except Exception:
            continue
        path = os.path.join(UPLOAD_DIR, "%s_%d_%s" % (stamp, i + 1, f["name"]))
        try:
            with open(path, "wb") as fh:
                fh.write(raw)
        except OSError:
            continue
        paths.append(path)
    return paths


_ATTACH_ERR_HINTS = {
    "attach_button_not_found": "桌面输入框旁找不到 + 菜单按钮",
    "attach_menu_item_not_found": "找不到 Add files or photos 菜单项",
    "attach_dialog_not_found": "桌面端没有弹出文件选择框（可能被别的窗口遮挡）",
    "attach_dialog_controls_not_found": "文件对话框结构不符合预期",
    "attach_dialog_not_closed": "文件对话框未能确认关闭",
    "attach_lost_text": "挂载附件后输入框文字丢失",
    "no_prompt": "找不到输入框",
}


def _send_via_helper(text, imgs, fcs, timeout=None):
    payload = {"cmd": "send", "text_b64": b64(text)}
    if imgs:
        payload["images_b64"] = imgs
    fpaths = []
    if fcs:
        fpaths = _save_uploads(fcs)
        if len(fpaths) != len(fcs):
            return None, {"ok": False, "error": "附件保存失败（临时目录不可写或数据损坏）"}
        payload["files"] = fpaths
    if timeout is None:
        timeout = 60 + 6 * len(imgs) + 20 * len(fpaths) + 4 * len(fcs)
    r = helper.call(payload, timeout=timeout)
    return r, None


def _send_error(r):
    det = {"prompt": unb64(r.get("prompt_b64")), "foreground": r.get("foreground"),
           "images_pasted": r.get("images_pasted")}
    fgi = unb64(r.get("fg_b64"))
    if fgi:
        det["foreground_window"] = fgi
    err = r.get("err") or "unknown"
    if err == "cannot_focus":
        msg = "桌面窗口切不到前台" + ("（当前前台窗口: %s）" % fgi if fgi else "") + "；若电脑锁屏或弹了权限框，请先解除后重试"
        return {"ok": False, "error": "发送失败: " + msg, "detail": det}
    if err.startswith("attach_failed:"):
        sub = err.split(":", 1)[1]
        return {"ok": False, "error": "附件挂载失败: %s" % _ATTACH_ERR_HINTS.get(sub, sub), "detail": det}
    if err == "attach_lost_text":
        return {"ok": False, "error": "附件挂载后输入框文字丢失，未发送（已粘贴文字被清除）", "detail": det}
    return {"ok": False, "error": "发送失败: %s" % err, "detail": det}


def send_to_session(sid, text, images=None, files=None):
    text = (text or "").strip()
    imgs = _clean_images(images)
    fcs = _clean_files(files)
    if not text and not imgs and not fcs:
        return {"ok": False, "error": "消息为空"}
    sess = find_session(sid)
    if not sess:
        return {"ok": False, "error": "找不到该会话"}
    ok, info = ensure_active(sess)
    if not ok:
        return {"ok": False, "error": info}
    r, early = _send_via_helper(text, imgs, fcs)
    if early is not None:
        return early
    if not r.get("ok"):
        return _send_error(r)
    return {"ok": True, "via": info, "method": r.get("via") or "keys", "prompt_cleared": bool(r.get("prompt_cleared")),
            "has_stop": bool(r.get("has_stop")), "images": len(imgs), "files": len(fcs)}


# ---------------------------------------------------------------- HTTP

def lan_ip():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect(("10.255.255.255", 1))
            return s.getsockname()[0]
        finally:
            s.close()
    except Exception:
        return "127.0.0.1"


class Handler(BaseHTTPRequestHandler):
    server_version = "ClaudeDesktopWeb/0.1"
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    def log_message(self, fmt, *args):
        sys.stderr.write("[%s] %s\n" % (time.strftime("%H:%M:%S"), fmt % args))

    def log_request(self, code="-", size="-"):
        # SSE 订阅 URL 的查询串里有 t/k 凭据，落盘日志时去掉
        if self.path.split("?", 1)[0] == "/api/events":
            self.log_message('"%s %s %s" %s -',
                             self.command, "/api/events", self.request_version, code)
            return
        super().log_request(code, size)

    def _client_key(self):
        peer = (self.client_address or ("",))[0]
        if peer in ("127.0.0.1", "::1"):
            real = (self.headers.get("X-Real-IP") or "").strip()
            if real:
                return real
        return peer

    def _auth(self):
        self._auth_blocked_for = 0
        key = self._client_key()
        now = time.time()
        with _AUTH_LOCK:
            until = _AUTH_BLOCK.get(key, 0)
            if until > now:
                self._auth_blocked_for = int(until - now) + 1
                return False
            if until:
                _AUTH_BLOCK.pop(key, None)
        tok = self.headers.get("X-Token")
        kk = self.headers.get("X-Key")
        if not tok or not kk:
            q = parse_qs(urlparse(self.path).query)
            if not tok:
                tok = (q.get("t") or [""])[0]
            if not kk:
                kk = (q.get("k") or [""])[0]
        if tok and kk:
            try:
                if hmac.compare_digest(tok, TOKEN) and hmac.compare_digest(kk, API_KEY):
                    with _AUTH_LOCK:
                        _AUTH_FAILS.pop(key, None)
                    return True
            except TypeError:
                pass
        with _AUTH_LOCK:
            fails = [t for t in _AUTH_FAILS.get(key, ()) if now - t < AUTH_FAIL_WINDOW]
            fails.append(now)
            if len(fails) >= AUTH_FAIL_LIMIT:
                _AUTH_BLOCK[key] = now + AUTH_BLOCK_SECONDS
                _AUTH_FAILS.pop(key, None)
                self._auth_blocked_for = AUTH_BLOCK_SECONDS
                sys.stderr.write("[%s] auth lockout %s for %ds\n" % (
                    time.strftime("%H:%M:%S"), key, AUTH_BLOCK_SECONDS))
            else:
                _AUTH_FAILS[key] = fails
                if len(_AUTH_FAILS) > 2000:
                    stale = [k for k, v in _AUTH_FAILS.items()
                             if not any(now - t < AUTH_FAIL_WINDOW for t in v)]
                    for k in stale[:1000]:
                        _AUTH_FAILS.pop(k, None)
        return False

    def _deny(self):
        wait = getattr(self, "_auth_blocked_for", 0)
        if wait:
            data = b'{"ok": false, "error": "too many attempts"}'
            self.send_response(429)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Retry-After", str(wait))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)
            return
        self._json(401, {"ok": False, "error": "unauthorized"})

    def _sse_chunk(self, data):
        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
        self.wfile.flush()

    def _sse(self, u):
        q = parse_qs(u.query)
        sid = (q.get("session") or [""])[0]
        want_sessions = (q.get("sessions") or ["1"])[0].lower() not in ("0", "false", "no")
        peer = self._client_key()
        snap = None
        if sid:
            snap, _ = _watch_snapshot(sid)
            _watch_prime(sid, snap)
        with _push_lock:
            if len(_push_state["subs"]) >= PUSH_MAX_SUBS:
                self._json(503, {"ok": False, "error": "too many push subscribers"})
                return
            if sum(1 for s in _push_state["subs"].values() if s.peer == peer) >= PUSH_MAX_SUBS_PER_CLIENT:
                self._json(429, {"ok": False, "error": "too many push subscribers"})
                return
            sub = _PushSub(sid, want_sessions, peer)
            sub_id = _push_state["next_id"]
            _push_state["next_id"] = sub_id + 1
            _push_state["subs"][sub_id] = sub
            seq = _push_state["seq"]
            epoch = _push_state["epoch"]
            version = _push_state["version"]
        hello = {"ok": True, "seq": seq, "epoch": epoch, "sessionsVersion": version}
        if sid:
            hello["session"] = sid
            hello["total"] = snap["total"] if snap else 0
            hello["status"] = snap["status"] if snap else "offline"
            hello["title"] = snap["title"] if snap else ""
            hello["activity"] = snap.get("activity") if snap else None
            if snap and snap.get("gone"):
                hello["gone"] = True
        self.close_connection = True
        t_open = time.time()
        frames = 0
        reason = "eof"
        try:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache, no-store")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            self.connection.settimeout(120)
            self._sse_chunk(_push_frame("hello", "%s-%d" % (epoch, seq), hello))
            sys.stderr.write("[%s] sse open sid=%s peer=%s sessions=%d\n" % (
                time.strftime("%H:%M:%S"), (sid[:16] or "-"), peer, 1 if want_sessions else 0))
            last_hb = time.time()
            while True:
                try:
                    item = sub.q.get(timeout=5.0)
                except queue.Empty:
                    if time.time() - last_hb >= PUSH_HEARTBEAT:
                        self._sse_chunk(b": hb\n\n")
                        last_hb = time.time()
                    continue
                self._sse_chunk(item)
                frames += 1
                last_hb = time.time()
        except Exception as e:
            reason = "write_err:%s" % type(e).__name__
        finally:
            with _push_lock:
                _push_state["subs"].pop(sub_id, None)
            try:
                sys.stderr.write("[%s] sse close sid=%s peer=%s dur=%.1fs frames=%d (%s)\n" % (
                    time.strftime("%H:%M:%S"), (sid[:16] or "-"), peer,
                    time.time() - t_open, frames, reason))
            except Exception:
                pass

    def _json(self, code, obj):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _cookies(self):
        out = {}
        raw = self.headers.get("Cookie") or ""
        for part in raw.split(";"):
            if "=" in part:
                k, v = part.split("=", 1)
                out[k.strip()] = v.strip()
        return out

    def _dev_cookie_port(self):
        v = self._cookies().get(DEV_COOKIE) or ""
        if "." not in v:
            return 0
        port_s, sig = v.split(".", 1)
        try:
            port = int(port_s)
        except ValueError:
            return 0
        if _valid_dev_port(port) and hmac.compare_digest(sig, _dev_sig(port)):
            return port
        return 0

    def _web_auth_ok(self):
        return hmac.compare_digest(self._cookies().get(DEV_AUTH_COOKIE) or "", _dev_auth_sig())

    def _has_bridge_creds(self, u):
        if self.headers.get("X-Token") or self.headers.get("X-Key"):
            return True
        qs = parse_qs(u.query, keep_blank_values=True)
        return "t" in qs and "k" in qs

    def _web_explicit(self, u):
        """解析 /web/<port>/... 显式转发入口；返回 (port, rest) 或 None（不是该入口）。
        校验失败/未授权时已写出响应并返回 (0, "")。"""
        m = re.match(r"^/web/(\d{2,5})(/.*)?$", u.path)
        if not m:
            return None
        dport = int(m.group(1))
        if not _valid_dev_port(dport):
            self._json(400, {"ok": False, "error": "port not allowed"})
            return (0, "")
        if not self._web_auth_ok():
            if not self._auth():
                self._deny()
                return (0, "")
        rest = m.group(2) or "/"
        qs = parse_qs(u.query, keep_blank_values=True)
        qs.pop("t", None)
        qs.pop("k", None)
        if qs:
            rest = rest + "?" + urlencode(qs, doseq=True)
        return (dport, rest)

    def _dev_fail(self, port, detail):
        try:
            if "text/html" in (self.headers.get("Accept") or ""):
                msg = ("电脑上 127.0.0.1:%d 当前没有服务在运行（目标计算机积极拒绝）。"
                       "请先在电脑上启动开发服务器，然后刷新本页。" % port)
                html = ("<!doctype html><html><head><meta charset='utf-8'>"
                        "<meta name='viewport' content='width=device-width,initial-scale=1'>"
                        "<title>无法连接开发服务器</title></head>"
                        "<body style='font-family:sans-serif;padding:24px;color:#1f1e1c;line-height:1.6'>"
                        "<h3>无法连接电脑上的 127.0.0.1:%d</h3><p>%s</p>"
                        "<p style='color:#888;font-size:12px'>%s</p></body></html>") % (port, msg, detail)
                data = html.encode("utf-8")
                self.send_response(502)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(data)
            else:
                self._json(502, {"ok": False, "error": "dev server 127.0.0.1:%d 不可达: %s" % (port, detail)})
        except Exception:
            pass

    def _dev_proxy_http(self, port, upstream_path, extra_headers=None):
        import http.client
        headers = {}
        for k, v in self.headers.items():
            kl = k.lower()
            if kl in ("host", "connection", "proxy-connection", "keep-alive", "upgrade", "te",
                      "trailer", "transfer-encoding", "content-length"):
                continue
            headers[k] = v
        headers["Host"] = "127.0.0.1:%d" % port
        headers["Connection"] = "close"
        body = None
        cl = self.headers.get("Content-Length")
        if cl:
            try:
                n = int(cl)
                if 0 <= n <= 40_000_000:
                    body = self.rfile.read(n)
            except Exception:
                body = None
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
        try:
            conn.request(self.command, upstream_path, body=body, headers=headers)
            resp = conn.getresponse()
            data = resp.read()
        except Exception as e:
            try:
                conn.close()
            except Exception:
                pass
            self._dev_fail(port, "%s" % e)
            return
        try:
            conn.close()
        except Exception:
            pass
        self.send_response(resp.status)
        for hk, hv in resp.getheaders():
            if hk.lower() in ("connection", "keep-alive", "transfer-encoding", "content-length",
                              "proxy-authenticate", "proxy-authorization", "upgrade",
                              "server", "date"):
                continue
            self.send_header(hk, hv)
        if extra_headers:
            for hk, hv in extra_headers:
                self.send_header(hk, hv)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if self.command != "HEAD":
            try:
                self.wfile.write(data)
            except Exception:
                pass

    def _dev_proxy_ws(self, port, upstream_path):
        import select
        try:
            upstream = socket.create_connection(("127.0.0.1", port), timeout=10)
        except Exception:
            self._dev_fail(port, "websocket upstream unreachable")
            return
        lines = ["%s %s %s" % (self.command, upstream_path, self.request_version)]
        for k, v in self.headers.items():
            if k.lower() == "host":
                lines.append("Host: 127.0.0.1:%d" % port)
            else:
                lines.append("%s: %s" % (k, v))
        try:
            upstream.sendall(("\r\n".join(lines) + "\r\n\r\n").encode("latin-1", "replace"))
        except Exception:
            try:
                upstream.close()
            except Exception:
                pass
            return
        client = self.connection
        self.close_connection = True
        try:
            client.setblocking(False)
            upstream.setblocking(False)
            while True:
                r, _, _ = select.select([client, upstream], [], [])
                done = False
                for s in r:
                    try:
                        chunk = s.recv(65536)
                    except BlockingIOError:
                        continue
                    except Exception:
                        chunk = b""
                    if not chunk:
                        done = True
                        break
                    other = upstream if s is client else client
                    try:
                        other.sendall(chunk)
                    except Exception:
                        done = True
                        break
                if done:
                    break
        except Exception:
            pass
        finally:
            try:
                upstream.close()
            except Exception:
                pass

    def _dev_other(self):
        u = urlparse(self.path)
        wr = self._web_explicit(u)
        if wr is not None:
            if wr[0]:
                self._dev_proxy_http(wr[0], wr[1])
            return
        dport = self._dev_cookie_port()
        if dport:
            self._dev_proxy_http(dport, self.path)
            return
        self._json(404, {"ok": False, "error": "not found"})

    def do_PUT(self):
        self._dev_other()

    def do_DELETE(self):
        self._dev_other()

    def do_PATCH(self):
        self._dev_other()

    def do_OPTIONS(self):
        self._dev_other()

    def do_HEAD(self):
        u = urlparse(self.path)
        wr = self._web_explicit(u)
        if wr is not None:
            if wr[0]:
                self._dev_proxy_http(wr[0], wr[1])
            return
        dport = self._dev_cookie_port()
        if dport:
            self._dev_proxy_http(dport, self.path)
            return
        self._json(404, {"ok": False, "error": "not found"})

    def do_GET(self):
        u = urlparse(self.path)
        if u.path in ("/", "/index.html"):
            try:
                with open(WEB_INDEX, "rb") as f:
                    data = f.read()
            except OSError:
                self.send_error(500, "index.html missing")
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)
            return
        if u.path == "/manifest.webmanifest":
            manifest = {
                "name": "Claude 桌面", "short_name": "Claude桌面",
                "start_url": "/", "scope": "/", "display": "standalone",
                "background_color": "#1f1e1c", "theme_color": "#1f1e1c",
                "icons": [
                    {"src": "/icon-192.png", "sizes": "192x192", "type": "image/png"},
                    {"src": "/icon-512.png", "sizes": "512x512", "type": "image/png", "purpose": "any maskable"},
                ],
            }
            data = json.dumps(manifest, ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/manifest+json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if u.path in ("/sw.js", "/icon-192.png", "/icon-512.png"):
            name = u.path.lstrip("/")
            try:
                with open(os.path.join(WEB_DIR, name), "rb") as f:
                    data = f.read()
            except OSError:
                self.send_error(404)
                return
            ctype = {"sw.js": "application/javascript; charset=utf-8",
                     "icon-192.png": "image/png", "icon-512.png": "image/png"}[name]
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            self.wfile.write(data)
            return
        if u.path == "/api/ping":
            self._json(200, {"ok": True, "name": "claude-desktop-web"})
            return
        m = re.match(r"^/web/(\d{2,5})(/.*)?$", u.path)
        if m:
            dport = int(m.group(1))
            if not _valid_dev_port(dport):
                self._json(400, {"ok": False, "error": "port not allowed"})
                return
            if not self._web_auth_ok():
                if not self._auth():
                    self._deny()
                    return
            rest = m.group(2) or "/"
            qs = parse_qs(u.query, keep_blank_values=True)
            qs.pop("t", None)
            qs.pop("k", None)
            if qs:
                rest = rest + "?" + urlencode(qs, doseq=True)
            extra = [
                ("Set-Cookie", "%s=%s; Path=/; HttpOnly; SameSite=Lax" % (DEV_AUTH_COOKIE, _dev_auth_sig())),
                ("Set-Cookie", "%s=%d.%s; Path=/; SameSite=Lax" % (DEV_COOKIE, dport, _dev_sig(dport))),
            ]
            if (self.headers.get("Upgrade") or "").lower() == "websocket":
                self._dev_proxy_ws(dport, rest)
                return
            self._dev_proxy_http(dport, rest, extra)
            return
        # 调试页自己发出的请求（带有效 dev cookie 且不带桥的 X-Token/X-Key 或 t/k）一律转给 dev 端口，
        # 包括 /api/...（例如 Vite 代理到后端接口）——否则会被桥自己的 /api/* 截走。
        dport = self._dev_cookie_port()
        if dport and (not u.path.startswith("/api/") or not self._has_bridge_creds(u)):
            if (self.headers.get("Upgrade") or "").lower() == "websocket":
                self._dev_proxy_ws(dport, self.path)
                return
            self._dev_proxy_http(dport, self.path)
            return
        if not self._auth():
            self._deny()
            return
        if u.path == "/api/events":
            self._sse(u)
            return
        if u.path == "/api/actions":
            try:
                r = helper.call({"cmd": "actions"}, timeout=20)
                acts = [unb64(a.get("b64")) for a in (r.get("actions") or [])]
                self._json(200, {"ok": True, "actions": acts})
            except HelperError as e:
                self._json(200, {"ok": False, "error": str(e)})
            return
        if u.path == "/api/sessions":
            try:
                self._json(200, build_layout())
            except Exception as e:
                self._json(500, {"ok": False, "error": str(e)})
            return
        if u.path == "/api/schedules":
            try:
                self._json(200, {"ok": True, "tasks": build_schedules()})
            except Exception as e:
                self._json(500, {"ok": False, "error": str(e)})
            return
        if u.path == "/api/transcript":
            q = parse_qs(u.query)
            sid = (q.get("session") or [""])[0]
            try:
                after = int((q.get("after") or ["0"])[0])
            except ValueError:
                after = 0
            try:
                before = int((q.get("before") or ["0"])[0])
            except ValueError:
                before = 0
            try:
                limit = int((q.get("limit") or [str(TRANSCRIPT_WINDOW)])[0])
            except ValueError:
                limit = TRANSCRIPT_WINDOW
            limit = max(1, min(limit, TRANSCRIPT_MAX_LIMIT))
            sess = find_session(sid)
            if not sess:
                self._json(404, {"ok": False, "error": "session not found"})
                return
            tp = transcript_path(sess)
            items = get_transcript(tp) if tp else []
            total = len(items)
            if before > 0:
                # 向上加载更早消息：返回 [before-limit, before) 切片
                end = min(before, total)
                start = max(0, end - limit)
                msgs = items[start:end]
            elif after <= 0:
                start = max(0, total - limit)
                msgs = items[start:total]
            else:
                start = min(after, total)
                if total - start > TRANSCRIPT_MAX_GAP:
                    # 掉线太久：只返回最新窗口（start 会跳变，客户端按 after=0 重载）
                    start = max(0, total - limit)
                msgs = items[start:total]
            resp = {
                "ok": True,
                "total": total,
                "start": start,
                "messages": msgs,
                "session": sess,
                "hasEarlier": start > 0,
            }
            resp["status"] = sess.get("status", "offline")
            resp["activity"] = _activity_for_path(tp, resp["status"], int(sess.get("busySince") or 0))
            self._json(200, resp)
            return
        if u.path == "/api/file":
            q = parse_qs(u.query)
            sid = (q.get("session") or [""])[0]
            req_path = (q.get("path") or [""])[0]
            sess = find_session(sid)
            if not sess or not req_path:
                self._json(404, {"ok": False, "error": "not found"})
                return
            tp = transcript_path(sess)
            if not os.path.isabs(req_path):
                cwd0 = sess.get("cwd") or ""
                if cwd0:
                    req_path = os.path.normpath(os.path.join(cwd0, req_path))
            allowed = set()
            if tp:
                for m in get_transcript(tp):
                    if m.get("kind") == "files":
                        for f in m.get("files") or []:
                            allowed.add(os.path.normcase(os.path.normpath(f.get("path") or "")))
                    for kk in ("text", "caption"):
                        tx = m.get(kk) or ""
                        if not tx or "](" not in tx:
                            continue
                        for mm in _MD_LINK_RE.finditer(tx):
                            lp = _norm_link_path(mm.group(1))
                            if not lp:
                                continue
                            if not os.path.isabs(lp):
                                cwd1 = sess.get("cwd") or ""
                                if not cwd1:
                                    continue
                                lp = os.path.normpath(os.path.join(cwd1, lp))
                            allowed.add(os.path.normcase(os.path.normpath(lp)))
            norm = os.path.normcase(os.path.normpath(req_path))
            if norm not in allowed:
                # 会话工作目录内的相对/绝对文件（文案里未以链接出现的产物路径）
                cwd_norm = os.path.normcase(os.path.normpath(sess.get("cwd") or ""))
                if not (cwd_norm and norm.startswith(cwd_norm + os.sep)):
                    self._json(403, {"ok": False, "error": "forbidden"})
                    return
            try:
                if os.path.getsize(req_path) > 40 * 1024 * 1024:
                    self._json(413, {"ok": False, "error": "file too large"})
                    return
                with open(req_path, "rb") as f:
                    data = f.read()
            except OSError:
                self._json(404, {"ok": False, "error": "file missing"})
                return
            ext = os.path.splitext(req_path)[1].lower()
            self.send_response(200)
            self.send_header("Content-Type", MIME_BY_EXT.get(ext, "application/octet-stream"))
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "private, max-age=3600")
            if not IMAGE_EXT_RE.search(req_path):
                disp = "inline" if ext in (".md", ".markdown", ".txt", ".csv", ".json", ".log", ".html") else "attachment"
                self.send_header("Content-Disposition", "%s; filename*=UTF-8''%s" % (disp, quote(os.path.basename(req_path))))
            self.end_headers()
            self.wfile.write(data)
            return
        if u.path == "/api/embed":
            q = parse_qs(u.query)
            ref = (q.get("ref") or [""])[0]
            sid = (q.get("session") or [""])[0]
            ent = _embed_get(ref)
            if ent is None and sid:
                sess = find_session(sid)
                if sess:
                    tp = transcript_path(sess)
                    if tp:
                        get_transcript(tp)
                        ent = _embed_get(ref)
            if ent is None:
                self._json(404, {"ok": False, "error": "not found"})
                return
            media, b64data = ent
            try:
                data = base64.b64decode(b64data)
            except Exception:
                self._json(500, {"ok": False, "error": "bad data"})
                return
            self.send_response(200)
            self.send_header("Content-Type", media)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "private, max-age=3600")
            self.end_headers()
            self.wfile.write(data)
            return
        if u.path == "/api/state":
            try:
                st = helper.call({"cmd": "state"}, timeout=25)
                self._json(200, {
                    "ok": bool(st.get("ok")),
                    "active_sid": st.get("active_sid"),
                    "active_title": unb64(st.get("active_title_b64")),
                    "has_prompt": st.get("has_prompt"),
                    "has_stop": st.get("has_stop"),
                    "prompt": unb64(st.get("prompt_b64")),
                    "foreground": st.get("foreground"),
                })
            except HelperError as e:
                self._json(200, {"ok": False, "error": str(e)})
            return
        self._json(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        u = urlparse(self.path)
        wr = self._web_explicit(u)
        if wr is not None:
            if wr[0]:
                self._dev_proxy_http(wr[0], wr[1])
            return
        dport = self._dev_cookie_port()
        if dport and (not u.path.startswith("/api/") or not self._has_bridge_creds(u)):
            self._dev_proxy_http(dport, self.path)
            return
        if not self._auth():
            self._deny()
            return
        if u.path == "/api/open":
            try:
                length = int(self.headers.get("Content-Length") or "0")
                body = json.loads(self.rfile.read(length).decode("utf-8")) if length > 0 else {}
                sess = find_session(body.get("session") or "")
                if not sess:
                    self._json(404, {"ok": False, "error": "session not found"})
                    return
                ok, info = ensure_active(sess)
                self._json(200, {"ok": ok, "via": info} if ok else {"ok": False, "error": info})
            except Exception as e:
                self._json(500, {"ok": False, "error": "内部错误: %s" % e})
            return
        if u.path == "/api/send":
            try:
                length = int(self.headers.get("Content-Length") or "0")
                if length <= 0 or length > MAX_SEND_BODY:
                    self._json(400, {"ok": False, "error": "bad length"})
                    return
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                sid = body.get("session") or ""
                text = body.get("text") or ""
                images = body.get("images") or []
                files = body.get("files") or []
                if len(text) > 20000:
                    self._json(400, {"ok": False, "error": "消息过长（上限 20000 字）"})
                    return
                res = send_to_session(sid, text, images, files)
                sys.stdout.write("[%s] send session=%s len=%d imgs=%d files=%d -> %s\n" % (
                    time.strftime("%H:%M:%S"), sid[:20], len(text),
                    len(images) if isinstance(images, list) else 0,
                    len(files) if isinstance(files, list) else 0,
                    json.dumps(res, ensure_ascii=False)[:300]))
                sys.stdout.flush()
                self._json(200, res)
            except Exception as e:
                self._json(500, {"ok": False, "error": "内部错误: %s" % e})
            return
        if u.path == "/api/stop":
            try:
                length = int(self.headers.get("Content-Length") or "0")
                body = json.loads(self.rfile.read(length).decode("utf-8")) if length > 0 else {}
                sess = find_session(body.get("session") or "")
                if not sess:
                    self._json(404, {"ok": False, "error": "session not found"})
                    return
                ok, info = ensure_active(sess)
                if not ok:
                    self._json(200, {"ok": False, "error": info})
                    return
                r = helper.call({"cmd": "stop"}, timeout=25)
                if not r.get("ok"):
                    msg = {"not_running": "当前没有正在运行的任务"}.get(r.get("err"), "停止失败: %s" % r.get("err"))
                    self._json(200, {"ok": False, "error": msg})
                    return
                self._json(200, {"ok": True})
            except Exception as e:
                self._json(500, {"ok": False, "error": "内部错误: %s" % e})
            return
        if u.path == "/api/schedules/create":
            try:
                length = int(self.headers.get("Content-Length") or "0")
                body = json.loads(self.rfile.read(length).decode("utf-8")) if length > 0 else {}
                res = schedule_create(body)
                sys.stdout.write("[%s] schedules/create %s -> %s\n" % (
                    time.strftime("%H:%M:%S"), json.dumps(body, ensure_ascii=False)[:200],
                    json.dumps(res, ensure_ascii=False)[:200]))
                sys.stdout.flush()
                self._json(200, res)
            except Exception as e:
                self._json(500, {"ok": False, "error": "内部错误: %s" % e})
            return
        if u.path == "/api/schedules/delete":
            try:
                length = int(self.headers.get("Content-Length") or "0")
                body = json.loads(self.rfile.read(length).decode("utf-8")) if length > 0 else {}
                res = schedule_delete(body)
                sys.stdout.write("[%s] schedules/delete %s -> %s\n" % (
                    time.strftime("%H:%M:%S"), json.dumps(body, ensure_ascii=False)[:200],
                    json.dumps(res, ensure_ascii=False)[:200]))
                sys.stdout.flush()
                self._json(200, res)
            except Exception as e:
                self._json(500, {"ok": False, "error": "内部错误: %s" % e})
            return
        if u.path == "/api/new":
            try:
                length = int(self.headers.get("Content-Length") or "0")
                body = json.loads(self.rfile.read(length).decode("utf-8")) if length > 0 else {}
                ws = (body.get("ws") or "").strip()
                text = body.get("text") or ""
                images = body.get("images") or []
                files = body.get("files") or []
                if not ws:
                    self._json(400, {"ok": False, "error": "缺少工作区"})
                    return
                st = helper.call({"cmd": "sid"}, timeout=25)
                if not st.get("ok"):
                    self._json(200, {"ok": False, "error": "桌面端未运行"})
                    return
                r = helper.call({"cmd": "new", "ws_b64": b64(ws), "prev_sid": st.get("active_sid") or ""}, timeout=40)
                if not r.get("ok"):
                    msg = {"workspace_button_not_found": "桌面侧栏里找不到该工作区的新建按钮（工作区可能被折叠）",
                           "no_new_session": "新建会话超时"}.get(r.get("err"), "新建失败: %s" % r.get("err"))
                    self._json(200, {"ok": False, "error": msg})
                    return
                sid = r.get("sid") or ""
                imgs = _clean_images(images)
                fcs = _clean_files(files)
                sent = False; send_res = None
                if text.strip() or imgs or fcs:
                    r2, early = _send_via_helper(text, imgs, fcs)
                    if early is not None:
                        self._json(200, {"ok": False, "error": early.get("error")})
                        return
                    sent = bool(r2.get("ok"))
                    send_res = {"ok": sent, "err": r2.get("err")}
                    if not sent and not sid:
                        self._json(200, {"ok": False, "error": "新会话已打开但首条消息发送失败: %s" % r2.get("err")})
                        return
                if not sid and not sent:
                    self._json(200, {"ok": True, "session": "", "draft": True, "sent": False})
                    return
                if not sid:
                    # 草稿页：首条消息发出后应用才会分配 local_xxx 会话 ID
                    prev = st.get("active_sid") or ""
                    for _ in range(40):
                        time.sleep(0.3)
                        try:
                            st2 = helper.call({"cmd": "sid"}, timeout=20)
                        except HelperError:
                            continue
                        s2 = st2.get("active_sid") or ""
                        if s2 and s2 != prev:
                            sid = s2
                            break
                if not sid:
                    self._json(200, {"ok": True, "session": "", "draft": True, "sent": sent, "send": send_res,
                                     "warning": "消息已发出，但会话 ID 暂未分配"})
                    return
                _bust_records()
                deadline = time.time() + 5
                while time.time() < deadline and not find_session(sid):
                    time.sleep(0.3)
                    _bust_records()
                self._json(200, {"ok": True, "session": sid, "sent": sent, "send": send_res})
            except Exception as e:
                self._json(500, {"ok": False, "error": "内部错误: %s" % e})
            return
        if u.path == "/api/click":
            try:
                length = int(self.headers.get("Content-Length") or "0")
                body = json.loads(self.rfile.read(length).decode("utf-8")) if length > 0 else {}
                name = (body.get("name") or "").strip()
                if not name:
                    self._json(400, {"ok": False, "error": "缺少按钮名"})
                    return
                r = helper.call({"cmd": "click_action", "name_b64": b64(name)}, timeout=25)
                if not r.get("ok"):
                    self._json(200, {"ok": False, "error": "点击失败: %s" % (r.get("err") or "unknown")})
                    return
                self._json(200, {"ok": True})
            except Exception as e:
                self._json(500, {"ok": False, "error": "内部错误: %s" % e})
            return
        self._json(404, {"ok": False, "error": "not found"})


def lan_candidates():
    """[(ip, adapter_alias)] for real LAN adapters, best first."""
    virtual = re.compile(r"(vmware|vethernet|tailscale|flclash|clash|nodebaby|loopback|bluetooth|wsl|hyper-v|virtualbox|zerotier|radmin|hamachi|tap|tun)", re.I)
    cands = []
    try:
        ps = ("[Console]::OutputEncoding=[Text.Encoding]::UTF8; "
              "Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } | "
              "ForEach-Object { $_.IPAddress + '|' + $_.InterfaceAlias }")
        out = subprocess.run(["powershell.exe", "-NoProfile", "-Command", ps],
                             capture_output=True, timeout=15,
                             creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        text = out.stdout.decode("utf-8", "replace")
        for line in text.splitlines():
            if "|" not in line:
                continue
            ip, alias = line.split("|", 1)
            ip, alias = ip.strip(), alias.strip()
            if not re.match(r"^\d+\.\d+\.\d+\.\d+$", ip):
                continue
            if virtual.search(alias):
                continue
            cands.append((ip, alias))
    except Exception:
        pass
    if not cands:
        ip = lan_ip()
        if ip and ip != "127.0.0.1":
            cands.append((ip, ""))
    cands.sort(key=lambda c: 0 if c[0].startswith("192.168.") else 1)
    return cands


def main():
    try:
        sys.stdout.reconfigure(line_buffering=True)
    except Exception:
        pass
    try:
        helper.call({"cmd": "ping"}, timeout=45)
    except Exception as e:
        sys.stderr.write("[warn] UIA 助手预启动失败（首次发送时会重试）: %s\n" % e)
    print("=" * 64)
    print("Claude 桌面 Web 桥已启动")
    print("手机浏览器打开（同一局域网）:")
    for ip, alias in lan_candidates():
        print("  http://%s:%d/?t=%s&k=%s%s" % (ip, PORT, TOKEN, API_KEY, ("   (%s)" % alias) if alias else ""))
    print("本机:  http://127.0.0.1:%d/?t=%s&k=%s" % (PORT, TOKEN, API_KEY))
    print("按 Ctrl+C 停止")
    print("=" * 64)
    threading.Thread(target=_push_watcher, name="push-watcher", daemon=True).start()
    try:
        httpd = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    except OSError as e:
        print("端口 %d 已被占用（可能已有一个桥在运行）: %s" % (PORT, e))
        return
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\n已停止")
    finally:
        httpd.server_close()


if __name__ == "__main__":
    main()
