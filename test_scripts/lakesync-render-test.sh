#!/bin/bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.

# Render tests of lakeSync and of the RDRS login with MySQL users.
# Needs only helm, bash and git: no cluster.
#
# Part 1 - values of a chart without these features, as "helm upgrade
#   --reuse-values" supplies them, still render, and render no lakeSync.
# Part 2 - a lakeSync pod gets the time it needs to stop and to start.
# Part 3 - the schema refuses values that the pod cannot run with.
# Part 4 - the CA for the MySQL server reaches the RDRS configuration.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

PASS=0; FAIL=0
assert() { # <description> <command>
  if eval "$2"; then PASS=$((PASS + 1)); echo "  ok: $1"
  else FAIL=$((FAIL + 1)); echo "  FAIL: $1"; echo "    check: $2"; fi
}

# Render from a copy without venv/.git: helm loads every file in the chart
# directory, and a local venv makes each render take minutes.
CHART="$WORK_DIR/chart"
rsync -a --exclude venv --exclude .git --exclude .claude "$REPO_ROOT/" "$CHART/"

LAKESYNC=(--set lakesync.enabled=true
  --set lakesync.catalog.uri=http://catalog:8181/api/catalog
  --set lakesync.catalog.warehouse=lake
  --set 'lakesync.tables[0].database=shop' --set 'lakesync.tables[0].table=orders')

render() { # <name> <helm arguments>: 0 if the chart renders
  local name=$1; shift
  helm template t "$CHART" "$@" > "$WORK_DIR/$name.yaml" 2> "$WORK_DIR/$name.err"
}

echo "Part 1 - values without the features"
# The values file of the last chart without lakeSync, and no schema: the
# schema of a new chart is not applied to what a release already has.
OLD="$WORK_DIR/old"
rsync -a "$CHART/" "$OLD/"
rm "$OLD/values.schema.json"
python3 - "$CHART/values.yaml" "$OLD/values.yaml" <<'PY'
import sys
import yaml
values = yaml.safe_load(open(sys.argv[1]))
values.pop("lakesync")
values["rdrs"]["security"].pop("mysqlAuth")
for section in ("networkPolicy", "podDisruptionBudget", "meta", "images", "nodeSelector",
                "tolerations", "terminationGracePeriodSeconds"):
    values[section].pop("lakesync", None)
for kind in ("limits", "requests"):
    values["resources"][kind]["cpus"].pop("lakesync", None)
    values["resources"][kind]["memory"].pop("lakesyncMiB", None)
values["timeoutsMinutes"].pop("lakesyncStartupProbe")
yaml.safe_dump(values, open(sys.argv[2], "w"))
PY
assert "the chart renders" 'helm template t "$OLD" > "$WORK_DIR/old.yaml" 2> "$WORK_DIR/old.err"'
assert "without a lakeSync object" '! grep -q "^  name: lakesync" "$WORK_DIR/old.yaml"'

echo "Part 2 - stopping and starting"
grace() { grep -A400 "^  name: lakesync$" "$WORK_DIR/$1.yaml" | grep -m1 terminationGracePeriodSeconds | tr -dc 0-9; }
threshold() { grep -A6 "startupProbe:" "$WORK_DIR/$1.yaml" | grep -m1 failureThreshold | tr -dc 0-9; }
assert "lakeSync renders" 'render on "${LAKESYNC[@]}"'
assert "120 seconds to stop by default" '[ "$(grace on)" = 120 ]'
assert "5 minutes to start by default" '[ "$(threshold on)" = 60 ]'
assert "the integer form renders" 'render integer "${LAKESYNC[@]}" --set terminationGracePeriodSeconds=600 --skip-schema-validation'
assert "and leaves lakeSync its 120 seconds" '[ "$(grace integer)" = 120 ]'
assert "a longer start renders" 'render slow "${LAKESYNC[@]}" --set timeoutsMinutes.lakesyncStartupProbe=30'
assert "as 30 minutes of probes" '[ "$(threshold slow)" = 360 ]'

echo "Part 3 - schema"
assert "a port that needs root is refused" '! render port "${LAKESYNC[@]}" --set lakesync.port=80'
assert "less time to stop than a commit takes is refused" '! render short "${LAKESYNC[@]}" --set terminationGracePeriodSeconds.lakesync=30'

echo "Part 4 - CA of the MySQL server"
AUTH=(--set rdrs.security.mysqlAuth.enabled=true --set meta.rdrs.statefulSet.endToEndTls.enabled=true)
assert "MySQL login renders" 'render auth "${AUTH[@]}"'
assert "without a CA file none is configured" '! grep -q ServerCACertFile "$WORK_DIR/auth.yaml"'
assert "with a CA file" 'render ca "${AUTH[@]}" --set rdrs.security.mysqlAuth.serverCaCertFile=/etc/tls/ca.crt'
assert "it is in the RDRS configuration" 'grep -q "\"ServerCACertFile\": \"/etc/tls/ca.crt\"" "$WORK_DIR/ca.yaml"'

echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" = "0" ]
