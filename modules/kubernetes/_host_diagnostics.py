"""Write one local diagnostic snapshot; never read commands from the socket."""

import json
import os
import re
import subprocess
from pathlib import Path

UNITS = (
    "k3s.service",
    "nix-daemon.service",
    "tailscaled.service",
    "kata-nix.socket",
)


def read(path):
    try:
        return path.read_text().strip()
    except OSError:
        return None


def systemd(*args):
    return subprocess.check_output(args, stdin=subprocess.DEVNULL, text=True, timeout=5)


def failed_units():
    units = json.loads(systemd("systemctl", "list-units", "--failed", "--output=json"))
    return [{k: row.get(k) for k in ("unit", "active", "sub")} for row in units]


def journal():
    # Export event metadata only. Free-form messages, arguments and environment
    # variables can contain credentials even in an otherwise routine error.
    lines = systemd(
        "journalctl",
        "--boot",
        "--since=-1h",
        "--priority=warning",
        "--lines=40",
        "--no-pager",
        "--quiet",
        "--output=json",
        "--output-fields=_SYSTEMD_UNIT,PRIORITY,MESSAGE_ID",
        *(f"--unit={unit}" for unit in UNITS),
    )
    events = []
    for line in lines.splitlines():
        row = json.loads(line)
        if row.get("_SYSTEMD_UNIT") not in UNITS:
            continue
        event = {
            "unit": row["_SYSTEMD_UNIT"],
            "priority": int(row["PRIORITY"]),
            "timestamp_us": int(row["__REALTIME_TIMESTAMP"]),
        }
        if re.fullmatch("[0-9a-f]{32}", str(row.get("MESSAGE_ID"))):
            event["message_id"] = row["MESSAGE_ID"]
        events.append(event)
    return events


def disks():
    result = {}
    for path in ("/", "/nix", "/persist", "/var/lib"):
        try:
            fs = os.statvfs(path)
        except OSError:
            continue
        result[path] = {
            "available_bytes": fs.f_bavail * fs.f_frsize,
            "total_bytes": fs.f_blocks * fs.f_frsize,
            "available_inodes": fs.f_favail,
        }
    return result


def temperatures():
    result = []
    for sensor in sorted(Path("/sys/class/hwmon").glob("hwmon*/temp*_input")):
        value = read(sensor)
        if value and re.fullmatch("-?[0-9]+", value):
            result.append(
                {
                    "chip": read(sensor.parent / "name"),
                    "sensor": read(
                        sensor.with_name(sensor.name.replace("_input", "_label"))
                    )
                    or sensor.stem,
                    "celsius": int(value) / 1000,
                }
            )
    return result


def filesystem_errors():
    result = {}
    for device in Path("/sys/fs/btrfs").glob("*/devinfo/*/error_stats"):
        data = read(device)
        if data:
            result[f"{device.parents[2].name}/{device.parent.name}"] = {
                key: int(count) for key, count in re.findall(r"(\w+)\s+(\d+)", data)
            }
    return result


def generation():
    system = Path("/run/current-system")
    profile = Path("/nix/var/nix/profiles/system")
    return {
        "active": system.resolve().name,
        "version": read(system / "nixos-version"),
        "profile": profile.readlink().name if profile.is_symlink() else None,
    }


def snapshot():
    report = {"hostname": os.uname().nodename}
    for section in (
        generation,
        disks,
        filesystem_errors,
        temperatures,
        failed_units,
        journal,
    ):
        try:
            report[section.__name__] = section()
        except (OSError, subprocess.SubprocessError, ValueError, TypeError, KeyError):
            report[section.__name__] = None
    return report


if __name__ == "__main__":
    print(json.dumps(snapshot()))
