"""Weekly homelab digest for Discord.

Alerts say what is broken now. This says what is drifting: disk growth,
backup ages, drive wear, restarts and pending updates, in one quiet message
a week, with the few things that deserve a look called out at the top.

Every section is independent: a source that cannot be read is reported as
unavailable instead of losing the whole digest. Standard library only.

    python digest.py --dry-run    # print the message instead of posting it
"""

import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

VM_URL = os.environ.get("VM_URL", "http://vmsingle-vm-victoria-metrics-k8s-stack:8428")
WEBHOOK_FILE = Path(os.environ.get("WEBHOOK_FILE", "/secrets/low"))
GITHUB_REPO = os.environ.get("GITHUB_REPO", "")
KUBERNETES = "https://kubernetes.default.svc"
SERVICE_ACCOUNT = Path("/var/run/secrets/kubernetes.io/serviceaccount")
USER_AGENT = "homelab-weekly-digest (1)"

IGNORED_ALERTS = "Watchdog|InfoInhibitor"
BACKUP_MAX_AGE = 36 * 3600
RESTORE_TEST_MAX_AGE = 40 * 86400
RENOVATE_MAX_AGE = 7 * 86400
VOLUME_FULL = 0.85
DISK_FULL_HORIZON_DAYS = 90
MAX_LINES = 8

COLOR_OK = 0x30A46C
COLOR_ATTENTION = 0xF5A623


def get_json(url, headers=None, context=None):
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, **(headers or {})})
    with urllib.request.urlopen(request, timeout=30, context=context) as response:
        return json.loads(response.read())


def query(expr):
    """Instant query; returns [(labels, value)]."""
    url = f"{VM_URL}/api/v1/query?{urllib.parse.urlencode({'query': expr})}"
    result = get_json(url)["data"]["result"]
    return [(sample["metric"], float(sample["value"][1])) for sample in result]


def scalar(expr):
    result = query(expr)
    return result[0][1] if result else None


def kubernetes(path):
    token = (SERVICE_ACCOUNT / "token").read_text()
    context = ssl.create_default_context(cafile=str(SERVICE_ACCOUNT / "ca.crt"))
    return get_json(f"{KUBERNETES}{path}", {"Authorization": f"Bearer {token}"}, context)


def age(seconds):
    seconds = max(0, int(seconds))
    if seconds >= 2 * 86400:
        return f"{seconds // 86400} days"
    if seconds >= 2 * 3600:
        return f"{seconds // 3600} hours"
    return f"{max(1, seconds // 60)} minutes"


def size(value):
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if abs(value) < 1024 or unit == "TiB":
            return f"{value:.0f} {unit}" if unit in ("B", "KiB", "MiB") else f"{value:.1f} {unit}"
        value /= 1024
    return ""


def parse_time(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()


def clip(lines):
    if len(lines) > MAX_LINES:
        lines = lines[: MAX_LINES - 1] + [f"…and {len(lines) - MAX_LINES + 1} more"]
    return "\n".join(lines)


# Each section returns (text, [things that need attention]).


def alerts(now):
    fired = query(
        f'count by (alertname) (count_over_time(ALERTS{{alertstate="firing", alertname!~"{IGNORED_ALERTS}"}}[7d]))'
    )
    firing = {
        labels["alertname"]
        for labels, _ in query(f'count by (alertname) (ALERTS{{alertstate="firing", alertname!~"{IGNORED_ALERTS}"}})')
    }
    if not fired:
        return "None fired this week.", []
    lines = []
    for labels, count in sorted(fired, key=lambda item: (item[0]["alertname"] not in firing, item[0]["alertname"])):
        name = labels["alertname"]
        line = f"{'🔴' if name in firing else '✅'} {name}"
        if count > 1:
            line += f" ×{count:.0f}"
        lines.append(line)
    attention = [f"{len(firing)} alert{'s are' if len(firing) > 1 else ' is'} still firing"] if firing else []
    return clip(lines), attention


def disk(now):
    used_expr = (
        'max(node_filesystem_size_bytes{mountpoint="/", fstype!="rootfs"}'
        ' - node_filesystem_avail_bytes{mountpoint="/", fstype!="rootfs"})'
    )
    total = scalar('max(node_filesystem_size_bytes{mountpoint="/", fstype!="rootfs"})')
    used = scalar(used_expr)
    before = scalar(f"{used_expr} offset 7d")
    lines, attention = [], []
    line = f"Node: {used / total:.0%} used ({size(used)} of {size(total)})"
    if before is not None:
        growth = used - before
        line += f", {'+' if growth >= 0 else '−'}{size(abs(growth))} this week"
        if growth > 0:
            days_left = (total - used) / (growth / 7)
            if days_left < DISK_FULL_HORIZON_DAYS:
                attention.append(f"the node's disk fills up in about {days_left:.0f} days at this week's rate")
    lines.append(line)
    full = query(
        # The kubelet target carries its own namespace label, so every claim
        # shows up under two; the claim name alone is unique here.
        "max by (persistentvolumeclaim) "
        f"(kubelet_volume_stats_used_bytes / kubelet_volume_stats_capacity_bytes) > {VOLUME_FULL}"
    )
    for labels, ratio in sorted(full, key=lambda item: -item[1]):
        lines.append(f"⚠️ {labels['persistentvolumeclaim']}: {ratio:.0%} full")
        attention.append(f"volume {labels['persistentvolumeclaim']} is {ratio:.0%} full")
    return clip(lines), attention


def backups(now):
    """Age of the newest backup of every volume that opted in."""
    opted_in = {
        (labels["namespace"], labels["persistentvolumeclaim"])
        for labels, _ in query('kube_persistentvolumeclaim_labels{label_recurring_job_group_longhorn_io_backup="enabled"}')
    }
    volumes = kubernetes("/apis/longhorn.io/v1beta2/namespaces/longhorn-system/volumes")["items"]
    newest = {}
    for volume in volumes:
        status = volume.get("status", {})
        claim = status.get("kubernetesStatus", {})
        newest[(claim.get("namespace"), claim.get("pvcName"))] = status.get("lastBackupAt")
    lines, attention, stale = [], [], []
    for key in sorted(opted_in):
        last = newest.get(key)
        seconds = now - parse_time(last) if last else None
        if seconds is None or seconds > BACKUP_MAX_AGE:
            stale.append(f"⚠️ {key[1]}: {'never backed up' if seconds is None else age(seconds) + ' old'}")
    if stale:
        lines += stale
        attention.append(f"{len(stale)} volume backup{'s are' if len(stale) > 1 else ' is'} out of date")
    lines.append(f"{len(opted_in) - len(stale)} of {len(opted_in)} volumes backed up in the last 36 hours")

    tested = scalar('max(kube_cronjob_status_last_successful_time{namespace="longhorn-system", cronjob="backup-restore-test"})')
    if tested is None:
        lines.append("Restore test: has not passed yet")
        attention.append("the backup restore test has never passed")
    elif now - tested > RESTORE_TEST_MAX_AGE:
        lines.append(f"⚠️ Restore test: last passed {age(now - tested)} ago")
        attention.append("the backup restore test is overdue")
    else:
        lines.append(f"Restore test: passed {age(now - tested)} ago")
    return clip(lines), attention


def drive(now):
    def value(metric, selector=""):
        return scalar(f"max({metric}{selector})")

    wear = value("smartctl_device_percentage_used")
    spare = value("smartctl_device_available_spare")
    errors = value("smartctl_device_media_errors")
    health = scalar("min(smartctl_device_smart_status)")
    temperature = value("smartctl_device_temperature", '{temperature_type="current"}')
    if health is None:
        return "No SMART data.", ["drive health is not being reported"]
    parts = [f"{wear:.0f}% of rated life used", f"{spare:.0f}% spare", f"{errors:.0f} media errors"]
    if temperature is not None:
        parts.append(f"{temperature:.0f} °C")
    attention = []
    if health == 0 or errors > 0:
        attention.append("the drive reports a health problem")
    return ("Healthy: " if not attention else "⚠️ ") + ", ".join(parts), attention


def restarts(now):
    result = query(
        "sum by (namespace, container) (increase(kube_pod_container_status_restarts_total[7d])) >= 1"
    )
    if not result:
        return "No container restarted.", []
    lines = [
        f"{labels['namespace']}/{labels['container']} ×{count:.0f}"
        for labels, count in sorted(result, key=lambda item: -item[1])
    ]
    return clip(lines), []


def updates(now):
    if not GITHUB_REPO:
        return "Not configured.", []
    api = f"https://api.github.com/repos/{GITHUB_REPO}"
    headers = {"Accept": "application/vnd.github+json"}
    pulls = get_json(f"{api}/pulls?state=open&per_page=100", headers)
    renovate = [pull for pull in pulls if pull["head"]["ref"].startswith("renovate/")]
    lines, attention = [], []
    if renovate:
        lines.append(f"{len(renovate)} update{'s' if len(renovate) > 1 else ''} waiting for review:")
        lines += [f"[{pull['title'][:70]}]({pull['html_url']})" for pull in renovate]
    else:
        lines.append("No updates waiting for review.")
    runs = get_json(f"{api}/actions/workflows/renovate.yml/runs?status=success&per_page=1", headers)["workflow_runs"]
    last = parse_time(runs[0]["updated_at"]) if runs else None
    if last is None or now - last > RENOVATE_MAX_AGE:
        lines.append("⚠️ Renovate has not run successfully for over a week")
        attention.append("Renovate has stopped running")
    else:
        lines.append(f"Renovate last ran {age(now - last)} ago")
    return clip(lines), attention


def node(now):
    booted = scalar("max(node_boot_time_seconds)")
    return f"Up for {age(now - booted)}.", []


SECTIONS = [
    ("Alerts", alerts),
    ("Disk", disk),
    ("Backups", backups),
    ("Drive health", drive),
    ("Restarts", restarts),
    ("Updates", updates),
    ("Node", node),
]


def build(now=None):
    now = now or time.time()
    fields, attention = [], []
    for title, section in SECTIONS:
        try:
            text, items = section(now)
        except Exception as error:  # noqa: BLE001 - one broken source must not lose the digest
            print(f"{title}: {type(error).__name__}: {error}", file=sys.stderr)
            text, items = "Unavailable.", [f"the digest could not read: {title.lower()}"]
        fields.append({"name": title, "value": text[:1024]})
        attention += items
    if attention:
        description = "**Worth a look:**\n" + "\n".join(f"• {item[0].upper()}{item[1:]}" for item in attention)
    else:
        description = "Nothing needs attention."
    embed = {
        "title": "Weekly digest",
        "description": description[:4000],
        "color": COLOR_ATTENTION if attention else COLOR_OK,
        "fields": fields,
        "timestamp": datetime.fromtimestamp(now, timezone.utc).isoformat(),
    }
    return {"embeds": [embed], "allowed_mentions": {"parse": []}}


def post(payload):
    request = urllib.request.Request(
        WEBHOOK_FILE.read_text().strip(),
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json", "User-Agent": USER_AGENT},
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            response.read()
    except urllib.error.HTTPError as error:
        # The URL is a secret; report the status only.
        raise SystemExit(f"Discord rejected the digest with HTTP {error.code}") from None


if __name__ == "__main__":
    message = build()
    if "--dry-run" in sys.argv:
        print(json.dumps(message, indent=2, ensure_ascii=False))
    else:
        post(message)
