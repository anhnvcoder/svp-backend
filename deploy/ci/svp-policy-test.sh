#!/usr/bin/env bash
# Tests for the image policies of chart svp-policy: the checks of an image split by what each verifies, one policy each,
# so that each has a webhook of its own and the API server calls them in parallel. Every check sits in exactly one
# policy, the spec they share is alike line for line, and every value reaches every policy. Renders the chart under
# temporary Helm homes. Needs bash, awk and helm: no cluster, no network.

# Usage, from anywhere: deploy/ci/svp-policy-test.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
chart=$(cd "$here/../helm/svp-policy" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0

ok() { echo "ok    $1"; }
bad() {
  echo "FAIL  $1" >&2
  failures=$((failures + 1))
}

# expected WHAT PART: the split, fixed here: the variables, checks (variables.<name> that must be empty) or
# attestations of policy <name>-PART.
expected() {
  case $1-$2 in
    variables-sig) echo "podImages foreign matched unsigned" ;;
    variables-vuln) echo "matched unattested wrongPlatforms critical stale" ;;
    variables-prov) echo "matched unproven wrongBuilder wrongRepository wrongRef" ;;
    checks-sig) echo "foreign unsigned" ;;
    checks-vuln) echo "unattested wrongPlatforms critical stale" ;;
    checks-prov) echo "unproven wrongBuilder wrongRepository wrongRef" ;;
    attestations-sig) echo "" ;;
    attestations-vuln) echo vuln ;;
    attestations-prov) echo provenance ;;
    *) echo "expected: no $1 of part $2" >&2 && exit 2 ;;
  esac
}

# render NAME [HELM ARGS...]: helm template of the chart into $work/NAME (output and errors), each image policy also
# into $work/NAME.d/<its name>.yaml, their names in order in $work/NAME.names. Fails when helm template does.
render() {
  local name=$1
  shift
  rm -rf "$work/$name.d"
  mkdir -p "$work/$name.d"
  HELM_CACHE_HOME=$work/helm/cache HELM_CONFIG_HOME=$work/helm/config HELM_DATA_HOME=$work/helm/data \
    helm template svp-policy "$chart" "$@" >"$work/$name" 2>&1 || return 1
  awk -v dir="$work/$name.d" 'function flush() { if (keep) { printf "%s", buf >(dir "/" name ".yaml")
      close(dir "/" name ".yaml"); print name } buf = ""; keep = 0; name = "" }
    /^---/ { flush(); next } { buf = buf $0 "\n" } $0 == "kind: ImageValidatingPolicy" { keep = 1 }
    keep && name == "" && /^  name: / { name = $2 } END { flush() }' "$work/$name" >"$work/$name.names"
}
# names NAME: the image policies of render NAME on one line.
names() { tr '\n' ' ' <"$work/$1.names" | sed 's/ $//'; }
# section FILE KEY: the lines of section KEY of spec (attestations, variables, validations) of the policy in FILE.
section() { awk -v key="  $2:" '$0 == key { on = 1; next } on && /^  [^ ]/ { on = 0 } on' "$1"; }
# common FILE: the policy in FILE without its name and its attestations, variables and validations.
common() {
  awk '/^  name: / && !named { named = 1; next } /^  (attestations|variables|validations):$/ { skip = 1; next }
    skip && /^  [^ ]/ { skip = 0 } !skip' "$1"
}
# declared FILE KEY: the names of the entries of section KEY (attestations or variables), on one line.
declared() { section "$1" "$2" | sed -n 's/^    - name: //p' | tr '\n' ' ' | sed 's/ $//'; }
# checks FILE: the variables whose emptiness the validations of FILE require, on one line; any other expression
# printed as it is.
checks() {
  section "$1" validations | sed -n 's/^    - expression: //p' |
    sed 's/^size(variables\.\([A-Za-z]*\)) == 0$/\1/' | tr '\n' ' ' | sed 's/ $//'
}

# split NAME PARTS: render NAME holds exactly the policies <prefix>-<part> of PARTS (prefix svp-images unless the
# render set another), each with the variables, checks and attestations above, reading only what it declares, with the
# spec of the first; every check of PARTS is in exactly one of them.
split() {
  local name=$1 parts=$2 prefix=${3:-svp-images} part f want="" all="" first="" got
  for part in $parts; do want="$want $prefix-$part"; done
  if [ "$(names "$name")" = "${want# }" ]; then
    ok "$name: image policies ${want# }"
  else
    bad "$name: image policies are '$(names "$name")', want '${want# }'"
    return 0
  fi
  for part in $parts; do
    f=$work/$name.d/$prefix-$part.yaml
    got=$(declared "$f" variables)
    want=$(expected variables "$part")
    if [ "$got" = "$want" ]; then ok "$name: $prefix-$part declares variables $want"; else
      bad "$name: $prefix-$part declares variables '$got', want '$want'"
    fi
    got=$(checks "$f")
    want=$(expected checks "$part")
    all="$all $got"
    if [ "$got" = "$want" ]; then ok "$name: $prefix-$part checks $want"; else
      bad "$name: $prefix-$part checks '$got', want '$want'"
    fi
    got=$(declared "$f" attestations)
    want=$(expected attestations "$part")
    if [ "$got" = "$want" ] && { [ -n "$want" ] || ! grep -q '^  attestations:' "$f"; }; then
      ok "$name: $prefix-$part has attestations '${want}'"
    else
      bad "$name: $prefix-$part has attestations '$got', want '$want'"
    fi
    got=$({ grep -o 'variables\.[A-Za-z]*' "$f" || true; } | sed 's/^variables\.//' | sort -u | while read -r v; do
      [[ " $(declared "$f" variables) " == *" $v "* ]] || printf '%s ' "$v"
    done)
    got=$got$({ grep -o 'attestations\.[A-Za-z]*' "$f" || true; } | sed 's/^attestations\.//' | sort -u |
      while read -r a; do
      [[ " $(declared "$f" attestations) " == *" $a "* ]] || printf 'attestations.%s ' "$a"
    done)
    if [ -z "$got" ]; then ok "$name: $prefix-$part reads only variables and attestations it declares"; else
      bad "$name: $prefix-$part reads undeclared $got"
    fi
    if [ -z "$first" ]; then
      first=$f
    elif [ "$(common "$f")" = "$(common "$first")" ]; then
      ok "$name: $prefix-$part has the spec of $(basename "$first" .yaml) line for line"
    else
      bad "$name: the spec of $prefix-$part differs from $(basename "$first" .yaml):"$'\n'"$(diff <(common "$first") \
        <(common "$f") || true)"
    fi
  done
  want=$(for part in $parts; do expected checks "$part"; done | tr ' ' '\n' | sort)
  got=$(tr ' ' '\n' <<<"${all# }" | sort)
  if [ "$got" = "$want" ] && [ -z "$(uniq -d <<<"$got")" ]; then
    ok "$name: $(grep -c . <<<"$got") checks in all, each in exactly one policy"
  else
    bad "$name: checks in all '$(tr '\n' ' ' <<<"$got")', want each of '$(tr '\n' ' ' <<<"$want")' once"
  fi
}

# each NAME DESCRIPTION PATTERN: every image policy of render NAME has a line matching the grep PATTERN.
each() {
  local f missing=""
  for f in "$work/$1.d"/*.yaml; do grep -q -- "$3" "$f" || missing="$missing $(basename "$f" .yaml)"; done
  if [ -z "$missing" ]; then ok "$1: every image policy $2"; else bad "$1: not every image policy $2:$missing"; fi
}
# none NAME DESCRIPTION PATTERN: no line of render NAME matches the grep PATTERN.
none() {
  if grep -q -- "$3" "$work/$1"; then bad "$1: $2: $(grep -m 1 -- "$3" "$work/$1")"; else ok "$1: no $2"; fi
}

# --- Default values: Enforce, no provenance.
if render default; then
  split default "sig vuln"
  each default "denies, fails closed" '^  failurePolicy: Fail$'
  each default "denies, fails closed (validationActions)" '^  validationActions: \[Deny\]$'
  none default "provenance attestation, variable or check" \
    'attestations\.provenance\|name: provenance\|unproven\|wrongBuilder\|wrongRepository\|wrongRef'
  none default "credentials" '^  credentials:'
  none default "objectSelector" '^    objectSelector:'
else
  bad "default values: helm template fails: $(tail -n 3 "$work/default")"
fi

# --- With provenance, as the overlays of stg and prd set it.
if render provenance --set imageVerification.requireProvenance=true; then
  split provenance "sig vuln prov"
  each provenance "has webhookConfiguration.timeoutSeconds 30, so a webhook of its own" '^    timeoutSeconds: 30$'
else
  bad "requireProvenance=true: helm template fails: $(tail -n 3 "$work/provenance")"
fi

# --- Audit, the dev path: nothing refused, and a Kyverno that is down lets pods through.
if render audit --set imageVerification.mode=Audit --set imageVerification.requireProvenance=true; then
  split audit "sig vuln prov"
  each audit "fails open" '^  failurePolicy: Ignore$'
  each audit "audits" '^  validationActions: \[Audit\]$'
  none audit "policy that fails closed" '^  failurePolicy: Fail$'
else
  bad "mode=Audit: helm template fails: $(tail -n 3 "$work/audit")"
fi

# --- Credentials of the release registry: in every policy.
if render credentials --set imageVerification.requireProvenance=true \
  --set-json 'registryCredentials={"providers":["amazon"]}'; then
  each credentials "has credentials" '^  credentials:'
else
  bad "registryCredentials: helm template fails: $(tail -n 3 "$work/credentials")"
fi

# --- A drill's temporary copy (case f of deploy/k8s/drills/supplychain/): its name prefixes every policy, its
# objectSelector reaches every policy's match.
if render drill --set imageVerification.mode=Enforce --set imageVerification.maxAttestationAge=5s \
  --set name=svp-drill-stale --set-json 'objectSelector={"matchLabels":{"svp-drill":"supplychain-stale"}}'; then
  split drill "sig vuln" svp-drill-stale
  each drill "matches only pods of the drill label" '^        svp-drill: supplychain-stale$'
else
  bad "a drill's copy: helm template fails: $(tail -n 3 "$work/drill")"
fi

# --- A value the template refuses fails the render with its message once, not once per policy.
# refused NAME MESSAGE HELM ARGS...: helm template with HELM ARGS fails with MESSAGE exactly once.
refused() {
  local name=$1 message=$2 n
  shift 2
  if render refused "$@"; then
    bad "$name: helm template renders"
  else
    n=$(grep -cF -- "$message" "$work/refused" || true)
    if [ "$n" = 1 ]; then ok "$name: refused once ($message)"; else
      bad "$name: \"$message\" $n times in: $(tail -n 3 "$work/refused")"
    fi
  fi
}
refused "a mode neither Enforce nor Audit" 'imageVerification.mode must be Enforce or Audit, not "Warn"' \
  --set imageVerification.mode=Warn
refused "a releaseRegistry ending in /" "releaseRegistry must be a registry host" \
  --set releaseRegistry=ghcr.io/anhnvcoder/

if [ "$failures" -gt 0 ]; then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo "all checks passed"
