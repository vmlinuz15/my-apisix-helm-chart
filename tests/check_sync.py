"""Integration test against the isolated, disposable gateway in coraza-sync-smoke.sh."""
import http.client
import json
import os
from pathlib import Path
import shutil
import sys
import time

sys.path.insert(0, "/sync")
import coraza_sync as sidecar


def admin(method="GET", body=None):
    conn = http.client.HTTPConnection("127.0.0.1", 9180, timeout=5)
    conn.request(method, sidecar.RULE, json.dumps(body) if body else None, {
        "X-API-KEY": os.environ["APISIX_ADMIN_KEY"], "Content-Type": "application/json"})
    response = conn.getresponse()
    assert response.status in (200, 201), (response.status, response.read())
    return json.load(response)


root = Path("/tmp/rules")
snapshot = shutil.copytree("/conf", root / "..first")
(root / "..data").symlink_to(snapshot)
initial = sidecar.directives(root, "DetectionOnly", True, [])
other = {"header_name": "X-Test-Request-ID"}
for attempt in range(40):
    try:
        admin("PUT", {"plugins": {
            "request-id": other,
            "coraza-filter": {"conf": {"default_directives": "default",
                "directives_map": {"default": initial, "keep": ["SecRuleEngine Off"]}}}
        }})
        break
    except OSError:
        time.sleep(0.5)
else:
    raise RuntimeError("isolated APISIX did not start")

before = admin()
assert sidecar.sync(initial) == "unchanged"
assert admin()["modifiedIndex"] == before["modifiedIndex"]
updated = shutil.copytree(snapshot, root / "..next")
(updated / "25-test.conf").write_text("# sync test")
(root / "..link").symlink_to(updated)
(root / "..link").replace(root / "..data")
desired = sidecar.directives(root, "DetectionOnly", True, [])
assert desired != initial and sidecar.sync(desired) == "updated"
expected = before["value"]["plugins"]
expected["coraza-filter"]["conf"]["directives_map"]["default"] = desired
assert admin()["value"]["plugins"] == expected
assert sidecar.sync(desired) == "unchanged"
(updated / "30-owasp-crs.conf").unlink()
try:
    sidecar.directives(root, "DetectionOnly", True, [])
except ValueError:
    pass
else:
    raise AssertionError("accepted missing CRS")
print("PASS: no-op, atomic projection, scoped PATCH, sibling plugins and groups, missing CRS")
