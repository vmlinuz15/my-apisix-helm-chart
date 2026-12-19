"""Sync only the default directive list of an existing APISIX Coraza rule."""

import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import time


RULE = "/apisix/admin/global_rules/coraza-filter"
TARGET = RULE + "/plugins/coraza-filter/conf/directives_map/default"


def directives(directory, mode, inspect_body, extra):
    # Pin one atomic kubelet projection; never mix files from two versions.
    snapshot = (directory / "..data").resolve(strict=True)
    files = {p.name: p.read_text(encoding="utf-8") for p in sorted(snapshot.glob("*.conf"))}
    if snapshot != (directory / "..data").resolve(strict=True):
        raise ValueError("projection changed")
    if mode not in ("DetectionOnly", "On") or not isinstance(extra, list):
        raise ValueError("invalid settings")
    result = ["Include @recommended-conf", "SecRuleEngine " + mode]
    if not inspect_body:
        result.append("SecRequestBodyAccess Off")
    result.append("SecResponseBodyAccess Off")
    for name, content in files.items():
        result.append(content)
        if name == "10-crs-setup.conf":
            result.extend(extra)
    text = "\n".join(result)
    for name, include in (("10-crs-setup.conf", "Include @crs-setup-conf"),
                          ("30-owasp-crs.conf", "Include @owasp_crs/*.conf")):
        if include not in files.get(name, "").splitlines() or text.splitlines().count(include) != 1:
            raise ValueError("missing or duplicate CRS include")
    if len(re.findall(r"(?im)^\s*SecRuleEngine\b", text)) != 1:
        raise ValueError("unexpected engine override")
    return result


def request(method, path, data=None):
    conn = http.client.HTTPConnection("127.0.0.1", int(os.environ["ADMIN_PORT"]), timeout=5)
    try:
        conn.request(method, path, None if data is None else json.dumps(data), {
            "X-API-KEY": os.environ["APISIX_ADMIN_KEY"],
            "Content-Type": "application/json",
        })
        response = conn.getresponse()
        if response.status != 200:
            raise RuntimeError(f"{method} HTTP {response.status}")
        return json.load(response)["value"]["plugins"]["coraza-filter"]["conf"]
    finally:
        conn.close()


def sync(desired):
    conf = request("GET", RULE)
    if conf["default_directives"] != "default":
        raise ValueError("unexpected default directive group")
    if conf["directives_map"]["default"] == desired:
        return "unchanged"
    updated = request("PATCH", TARGET, desired)
    if updated["directives_map"]["default"] != desired:
        raise ValueError("update not confirmed")
    return "updated"


def main():
    interval = int(os.environ["SYNC_INTERVAL"])
    settings = (Path("/rules"), os.environ["RULE_MODE"],
                os.environ["INSPECT_BODY"] == "true", json.loads(os.environ["EXTRA_DIRECTIVES"]))
    applied = None
    while True:
        try:
            desired = directives(*settings)
            digest = hashlib.sha256(json.dumps(desired).encode()).hexdigest()
            if digest != applied:
                status = sync(desired)
                print(f"coraza-filter {status} sha256={digest[:16]}")
                applied = digest
        except (OSError, http.client.HTTPException, ValueError, KeyError, TypeError, RuntimeError) as exc:
            applied = None
            # Never print credentials, response bodies or user-provided rules.
            reason = str(exc) if isinstance(exc, RuntimeError) else type(exc).__name__
            print(f"coraza-filter sync failed: {reason}; retry in {interval}s")
        time.sleep(interval)


if __name__ == "__main__":
    main()
