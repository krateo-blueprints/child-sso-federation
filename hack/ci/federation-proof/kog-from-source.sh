#!/usr/bin/env bash
# Package the keystone KOG chart from a checkout of its repository at an exact commit, inside CI.
# Usage: kog-from-source.sh <40-char sha> <checkout dir>. Exports KOG_CHART_TGZ and KOG_SOURCE_DESC through
# GITHUB_ENV. Nothing published is used.
set -euo pipefail
sha=$1 dir=$2
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::kog_ref must be a full 40-character lowercase commit SHA, got '$sha'"; exit 1; }
head=$(git -C "$dir" rev-parse HEAD)
[ "$head" = "$sha" ] || { echo "::error::checked out $head, not $sha"; exit 1; }
chart="$dir/helm/openstack-keystone-operator-kog"
work=$(mktemp -d); cp -r "$chart" "$work/chart"
sed -i "s/CHART_VERSION/0.0.0-src.${sha:0:12}/g" "$work/chart/Chart.yaml"
helm package "$work/chart" -d "$work/out" >/dev/null
tgz=$(ls "$work"/out/*.tgz)
n=$(tar -xzOf "$tgz" | grep -c 'action: findby' || true)
[ "$n" = 3 ] || { echo "::error::the packaged chart has $n 'action: findby' verbs, expected 3 (group, domain, project)"; exit 1; }
echo "packaged chart carries $n findby verbs"
echo "KOG_CHART_TGZ=$tgz" >> "$GITHUB_ENV"
echo "KOG_SOURCE_DESC=krateo-blueprints/openstack-keystone-operator-kog@$sha (chart packaged from source in this job)" >> "$GITHUB_ENV"
echo "packaged $tgz from $sha"
