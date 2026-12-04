"""Read independent persisted fixture state after each mutation."""
import json
import ssl
import sys
import urllib.request

context = ssl.create_default_context(cafile="/packs/datadog/test/fixtures/server.crt")
with urllib.request.urlopen("https://datadog-api/fixture/state", context=context, timeout=5) as response:
    state = json.load(response)

mode = sys.argv[1]
if mode == "create-monitor":
    value = state["new_monitor"]
    assert value["name"] == "Capacity" and value["query"].endswith(" > 95") and value["options"]["thresholds"] == {"critical":95}
elif mode in ("update-monitor","rename-monitor"):
    value = state["monitor"]
    assert value["options"]["notify_no_data"] is True and value["message"] == "Review latency"
    assert value["tags"] == ["service:api"] and value["options"]["thresholds"]["warning"] == 75
    expected = 95 if mode == "update-monitor" else 90
    assert value["options"]["thresholds"]["critical"] == expected and value["query"].endswith(" > " + str(expected))
    assert value["name"] == ("API saturation" if mode == "update-monitor" else "Renamed")
elif mode == "create-downtime":
    value = state["new_downtime"]["attributes"]
    assert value["monitor_identifier"] == {"monitor_id":42} and value["scope"] == "env:staging" and value["schedule"]["end"]
elif mode == "copy-dashboard":
    original, new = state["dashboard"], state["new_dashboard"]
    assert len(original["widgets"]) == 1 and original["title"] == "Operations"
    assert new["title"] == "Investigation" and len(new["widgets"]) == 2
    assert new["widgets"][0] == {"definition": original["widgets"][0]["definition"]}
    assert new["widgets"][1]["definition"]["requests"][0]["q"] == "avg:system.cpu.user{env:prod}"
elif mode == "create-dashboard":
    value = state["new_dashboard"]
    assert value["title"] == "API metrics" and value["widgets"][0]["definition"]["requests"][0]["q"] == "avg:system.cpu.user{env:prod}"
elif mode in ("add-member","remove-member"):
    ids = [r["id"] for r in state["members"]]
    assert "other" in ids and ("abc-def-123" in ids) == (mode == "add-member")
    assert ("foo-123-bar" in ids) == (mode == "add-member") and "dashboard" in state
elif mode in ("delete-monitor","cancel-downtime","delete-dashboard"):
    assert mode.split("-")[1] not in state
else:
    raise AssertionError("Unrecognized postcondition")
print("verified")
