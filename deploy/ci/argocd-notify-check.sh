#!/usr/bin/env bash
# argocd-notify-check.sh [--label TEXT] GITOPS_DIR [RENDER]: the commit statuses Argo CD Notifications writes for the
# root on eks in each case of deploy/ci/testdata/argocd-notify/cases/, by the triggers of RENDER (Argo CD with
# platforms/eks/argo-cd.yaml; rendered here without it) and the CLI of the image base/argo-cd.yaml pins, no network.
# Status 1 when a case gets another status than it wants. Design notes: docs/reference/ci.md.
set -euo pipefail

# shellcheck source=deploy/ci/common.sh
. "$(dirname "$0")/common.sh"

label=
if [ "${1:-}" = --label ]; then
  label=${2:-}
  shift 2
fi
[ $# -ge 1 ] && [ $# -le 2 ] || fail "usage: argocd-notify-check.sh [--label TEXT] GITOPS_DIR [RENDER]"
tree=$(cd "$1" 2>/dev/null && pwd -P) || fail "$1 is not a directory"
render=${2:-}
label=${label:-$tree}
for tool in jq helm docker; do
  command -v "$tool" >/dev/null || fail "$tool is not installed"
done
cases=$ci_dir/testdata/argocd-notify

tmp=$(mktemp -d) || fail "create a temporary directory"
trap 'rm -rf "$tmp"' EXIT
export HELM_CACHE_HOME=$tmp/helm/cache HELM_CONFIG_HOME=$tmp/helm/config HELM_DATA_HOME=$tmp/helm/data
n=$tmp/n
mkdir -p "$n/s" "$n/o"

# The image every Argo CD component runs: global.image of base/argo-cd.yaml, its tag holding version@digest.
image=$(awk '/^[^[:space:]#]/ { g = ($0 ~ /^global:/); i = 0 }
  g && /^  [^[:space:]#]/ { i = ($0 ~ /^  image:/) }
  g && i && /^    repository:/ { r = $2 }
  g && i && /^    tag:/ { t = $2 }
  END { if (r != "" && t != "") print r ":" t }' "$tree/base/argo-cd.yaml" | tr -d "\"'")
[[ $image =~ ^[^@]+@sha256:[0-9a-f]{64}$ ]] ||
  fail "base/argo-cd.yaml: global.image.repository and tag give '$image', not an image pinned by one digest"

if [ -z "$render" ]; then
  render=$tmp/argocd.yaml
  bootstrap=$tree/argocd/bootstrap.json
  helm template argocd "$(jq -r .chart "$bootstrap")" --repo "$(jq -r .repo "$bootstrap")" \
    --version "$(jq -r .version "$bootstrap")" --namespace argocd --values "$tree/$(jq -r .values "$bootstrap")" \
    --values "$tree/platforms/eks/argo-cd.yaml" >"$render" 2>"$tmp/err" ||
    { cat "$tmp/err" >&2; fail "helm template Argo CD with platforms/eks/argo-cd.yaml"; }
fi

# The ConfigMap of the notifications without its services: a trigger is evaluated without one, and the GitHub service
# would need a real private key. Every trigger counts as the root's: its subscription names them all.
awk 'function flush() { if (doc ~ /(^|\n)kind: ConfigMap\n/ && doc ~ /\n  name: argocd-notifications-cm\n/) printf "%s", doc
    doc = "" }
  /^---/ { flush(); next } { doc = doc $0 "\n" } END { flush() }' "$render" |
  awk '/^  service\./ { skip = 1; next } skip && /^    / { next } { skip = 0; print }' >"$n/cm.yaml"
[ "$(grep -c '^kind: ConfigMap' "$n/cm.yaml")" = 1 ] ||
  fail "$render holds not exactly one ConfigMap argocd-notifications-cm"
triggers=$(sed -n 's/^  trigger\.\([^:]*\):.*/\1/p' "$n/cm.yaml" | paste -sd ' ' -)
[ -n "$triggers" ] || fail "ConfigMap argocd-notifications-cm of $render has no trigger"

# Each document of a case is one snapshot: the Application of app.yaml followed by its status, wanting the newest
# commit status (# want:, - for none) of the commit the snapshot's root is at (status.sync.revision).
: >"$tmp/wants"
for f in "$cases"/cases/*.yaml; do
  awk -v c="$(basename "$f" .yaml)" -v dir="$n/s" -v app="$cases/app.yaml" -v wants="$tmp/wants" '
    function flush(  file, l) {
      if (doc == "") return
      i++
      file = sprintf("%s/%s.%02d.yaml", dir, c, i)
      while ((getline l < app) > 0) print l > file
      close(app)
      printf "%s", doc > file
      close(file)
      print c "\t" i "\t" want >> wants
      doc = ""; want = ""
    }
    /^---/ { flush(); next }
    /^# want: / { want = $3 }
    { doc = doc $0 "\n" }
    END { flush() }' "$f"
done
bad=$(awk -F '\t' '$3 !~ /^(pending|success|failure|-)$/ { print "  " $1 " snapshot " $2 }' "$tmp/wants")
[ -z "$bad" ] || fail "snapshots without '# want: pending|success|failure|-':"$'\n'"$bad"

# One container for every evaluation. The CLI builds a Kubernetes client before it reads the files: a server nobody
# listens on (there is no network) and a token keep it from asking for one.
# shellcheck disable=SC2016 # expanded by the shell of the container
inner='f="--config-map /n/cm.yaml --secret :empty --server https://127.0.0.1:1 --token none -n argocd"
argocd admin notifications trigger get -o json $f >/n/triggers.json 2>/n/triggers.err
argocd admin notifications template get -o json $f >/n/templates.json 2>/n/templates.err
for s in /n/s/*.yaml; do
  for t in "$@"; do
    b=${s##*/}
    argocd admin notifications trigger run "$t" "$s" $f >"/n/o/${b%.yaml}.$t" 2>"/n/o/${b%.yaml}.$t.err"
  done
done'
# shellcheck disable=SC2086 # one argument per trigger
docker_ run --rm --network none --user "$(id -u):$(id -g)" -v "$n:/n" "$image" sh -c "$inner" sh $triggers \
  </dev/null >"$tmp/run" 2>&1 || { cat "$tmp/run" >&2; fail "run the Argo CD CLI of $image"; }
for what in triggers templates; do
  jq -e 'type == "object"' "$n/$what.json" >/dev/null 2>&1 ||
    { cat "$n/$what.err" >&2; fail "the Argo CD CLI read no $what from ConfigMap argocd-notifications-cm (above)"; }
done

# The result of each condition of each trigger on each snapshot, as the CLI prints them: one row per condition.
: >"$tmp/evals"
while IFS=$'\t' read -r c i _; do
  s=$(printf '%s.%02d' "$c" "$i")
  for t in $triggers; do
    awk 'NR > 1 && ($NF == "true" || $NF == "false") { print $NF }' "$n/o/$s.$t" >"$tmp/rows"
    want=$(jq --arg t "$t" '.[$t] | length' "$n/triggers.json")
    if [ "$(grep -c . "$tmp/rows")" != "$want" ]; then
      cat "$n/o/$s.$t" "$n/o/$s.$t.err" >&2
      fail "case $c snapshot $i: the Argo CD CLI evaluated $(grep -c . "$tmp/rows") conditions of trigger $t, not $want (above)"
    fi
    awk -v c="$c" -v i="$i" -v t="$t" '{ print c "\t" i "\t" t "\t" (NR - 1) "\t" $0 }' "$tmp/rows" >>"$tmp/evals"
  done
done <"$tmp/wants"

# The snapshots as JSON, read by Helm as Argo CD reads YAML, so the check needs no YAML tool of its own.
mkdir -p "$tmp/yj/templates" "$tmp/yj/in"
printf 'apiVersion: v2\nname: yj\nversion: 0.1.0\n' >"$tmp/yj/Chart.yaml"
printf '%s\n' '{{- range $doc := regexSplit `(?m)^---.*$` (.Files.Get "in/doc") -1 }}' \
  '{{- if regexMatch `(?m)^[^#\s]` $doc }}' '# json {{ fromYaml $doc | toJson }}' '{{- end }}' '{{- end }}' \
  >"$tmp/yj/templates/json.yaml"
while IFS=$'\t' read -r c i _; do
  echo ---
  cat "$n/s/$(printf '%s.%02d' "$c" "$i").yaml"
done <"$tmp/wants" >"$tmp/yj/in/doc"
helm template yj "$tmp/yj" | sed -n 's/^# json //p' >"$tmp/apps" || fail "read the snapshots of $cases"
[ "$(wc -l <"$tmp/apps")" -eq "$(wc -l <"$tmp/wants")" ] || fail "read the snapshots of $cases: not one Application each"

# The rules of notifications-engine (pkg/controller): a condition with oncePer sends once per value of it; one without
# sends each time it turns true, its state forgotten while false. The triggers of one snapshot run in no set order, so
# two that send different states to one commit at once are a problem. oncePer and a template's revisionPath must be
# plain fields of the Application, which the check reads itself.
jq -n -r --slurpfile trig "$n/triggers.json" --slurpfile tmpl "$n/templates.json" \
  --rawfile evals "$tmp/evals" --rawfile wants "$tmp/wants" --rawfile apps "$tmp/apps" '
  $trig[0] as $T | $tmpl[0] as $P
  | def field($e; $app): if ($e | test("^app(\\.[A-Za-z_][A-Za-z0-9_]*)+$")) then $app | getpath($e | split(".")[1:])
      else error("oncePer \($e) is no field app.<key>...: the check reads no other form") end;
    def revision($name; $app): ($P[$name].github.revisionPath // "") as $r
      | ($r | capture("^\\{\\{ *\\.app(?<p>(\\.[A-Za-z_][A-Za-z0-9_]*)+) *\\}\\}$")
         // error("template \($name): revisionPath \($r) is no field {{.app.<key>...}}: the check reads no other form"))
      | .p | split(".")[1:] as $p | $app | getpath($p);
    def lines($s): $s | split("\n") | map(select(. != "") | split("\t"));
  (lines($evals) | map({key: (.[0:4] | join("\t")), value: .[4]}) | from_entries) as $R
  | [$T | to_entries[] | .key as $t | .value | to_entries[] | {t: $t, ci: (.key | tostring), c: .value}] as $conds
  | [lines($wants), ($apps | split("\n") | map(select(. != ""))) ] | transpose
  | map({case: .[0][0], idx: .[0][1], want: .[0][2], app: (.[1] | fromjson)})
  | group_by(.case)[] | sort_by(.idx | tonumber) as $seq
  | reduce $seq[] as $s ({notified: {}, last: {}, got: [], problems: []};
      reduce $conds[] as $x (.sent = [];
        ($R[[$s.case, $s.idx, $x.t, $x.ci] | join("\t")] // error("no result of \($x.t) on \($s.case) \($s.idx)")) as $r
        | ("\($x.t)[\($x.ci)]" + (if $x.c.oncePer then " " + (field($x.c.oncePer; $s.app) | tojson) else "" end)) as $key
        | if $r == "false" then (if $x.c.oncePer then . else del(.notified[$key]) end)
          elif .notified[$key] then .
          else .notified[$key] = true
            | .sent += [$x.c.send[] | select($P[.].github.status.state)
                | {rev: revision(.; $s.app), state: $P[.].github.status.state, t: $x.t}]
          end)
      | .problems += [.sent | group_by(.rev)[] | select(map(.state) | unique | length > 1)
          | "snapshot \($s.idx): triggers \(map(.t) | unique | join(", ")) send \(map(.state) | unique | join(" and "))"
            + " to \(.[0].rev) at once, in no set order"]
      | reduce .sent[] as $m (.; .last[$m.rev] = $m.state)
      | .got += [.last[$s.app.status.sync.revision] // "-"])
  | [$seq[0].case, (.got | join(" ")), ($seq | map(.want) | join(" ")), (.problems | join("; "))] | @tsv' \
  >"$tmp/results" 2>"$tmp/err" || { sed 's/^/    /' "$tmp/err" >&2; fail "follow the cases of $cases (above)"; }

failed=0
while IFS=$'\t' read -r c got want problems; do
  if [ "$got" = "$want" ] && [ -z "$problems" ]; then
    echo "ok    argocd notifications of $label: case $c: $got"
  else
    echo "FAIL  argocd notifications of $label: case $c: newest status per snapshot $got, want $want${problems:+; $problems}" >&2
    failed=1
  fi
done <"$tmp/results"
[ "$failed" -eq 0 ] || exit 1
echo "ok    argocd notifications of $label: $(wc -l <"$tmp/results" | tr -d ' ') cases with the CLI of $image"
