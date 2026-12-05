#!/usr/bin/env bash
# system-node-check.sh [--table FILE] [--label TEXT] ENV FILE...: the load the GuardDuty agent cannot preempt on one
# system node of ENV on eks, from the rendered manifests FILE (named <component>.yaml) and the add-on table
# (deploy/ci/system-node.json, or FILE), against the node's allocatable CPU and memory; status 1 over either.
# Design notes: docs/reference/ci.md.
set -euo pipefail

# shellcheck source=deploy/ci/common.sh
. "$(dirname "$0")/common.sh"

table=$ci_dir/system-node.json label=
while [ $# -gt 0 ]; do
  case $1 in
  --table) table=${2:-} && shift 2 ;;
  --label) label=${2:-} && shift 2 ;;
  *) break ;;
  esac
done
[ $# -ge 2 ] || fail "usage: system-node-check.sh [--table FILE] [--label TEXT] ENV FILE..."
env=$1
shift
label=${label:-$env on eks}
for tool in jq helm; do
  command -v "$tool" >/dev/null || fail "$tool is not installed"
done
jq -e --arg env "$env" '.node.count[$env] | numbers' "$table" >/dev/null ||
  fail "$table has no number of system nodes for $env (node.count.$env)"
jq -e '.node.allocatable | (.cpu | test("^[0-9]+m$")) and (.memory | test("^[0-9]+Mi$"))' "$table" >/dev/null ||
  fail "$table: node.allocatable must give cpu in millicores (1930m) and memory in MiB (6627Mi)"

tmp=$(mktemp -d) || fail "create a temporary directory"
trap 'rm -rf "$tmp"' EXIT
export HELM_CACHE_HOME=$tmp/helm/cache HELM_CONFIG_HOME=$tmp/helm/config HELM_DATA_HOME=$tmp/helm/data

# The workloads and PriorityClasses of the renders, each document tagged with its file's component on a first line.
# The rest stays out: CustomResourceDefinitions alone make a render too large for Helm's file reader below.
for f in "$@"; do
  awk -v c="$(basename "$f" .yaml)" '
    function flush() { if (keep) printf "---\nsvpComponent: %s\n%s", c, doc; doc = ""; keep = 0 }
    /^---/ { flush(); next }
    { doc = doc $0 "\n" }
    /^kind: *["'\'']?(DaemonSet|Deployment|StatefulSet|PriorityClass)["'\'']?$/ { keep = 1 }
    END { flush() }' "$f"
done >"$tmp/docs.yaml"

# Helm reads the YAML, as Argo CD and the charts do, so no YAML tool of its own: one line of JSON per document.
mkdir -p "$tmp/yj/templates" "$tmp/yj/in"
printf 'apiVersion: v2\nname: yj\nversion: 0.1.0\n' >"$tmp/yj/Chart.yaml"
printf '%s\n' '{{- range $doc := regexSplit `(?m)^---.*$` (.Files.Get "in/doc") -1 }}' \
  '{{- if regexMatch `(?m)^[^#\s]` $doc }}' '# json {{ fromYaml $doc | toJson }}' '{{- end }}' '{{- end }}' \
  >"$tmp/yj/templates/json.yaml"
cp "$tmp/docs.yaml" "$tmp/yj/in/doc"
helm template yj "$tmp/yj" | sed -n 's/^# json //p' >"$tmp/docs.json" || fail "read the renders of $label"

# One line per pod: kind, name, the requests a node gives it per replica, how many replicas one node holds, and
# whether the agent may preempt it (counted 0 then). Requests follow the scheduler: a container without a request has
# its limit as request; an init container runs before the others, beside the native sidecars started before it.
jq -n -r --arg env "$env" --slurpfile table "$table" '
  $table[0] as $t | $t.node.count[$env] as $nodes
  | $t.priority_classes[$t.preemptor.priority_class] as $floor
  | def cpu: if . == null then 0 elif type == "number" then . * 1000
      elif endswith("m") then .[:-1] | tonumber else tonumber * 1000 end | ceil;
    def mem: if . == null then 0 elif type == "number" then .
      else (capture("^(?<n>[0-9.eE+-]+)(?<u>[A-Za-z]*)$") // error("memory quantity \(.)"))
        | (.n | tonumber) * ({"": 1, "m": 0.001, "k": 1e3, "K": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "Ki": 1024,
            "Mi": 1048576, "Gi": 1073741824, "Ti": 1099511627776}[.u] // error("memory unit \(.u)")) end;
    def req: (.resources // {}) as $r | {cpu: ($r.requests.cpu // $r.limits.cpu | cpu),
      mem: ($r.requests.memory // $r.limits.memory | mem)};
    def add($a; $b): {cpu: ($a.cpu + $b.cpu), mem: ($a.mem + $b.mem)};
    def most($a; $b): {cpu: ([$a.cpu, $b.cpu] | max), mem: ([$a.mem, $b.mem] | max)};
    def pod: (reduce (.containers // [])[] as $c ({cpu: 0, mem: 0}; add(.; $c | req))) as $run
      | reduce (.initContainers // [])[] as $c ({side: {cpu: 0, mem: 0}, init: {cpu: 0, mem: 0}};
          if $c.restartPolicy == "Always" then .side = add(.side; $c | req)
          else .init = most(.init; add(.side; $c | req)) end)
      | most(add($run; .side); .init);
    def forbidden: (.nodeSelector // {} | has("karpenter.sh/nodepool")) or
      ((.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms // []) as $terms
        | ($terms | length) > 0 and all($terms[]; any(.matchExpressions[]?;
          .key == "karpenter.sh/nodepool" and (.operator == "Exists" or .operator == "In"))));
  [inputs] as $docs
  | ({"system-node-critical": 2000001000, "system-cluster-critical": 2000000000}
     + ($t.priority_classes // {})
     + ([$docs[] | select(.kind == "PriorityClass") | {(.metadata.name): .value}] | add // {})) as $classes
  | ([$docs[] | select(.kind == "PriorityClass" and .globalDefault == true) | .value] | max // 0) as $default
  | def priority($c): if $c == null then $default else $classes[$c] // error("PriorityClass \($c) is neither"
      + " built in, rendered nor in priority_classes of the add-on table") end;
    def per_node($kind; $replicas; $prio; $karpenter):
      if $kind == "DaemonSet" or $karpenter then 1
      elif $prio >= $floor then (($replicas // 1) / $nodes | ceil) else 0 end;
  ($docs[] | select(.kind != "PriorityClass") | .spec.template.spec as $s
    | select($s | forbidden | not)
    | ($s | pod) as $r
    | [.svpComponent + "/" + .kind + "/" + .metadata.name,
       per_node(.kind; .spec.replicas; priority($s.priorityClassName); .svpComponent == "karpenter"
         and .kind == "Deployment"), $r.cpu, $r.mem]),
  ($t.addons[] as $a | $a.pods[]
    | ["add-on " + $a.addon + "/" + .kind + "/" + .name,
       per_node(.kind; .replicas; priority(.priority_class); false), (.requests.cpu | cpu), (.requests.memory | mem)])
  | @tsv' "$tmp/docs.json" >"$tmp/pods" 2>"$tmp/err" || {
  sed 's/^/    /' "$tmp/err" >&2
  fail "read the pods of $label (above)"
}

nodes=$(jq -r --arg env "$env" '.node.count[$env]' "$table")
type=$(jq -r '.node.instance_type' "$table")
read -r alloc_cpu alloc_mem < <(jq -r '.node.allocatable | "\(.cpu[:-1]) \(.memory[:-2])"' "$table")
# The load of one node: each pod's requests times the replicas one node holds, CPU in millicores, memory in MiB.
awk -F '\t' '$2 > 0 { printf "%s\t%d\t%d\n", $1, $2 * $3, ($2 * $4 + 1048575) / 1048576 }' "$tmp/pods" >"$tmp/load"
read -r cpu mem < <(awk -F '\t' '{ c += $2; m += $3 } END { printf "%d %d\n", c, m }' "$tmp/load")
summary="CPU ${cpu}m of ${alloc_cpu}m, memory ${mem}Mi of ${alloc_mem}Mi allocatable on one of $nodes $type nodes"
if [ "$cpu" -le "$alloc_cpu" ] && [ "$mem" -le "$alloc_mem" ]; then
  echo "ok    system node of $label: the load the GuardDuty agent cannot preempt is $summary"
  exit 0
fi
echo "FAIL  system node of $label: the load the GuardDuty agent cannot preempt is over allocatable: $summary" >&2
for res in cpu mem; do
  if [ "$res" = cpu ]; then
    [ "$cpu" -gt "$alloc_cpu" ] || continue
    col=2 unit=m name=CPU
  else
    [ "$mem" -gt "$alloc_mem" ] || continue
    col=3 unit=Mi name=memory
  fi
  echo "      the five pods that request the most $name on it:" >&2
  sort -t $'\t' -k"$col","$col"nr -k1,1 "$tmp/load" | head -5 |
    awk -F '\t' -v c="$col" -v u="$unit" '{ printf "        %s %d%s\n", $1, $c, u }' >&2
done
exit 1
