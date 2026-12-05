#!/usr/bin/env bash
# Cases of deploy/ci/system-node-check.sh on small renders written here and in stg2/ (Karpenter requesting its limit,
# which leaves the agent no room), against table.json or the add-on table of the repository. Needs bash, jq and helm;
# no cluster.
# Usage, from anywhere: deploy/ci/testdata/system-node/system-node-check-test.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
check=$here/../../system-node-check.sh
table=$here/table.json
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0

ok() { echo "ok    $1"; }
fail() {
  echo "FAIL  $1" >&2
  failures=$((failures + 1))
}

# expect NAME RC PATTERN... -- ARG...: system-node-check.sh ARGs exits RC and prints every fixed-string PATTERN.
expect() {
  local name=$1 want=$2 out rc=0 p
  shift 2
  local patterns=()
  while [ "$1" != -- ]; do patterns+=("$1") && shift; done
  shift
  out=$("$check" "$@" 2>&1) || rc=$?
  if [ "$rc" != "$want" ]; then
    fail "$name: exit $rc, want $want; output:"$'\n'"$out"
    return
  fi
  for p in "${patterns[@]}"; do
    grep -qF -- "$p" <<<"$out" || { fail "$name: no '$p' in:"$'\n'"$out" && return; }
  done
  ok "$name"
}
# refuse NAME PATTERN -- ARG...: like expect with exit 1, and PATTERN must not be printed.
refuse() {
  local name=$1 p=$2 out
  shift 3
  out=$("$check" "$@" 2>&1) || true
  if grep -qF -- "$p" <<<"$out"; then fail "$name: '$p' in:"$'\n'"$out"; else ok "$name"; fi
}

# deployment NAME CLASS REPLICAS CPU MEMORY [SPEC...]: a Deployment of one container; CLASS "" for none; each SPEC is
# a line of the pod spec, indented as its first level.
deployment() {
  local name=$1 class=$2 replicas=$3 cpu=$4 mem=$5 line
  shift 5
  printf -- '---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: %s\n' "$name"
  printf 'spec:\n  replicas: %s\n' "$replicas"
  printf '  template:\n    spec:\n'
  [ -z "$class" ] || printf '      priorityClassName: %s\n' "$class"
  for line in "$@"; do printf '      %s\n' "$line"; done
  printf '      containers:\n        - name: main\n          resources:\n            requests:\n'
  printf '              cpu: %s\n              memory: %s\n' "$cpu" "$mem"
}

# --- stg2/: Karpenter requesting its limit of 1 CPU leaves no room for the agent on a stg system node; at 250m it fits.
expect "stg2: Karpenter requesting 1 CPU is over allocatable" 1 \
  "FAIL  system node of stg on eks" "CPU 1990m of 1930m" "on one of 2 m7g.large nodes" \
  "the five pods that request the most CPU on it:" "karpenter/Deployment/karpenter 1000m" \
  "add-on aws-guardduty-agent/DaemonSet/aws-guardduty-agent 200m" "ztunnel/DaemonSet/ztunnel 200m" \
  -- stg "$here"/stg2/*.yaml
mkdir -p "$work/fix"
cp "$here"/stg2/*.yaml "$work/fix/"
sed '/requests:/,/memory:/ s/cpu: 1$/cpu: 250m/' "$here/stg2/karpenter.yaml" >"$work/fix/karpenter.yaml"
expect "stg2: Karpenter requesting 250m fits" 0 \
  "ok    system node of stg on eks: the load the GuardDuty agent cannot preempt is CPU 1240m of 1930m" \
  -- stg "$work"/fix/*.yaml
expect "stg2: the same on prd, a replica of a Deployment of two per node of three" 0 \
  "ok    system node of prd (charts x) on eks" "CPU 1240m of 1930m" "on one of 3 m7g.large nodes" \
  -- --label "prd (charts x) on eks" prd "$work"/fix/*.yaml

# --- CPU: three replicas on two nodes are two on one; the add-ons of the table count, a DaemonSet once per node.
mkdir -p "$work/cpu"
deployment big system-cluster-critical 3 450m 10Mi >"$work/cpu/big.yaml"
expect "cpu: over allocatable, with the pods requesting the most" 1 \
  "FAIL  system node of stg on eks" "CPU 1100m of 1000m, memory 140Mi of 1000Mi" "big/Deployment/big 900m" \
  "add-on agent/DaemonSet/agent 100m" "add-on dns/Deployment/dns 100m" \
  -- --table "$table" stg "$work/cpu/big.yaml"
refuse "cpu: no list of memory when memory fits" "the most memory" -- --table "$table" stg "$work/cpu/big.yaml"

# --- memory
mkdir -p "$work/mem"
{
  printf -- '---\napiVersion: apps/v1\nkind: DaemonSet\nmetadata:\n  name: hog\nspec:\n  template:\n    spec:\n'
  printf '      containers:\n        - name: hog\n          resources:\n            requests:\n              cpu: 10m\n'
  printf '              memory: 1Gi\n'
} >"$work/mem/hog.yaml"
expect "memory: over allocatable, with the pods requesting the most" 1 \
  "CPU 210m of 1000m, memory 1144Mi of 1000Mi" "the five pods that request the most memory on it:" \
  "hog/DaemonSet/hog 1024Mi" "add-on agent/DaemonSet/agent 100Mi" \
  -- --table "$table" stg "$work/mem/hog.yaml"
refuse "memory: no list of CPU when CPU fits" "the most CPU" -- --table "$table" stg "$work/mem/hog.yaml"

# --- pods kept off the system nodes: required affinity or a selector on karpenter.sh/nodepool; one term without it
# lets the pod onto them.
mkdir -p "$work/off"
{
  deployment exists system-cluster-critical 2 5 1Mi 'affinity:' '  nodeAffinity:' \
    '    requiredDuringSchedulingIgnoredDuringExecution:' '      nodeSelectorTerms:' '        - matchExpressions:' \
    '            - {key: karpenter.sh/nodepool, operator: Exists}'
  deployment selector system-node-critical 2 5 1Mi 'nodeSelector: {karpenter.sh/nodepool: default}'
  deployment either system-cluster-critical 2 100m 1Mi 'affinity:' '  nodeAffinity:' \
    '    requiredDuringSchedulingIgnoredDuringExecution:' '      nodeSelectorTerms:' '        - matchExpressions:' \
    '            - {key: karpenter.sh/nodepool, operator: Exists}' '        - matchExpressions:' \
    '            - {key: kubernetes.io/os, operator: In, values: [linux]}'
} >"$work/off/platform.yaml"
expect "off the system nodes: not counted" 0 "CPU 300m of 1000m, memory 121Mi of 1000Mi" \
  -- --table "$table" stg "$work/off/platform.yaml"

# --- priority: a pod the agent may preempt (no class, a class below it) is not counted; a rendered class at or above
# it is, as is the agent's own class.
mkdir -p "$work/prio"
{
  printf -- '---\napiVersion: scheduling.k8s.io/v1\nkind: PriorityClass\nmetadata:\n  name: low\nvalue: 1000\n'
  printf -- '---\napiVersion: scheduling.k8s.io/v1\nkind: PriorityClass\nmetadata:\n  name: high\nvalue: 200000000\n'
  deployment none "" 1 5 1Mi
  deployment low low 1 5 1Mi
  deployment high high 1 100m 1Mi
  deployment floor agent-high 1 100m 1Mi
} >"$work/prio/platform.yaml"
expect "priority: only pods the agent cannot preempt" 0 "CPU 400m of 1000m, memory 122Mi of 1000Mi" \
  -- --table "$table" stg "$work/prio/platform.yaml"
{
  printf -- '---\napiVersion: scheduling.k8s.io/v1\nkind: PriorityClass\nmetadata:\n  name: default\n'
  printf 'value: 200000000\nglobalDefault: true\n'
  deployment none "" 1 100m 1Mi
} >"$work/prio/default.yaml"
expect "priority: a pod without a class gets the global default's" 0 "CPU 300m of 1000m" \
  -- --table "$table" stg "$work/prio/default.yaml"
deployment mystery mystery 1 100m 1Mi >"$work/prio/mystery.yaml"
expect "priority: a class nobody defines fails" 1 "PriorityClass mystery is neither built in, rendered nor in" \
  -- --table "$table" stg "$work/prio/mystery.yaml"

# --- Karpenter: one replica on each system node, whatever its priority and however many replicas it has.
mkdir -p "$work/karpenter"
deployment karpenter "" 3 100m 1Mi >"$work/karpenter/karpenter.yaml"
expect "karpenter: one replica per node, at any priority and number of replicas" 0 "CPU 300m of 1000m, memory 121Mi" \
  -- --table "$table" stg "$work/karpenter/karpenter.yaml"

# --- init containers: an init container runs alone (the most of it and the others); a native sidecar runs beside
# the containers and beside the init containers after it.
mkdir -p "$work/init"
{
  deployment heavy system-cluster-critical 1 100m 1Mi 'initContainers:' '  - name: setup' '    resources:' \
    '      requests: {cpu: 800m, memory: 1Mi}'
  deployment sidecar system-cluster-critical 1 100m 1Mi 'initContainers:' '  - name: proxy' \
    '    restartPolicy: Always' '    resources:' '      requests: {cpu: 300m, memory: 1Mi}' '  - name: setup' \
    '    resources:' '      requests: {cpu: 150m, memory: 1Mi}'
} >"$work/init/platform.yaml"
expect "init: the scheduler's request of a pod" 1 "CPU 1450m of 1000m" "platform/Deployment/heavy 800m" \
  "platform/Deployment/sidecar 450m" -- --table "$table" stg "$work/init/platform.yaml"

# --- quantities: decimal CPU, decimal and binary memory units, bytes, a limit standing for a missing request.
mkdir -p "$work/units"
{
  printf -- '---\napiVersion: apps/v1\nkind: DaemonSet\nmetadata:\n  name: units\nspec:\n  template:\n    spec:\n'
  printf '      containers:\n        - name: a\n          resources: {requests: {cpu: "0.25", memory: 100M}}\n'
  printf '        - name: b\n          resources: {requests: {memory: 104857600}}\n'
  printf '        - name: c\n          resources: {limits: {cpu: 50m, memory: 200M}}\n'
} >"$work/units/units.yaml"
expect "units: m, decimals, M, Mi, bytes, limits" 0 "CPU 500m of 1000m, memory 507Mi of 1000Mi" \
  -- --table "$table" stg "$work/units/units.yaml"

# --- an environment the table has no system nodes for
expect "table: an environment without its number of nodes fails" 1 "has no number of system nodes for prd" \
  -- --table "$table" prd "$work/units/units.yaml"

[ "$failures" -eq 0 ] || { echo "FAIL  $failures case(s) of system-node-check.sh" >&2 && exit 1; }
echo "ok    every case of system-node-check.sh"
