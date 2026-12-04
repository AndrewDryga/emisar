"""Resolve a continuation through the shipped client for the second-page behavior case."""
import json
import subprocess

result = subprocess.run(["/bin/bash", "/packs/datadog/scripts/datadog.sh", "metrics_list", "large.cursor", "", "1"],
                        check=True, stdout=subprocess.PIPE)
cursor = json.loads(result.stdout)["next_page_cursor"]
assert len(cursor) == 6136
print(cursor)
