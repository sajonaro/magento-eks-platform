#!/bin/bash
# One-shot downloader for community Grafana dashboards.
# Run from the repo root. The output JSON files are committed to git so the
# bootstrap script does not need network egress to grafana.com.
#
#   bash cluster/observability/grafana-dashboards/download-dashboards.sh

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

declare -A DASHBOARDS=(
  [cluster-overview]=7249    # Kubernetes Cluster (overview)
  [nodes]=1860               # Node Exporter Full
  [kube-state]=13332         # kube-state-metrics-v2
)

for name in "${!DASHBOARDS[@]}"; do
  id="${DASHBOARDS[$name]}"
  echo "→ Fetching dashboard $id ($name)..."
  # grafana.com API: get latest revision metadata, then download the JSON
  REV=$(curl -fsSL "https://grafana.com/api/dashboards/${id}" \
        | python3 -c 'import sys,json; print(json.load(sys.stdin)["revision"])')
  curl -fsSL "https://grafana.com/api/dashboards/${id}/revisions/${REV}/download" \
       -o "${name}.json"

  # Strip the `__inputs` block (asks user to pick a Prometheus DS at import) —
  # not needed when imported via the kube-prometheus-stack sidecar
  python3 -c "
import json,sys
with open('${name}.json') as f: d = json.load(f)
d.pop('__inputs', None)
d.pop('__requires', None)
# Hardcode our datasource UID instead of leaving it as a variable.
# Grafana dashboards use TWO formats for datasource references:
#   - new (dict): {\"type\": \"prometheus\", \"uid\": \"...\"}
#   - old (str):  \"\${DS_PROMETHEUS}\"  or  \"\$datasource\"
# We normalise both to the new format with uid=\"prometheus\".
def fix_ds(obj):
    if isinstance(obj, dict):
        if 'datasource' in obj:
            if isinstance(obj['datasource'], dict):
                if obj['datasource'].get('type') == 'prometheus':
                    obj['datasource']['uid'] = 'prometheus'
            elif isinstance(obj['datasource'], str):
                # Old-style string reference — convert to new dict format
                obj['datasource'] = {'type': 'prometheus', 'uid': 'prometheus'}
        for v in obj.values(): fix_ds(v)
    elif isinstance(obj, list):
        for v in obj: fix_ds(v)
fix_ds(d)
with open('${name}.json', 'w') as f: json.dump(d, f, indent=2)
"
  echo "  ✓ ${name}.json"
done

echo ""
echo "Done. Commit the JSON files alongside this script."
