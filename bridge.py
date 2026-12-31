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
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs, quote, urlencode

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
                        "model": o.get("model"),
                        "permissionMode": o.get("permissionMode"),
                        "_scope": "%s/%s" % (os.path.basename(acct), os.path.basename(ws)),
                    }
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


# ---------------------------------------------------------------- transcript

_cache_lock = threading.Lock()
_cache = {}  # path -> {"ident": (dev, ino), "offset": bytes_parsed, "items": [...], "seen": {...}}


def clean_ws(s):
    return re.sub(r"[\u200b\ufeff\u200d]", "", s or "").strip()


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


def _consume_record(o, items, seen):
    if o.get("isSidechain"):
        return
    t = o.get("type")
    ts = o.get("timestamp")
    if t == "user":
        if o.get("isMeta"):
            return
        msg = o.get("message") or {}
        content = msg.get("content")
        texts = []
        images = []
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
        if not texts and not images:
            return
        item = {
            "role": "user",
            "kind": "text",
            "text": "\n".join(texts),
            "ts": ts,
        }
        if images:
            item["images"] = images
        items.append(item)
    elif t == "assistant":
        msg = o.get("message") or {}
        mid = msg.get("id") or o.get("uuid") or ""
        bidx = o.get("apiBlockIndex", 0)
        content = msg.get("content")
        if not isinstance(content, list):
            return
        for b in content:
            if not isinstance(b, dict):
                continue
            bt = b.get("type")
            if bt == "text":
                txt = b.get("text") or ""
                if not clean_ws(txt):
                    continue
                key = (mid, bidx, "text")
                if key in seen:
                    items[seen[key]]["text"] = txt
                else:
                    seen[key] = len(items)
                    items.append({
                        "role": "assistant",
                        "kind": "text",
                        "text": txt,
                        "ts": ts,
                    })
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
                    items.append({
                        "role": "assistant",
                        "kind": "files",
                        "caption": inp.get("caption") or "",
                        "files": files,
                        "ts": ts,
                    })
            # other tool_use / tool_result / thinking blocks are not shown on the phone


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


def get_transcript(path):
    """Incremental parse: only lines appended since the last call are processed."""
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
        for line in raw[:consumed].decode("utf-8", "replace").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                o = json.loads(line)
            except Exception:
                continue
            _consume_record(o, ent["items"], ent["seen"])
        ent["offset"] += consumed
        return ent["items"]
    items = []
    seen = {}
    offset = 0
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
                _consume_record(o, items, seen)
    except OSError:
        return []
    ent = {"ident": ident, "offset": offset, "items": items, "seen": seen}
    with _cache_lock:
        if len(_cache) > 60:
            _cache.clear()
        _cache[path] = ent
    return items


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


def send_to_session(sid, text, images=None):
    text = (text or "").strip()
    imgs = _clean_images(images)
    if not text and not imgs:
        return {"ok": False, "error": "消息为空"}
    sess = find_session(sid)
    if not sess:
        return {"ok": False, "error": "找不到该会话"}
    ok, info = ensure_active(sess)
    if not ok:
        return {"ok": False, "error": info}
    payload = {"cmd": "send", "text_b64": b64(text)}
    if imgs:
        payload["images_b64"] = imgs
    r = helper.call(payload, timeout=60 + 6 * len(imgs))
    if not r.get("ok"):
        det = {"prompt": unb64(r.get("prompt_b64")), "foreground": r.get("foreground"),
               "images_pasted": r.get("images_pasted")}
        fgi = unb64(r.get("fg_b64"))
        if fgi:
            det["foreground_window"] = fgi
        err = r.get("err") or "unknown"
        if err == "cannot_focus":
            msg = "桌面窗口切不到前台" + ("（当前前台窗口: %s）" % fgi if fgi else "") + "；若电脑锁屏或弹了权限框，请先解除后重试"
            return {"ok": False, "error": "发送失败: " + msg, "detail": det}
        return {"ok": False, "error": "发送失败: %s" % err, "detail": det}
    return {"ok": True, "via": info, "method": r.get("via") or "keys", "prompt_cleared": bool(r.get("prompt_cleared")),
            "has_stop": bool(r.get("has_stop")), "images": len(imgs)}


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

    def log_message(self, fmt, *args):
        sys.stderr.write("[%s] %s\n" % (time.strftime("%H:%M:%S"), fmt % args))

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
        if u.path == "/api/transcript":
            q = parse_qs(u.query)
            sid = (q.get("session") or [""])[0]
            try:
                after = int((q.get("after") or ["0"])[0])
            except ValueError:
                after = 0
            sess = find_session(sid)
            if not sess:
                self._json(404, {"ok": False, "error": "session not found"})
                return
            tp = transcript_path(sess)
            items = get_transcript(tp) if tp else []
            total = len(items)
            start = 0
            if after <= 0:
                if total > 300:
                    start = total - 300
            else:
                start = after
            if start > total:
                start = total
            resp = {
                "ok": True,
                "total": total,
                "start": start,
                "messages": items[start:],
                "session": sess,
            }
            resp["status"] = sess.get("status", "offline")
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
            allowed = set()
            if tp:
                for m in get_transcript(tp):
                    if m.get("kind") == "files":
                        for f in m.get("files") or []:
                            allowed.add(os.path.normcase(os.path.normpath(f.get("path") or "")))
            norm = os.path.normcase(os.path.normpath(req_path))
            if norm not in allowed:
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
                self.send_header("Content-Disposition", "attachment; filename*=UTF-8''%s" % quote(os.path.basename(req_path)))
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
                if length <= 0 or length > 40_000_000:
                    self._json(400, {"ok": False, "error": "bad length"})
                    return
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                sid = body.get("session") or ""
                text = body.get("text") or ""
                images = body.get("images") or []
                if len(text) > 20000:
                    self._json(400, {"ok": False, "error": "消息过长（上限 20000 字）"})
                    return
                res = send_to_session(sid, text, images)
                sys.stdout.write("[%s] send session=%s len=%d imgs=%d -> %s\n" % (
                    time.strftime("%H:%M:%S"), sid[:20], len(text),
                    len(images) if isinstance(images, list) else 0, json.dumps(res, ensure_ascii=False)[:300]))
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
        if u.path == "/api/new":
            try:
                length = int(self.headers.get("Content-Length") or "0")
                body = json.loads(self.rfile.read(length).decode("utf-8")) if length > 0 else {}
                ws = (body.get("ws") or "").strip()
                text = body.get("text") or ""
                images = body.get("images") or []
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
                sent = False; send_res = None
                if text.strip() or imgs:
                    payload = {"cmd": "send", "text_b64": b64(text)}
                    if imgs:
                        payload["images_b64"] = imgs
                    r2 = helper.call(payload, timeout=60 + 6 * len(imgs))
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
