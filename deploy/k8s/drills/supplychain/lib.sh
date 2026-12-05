# shellcheck shell=bash
# Helpers of the supply chain drill (case-*/chainsaw-test.yaml): the image policies of namespace svp on cluster svp
# (chart deploy/helm/svp-policy). A script step sources it from the test's folder (`. ../lib.sh`) with CASE (the
# case letter), CALLER_KUBECONFIG (chainsaw's KUBECONFIG; empty: ~/.kube/config; kubectl and helm name context k3d-svp,
# not Chainsaw's copy of the cluster) and the Chainsaw values UNSIGNED, VULNERABLE, NO_PROVENANCE, ENFORCE_TMP.

# A check prints `PASS|FAIL|SKIP  (<case>) <detail>[ [<ms> ms]]` and its script exits 1 after a FAIL. Chainsaw has no
# skip decided while a test runs, so a SKIP is a passing step whose line gives the reason; the case's later steps print
# `ok`. State for later steps: .k8s/drills/supplychain-state/case-<case>/ (ignored by git). The drill reads no Secret
# and calls no API of the gateway, so it deletes no rate limit key.

# Design notes: docs/threat-model.md.
set -euo pipefail
: "${CASE:?CASE, the letter of the case, is not set}"

# The cluster of Chainsaw's own client, which runs the declarative steps: the server of the kubeconfig Chainsaw puts in
# KUBECONFIG for a script. preflight checks it is context k3d-svp.
chainsaw_server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
export KUBECONFIG=${CALLER_KUBECONFIG:-}
# kc and hc of deploy/k8s/lib.sh name this context on every call.
export SVP_KUBE_CONTEXT=k3d-svp
# cosign_ (cosign from PATH, otherwise the pinned COSIGN_IMAGE; verification only), sign_identity,
# check_vuln_statement and provenance_absent; with them deploy/k8s/lib.sh (kc, hc, ok, fail, wait_until,
# image_policy_ready, release_sources, source_of_repository).
# shellcheck source=deploy/ci/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/../../../ci/common.sh"

umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
state=$repo_root/.k8s/drills/supplychain-state/case-$CASE

# The value name of chart svp-policy: its policies are <policy>-sig, <policy>-vuln and, with requireProvenance,
# <policy>-prov.
policy=svp-images
policy_values=$repo_root/deploy/helm/svp-policy/values.yaml
admission=kyverno-admission-controller
owner=svp-drill-supplychain
deploy_name=drill-supplychain-unsigned
rebuild="gh workflow run images.yml --repo anhnvcoder/svp-backend --ref main -f drill=true"
# Case k: CloudNativePG's operator v1.28.1, signed with cosign's older format (a .sig image beside it, as the project's
# releases are) by its release workflow.
vendor_image=ghcr.io/cloudnative-pg/cloudnative-pg:1.28.1@sha256:0edcdaefaa83d68822158cf4370d83d185c54db2b6beb7e0848aca16eafa6344
vendor_subject=https://github.com/cloudnative-pg/cloudnative-pg/.github/workflows/release-publish.yml@refs/tags/v1.28.1
github_issuer=https://token.actions.githubusercontent.com

# The release sources the policy admits (files/sources.json of its chart): this repository's own, backend, holds the
# drill images and the images of cases a, e and f; every image a case reads with cosign is read with the identity of
# the source whose prefix it is under (image_identity), as Kyverno picks its attestor.
sources=$(release_sources) || exit 1
prefix=$(jq -r '.sources[] | select(.name == "backend") | .imagePrefix' <<<"$sources")
[[ $prefix == */ ]] || fail "read the imagePrefix of release source backend (got '$prefix')"
# The maximum age the policy checks, for the cases that read an attestation's age themselves (c, l).
max_age=$(sed -n 's/^  maxAttestationAge: *//p' "$policy_values")
[[ $max_age =~ ^[0-9]+[hms]$ ]] ||
  fail "read imageVerification.maxAttestationAge of deploy/helm/svp-policy/values.yaml as <number>h, m or s (got '$max_age')"
case $max_age in
*h) max_age_s=$((${max_age%h} * 3600)) ;;
*m) max_age_s=$((${max_age%m} * 60)) ;;
*s) max_age_s=${max_age%s} ;;
esac
# Every <imagePrefix><name> the policy's first check admits: a service or drill image of a source, under its prefix.
admitted_names=$(jq -r '.sources[] | .imagePrefix as $p | (.services + .drillImages)[] | $p + .' <<<"$sources")

# st NAME: what an earlier step of the test recorded under NAME (empty when nothing); st_set NAME VALUE records it.
st() { cat "$state/$1" 2>/dev/null || true; }
st_set() { printf '%s' "$2" >"$state/$1"; }

failed=
# result PASS|FAIL|SKIP DETAIL [MS]: the verdict line of a check of this case.
result() {
  printf '%-4s  (%s) %s%s\n' "$1" "$CASE" "$2" "${3:+ [${3} ms]}"
  [[ $1 != FAIL ]] || failed=1
}
# skip REASON: the case cannot run on this cluster or with these images; its later steps do not run.
skip() {
  result SKIP "$1"
  st_set skip "$1"
}
# not_skipped WHAT: false, after a line saying WHAT is not run, when an earlier step skipped the case.
not_skipped() {
  [ -f "$state/skip" ] || return 0
  ok "($CASE) $1: not run, the case is SKIP above"
  return 1
}
# finish: the script's status, 1 when one of its checks failed.
finish() { [ -z "$failed" ]; }

# now: seconds since the epoch with milliseconds (bash 3.2 has no EPOCHREALTIME).
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }

# timed COMMAND...: runs COMMAND; sets out (its stdout and stderr), rc and ms (wall time). Never at the end of a pipe,
# where it would run in a subshell and set nothing.
timed() {
  local t0 t1
  t0=$(now)
  rc=0
  out=$("$@" 2>&1) || rc=$?
  t1=$(now)
  ms=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%d", (b - a) * 1000 }')
}

# pod NAME NAMESPACE IMAGE [LABEL]: a pod that meets Pod Security "restricted" in every respect, so what refuses it is
# the image policy, never PSA; LABEL is the value of label svp-drill.
pod() {
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $2
  labels:
    app.kubernetes.io/managed-by: $owner
    svp-drill: ${4:-supplychain}
EOF
  pod_spec "$3"
}

# pod_spec IMAGE: the spec of those pods, at the indentation of a Pod (sed indents it for a pod template).
pod_spec() {
  cat <<EOF
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: c
      image: $1
      command: ["sleep", "60"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {cpu: 100m, memory: 32Mi}
EOF
}

# dry_run NAME NAMESPACE IMAGE [LABEL]: a server-side dry run of pod NAME; out, rc, ms as timed.
dry_run() {
  pod "$@" >"$work/pod.yaml"
  timed kc create --dry-run=server -f "$work/pod.yaml"
}

# reason: Kyverno's message out of $out (what follows "denied the request: "), or the first line of $out.
reason() {
  local r
  r=$(sed -n 's/.*denied the request: //p' <<<"$out" | head -n 1)
  printf '%s' "${r:-$(head -n 1 <<<"$out")}"
}

# admitted WHAT [MARK]: PASS when the command succeeded and $out holds MARK, the line kubectl prints for an admitted
# dry run: "(server dry run)" for create (the default), "pod/<name> patched" for patch, which prints no dry-run suffix.
admitted() {
  local mark=${2:-"(server dry run)"}
  if [[ $rc == 0 && $out == *"$mark"* ]]; then
    result PASS "$1: admitted" "$ms"
  else
    result FAIL "$1: admitted (got: $(reason))" "$ms"
  fi
}

# refused WANT WHAT [MAX_MS]: PASS when the request was refused with a message holding WANT, or one line of WANT (and,
# with MAX_MS, in less than MAX_MS). The message of a rule that should refuse it, not any refusal. One line per policy
# that refuses the image: the API server calls their webhooks in parallel and returns the refusal that comes first.
refused() {
  local want sep="' or '" wants held=
  while IFS= read -r want; do
    [[ -z $want || $out != *"$want"* ]] || held=1
  done <<<"$1"
  wants=${1//$'\n'/$sep}
  if [[ $rc == 0 ]]; then
    result FAIL "$2: refused with '$wants' (it was admitted)" "$ms"
  elif [[ -z $held ]]; then
    result FAIL "$2: refused with '$wants' (got: $(reason))" "$ms"
  elif [[ -n ${3:-} ]] && ((ms >= $3)); then
    result FAIL "$2: refused within $3 ms (took $ms ms): $(reason)" "$ms"
  else
    result PASS "$2: $(reason)" "$ms"
  fi
}

# image_identity IMAGE: sets policy_issuer and policy_subject to the identity of the release source of IMAGE
# (REPOSITORY@DIGEST, or with a tag), what the policy verifies it with.
image_identity() {
  local repo=${1%@*} name
  [[ $repo == */*:* ]] && repo=${repo%:*}
  name=$(source_of_repository "$repo") || exit 1
  sign_identity "$name"
  policy_issuer=$sign_issuer policy_subject=$sign_subject
}

# check_inputs: each input image given is <imagePrefix of a release source><one of its services or drill images>
# @sha256:<64 hex>; noProvenance may also be none.
check_inputs() {
  local pair var value
  for pair in UNSIGNED:unsigned VULNERABLE:vulnerable NO_PROVENANCE:noProvenance; do
    var=${pair%%:*}
    value=${!var:-}
    [ -n "$value" ] || continue
    [ "$var" != NO_PROVENANCE ] || [ "$value" != none ] || continue
    [[ $value =~ ^([a-z0-9._/-]+)(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$ ]] &&
      grep -qxF -- "${BASH_REMATCH[1]}" <<<"$admitted_names" ||
      fail "value ${pair#*:} must be <imagePrefix of a release source><one of its services or drill images>@sha256:<64 hex>, one of: $(tr "\n" " " <<<"$admitted_names")(got '$value')"
  done
}

# Webhooks of the image policies (names starting ivpol.) in Kyverno's resource webhook configuration: what scopes them
# (selectors, rules, match conditions) and failurePolicy, as sorted JSON. Kyverno writes them; the drill must leave
# them as it found them.
webhooks() {
  kc get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o json | jq -S -c '[.webhooks[]
    | select(.name | startswith("ivpol."))
    | {name, failurePolicy, namespaceSelector, objectSelector, rules, matchConditions, timeoutSeconds}] | sort_by(.name)'
}
# webhooks_line JSON: the webhooks as one readable line (name, failurePolicy, namespaceSelector).
webhooks_line() { jq -r 'map("\(.name) \(.failurePolicy) \(.namespaceSelector | tostring)") | join("; ")' <<<"$1"; }

# running_policies: the policies of chart svp-policy on the cluster, one per line, sorted.
running_policies() {
  kc get imagevalidatingpolicies.policies.kyverno.io -o json | jq -r --arg p "$policy" '[.items[].metadata.name
    | select(. == $p + "-sig" or . == $p + "-vuln" or . == $p + "-prov")] | sort[]'
}

# policies: the policies preflight found, one per line.
policies() { st policies; }

# policy_mode NAME: Deny or Audit, the validationActions of ImageValidatingPolicy NAME.
policy_mode() { kc get imagevalidatingpolicies.policies.kyverno.io "$1" -o jsonpath='{.spec.validationActions[*]}'; }

# preflight: the first step of every test. Chainsaw runs on context k3d-svp; the inputs are well formed; the state of
# the test is made anew with the path (gitops when Argo CD's root Application svp-root exists, dev otherwise), the
# policies (-prov only when the release checks provenance), their one mode and their webhooks now (compared again by
# webhooks_back at the end).
preflight() {
  local k3d found mode modes provenance=no hooks p path=dev
  k3d=$(kubectl config view --minify --context k3d-svp -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
  [ -n "$k3d" ] && [ "$chainsaw_server" = "$k3d" ] ||
    fail "chainsaw runs on ${chainsaw_server:-no cluster}, not on context k3d-svp (${k3d:-not in the kubeconfig}): run it with --kube-context k3d-svp"
  check_inputs
  rm -rf "$state"
  mkdir -p "$state"
  if kc -n argocd get applications.argoproj.io svp-root >/dev/null 2>&1; then path=gitops; fi
  found=$(running_policies) || fail "read the ImageValidatingPolicies (is Kyverno installed? make k8s-up)"
  if ! grep -qx -- "$policy-sig" <<<"$found" || ! grep -qx -- "$policy-vuln" <<<"$found"; then
    fail "ImageValidatingPolicies $policy-sig and $policy-vuln of chart svp-policy (got: ${found:-none}; make k8s-up)"
  fi
  modes=
  for p in $found; do
    image_policy_ready "$p" || fail "ImageValidatingPolicy $p is not ready with its webhook"
    mode=$(policy_mode "$p") || fail "read the mode of ImageValidatingPolicy $p"
    modes=$(printf '%s\n%s' "$modes" "$mode" | sed '/^$/d' | sort -u)
  done
  [[ $modes == Deny || $modes == Audit ]] ||
    fail "the policies of chart svp-policy share one mode, Deny or Audit (got: $(paste -sd ' ' - <<<"$modes"))"
  ! grep -qx -- "$policy-prov" <<<"$found" || provenance=yes
  hooks=$(webhooks) || fail "read Kyverno's webhook configuration kyverno-resource-validating-webhook-cfg"
  st_set path "$path"
  st_set policies "$found"
  st_set mode "$modes"
  st_set provenance "$provenance"
  st_set webhooks-start "$hooks"
  ok "($CASE) cluster on the $path path, policies $(paste -sd ' ' - <<<"$found") in $modes, provenance checked: $provenance; their webhooks: $(webhooks_line "$hooks")"
}

# enforce_tmp_allowed: fails unless the policies may be put in Enforce for the case: the dev path, whose policies are
# in Audit and refuse nothing, with enforceTmp.
enforce_tmp_allowed() {
  [[ $(st path) == dev && ${ENFORCE_TMP:-} =~ ^(1|true)$ ]] ||
    fail "the policies are in $(st mode), which refuses nothing (the dev path's mode): run SUPPLYCHAIN_ENFORCE_TMP=1 make drill-k8s-supplychain, which switches release svp-policy to Enforce for each case and back to Audit at its end"
}

# enforce_tmp_up: the policies in Enforce for the case. Nothing to do when they are (the GitOps path); on the dev path,
# with enforceTmp, release svp-policy upgraded to Enforce, recorded first so that audit_back puts Audit back whatever
# happens. Case k, which needs Audit, runs before every case that calls this: its test is the drill's one test that is
# not concurrent, and Chainsaw runs those first.
enforce_tmp_up() {
  [ "$(st mode)" != Deny ] || return 0
  enforce_tmp_allowed
  st_set enforce-tmp 1
  set_mode Enforce
  ok "($CASE) release svp-policy in Enforce for the case (enforceTmp)"
}

# audit_back: release svp-policy back in Audit when enforce_tmp_up put it in Enforce.
audit_back() {
  [ -n "$(st enforce-tmp)" ] || return 0
  if (set_mode Audit); then
    rm -f "$state/enforce-tmp"
    ok "($CASE) release svp-policy back in Audit"
  else
    echo "FAIL  ($CASE) put release svp-policy back in Audit: make k8s-up" >&2
    return 1
  fi
}

# webhooks_back: the last cleanup of every test. The webhooks of the image policies are as preflight found them, then
# the state of the test is removed.
webhooks_back() {
  local start now
  start=$(st webhooks-start)
  if [ -n "$start" ]; then
    now=$(webhooks 2>&1) || true
    if [[ $now == "$start" ]]; then
      ok "($CASE) the image policies' webhooks are as at the start of the case: $(webhooks_line "$start")"
    else
      echo "FAIL  ($CASE) the image policies' webhooks differ from the start of the case (start: $start; now: $now)" >&2
      return 1
    fi
  fi
  rm -rf "$state"
}

# kyverno_up: the admission controller has its replica ready and every policy preflight found is ready with its webhook.
kyverno_up() {
  local p
  kc -n kyverno rollout status deployment "$admission" --timeout=180s >/dev/null ||
    fail "deployment kyverno/$admission ready within 180s"
  for p in $(policies); do
    wait_until 120 "ImageValidatingPolicy $p ready with its webhook" image_policy_ready "$p"
  done
}

# set_mode MODE: release svp-policy upgraded with imageVerification.mode MODE (the dev path only), then waits until
# Kyverno has every policy preflight found ready with the webhook of that failurePolicy. --reuse-values keeps the other
# values of the running release (requireProvenance among them), which a plain --set would put back to the chart's.
set_mode() {
  local want=Ignore p
  [[ $1 == Enforce ]] && want=Fail
  hc upgrade svp-policy "$repo_root/deploy/helm/svp-policy" --namespace kyverno --reuse-values \
    --set "imageVerification.mode=$1" --wait --timeout 2m >/dev/null || fail "upgrade release svp-policy to $1"
  for p in $(policies); do
    wait_until 120 "ImageValidatingPolicy $p ready in $1 with a webhook of failurePolicy $want" \
      image_policy_ready "$p" "$want"
  done
}

# apply_policy FILE [NAMESPACE]: applies the temporary ImageValidatingPolicies of manifest FILE (one, or a render of
# chart svp-policy) and waits until Kyverno has each ready with its webhook for namespace NAMESPACE (default svp); their
# names are recorded first, so delete_temp_policies deletes them whatever happens.
apply_policy() {
  local names p ns=${2:-svp}
  names=$(awk '/^---/ { k = 0 } $0 == "kind: ImageValidatingPolicy" { k = 1 } k && /^  name: / { print $2; k = 0 }' "$1")
  [ -n "$names" ] || fail "find the name of an ImageValidatingPolicy in $1"
  printf '%s\n' "$names" >>"$state/temp-policies"
  kc apply -f "$1" >/dev/null || fail "apply the temporary ImageValidatingPolicies $(paste -sd ' ' - <<<"$names")"
  for p in $names; do
    wait_until 120 "temporary ImageValidatingPolicy $p ready with its webhook" image_policy_ready "$p" Fail "$ns"
  done
}

# drill_webhooks_gone: no webhook of a temporary policy is left. Each selects pods by label svp-drill, which the
# policies of chart svp-policy never do. Kyverno removes a deleted policy's webhook a moment after the policy
# (informer, queue, then an update of the configuration), so whatever compares the webhooks afterwards waits for this.
drill_webhooks_gone() {
  kc get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o json | jq -e '[.webhooks[]
    | select(.name | startswith("ivpol."))
    | select((.objectSelector.matchLabels // {})["svp-drill"] != null)] | length == 0' >/dev/null
}

# delete_temp_policies: every temporary policy apply_policy recorded deleted, then their webhooks gone. Goes on after
# a failure, and fails at the end.
delete_temp_policies() {
  local p rc=0
  [ -s "$state/temp-policies" ] || return 0
  for p in $(sort -u "$state/temp-policies"); do
    if kc delete imagevalidatingpolicies.policies.kyverno.io "$p" --ignore-not-found --wait=true >/dev/null; then
      ok "($CASE) temporary ImageValidatingPolicy $p deleted"
    else
      echo "FAIL  ($CASE) delete the temporary policy: kubectl --context k3d-svp delete imagevalidatingpolicies.policies.kyverno.io $p" >&2
      rc=1
    fi
  done
  # In a subshell: wait_until's fail would otherwise end the script before the status below.
  if (wait_until 120 "Kyverno removed the webhooks of the temporary policies" drill_webhooks_gone); then
    ok "($CASE) the webhooks of the temporary policies are gone"
  else
    rc=1
  fi
  [ "$rc" -ne 0 ] || rm -f "$state/temp-policies"
  return "$rc"
}

# signed_image: the first image by digest under backend's prefix that a pod of svp runs (a GHCR release), empty when
# none does (the dev path's images are unsigned dev builds).
signed_image() {
  kc -n svp get pods -o json | jq -r --arg p "$prefix" '[.items[].spec.containers[].image
    | select(startswith($p) and test("@sha256:[0-9a-f]{64}$"))] | first // empty'
}

# local_image: the first image of the local registry a pod of svp runs, else a dev image of it by name.
local_image() {
  local image
  image=$(kc -n svp get pods -o json | jq -r '[.items[].spec.containers[].image
    | select(startswith("k3d-svp-registry:5111/"))] | first // empty')
  echo "${image:-k3d-svp-registry:5111/svp/gateway:dev-000000000000}"
}

# unsigned_image: value unsigned when given, otherwise the newest drill-unsigned under the prefix of release source
# backend on GHCR (deploy/ci/ghcr-digest.sh newest, anonymous; its last error line in $work/unsigned.err), empty when
# there is none. CI pushes it with no signature and no attestation. Not a platform manifest of a signed release: Kyverno
# counts its Sigstore attestations as a signature, so b, h and i would depend on the format.
unsigned_image() {
  if [ -n "${UNSIGNED:-}" ]; then
    echo "$UNSIGNED"
  else
    "$repo_root/deploy/ci/ghcr-digest.sh" newest drill-unsigned 2>"$work/unsigned.err" || true
  fi
}

# bad_image: the image h and i send as "unsigned", with bad_rule the message of policy -sig that refuses it: the
# unsigned image (unsigned_image; the signature rule), or the dev image of the local registry when there is none (the
# prefix rule). Case h then calls ephemeral_rule, for the images its target pod runs already.
bad_image() {
  bad=$(unsigned_image)
  if [ -n "$bad" ]; then
    bad_rule="image without a keyless signature by"
  else
    bad=$(local_image)
    bad_rule="image not allowed in namespace $sig_ns"
  fi
}

# The -sig copy (cases b, h, i): the API server returns the first refusal of the webhooks it calls in parallel, and
# -vuln and -prov refuse an unsigned image too. These cases therefore send their pods to a copy of -sig alone, which
# selects the pods of namespace $sig_ns labelled svp-drill=$sig_label; the cluster's own policies select svp only.
sig_ns=default
sig_label=supplychain-sig

# sig_copy: chart svp-policy rendered as svp-drill-only (Enforce, no provenance, namespace $sig_ns, that label), only
# its -sig policy kept, applied and ready with its webhook. delete_temp_policies removes it.
sig_copy() {
  hc template svp-drill-only "$repo_root/deploy/helm/svp-policy" --set imageVerification.mode=Enforce \
    --set imageVerification.requireProvenance=false --set "imageVerification.namespace=$sig_ns" \
    --set name=svp-drill-only --set-json "objectSelector={\"matchLabels\":{\"svp-drill\":\"$sig_label\"}}" |
    awk '/^---/ { if (keep) printf "%s", doc; doc = ""; keep = 0 } { doc = doc $0 "\n" } /^  name: .*-sig$/ { keep = 1 }
      END { if (keep) printf "%s", doc }' >"$work/policy.yaml" || fail "render chart svp-policy as svp-drill-only"
  [ -s "$work/policy.yaml" ] || fail "find policy svp-drill-only-sig in the render of chart svp-policy"
  apply_policy "$work/policy.yaml" "$sig_ns"
}

# sig_target (cases h, i): a pod of namespace $sig_ns that runs the first image of the Running pod of svp target_pod
# finds, then sig_copy; the pod comes first, as the copy would judge it. Recorded first, so sig_target_down deletes it
# whatever happens.
sig_target() {
  local name=drill-supplychain-$CASE image
  target_pod
  image=$(kc -n svp get pod "$target" -o jsonpath='{.spec.containers[0].image}') ||
    fail "read the first image of pod svp/$target"
  st_set sig-target "$name"
  pod "$name" "$sig_ns" "$image" "$sig_label" | kc apply -f - >/dev/null || fail "create pod $sig_ns/$name"
  sig_copy
}

# sig_target_down: pod sig_target made deleted.
sig_target_down() {
  [ -n "$(st sig-target)" ] || return 0
  kc -n "$sig_ns" delete pod "$(st sig-target)" --ignore-not-found --now --wait=true >/dev/null ||
    fail "delete pod $sig_ns/$(st sig-target): kubectl --context k3d-svp -n $sig_ns delete pod $(st sig-target)"
  rm -f "$state/sig-target"
  ok "($CASE) pod $sig_ns/drill-supplychain-$CASE deleted"
}

# sig_target_use (cases h, i): target and target_container name the pod sig_target made.
sig_target_use() {
  target=$(st sig-target)
  [ -n "$target" ] || fail "pod of namespace $sig_ns made by the setup step of case $CASE"
  target_container=c
}

# target_pod: target, a Running pod of svp, and target_container, its first container, for cases h and i.
target_pod() {
  target=$(kc -n svp get pods -l app.kubernetes.io/component=server --field-selector=status.phase=Running \
    -o jsonpath='{.items[0].metadata.name}') || target=
  [[ -n $target ]] || fail "a Running pod of svp (app.kubernetes.io/component=server) to patch in cases h and i"
  target_container=$(kc -n svp get pod "$target" -o jsonpath='{.spec.containers[0].name}')
}

# foreign_images POD: the images of pod POD of namespace $sig_ns (its containers, init containers and ephemeral
# containers) that the policy's first check refuses, one per line: not <imagePrefix><name>[:tag]@sha256:<64 hex> of a
# release source (the dev path's k3d-svp-registry:5111/… images, for one).
foreign_images() {
  local images image
  images=$(kc -n "$sig_ns" get pod "$1" -o json |
    jq -r '.spec | ((.containers // []) + (.initContainers // []) + (.ephemeralContainers // []))[].image') ||
    fail "read the images of pod $sig_ns/$1"
  while IFS= read -r image; do
    [ -n "$image" ] || continue
    [[ $image =~ ^([a-z0-9._/-]+)(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$ ]] &&
      grep -qxF -- "${BASH_REMATCH[1]}" <<<"$admitted_names" ||
      printf '%s\n' "$image"
  done <<<"$images"
}

# ephemeral_rule (case h, after sig_target_use and bad_image): policy -sig reads every image of the pod, so when pod
# target runs an image outside every release source its first check (the prefix rule) refuses the ephemeral container
# whatever its image: bad_rule becomes the prefix rule. Case i needs none of this: it sets the image of the pod's one
# container, so the pod it sends keeps no image of before.
ephemeral_rule() {
  local foreign
  foreign=$(foreign_images "$target") || exit 1
  [ -n "$foreign" ] || return 0
  bad_rule="image not allowed in namespace $sig_ns"
  ok "($CASE) pod $sig_ns/$target runs images outside every release source ($(paste -sd ' ' - <<<"$foreign")): the prefix rule refuses first"
}

# ephemeral IMAGE (case h): the patch that adds ephemeral container drill-debug with IMAGE to pod target, as kubectl
# debug does, restricted in every respect.
ephemeral() {
  jq -nc --arg i "$1" --arg t "$target_container" '{spec: {ephemeralContainers: [{
    name: "drill-debug", image: $i, command: ["sleep", "1"], targetContainerName: $t,
    securityContext: {runAsNonRoot: true, runAsUser: 65532, allowPrivilegeEscalation: false,
      readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}, seccompProfile: {type: "RuntimeDefault"}}}]}}'
}

# Argo CD on the GitOps cluster (case g): the root svp-root makes Application svp-apps, which makes Application kyverno,
# each with automated sync and selfHeal; any of them would put back what the case changes (svp-apps the syncPolicy of
# kyverno, kyverno the admission controller). argo_pause turns off the automated sync of each, top down, once no sync of
# it runs; argo_restore puts the syncPolicy each had back, bottom up, and checks it is the same as before.
argo_pause() {
  local app deadline
  for app in svp-root svp-apps kyverno; do
    kc -n argocd get applications.argoproj.io "$app" -o json | jq -S -c '.spec.syncPolicy' >"$state/syncpolicy-$app" ||
      fail "read the syncPolicy of Application argocd/$app"
    st_set argo-paused "$app $(st argo-paused)"
    if jq -e '.automated != null' "$state/syncpolicy-$app" >/dev/null; then
      kc -n argocd patch applications.argoproj.io "$app" --type json \
        -p '[{"op": "remove", "path": "/spec/syncPolicy/automated"}]' >/dev/null ||
        fail "turn off the automated sync of Application argocd/$app"
    fi
    deadline=$((SECONDS + 300))
    while [[ $(kc -n argocd get applications.argoproj.io "$app" -o jsonpath='{.status.operationState.phase}') == Running ]]; do
      ((SECONDS < deadline)) || fail "the running sync of Application argocd/$app ends within 300s"
      sleep 2
    done
    ok "($CASE) Application $app: automated sync off, no sync running"
  done
}
argo_restore() {
  local app now
  for app in $(st argo-paused); do
    kc -n argocd patch applications.argoproj.io "$app" --type merge \
      -p "{\"spec\":{\"syncPolicy\":$(cat "$state/syncpolicy-$app")}}" >/dev/null || return 1
    now=$(kc -n argocd get applications.argoproj.io "$app" -o json | jq -S -c '.spec.syncPolicy') || return 1
    [[ $now == "$(cat "$state/syncpolicy-$app")" ]] || {
      echo "FAIL  ($CASE) Application argocd/$app: syncPolicy $now, before the drill $(cat "$state/syncpolicy-$app")" >&2
      return 1
    }
    ok "($CASE) Application $app: syncPolicy back as before the drill"
  done
  rm -f "$state/argo-paused"
}

# park (case g): the admission controller stopped without scaling it: strategy Recreate stops the running pod before
# its replacement, which waits for a node labelled svp-drill-supplychain=no-such-node that never comes; the replicas
# stay as they are, so Kyverno keeps its webhooks. Recorded first, so unpark runs whatever happens.
park() {
  st_set parked 1
  kc -n kyverno patch deployment "$admission" --type json -p '[
    {"op": "replace", "path": "/spec/strategy", "value": {"type": "Recreate"}},
    {"op": "add", "path": "/spec/template/spec/nodeSelector/svp-drill-supplychain", "value": "no-such-node"}]' >/dev/null ||
    fail "make deployment kyverno/$admission unschedulable"
}

# unpark (case g): the admission controller's strategy and nodeSelector back as they were, then the pod and the policies
# ready.
unpark() {
  kc -n kyverno patch deployment "$admission" --type json -p "[
    {\"op\": \"replace\", \"path\": \"/spec/strategy\", \"value\": $(st strategy)},
    {\"op\": \"remove\", \"path\": \"/spec/template/spec/nodeSelector/svp-drill-supplychain\"}]" >/dev/null || return 1
  kyverno_up
}

# down (case g): the Deployment still asks for its replicas, with the drill's nodeSelector, and no pod of it is ready.
down() {
  local d
  d=$(kc -n kyverno get deployment "$admission" -o json) || return 1
  [[ $(jq -r --arg r "$(st replicas)" '(.spec.replicas | tostring) == $r
    and .spec.template.spec.nodeSelector["svp-drill-supplychain"] == "no-such-node"
    and (.status.readyReplicas // 0) == 0' <<<"$d") == true ]]
}
