#!/usr/bin/env bash
# Create the quality gate this pipeline is held to and make it the default.
#
# Usage: scripts/sonar-quality-gate.sh <sonar-url> <user:password> [gate-name]
#
# The conditions are numbers on purpose: a gate with no numbers cannot fail, and
# a gate that cannot fail proves nothing. See docs/phase-3-quality-gate-ar.md for
# what each condition means.
set -euo pipefail

url="${1:?the SonarQube url, for example http://localhost:9000}"
auth="${2:?user:password}"
gate="${3:-shortlink}"

# coverage and duplication are judged on the change, because a project that starts
# at 20% coverage could otherwise never merge anything. Blockers and criticals are
# judged on the whole project, because one of those anywhere is already too many.
conditions=(
  "coverage:LT:95"
  "new_coverage:LT:80"
  "new_duplicated_lines_density:GT:3"
  "blocker_violations:GT:0"
  "critical_violations:GT:0"
)

gate_id=$(curl -s -u "$auth" "$url/api/qualitygates/list" \
  | jq -r --arg name "$gate" '.qualitygates[] | select(.name == $name) | .id')

if [ -z "$gate_id" ]; then
  gate_id=$(curl -s -u "$auth" -X POST "$url/api/qualitygates/create" \
    --data-urlencode "name=$gate" | jq -r '.id')
fi
echo "quality gate id: $gate_id"

for spec in "${conditions[@]}"; do
  metric="${spec%%:*}"
  rest="${spec#*:}"
  op="${rest%%:*}"
  error="${rest#*:}"
  curl -s -u "$auth" -X POST "$url/api/qualitygates/create_condition" \
    --data-urlencode "gateId=$gate_id" \
    --data-urlencode "metric=$metric" \
    --data-urlencode "op=$op" \
    --data-urlencode "error=$error" >/dev/null
  printf 'condition: %s %s %s\n' "$metric" "$op" "$error"
done

curl -s -u "$auth" -X POST "$url/api/qualitygates/set_as_default" \
  --data-urlencode "id=$gate_id" >/dev/null

curl -s -u "$auth" "$url/api/qualitygates/show?id=$gate_id" \
  | jq -r '"gate: \(.name) (default)", (.conditions[] | "  \(.metric) \(.op) \(.error)")'
