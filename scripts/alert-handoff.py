"""Start a T3 Code agent on a firing alert.

The Discord alert embeds link here (kubernetes/alertmanager-discord.nix).
GET /alert?name=<alertname> shows what Alertmanager knows about the alert
and a button; pressing it starts a thread on this node's T3 Code server,
briefed with the alert, its labels and the latest logs of the pod it names.
The thread then shows up in every T3 Code client paired with this node.

Only a POST starts an agent, so link previews and prefetching cannot, and
the POST must carry a token that only the page holds, so another web page
cannot submit the form either.

Runs as the T3 Code user from modules/nixos/alert-handoff.nix. Standard
library only.
"""

import hashlib
import hmac
import html
import json
import os
import re
import secrets
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BIND = os.environ.get("BIND", "127.0.0.1")
PORT = int(os.environ.get("PORT", "3780"))
# Clone of the repository that defines the node; the agent works in it.
REPO_DIR = os.environ["REPO_DIR"]
REPO_URL = os.environ["REPO_URL"]
# Where the user opens T3 Code.
T3_URL = os.environ["T3_URL"]
# A project made from the command line has no default model.
T3_PROVIDER = os.environ["T3_PROVIDER"]
T3_MODEL = os.environ["T3_MODEL"]
ALERTMANAGER = (
    "/api/v1/namespaces/victoria-metrics/services/"
    "http:vmalertmanager-vm-victoria-metrics-k8s-stack:9093/proxy/api/v2/alerts"
)
LOG_LINES = 50
MAX_LOG_CHARS = 6000
# A second press within this window opens the thread already started.
REUSE_SECONDS = 30 * 60

SECRET = secrets.token_bytes(32)
lock = threading.Lock()
started = {}  # alert name -> (time, thread id)


def log(message):
    print(message, file=sys.stderr, flush=True)


def run(args, stdin=None, timeout=60):
    return subprocess.run(args, input=stdin, capture_output=True, text=True, timeout=timeout, check=False)


def token(name):
    return hmac.new(SECRET, name.encode(), hashlib.sha256).hexdigest()


def fetch_alerts(name):
    """Alerts of this name that Alertmanager holds right now."""
    query = urllib.parse.urlencode({"filter": f'alertname="{name}"'})
    result = run(["kubectl", "get", "--raw", f"{ALERTMANAGER}?{query}"])
    if result.returncode != 0:
        raise RuntimeError(f"Alertmanager did not answer: {result.stderr.strip()[:300]}")
    return json.loads(result.stdout)


def pod_logs(labels):
    namespace, pod = labels.get("namespace"), labels.get("pod")
    if not namespace or not pod:
        return None
    args = ["kubectl", "logs", "--namespace", namespace, pod, f"--tail={LOG_LINES}"]
    if labels.get("container"):
        args += ["--container", labels["container"]]
    else:
        args += ["--all-containers", "--prefix"]
    result = run(args, timeout=30)
    text = result.stdout.strip() if result.returncode == 0 else ""
    return text[-MAX_LOG_CHARS:] or None


def build_prompt(name, alerts):
    lines = []
    if alerts:
        lines.append(f"The alert {name} is firing on the homelab. Investigate it: find the root cause and say how to fix it.")
        lines.append("")
        lines.append("What Alertmanager reports:")
        for alert in alerts:
            labels = alert.get("labels", {})
            annotations = alert.get("annotations", {})
            lines.append("")
            lines.append("- labels: " + ", ".join(f"{key}={value}" for key, value in sorted(labels.items())))
            lines.append(f"  firing since: {alert.get('startsAt', 'unknown')}")
            for key in ("summary", "description", "runbook_url"):
                if annotations.get(key):
                    lines.append(f"  {key}: {annotations[key]}")
        seen = set()
        for alert in alerts:
            labels = alert.get("labels", {})
            key = (labels.get("namespace"), labels.get("pod"), labels.get("container"))
            if key in seen or len(seen) >= 3:
                continue
            seen.add(key)
            logs = pod_logs(labels)
            if logs:
                lines.append("")
                lines.append(f"Last {LOG_LINES} log lines of pod {key[0]}/{key[1]}:")
                lines.append("```")
                lines.append(logs)
                lines.append("```")
    else:
        lines.append(
            f"The alert {name} fired on the homelab and Alertmanager no longer lists it, so it has "
            "probably resolved. Find out why it fired and whether it is likely to come back."
        )
    lines += [
        "",
        "Where you are:",
        "- On the homelab node itself: a single-node k3s cluster on NixOS. kubectl, journalctl, nix and sudo work.",
        "- This folder is a clone of the repository that defines the node and the cluster; start with AGENTS.md. "
        "Argo CD deploys the cluster from GitHub main, and this clone cannot push.",
        "- Metrics are in VictoriaMetrics and logs in VictoriaLogs, both in the victoria-metrics namespace "
        "(reach them with `kubectl get --raw` through the service proxy).",
        "",
        "Diagnose first. Do not change the cluster, the host or the repository without asking; "
        "end with what is wrong, the evidence, and the fix you propose.",
    ]
    return "\n".join(lines)


def ensure_project():
    """Clone the repository once and register it as a T3 Code project."""
    if not os.path.isdir(os.path.join(REPO_DIR, ".git")):
        result = run(["git", "clone", "--quiet", REPO_URL, REPO_DIR], timeout=300)
        if result.returncode != 0:
            raise RuntimeError(f"could not clone the repository: {result.stderr.strip()[:300]}")
        added = run(["t3", "project", "add", "--title", "homelab alerts", REPO_DIR])
        if added.returncode != 0:
            log(f"t3 project add: {(added.stderr or added.stdout).strip()[:300]}")
    else:
        # Best effort: a stale clone is still good enough to investigate with.
        run(["git", "-C", REPO_DIR, "pull", "--quiet", "--ff-only"], timeout=120)


def start_thread(name, alerts):
    ensure_project()
    result = run(
        [
            "t3", "thread", "start",
            "--title", f"Alert: {name}",
            "--provider", T3_PROVIDER,
            "--model", T3_MODEL,
            "--json", REPO_DIR, "-",
        ],
        stdin=build_prompt(name, alerts),
        timeout=120,
    )
    if result.returncode != 0:
        raise RuntimeError(f"T3 Code did not start a thread: {(result.stderr or result.stdout).strip()[:400]}")
    try:
        reply = json.loads(result.stdout)
        return str(reply.get("threadId") or reply.get("id") or "")
    except ValueError:
        return result.stdout.strip().splitlines()[-1] if result.stdout.strip() else ""


PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title>
<style>
  :root {{ color-scheme: dark; }}
  body {{ font: 16px/1.5 system-ui, sans-serif; background: #111; color: #eee;
         max-width: 40rem; margin: 0 auto; padding: 1.5rem 1rem; }}
  h1 {{ font-size: 1.3rem; overflow-wrap: anywhere; }}
  .alert {{ background: #1c1c1c; border-left: 4px solid #e5484d; border-radius: 6px;
            padding: .75rem 1rem; margin: .75rem 0; overflow-wrap: anywhere; }}
  .muted {{ color: #999; font-size: .9rem; }}
  button, a.button {{ display: inline-block; font: inherit; font-weight: 600; color: #111;
            background: #eee; border: 0; border-radius: 6px; padding: .7rem 1.2rem;
            margin-top: 1rem; text-decoration: none; cursor: pointer; }}
</style></head><body>
<h1>{title}</h1>
{body}
</body></html>
"""


def describe(alerts):
    if not alerts:
        return '<p class="muted">Alertmanager no longer lists this alert, so it has probably resolved. ' \
               "An agent can still look into why it fired.</p>"
    parts = []
    for alert in alerts[:20]:
        annotations = alert.get("annotations", {})
        labels = alert.get("labels", {})
        summary = annotations.get("summary") or ", ".join(
            f"{key}={value}" for key, value in sorted(labels.items()) if key not in ("alertname", "severity")
        )
        text = f"<strong>{html.escape(summary)}</strong>"
        if annotations.get("description"):
            text += f"<br>{html.escape(annotations['description'])}"
        text += f'<br><span class="muted">since {html.escape(alert.get("startsAt", "unknown"))}</span>'
        parts.append(f'<div class="alert">{text}</div>')
    return "\n".join(parts)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _page(self, status, title, body):
        data = PAGE.format(title=html.escape(title), body=body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _name(self):
        url = urllib.parse.urlsplit(self.path)
        if url.path != "/alert":
            return None
        name = urllib.parse.parse_qs(url.query).get("name", [""])[0]
        # Alert names are Prometheus label values written in this repository.
        return name if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_:]{0,99}", name) else None

    def do_GET(self):
        if self.path == "/healthz":
            self._page(200, "ok", "")
            return
        name = self._name()
        if not name:
            self._page(404, "Not found", "<p>No such page.</p>")
            return
        try:
            alerts = fetch_alerts(name)
        except Exception as error:  # noqa: BLE001 - shown to the user
            self._page(502, name, f"<p>{html.escape(str(error))}</p>")
            return
        form = (
            f'<form method="post" action="/alert?name={html.escape(name)}">'
            f'<input type="hidden" name="token" value="{token(name)}">'
            "<button>Start an agent on this</button></form>"
        )
        self._page(200, name, describe(alerts) + form)

    def do_POST(self):
        name = self._name()
        if not name:
            self._page(404, "Not found", "<p>No such page.</p>")
            return
        length = min(int(self.headers.get("Content-Length", "0")), 4096)
        form = urllib.parse.parse_qs(self.rfile.read(length).decode(errors="replace"))
        if not hmac.compare_digest(form.get("token", [""])[0], token(name)):
            self._page(403, name, "<p>This page has expired. Open the link from Discord again.</p>")
            return
        link = f'<a class="button" href="{html.escape(T3_URL)}">Open T3 Code</a>'
        with lock:
            previous = started.get(name)
            if previous and time.time() - previous[0] < REUSE_SECONDS:
                self._page(200, name, f"<p>An agent is already on this (thread {html.escape(previous[1])}).</p>{link}")
                return
            try:
                thread = start_thread(name, fetch_alerts(name))
            except Exception as error:  # noqa: BLE001 - shown to the user
                log(f"{name}: {error}")
                self._page(502, name, f"<p>{html.escape(str(error))}</p>")
                return
            started[name] = (time.time(), thread)
        log(f"{name}: started thread {thread}")
        self._page(
            200,
            name,
            f"<p>An agent is investigating in the thread <strong>Alert: {html.escape(name)}</strong> "
            f"of the project <strong>homelab alerts</strong>.</p>{link}",
        )


if __name__ == "__main__":
    ThreadingHTTPServer((BIND, PORT), Handler).serve_forever()
