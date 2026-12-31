#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Keep the reverse SSH tunnel to the Aliyun relay host alive.

The tunnel binds 127.0.0.1:8787 on the Aliyun host and forwards it to this
PC's Claude Desktop Web bridge (127.0.0.1:8787). nginx on the host publishes
it over HTTPS on port 8444 (https://your-domain.example:8444/); access is
protected by the bridge's two-layer auth (access code + long key).
If ssh exits for any reason this supervisor restarts it with a short backoff.
"""
import ctypes
import json
import os
import subprocess
import sys
import time

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
SSH_EXE = r"C:\Windows\System32\OpenSSH\ssh.exe"
LOG_FILE = os.path.join(BASE_DIR, "relay.log")
SSH_LOG_FILE = os.path.join(BASE_DIR, "ssh.log")

CONFIG_FILE = os.path.join(BASE_DIR, "config.json")


def _load_config():
    cfg = {}
    try:
        with open(CONFIG_FILE, encoding="utf-8") as f:
            cfg = json.load(f)
    except Exception:
        pass
    return cfg


_CFG = _load_config()
KEY = os.path.join(BASE_DIR, _CFG.get("key") or "relay_key")
KNOWN_HOSTS = os.path.join(BASE_DIR, _CFG.get("known_hosts") or "known_hosts")
REMOTE_USER = os.environ.get("CDW_RELAY_USER") or _CFG.get("user") or "claude-relay"
REMOTE_HOST = os.environ.get("CDW_RELAY_HOST") or _CFG.get("host") or ""
REMOTE_FORWARD = _CFG.get("forward") or "127.0.0.1:8787:127.0.0.1:8787"

SSH_ARGS = [
    SSH_EXE, "-N", "-T",
    "-i", KEY,
    "-o", "IdentitiesOnly=yes",
    "-o", "BatchMode=yes",
    "-o", "UserKnownHostsFile=" + KNOWN_HOSTS,
    "-o", "StrictHostKeyChecking=yes",
    "-o", "ExitOnForwardFailure=yes",
    "-o", "ServerAliveInterval=10",
    "-o", "ServerAliveCountMax=3",
    "-o", "ConnectTimeout=10",
    "-o", "TCPKeepAlive=yes",
    "-R", REMOTE_FORWARD,
    "%s@%s" % (REMOTE_USER, REMOTE_HOST),
]

MIN_BACKOFF = 2
MAX_BACKOFF = 30
STABLE_SECONDS = 120
LOG_MAX_BYTES = 1_000_000


def log(msg):
    sys.stdout.write("[%s] %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), msg))
    sys.stdout.flush()


def acquire_single_instance():
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.CreateMutexW.restype = ctypes.c_void_p
    kernel32.CreateMutexW.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_wchar_p]
    handle = kernel32.CreateMutexW(None, False, "Local\\ClaudeDesktopWebRelaySupervisor")
    if not handle:
        return None
    if ctypes.get_last_error() == 183:  # ERROR_ALREADY_EXISTS
        return None
    return handle


def rotate_log(path):
    try:
        if os.path.getsize(path) > LOG_MAX_BYTES:
            os.replace(path, path + ".1")
    except OSError:
        pass


def main():
    if not REMOTE_HOST:
        log("relay host not configured: create relay/config.json (see relay/config.example.json)")
        return
    mutex = acquire_single_instance()
    if not mutex:
        log("another supervisor instance is already running; exiting")
        return
    rotate_log(LOG_FILE)
    rotate_log(SSH_LOG_FILE)
    log("supervisor started (pid=%d)" % os.getpid())
    backoff = MIN_BACKOFF
    while True:
        started = time.time()
        log("starting tunnel: %s@%s -R %s" % (REMOTE_USER, REMOTE_HOST, REMOTE_FORWARD))
        proc = None
        ssh_log = None
        try:
            ssh_log = open(SSH_LOG_FILE, "ab", buffering=0)
            proc = subprocess.Popen(
                SSH_ARGS,
                stdin=subprocess.DEVNULL,
                stdout=ssh_log,
                stderr=subprocess.STDOUT,
                creationflags=subprocess.CREATE_NO_WINDOW,
            )
        except OSError as e:
            log("failed to start ssh: %s" % e)
        if proc is not None:
            rc = proc.wait()
            lived = time.time() - started
            log("tunnel exited rc=%s after %.1fs" % (rc, lived))
            if lived > STABLE_SECONDS:
                backoff = MIN_BACKOFF
            else:
                backoff = min(backoff * 2, MAX_BACKOFF)
        else:
            backoff = min(backoff * 2, MAX_BACKOFF)
            lived = 0
        if ssh_log is not None:
            try:
                ssh_log.close()
            except OSError:
                pass
        log("restarting in %ds" % backoff)
        time.sleep(backoff)


if __name__ == "__main__":
    main()
