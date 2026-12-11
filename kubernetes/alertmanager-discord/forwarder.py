"""Alertmanager -> Discord forwarder that keeps one embed per alert group.

Alertmanager's own Discord integration can only post new messages, so a
problem and its resolution arrive as two. This receives Alertmanager's
webhook instead and uses the Discord webhook's ability to edit its own
messages:

  * a group that starts firing posts one embed (this notifies);
  * a partial or full resolution edits that embed in place, turning it
    green once nothing is firing (edits do not notify);
  * a new instance joining a firing group, or Alertmanager's repeat
    reminder, replaces the embed with a fresh one so it notifies again and
    sits at the bottom of the channel.

A firing embed ends with a link to the hand-off page on the node
(modules/nixos/alert-handoff.nix), which starts an agent on the alert.

POST /hook/heartbeat is the dead-man switch: Alertmanager delivers its
always-firing Watchdog alert there every few minutes and each delivery
pings an outside monitor, which raises the alarm when the pings stop.

Standard library only: it runs from a ConfigMap on a stock Python image.
"""

import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

SECRETS_DIR = Path(os.environ.get("WEBHOOK_URL_DIR", "/secrets"))
STATE_FILE = Path(os.environ.get("STATE_FILE", "/state/state.json"))
PORT = int(os.environ.get("PORT", "8000"))
# Page that starts an agent on an alert; empty leaves the link out.
HANDOFF_URL = os.environ.get("HANDOFF_URL", "")
USER_AGENT = "alertmanager-discord-forwarder (homelab, 1)"

COLORS = {"critical": 0xE5484D, "warning": 0xF5A623, "resolved": 0x30A46C}
DEFAULT_FIRING_COLOR = 0xF5A623
# Discord rejects embeds whose description exceeds 4096 characters.
MAX_DESCRIPTION = 3900
MAX_ALERT_TEXT = 500
# An incident nobody resolved (rule deleted, Alertmanager state lost) should
# not be remembered forever.
STATE_MAX_AGE = 30 * 86400

lock = threading.Lock()


def log(message):
    print(message, file=sys.stderr, flush=True)


def parse_time(value):
    """Parse Alertmanager's RFC 3339 timestamps (up to nanosecond precision)."""
    if not value or value.startswith("0001-"):
        return None
    match = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?(Z|[+-]\d\d:\d\d)$", value)
    if not match:
        return None
    offset = "+00:00" if match.group(2) == "Z" else match.group(2)
    return datetime.fromisoformat(match.group(1) + offset).timestamp()


def format_duration(seconds):
    seconds = max(0, int(seconds))
    days, rest = divmod(seconds, 86400)
    hours, rest = divmod(rest, 3600)
    minutes = rest // 60
    if days:
        return f"{days}d {hours}h"
    if hours:
        return f"{hours}h {minutes}m"
    if minutes:
        return f"{minutes}m"
    return "under a minute"


def alert_text(alert):
    """Summary in bold plus the first paragraph of the description."""
    annotations = alert.get("annotations", {})
    summary = (annotations.get("summary") or "").strip()
    description = (annotations.get("description") or "").strip().split("\n\n")[0].strip()
    if not summary:
        labels = alert.get("labels", {})
        summary = ", ".join(
            f"{key}={value}" for key, value in sorted(labels.items()) if key not in ("alertname", "severity")
        ) or labels.get("alertname", "alert")
    text = f"**{summary}**"
    if description and description != summary:
        text += f"\n{description}"
    if len(text) > MAX_ALERT_TEXT:
        text = text[: MAX_ALERT_TEXT - 1] + "…"
    return text


def render(incident):
    """Build the Discord webhook payload for an incident."""
    alerts = sorted(incident["alerts"].values(), key=lambda a: (a["status"] != "firing", a["starts"] or 0))
    firing = [a for a in alerts if a["status"] == "firing"]
    resolved = not firing

    lines = []
    for alert in alerts:
        if alert["status"] == "firing":
            lines.append(f"🔴 {alert['text']}")
        else:
            duration = ""
            if alert["starts"] and alert["ends"]:
                duration = f" after {format_duration(alert['ends'] - alert['starts'])}"
            lines.append(f"✅ {alert['text']}\n*Resolved{duration}*")

    description = ""
    for index, line in enumerate(lines):
        if len(description) + len(line) + 2 > MAX_DESCRIPTION:
            description += f"\n\n…and {len(lines) - index} more"
            break
        description += ("\n\n" if description else "") + line
    if HANDOFF_URL and not resolved:
        query = urllib.parse.urlencode({"name": incident["alertname"]})
        description += f"\n\n[Hand to agent]({HANDOFF_URL}?{query})"

    severity = incident.get("severity") or "none"
    if resolved:
        color = COLORS["resolved"]
        title = f"Resolved: {incident['alertname']}"
    else:
        color = COLORS.get(severity, DEFAULT_FIRING_COLOR)
        title = incident["alertname"]
        if len(alerts) > 1:
            title += f" ({len(firing)} firing)"

    embed = {
        "title": title[:256],
        "description": description,
        "color": color,
        "footer": {"text": f"severity: {severity}"},
    }
    started = min((a["starts"] for a in alerts if a["starts"]), default=None)
    if started:
        embed["timestamp"] = datetime.fromtimestamp(started, timezone.utc).isoformat()
    return {"embeds": [embed], "allowed_mentions": {"parse": []}}


class Discord:
    """Minimal client for one webhook URL."""

    def __init__(self, url):
        self.url = url.strip()

    def _request(self, method, url, payload=None):
        data = json.dumps(payload).encode() if payload is not None else None
        for attempt in range(4):
            request = urllib.request.Request(url, data=data, method=method)
            request.add_header("Content-Type", "application/json")
            # Discord rejects urllib's default User-Agent.
            request.add_header("User-Agent", USER_AGENT)
            try:
                with urllib.request.urlopen(request, timeout=10) as response:
                    body = response.read()
                    return response.status, json.loads(body) if body else None
            except urllib.error.HTTPError as error:
                body = error.read()
                if error.code == 429 and attempt < 3:
                    try:
                        delay = float(json.loads(body).get("retry_after", 1))
                    except (ValueError, AttributeError):
                        delay = 1.0
                    time.sleep(min(delay, 10) + 0.1)
                    continue
                return error.code, None
        return 429, None

    def post(self, payload):
        status, body = self._request("POST", f"{self.url}?wait=true", payload)
        if status != 200 or not body:
            raise RuntimeError(f"Discord rejected the new message with HTTP {status}")
        return body["id"]

    def edit(self, message_id, payload):
        """Returns False when the message no longer exists."""
        status, _ = self._request("PATCH", f"{self.url}/messages/{message_id}", payload)
        if status == 404:
            return False
        if status != 200:
            raise RuntimeError(f"Discord rejected the edit with HTTP {status}")
        return True

    def delete(self, message_id):
        status, _ = self._request("DELETE", f"{self.url}/messages/{message_id}")
        if status not in (204, 404):
            log(f"could not delete superseded message {message_id}: HTTP {status}")


def ping(url):
    """Tell the outside monitor that alerts still get this far."""
    request = urllib.request.Request(url.strip(), headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(request, timeout=10) as response:
        response.read()


def load_state():
    try:
        return json.loads(STATE_FILE.read_text())
    except (FileNotFoundError, ValueError):
        return {}


def save_state(state):
    temporary = STATE_FILE.with_suffix(".tmp")
    temporary.write_text(json.dumps(state))
    temporary.replace(STATE_FILE)


def handle(channel, payload, discord, state, now=None):
    """Apply one Alertmanager notification. Mutates `state`."""
    now = now or time.time()
    for key in [k for k, v in state.items() if now - v.get("updated", now) > STATE_MAX_AGE]:
        del state[key]

    key = f"{channel}:{payload.get('groupKey', '')}"
    incident = state.get(key)
    known = incident is not None
    if not known:
        common = payload.get("commonLabels", {})
        alerts = payload.get("alerts", [])
        first_labels = alerts[0].get("labels", {}) if alerts else {}
        incident = {
            "alertname": common.get("alertname") or first_labels.get("alertname") or "Alert",
            "severity": common.get("severity") or first_labels.get("severity"),
            "alerts": {},
            "message_id": None,
        }

    new_firing = False
    newly_resolved = False
    for alert in payload.get("alerts", []):
        fingerprint = alert.get("fingerprint") or json.dumps(alert.get("labels", {}), sort_keys=True)
        record = {
            "status": alert.get("status", "firing"),
            "text": alert_text(alert),
            "starts": parse_time(alert.get("startsAt")),
            "ends": parse_time(alert.get("endsAt")),
        }
        previous = incident["alerts"].get(fingerprint)
        if record["status"] == "firing" and (previous is None or previous["status"] != "firing"):
            new_firing = True
        if record["status"] != "firing" and previous is not None and previous["status"] == "firing":
            newly_resolved = True
        incident["alerts"][fingerprint] = record

    # Alertmanager lists every firing alert of the group in each notification,
    # so a remembered firing alert it no longer mentions has resolved.
    mentioned = {
        a.get("fingerprint") or json.dumps(a.get("labels", {}), sort_keys=True) for a in payload.get("alerts", [])
    }
    for fingerprint, record in incident["alerts"].items():
        if fingerprint not in mentioned and record["status"] == "firing":
            record["status"] = "resolved"
            record["ends"] = now
            newly_resolved = True

    all_resolved = all(a["status"] != "firing" for a in incident["alerts"].values())
    if all_resolved and not known:
        # A resolution for an incident we never posted (state lost): one
        # green message is the best that can be done.
        discord.post(render(incident))
        return

    body = render(incident)
    message_id = incident["message_id"]
    # A notification in which nothing started or stopped firing is
    # Alertmanager's repeat reminder.
    repost = message_id is None or new_firing or not (newly_resolved or all_resolved)
    if not repost and not discord.edit(message_id, body):
        repost = True
    if repost:
        incident["message_id"] = discord.post(body)
        if message_id:
            discord.delete(message_id)

    if all_resolved:
        state.pop(key, None)
    else:
        incident["updated"] = now
        state[key] = incident


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _reply(self, status, text):
        body = text.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/healthz":
            self._reply(200, "ok\n")
        else:
            self._reply(404, "not found\n")

    def do_POST(self):
        match = re.fullmatch(r"/hook/([a-z0-9-]+)", self.path)
        if not match:
            self._reply(404, "not found\n")
            return
        channel = match.group(1)
        try:
            url = (SECRETS_DIR / channel).read_text()
        except OSError:
            self._reply(404, f"no webhook configured for {channel}\n")
            return
        try:
            payload = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
        except ValueError:
            self._reply(400, "invalid JSON\n")
            return
        if channel == "heartbeat":
            try:
                ping(url)
            except Exception as error:  # noqa: BLE001 - Alertmanager retries
                # The exception text can hold the ping URL, which is a secret.
                log(f"heartbeat: ping failed ({type(error).__name__})")
                self._reply(502, "ping failed\n")
                return
            self._reply(200, "ok\n")
            return
        # A non-2xx answer makes Alertmanager retry the notification.
        try:
            with lock:
                state = load_state()
                try:
                    handle(channel, payload, Discord(url), state)
                finally:
                    save_state(state)
        except Exception as error:  # noqa: BLE001 - report and let Alertmanager retry
            log(f"{channel}: {payload.get('groupKey')}: {error}")
            self._reply(502, "delivery failed\n")
            return
        log(f"{channel}: {payload.get('status')} {payload.get('groupKey')}")
        self._reply(200, "ok\n")


if __name__ == "__main__":
    ThreadingHTTPServer(("", PORT), Handler).serve_forever()
