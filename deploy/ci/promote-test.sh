#!/usr/bin/env bash
# Tests for the promote guards of deploy/ci/common.sh and the release list of deploy/ci/rescan.sh.
# Throwaway repositories stand for this repository and svp-gitops; a fake gh answers from fixtures: no network.

# Usage, from anywhere: deploy/ci/promote-test.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
real_git=$(command -v git)

ok() { echo "ok    $1"; }
fail() {
  echo "FAIL  $1" >&2
  failures=$((failures + 1))
}
check() {
  local name=$1
  shift
  if "$@"; then ok "$name"; else fail "$name"; fi
}
same() {
  if [ "$2" = "$3" ]; then ok "$1"; else fail "$1"$'\n'"      want: $2"$'\n'"      got:  $3"; fi
}
has() { grep -qF -- "$2" "$1"; }
lacks() { ! grep -qF -- "$2" "$1"; }

# --- The fake gh writes each call to gh.log (one line of %q-quoted arguments), answers pr list from gh/prs.json (an
# entry with a head answers only for that --head) and the statuses of a commit of svp-gitops (gh api --paginate --slurp
# repos/<repo>/commits/<commit>/statuses...) from gh/statuses/<commit>.json; without the file it fails, as a host that
# does not answer.
mkdir -p "$work/bin" "$work/gh" "$work/home"
cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%q ' "$@" >>"$FAKE_GH_LOG"
echo >>"$FAKE_GH_LOG"
case "$1 $2" in
"pr list")
  head= prev=
  for a in "$@"; do
    [ "$prev" != --head ] || head=$a
    prev=$a
  done
  jq --arg h "$head" '[.[] | select((.head // $h) == $h) | del(.head)]' "$FAKE_GH_DIR/prs.json"
  ;;
"api --paginate")
  commit=${4#*/commits/}
  cat "$FAKE_GH_DIR/statuses/${commit%%/*}.json"
  ;;
# pr view: the next line of views (the last again once none is left; a line "error" fails, as a host that does not
# answer); pr checks: checks.json, but once exit 1 with no stdout when checks-unreported exists (no required check has
# reported yet); pr merge without --auto: fails saying the text of merge-error when that file exists.
"pr view")
  n=$(($(cat "$FAKE_GH_DIR/views.n" 2>/dev/null || echo 0) + 1))
  echo "$n" >"$FAKE_GH_DIR/views.n"
  line=$(sed -n "${n}p" "$FAKE_GH_DIR/views")
  [ -n "$line" ] || line=$(tail -n 1 "$FAKE_GH_DIR/views")
  [ "$line" != error ] || exit 1
  echo "$line"
  ;;
"pr checks")
  if [ -f "$FAKE_GH_DIR/checks-unreported" ]; then
    rm "$FAKE_GH_DIR/checks-unreported"
    echo "no required checks reported on the branch" >&2
    exit 1
  fi
  cat "$FAKE_GH_DIR/checks.json"
  ;;
"pr merge")
  if [ -f "$FAKE_GH_DIR/merge-error" ] && [[ " $* " != *" --auto "* ]]; then
    cat "$FAKE_GH_DIR/merge-error" >&2
    exit 1
  fi
  ;;
*) exit 1 ;;
esac
EOF
chmod 755 "$work/bin/gh"
echo '[]' >"$work/gh/prs.json"

# on COMMAND...: runs COMMAND as a machine would, with no variable of the caller's but these (env -i: none of a CI
# job's). git reads no configuration of this machine.
on() {
  env -i PATH="$work/bin:$PATH" HOME="$work/home" TMPDIR="${TMPDIR:-/tmp}" LANG="${LANG:-}" LC_ALL="${LC_ALL:-}" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 FAKE_GH_LOG="$work/gh.log" FAKE_GH_DIR="$work/gh" "$@"
}
fresh() { : >"$work/gh.log"; }
gh_line() { printf '%q ' "$@"; }

# --- This repository: deploy/ci/, lib.sh and the policy's values and release sources.
tree=$work/code
mkdir -p "$tree/deploy/k8s" "$tree/deploy/helm/svp-policy"
cp -R "$here" "$tree/deploy/ci"
cp "$src/deploy/k8s/lib.sh" "$tree/deploy/k8s/"
cp "$src/deploy/docker-bake.json" "$tree/deploy/"
cp -R "$src/deploy/helm/svp-policy/values.yaml" "$src/deploy/helm/svp-policy/files" "$tree/deploy/helm/svp-policy/"
g() {
  GIT_DIR=$tree/.git GIT_WORK_TREE=$tree GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 "$real_git" -c user.name=test \
    -c user.email=test@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"
}
g init -q -b main && g add -A && g commit -qm base
# The services of the image table and web, as the scripts read them.
read -r -a services <<<"$(bash -c '. "$1/deploy/k8s/lib.sh" && echo "${svp_services[*]}"' _ "$tree")"
"$real_git" init -q --bare "$work/code-origin.git"
g remote add origin "$work/code-origin.git"
c0=$(g rev-parse HEAD)
for n in one two three; do echo "# $n" >>"$tree/README.md" && g add README.md && g commit -qm "$n"; done
c1=$(g rev-parse HEAD~2) c2=$(g rev-parse HEAD~1) c3=$(g rev-parse HEAD)
g push -q origin main
digest() { echo "sha256:$(printf "$1%.0s" $(seq 64))"; }
digest_a=$(digest a) digest_b=$(digest b) digest_c=$(digest c) digest_d=$(digest d)

# guard FUNCTION ARGS...: FUNCTION of common.sh of the throwaway checkout, on a machine; output in guard.out.
guard() {
  local rc=0
  on "$BASH" -c '. "$0"; "$@"' "$tree/deploy/ci/common.sh" "$@" >"$work/guard.out" 2>&1 || rc=$?
  return "$rc"
}
# refused NAME MESSAGE FUNCTION ARGS...: FUNCTION fails with exactly the line MESSAGE.
refused() {
  local name=$1 want=$2
  shift 2
  if guard "$@"; then
    fail "$name: refused (passed: $(cat "$work/guard.out"))"
  else
    same "$name: refused, saying why" "FAIL  $want" "$(cat "$work/guard.out")"
  fi
}

# --- promote_image_file ENV SERVICE REPOSITORY TAG DIGEST: the image file a promote writes for a new release, opening
# with the comment of the files of svp-gitops (wrapped where the name is long), or a refusal for an image of no source.
check "promote_image_file: a new release of stg" guard promote_image_file stg dlq-replay \
  ghcr.io/anhnvcoder/svp-backend/dlq-replay "${c0:0:12}" "$digest_a"
same "promote_image_file: the file of a new release of stg" "# The release image of dlq-replay in stg, nothing else: the release on GHCR that CI of
# https://github.com/anhnvcoder/svp-backend built, scanned and signed (.github/workflows/images.yml there). The tag
# names the commit for people; the cluster pulls the digest. Its configuration is base/services/dlq-replay.yaml and
# envs/stg/dlq-replay.yaml when there is one.
image:
  repository: ghcr.io/anhnvcoder/svp-backend/dlq-replay
  tag: \"${c0:0:12}\"
  digest: \"$digest_a\"" "$(cat "$work/guard.out")"
check "promote_image_file: a release of web in prd" guard promote_image_file prd web \
  ghcr.io/anhnvcoder/svp-frontend/web "${c0:0:12}" "$digest_a"
same "promote_image_file: web's comment names svp-frontend" "# The release image of web in prd, nothing else: the release on GHCR that CI of
# https://github.com/anhnvcoder/svp-frontend built, scanned and signed (.github/workflows/images.yml there). The tag
# names the commit for people; the cluster pulls the digest. Its configuration is base/services/web.yaml and
# envs/prd/web.yaml when there is one." "$(head -n 4 "$work/guard.out")"
check "promote_image_file: a long service name" guard promote_image_file stg engagement-service \
  ghcr.io/anhnvcoder/svp-backend/engagement-service "${c0:0:12}" "$digest_a"
same "promote_image_file: a long service name wraps before its base file" \
  "# names the commit for people; the cluster pulls the digest. Its configuration is
# base/services/engagement-service.yaml and envs/stg/engagement-service.yaml when there is one." \
  "$(sed -n 3,4p "$work/guard.out")"
refused "promote_image_file: an image under the prefix of another source" \
  "ghcr.io/anhnvcoder/svp-frontend/dlq-replay is no release of dlq-replay in deploy/helm/svp-policy/files/sources.json" \
  promote_image_file stg dlq-replay ghcr.io/anhnvcoder/svp-frontend/dlq-replay "${c0:0:12}" "$digest_a"

# --- promote_not_behind COMMIT REVISION.
refused "promote_not_behind: a run older than stg's charts" \
  "this run's commit ${c1:0:12} is older than ${c2:0:12}, whose charts stg runs: promoting it would take stg back" \
  promote_not_behind "$c1" "$c2"
check "promote_not_behind: the same commit passes" guard promote_not_behind "$c2" "$c2"
check "promote_not_behind: a newer commit passes" guard promote_not_behind "$c3" "$c2"
refused "promote_not_behind: a revision that is no full commit" \
  "stg's charts name revision '${c2:0:12}', not a full commit of this repository" \
  promote_not_behind "$c3" "${c2:0:12}"
refused "promote_not_behind: a revision this clone has not" \
  "revision ffffffffffff of stg's charts is no commit of this clone: cannot tell whether this run is older" \
  promote_not_behind "$c3" "$(printf 'f%.0s' $(seq 40))"

# --- svp-gitops. main: stg and prd at c0 with the gateway released there, then the gateway of stg released at c1 and
# the charts of stg at c2. bot/promote-stg: one commit on top of main, user-service of stg released at c2.
gtree=$work/gitops-src
gs() {
  GIT_DIR=$gtree/.git GIT_WORK_TREE=$gtree GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 "$real_git" \
    -c user.name=owner -c user.email=owner@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"
}
# image_file ENV SERVICE REPOSITORY TAG DIGEST: writes envs/ENV/images/SERVICE.yaml of the svp-gitops tree.
image_file() {
  printf '# The release image of %s in %s.\nimage:\n  repository: %s\n  tag: "%s"\n  digest: "%s"\n' \
    "$2" "$1" "$3" "$4" "$5" >"$gtree/envs/$1/images/$2.yaml"
}
mkdir -p "$gtree/base"
echo "replicas: 1" >"$gtree/base/gateway.yaml"
for env in stg prd; do
  mkdir -p "$gtree/envs/$env/images"
  printf '# The commit whose charts this environment runs.\nrevision: %s\n' "$c0" >"$gtree/envs/$env/charts.yaml"
  for svc in "${services[@]}"; do
    image_file "$env" "$svc" "ghcr.io/anhnvcoder/svp-backend/$svc" "" ""
  done
  image_file "$env" gateway ghcr.io/anhnvcoder/svp-backend/gateway "${c0:0:12}" "$digest_a"
done
gs init -q -b main && gs add -A && gs commit -qm init
image_file stg gateway ghcr.io/anhnvcoder/svp-backend/gateway "${c1:0:12}" "$digest_b"
printf '# The commit whose charts this environment runs.\nrevision: %s\n' "$c2" >"$gtree/envs/stg/charts.yaml"
gs commit -qam "stg: gateway c1, charts c2"
"$real_git" init -q --bare "$work/gitops.git"
gs remote add origin "$work/gitops.git" && gs push -q origin main
gs checkout -q -b bot
image_file stg user-service ghcr.io/anhnvcoder/svp-backend/user-service "${c2:0:12}" "$digest_a"
gs commit -qam "stg: user-service c2" && gs push -q origin HEAD:refs/heads/bot/promote-stg
gitops_url="file://$work/gitops.git"
# remote ARGS...: git in svp-gitops's own repository.
remote() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 "$real_git" --git-dir="$work/gitops.git" "$@"; }
"$real_git" clone -q "$gitops_url" "$work/clone"

# --- promote_stg_ref REF CLONE.
same "promote_stg_ref: main is the commit of main of svp-gitops" "$(remote rev-parse main)" \
  "$(guard promote_stg_ref main "$work/clone" && cat "$work/guard.out")"
older=$(remote rev-parse main~1)
same "promote_stg_ref: an older full commit on main (a rollback) is given back" "$older" \
  "$(guard promote_stg_ref "$older" "$work/clone" && cat "$work/guard.out")"
for ref in bot/promote-stg refs/heads/main "${older:0:12}"; do
  refused "promote_stg_ref: $ref" "stg_ref '$ref' must be main or a full commit (40 hex digits) of svp-gitops" \
    promote_stg_ref "$ref" "$work/clone"
done
bot_commit=$(remote rev-parse bot/promote-stg)
refused "promote_stg_ref: a full commit only of bot/promote-stg" \
  "stg_ref $bot_commit is not on main of svp-gitops: only a set that main of stg held goes to prd" \
  promote_stg_ref "$bot_commit" "$work/clone"
unknown=$(printf 'e%.0s' $(seq 40))
refused "promote_stg_ref: a full commit svp-gitops has not" "stg_ref $unknown is no commit of svp-gitops" \
  promote_stg_ref "$unknown" "$work/clone"

# --- promote_stg_evidence COMMIT: the statuses of a commit come from the fake gh, statuses/<commit>.json (a list of
# pages, as gh api --paginate --slurp gives them); main has a failure of stg as its newest status, the commit before it
# a success (a rollback to it).
main_commit=$(remote rev-parse main)
mkdir -p "$work/gh/statuses"
# statuses COMMIT PAGES: the answer for COMMIT.
statuses() { printf '%s\n' "$2" >"$work/gh/statuses/$1.json"; }
status() { printf '{"id": %s, "context": "%s", "state": "%s"}' "$1" "$2" "$3"; }
statuses "$main_commit" "[[$(status 30 argocd/stg failure), $(status 20 argocd/prd success)], [$(status 10 argocd/stg success)]]"
statuses "$older" "[[$(status 9 argocd/prd failure)], [$(status 8 argocd/stg success), $(status 7 argocd/stg pending)]]"
fresh
check "promote_stg_evidence: a rollback to a commit whose newest status of stg is success passes" \
  guard promote_stg_evidence "$older"
same "promote_stg_evidence: reads every page of the commit's statuses" \
  "$(gh_line api --paginate --slurp "repos/anhnvcoder/svp-gitops/commits/$older/statuses?per_page=100")" "$(cat "$work/gh.log")"
refused "promote_stg_evidence: the newest status of stg is failure, an older one success" \
  "the newest commit status argocd/stg of ${main_commit:0:12} in anhnvcoder/svp-gitops is failure, not success: only a set stg ran healthy goes to prd" \
  promote_stg_evidence "$main_commit"
statuses "$main_commit" "[[$(status 31 argocd/stg pending), $(status 30 argocd/stg success)]]"
refused "promote_stg_evidence: the newest status of stg is pending" \
  "the newest commit status argocd/stg of ${main_commit:0:12} in anhnvcoder/svp-gitops is pending, not success: only a set stg ran healthy goes to prd" \
  promote_stg_evidence "$main_commit"
statuses "$main_commit" "[[$(status 30 argocd/stg success)], [$(status 40 argocd/stg success), $(status 35 argocd/stg failure)]]"
check "promote_stg_evidence: the newest is on a later page and is success" guard promote_stg_evidence "$main_commit"
statuses "$main_commit" "[[$(status 20 argocd/prd success), $(status 21 ci/check success)], []]"
refused "promote_stg_evidence: no status of stg (only prd's and another context's)" \
  "${main_commit:0:12} of anhnvcoder/svp-gitops has no commit status argocd/stg: stg never ran that set, so it does not go to prd" \
  promote_stg_evidence "$main_commit"
statuses "$main_commit" "[]"
refused "promote_stg_evidence: no status at all" \
  "${main_commit:0:12} of anhnvcoder/svp-gitops has no commit status argocd/stg: stg never ran that set, so it does not go to prd" \
  promote_stg_evidence "$main_commit"
statuses "$main_commit" '{"message": "Not Found"}'
refused "promote_stg_evidence: an answer that is no list of pages" \
  "read the commit statuses of ${main_commit:0:12} in anhnvcoder/svp-gitops: the answer is no list of pages of statuses" \
  promote_stg_evidence "$main_commit"
rm "$work/gh/statuses/$main_commit.json"
if guard promote_stg_evidence "$main_commit"; then
  fail "promote_stg_evidence: gh fails: refused (passed: $(cat "$work/guard.out"))"
else
  check "promote_stg_evidence: gh fails (the host does not answer): refused, saying why" has "$work/guard.out" \
    "FAIL  read the commit statuses of ${main_commit:0:12} in anhnvcoder/svp-gitops"
fi

# --- promote_open_pr REPO BRANCH APP.
open_pr=(promote_open_pr anhnvcoder/svp-gitops bot/promote-stg svp-gitops-promoter)
cat >"$work/gh/prs.json" <<'EOF'
[{"number": 7, "isCrossRepository": true, "author": {"login": "app/svp-gitops-promoter"}},
 {"number": 8, "isCrossRepository": false, "author": {"login": "someone"}},
 {"number": 9, "isCrossRepository": false, "author": {"login": "app/svp-gitops-promoter"}}]
EOF
fresh
same "promote_open_pr: the app's own, not a fork's or a person's" 9 "$(guard "${open_pr[@]}" && cat "$work/guard.out")"
same "promote_open_pr: asks for up to 500 open pull requests of the branch into main" \
  "$(gh_line pr list --repo anhnvcoder/svp-gitops --head bot/promote-stg --base main --state open --limit 500 \
    --json number,isCrossRepository,author)" "$(cat "$work/gh.log")"
echo '[{"number": 8, "isCrossRepository": false, "author": {"login": "someone"}}]' >"$work/gh/prs.json"
check "promote_open_pr: none of the app's" guard "${open_pr[@]}"
check "promote_open_pr: none of the app's, nothing printed" test ! -s "$work/guard.out"
jq -n '[range(500) | {number: ., isCrossRepository: true, author: {login: "someone"}}]' >"$work/gh/prs.json"
refused "promote_open_pr: a full list" \
  "500 or more open pull requests from a branch bot/promote-stg in anhnvcoder/svp-gitops: close the forks' before promoting" \
  "${open_pr[@]}"
rm "$work/gh/prs.json"
if guard "${open_pr[@]}"; then
  fail "promote_open_pr: gh fails: refused (passed: $(cat "$work/guard.out"))"
else
  check "promote_open_pr: gh fails: refused, saying why" has "$work/guard.out" \
    "FAIL  list the open pull requests of bot/promote-stg in anhnvcoder/svp-gitops"
fi
echo '[]' >"$work/gh/prs.json"

# --- promote_image_row SERVICE REPOSITORY TAG DIGEST.
check "promote_image_row: a row" guard promote_image_row gateway ghcr.io/anhnvcoder/svp-backend/gateway "${c1:0:12}" "$digest_a"
same "promote_image_row: commit and package link to the repo of the image, digest cut to 12 hex digits" \
  "| \`gateway\` | [\`${c1:0:12}\`](https://github.com/anhnvcoder/svp-backend/commit/${c1:0:12}) | [\`ghcr.io/anhnvcoder/svp-backend/gateway@sha256:aaaaaaaaaaaa…\`](https://github.com/anhnvcoder/svp-backend/pkgs/container/svp-backend%2Fgateway) |" \
  "$(cat "$work/guard.out")"
guard promote_image_row web ghcr.io/anhnvcoder/svp-frontend/web "${c2:0:12}" "$digest_b" || true
check "promote_image_row: web links to svp-frontend" has "$work/guard.out" \
  "https://github.com/anhnvcoder/svp-frontend/pkgs/container/svp-frontend%2Fweb"
refused "promote_image_row: a repository that is no ghcr.io image" \
  "image 'docker.io/library/nginx' of web is no ghcr.io/<owner>/<repo>/<name>" \
  promote_image_row web docker.io/library/nginx "${c2:0:12}" "$digest_b"

# --- promote_merge REPO PR HEAD: pull request 215 at head_a. merging CLEAN LIMIT VIEW...: promote_merge on a machine
# with no wait between reads, CLEAN and LIMIT its seconds, the fake gh answering pr view with VIEW... in turn (a view is
# STATE HEAD MERGE_STATE, or error); output in guard.out. The required checks pass unless a case says otherwise.
head_a=$(printf 'a%.0s' $(seq 40)) head_b=$(printf 'b%.0s' $(seq 40))
pr_url=https://github.com/anhnvcoder/svp-gitops/pull/215
merging() {
  local clean=$1 limit=$2 v s h m rc=0
  shift 2
  : >"$work/gh/views" && rm -f "$work/gh/views.n"
  for v in "$@"; do
    if [ "$v" = error ]; then
      echo error
    else
      read -r s h m <<<"$v"
      jq -cn --arg s "$s" --arg h "$h" --arg m "$m" '{state: $s, headRefOid: $h, mergeStateStatus: $m}'
    fi >>"$work/gh/views"
  done
  fresh
  on env SVP_PROMOTE_POLL=0 SVP_PROMOTE_CLEAN="$clean" SVP_PROMOTE_LIMIT="$limit" \
    "$BASH" -c '. "$0"; promote_merge "$@"' "$tree/deploy/ci/common.sh" anhnvcoder/svp-gitops 215 "$head_a" \
    >"$work/guard.out" 2>&1 || rc=$?
  return "$rc"
}
checks_pass='[{"name": "gitops-ok", "bucket": "pass", "link": "https://example.invalid/gitops-ok"},
  {"name": "pr-title", "bucket": "pass", "link": "https://example.invalid/pr-title"}]'
echo "$checks_pass" >"$work/gh/checks.json"
auto_line=$(gh_line pr merge 215 --repo anhnvcoder/svp-gitops --auto --squash --match-head-commit "$head_a")
direct_line=$(gh_line pr merge 215 --repo anhnvcoder/svp-gitops --squash --match-head-commit "$head_a")
merge_calls() { grep -c '^pr merge ' "$work/gh.log" || true; }

check "promote_merge: auto-merge fires while waiting" merging 1000 1000 "OPEN $head_a BLOCKED" "OPEN $head_a CLEAN" \
  "MERGED $head_a UNKNOWN"
same "promote_merge: turns on auto-merge (squash, at the head) first" "$auto_line" "$(head -n 1 "$work/gh.log")"
same "promote_merge: auto-merge fired, no second merge" 1 "$(merge_calls)"
same "promote_merge: reads the pull request and its required checks" \
  "$(gh_line pr view 215 --repo anhnvcoder/svp-gitops --json state,headRefOid,mergeStateStatus)
$(gh_line pr checks 215 --repo anhnvcoder/svp-gitops --required --json name,bucket,link)" \
  "$(sed -n 2,3p "$work/gh.log")"

check "promote_merge: CLEAN past the wait, merged directly" merging 0 1000 "OPEN $head_a CLEAN"
same "promote_merge: the direct merge is squash at the head, nothing more" "$auto_line
$direct_line" "$(grep '^pr merge ' "$work/gh.log")"
check "promote_merge: the direct merge never bypasses the rules" lacks "$work/gh.log" --admin
check "promote_merge: the direct merge warns that auto-merge did not fire" has "$work/guard.out" \
  "::warning::auto-merge of $pr_url did not fire though GitHub reported it mergeable for 0s: merging it directly"
check "promote_merge: CLEAN only after BLOCKED, merged directly" merging 0 1000 "OPEN $head_a BLOCKED" \
  "OPEN $head_a CLEAN"
same "promote_merge: the direct merge after BLOCKED" "$direct_line" "$(grep '^pr merge ' "$work/gh.log" | tail -n 1)"

: >"$work/gh/checks-unreported"
check "promote_merge: no list of required checks at first, then passing ones" merging 1000 1000 \
  "OPEN $head_a BLOCKED" "OPEN $head_a BLOCKED" "MERGED $head_a UNKNOWN"
check "promote_merge: no list of checks is said and asked again" has "$work/guard.out" \
  "read the required checks of $pr_url: no answer, trying again"
same "promote_merge: no list of checks, asked again at the next read" 2 "$(grep -c '^pr checks ' "$work/gh.log")"
same "promote_merge: no list of checks, no direct merge" 1 "$(merge_calls)"

check "promote_merge: a later run pushed another head" merging 0 1000 "OPEN $head_b CLEAN"
same "promote_merge: another head, no merge of the old one" 1 "$(merge_calls)"
check "promote_merge: another head, says the later run merges" has "$work/guard.out" \
  "$pr_url now holds ${head_b:0:12}, pushed by a later run, not ${head_a:0:12}: that run merges it"

if merging 0 1000 "OPEN $head_a BLOCKED" "CLOSED $head_a UNKNOWN"; then
  fail "promote_merge: a closed pull request: refused (passed: $(cat "$work/guard.out"))"
else
  same "promote_merge: a closed pull request: refused, saying why" \
    "FAIL  $pr_url was closed without merging: nothing promoted" "$(tail -n 1 "$work/guard.out")"
fi

cat >"$work/gh/checks.json" <<'EOF'
[{"name": "gitops-ok", "bucket": "fail", "link": "https://example.invalid/gitops-ok"},
 {"name": "pr-title", "bucket": "pass", "link": "https://example.invalid/pr-title"}]
EOF
if merging 0 1000 "OPEN $head_a BLOCKED"; then
  fail "promote_merge: a failing required check: refused (passed: $(cat "$work/guard.out"))"
else
  same "promote_merge: a failing required check: refused, naming it" \
    "FAIL  required check gitops-ok (https://example.invalid/gitops-ok) failed on $pr_url: not merged" \
    "$(tail -n 1 "$work/guard.out")"
fi
same "promote_merge: a failing required check, no direct merge" 1 "$(merge_calls)"
echo "$checks_pass" >"$work/gh/checks.json"

echo 'GraphQL: Repository rule violations found (mergePullRequest)' >"$work/gh/merge-error"
if merging 0 1000 "OPEN $head_a CLEAN"; then
  fail "promote_merge: the direct merge refused: refused (passed: $(cat "$work/guard.out"))"
else
  same "promote_merge: the direct merge refused: refused, with gh's error" \
    "FAIL  GitHub refused to merge $pr_url: GraphQL: Repository rule violations found (mergePullRequest)" \
    "$(tail -n 1 "$work/guard.out")"
fi
rm "$work/gh/merge-error"

if merging 1000 0 "OPEN $head_a BLOCKED"; then
  fail "promote_merge: past the time limit: refused (passed: $(cat "$work/guard.out"))"
else
  same "promote_merge: past the time limit: refused, saying the last state" \
    "FAIL  $pr_url not merged within 0s (state OPEN, merge state BLOCKED): read the pull request" \
    "$(tail -n 1 "$work/guard.out")"
fi

check "promote_merge: gh fails to read, then answers merged" merging 1000 1000 error "MERGED $head_a UNKNOWN"
check "promote_merge: a failed read is said and retried" has "$work/guard.out" "read $pr_url: no answer, trying again"
if merging 1000 0 error; then
  fail "promote_merge: gh never answers: refused (passed: $(cat "$work/guard.out"))"
else
  same "promote_merge: gh never answers: refused at the time limit" \
    "FAIL  $pr_url not merged within 0s (state unread, merge state unread): read the pull request" \
    "$(tail -n 1 "$work/guard.out")"
fi

# --- rescan.sh list on the clone, as make gitops-clone leaves it.
# list NAME WANT_RC [--source NAME] [VALUES_REF]: rescan.sh list on a machine, stdout in list.out, stderr in list.err.
list() {
  local name=$1 want=$2 rc=0 src=()
  shift 2
  if [ "${1:-}" = --source ]; then
    src=("$1" "$2")
    shift 2
  fi
  fresh
  on "$tree/deploy/ci/rescan.sh" list ${src[@]+"${src[@]}"} "$work/clone" "$@" >"$work/list.out" 2>"$work/list.err" ||
    rc=$?
  same "rescan.sh list: $name (exit $want)" "$want" "$rc"
  [ "$rc" = "$want" ] || sed "s/^/      | /" "$work/list.err" >&2
}
tab=$'\t'
app_pr='[{"head": "bot/promote-stg", "number": 9, "isCrossRepository": false, "author": {"login": "app/svp-gitops-promoter"}}]'
person_pr='[{"head": "bot/promote-stg", "number": 9, "isCrossRepository": false, "author": {"login": "someone"}},
  {"head": "bot/promote-stg", "number": 10, "isCrossRepository": true, "author": {"login": "app/svp-gitops-promoter"}}]'
# pr_queries BRANCH: the two pr list calls of list: the source's promote branch BRANCH, then prd's.
pr_queries() {
  gh_line pr list --repo anhnvcoder/svp-gitops --head "$1" --base main --state open --limit 500 \
    --json number,isCrossRepository,author
  echo
  gh_line pr list --repo anhnvcoder/svp-gitops --head bot/promote-prd --base main --state open --limit 500 \
    --json number,isCrossRepository,author
}
list "main of svp-gitops" 0
same "rescan.sh list: every image file of main" $((2 * ${#services[@]})) \
  "$(grep -c "main of svp-gitops, envs/" "$work/list.out")"
check "rescan.sh list: the gateway of stg on main" has "$work/list.out" \
  "gateway${tab}ghcr.io/anhnvcoder/svp-backend/gateway${tab}$digest_b${tab}main of svp-gitops, envs/stg/images/gateway.yaml"
check "rescan.sh list: a service not released, with an empty digest" has "$work/list.out" \
  "web${tab}ghcr.io/anhnvcoder/svp-backend/web${tab}${tab}main of svp-gitops, envs/prd/images/web.yaml"
same "rescan.sh list: the app's open pull requests of stg and of prd are asked for" "$(pr_queries bot/promote-stg)" \
  "$(cat "$work/gh.log")"
check "rescan.sh list: no pull request open, bot/promote-stg not read" lacks "$work/list.out" "bot/promote-stg"
echo "$app_pr" >"$work/gh/prs.json"
list "the app's pull request open" 0
check "rescan.sh list: the release of bot/promote-stg" has "$work/list.out" \
  "user-service${tab}ghcr.io/anhnvcoder/svp-backend/user-service${tab}$digest_a${tab}bot/promote-stg of svp-gitops (pull request #9), envs/stg/images/user-service.yaml"
echo "$person_pr" >"$work/gh/prs.json"
list "only a person's and a fork's pull request" 0
check "rescan.sh list: theirs not read" lacks "$work/list.out" "bot/promote-stg"
# bot/promote-prd: the video-service of backend and the web of svp-frontend released to prd, neither on main nor on
# a promote branch of stg; its pull request is opened by backend's promoter for every source.
gs checkout -q -b prd main
image_file prd video-service ghcr.io/anhnvcoder/svp-backend/video-service "${c2:0:12}" "$digest_c"
image_file prd web ghcr.io/anhnvcoder/svp-frontend/web "aaaaaaaaaaaa" "$digest_d"
gs commit -qam "prd: video-service c2, web" && gs push -q origin HEAD:refs/heads/bot/promote-prd
prd_pr='[{"head": "bot/promote-prd", "number": 12, "isCrossRepository": false, "author": {"login": "app/svp-gitops-promoter"}}]'
echo "$prd_pr" >"$work/gh/prs.json"
list "prd's pull request open" 0
check "rescan.sh list: a release only bot/promote-prd names" has "$work/list.out" \
  "video-service${tab}ghcr.io/anhnvcoder/svp-backend/video-service${tab}$digest_c${tab}bot/promote-prd of svp-gitops (pull request #12), envs/prd/images/video-service.yaml"
check "rescan.sh list: backend leaves prd's web to svp-frontend" lacks "$work/list.out" "svp-frontend/web"
list "prd's pull request open, for web" 0 --source web
same "rescan.sh list --source web: only the web of bot/promote-prd" \
  "web${tab}ghcr.io/anhnvcoder/svp-frontend/web${tab}$digest_d${tab}bot/promote-prd of svp-gitops (pull request #12), envs/prd/images/web.yaml" \
  "$(cat "$work/list.out")"
echo '[{"head": "bot/promote-prd", "number": 12, "isCrossRepository": false, "author": {"login": "someone"}}]' \
  >"$work/gh/prs.json"
list "a person's pull request of bot/promote-prd" 0
check "rescan.sh list: theirs of prd not read" lacks "$work/list.out" "bot/promote-prd"
echo '[]' >"$work/gh/prs.json"
# The host does not answer pr list (no prs.json): main's releases and values_ref's are still listed, then it fails.
rm "$work/gh/prs.json"
list "the pull requests not answered" 1 bot/promote-stg
same "rescan.sh list: not answered, every image file of main still listed" $((2 * ${#services[@]})) \
  "$(grep -c "main of svp-gitops, envs/" "$work/list.out")"
check "rescan.sh list: not answered, values_ref still listed" has "$work/list.out" \
  "${tab}$digest_a${tab}bot/promote-stg of svp-gitops, envs/stg/images/user-service.yaml"
check "rescan.sh list: not answered, says so" has "$work/list.err" \
  "FAIL  ask the repository's host whether the promote pull request of anhnvcoder/svp-gitops is open"
echo '[]' >"$work/gh/prs.json"
list "values_ref a branch of svp-gitops" 0 bot/promote-stg
check "rescan.sh list: the releases of values_ref" has "$work/list.out" \
  "${tab}$digest_a${tab}bot/promote-stg of svp-gitops, envs/stg/images/user-service.yaml"
list "values_ref a commit of svp-gitops" 0 "$older"
check "rescan.sh list: the releases of that commit" has "$work/list.out" "$older of svp-gitops, envs/"
# A commit of this repository from before svp-gitops held the releases: its deploy/k8s/values/services/. Those were
# released before the rename, under the former prefix of this repository, which no source has: listed, so the run
# fails on them.
mkdir -p "$tree/deploy/k8s/values/services"
for svc in "${services[@]}"; do
  printf 'image:\n  repository: ghcr.io/anhnvcoder/short-video-platform/%s\n  tag: ""\n  digest: ""\n' "$svc" \
    >"$tree/deploy/k8s/values/services/$svc.yaml"
done
printf 'replicas: 1\nimage:\n  repository: ghcr.io/anhnvcoder/short-video-platform/web\n  tag: "%s"\n  digest: "%s"\n' \
  "${c0:0:12}" "$digest_c" >"$tree/deploy/k8s/values/services/web.yaml"
g add -A deploy/k8s/values && g commit -qm "the values before svp-gitops"
old=$(g rev-parse HEAD)
list "values_ref a commit of this repository from before svp-gitops" 0 "$old"
check "rescan.sh list: the web release of that commit is listed, under the prefix of no source" has "$work/list.out" \
  "web${tab}ghcr.io/anhnvcoder/short-video-platform/web${tab}$digest_c${tab}commit ${old:0:12} of the code repository, deploy/k8s/values/services/web.yaml"
list "values_ref a commit of this repository without values" 1 "$c3"
check "rescan.sh list: says it is neither" has "$work/list.err" \
  "values_ref $c3 is neither a commit of svp-gitops nor one of this repository with deploy/k8s/values/services/"
list "values_ref no ref at all" 1 no-such-branch
check "rescan.sh list: says it is no ref of svp-gitops" has "$work/list.err" "values_ref no-such-branch is no ref of svp-gitops"

# --- Release source web: web of stg on main is svp-frontend's release, and bot/promote-stg-web holds it too.
gs checkout -q main
image_file stg web ghcr.io/anhnvcoder/svp-frontend/web "aaaaaaaaaaaa" "$digest_d"
gs commit -qam "stg: web of svp-frontend" && gs push -q origin main
gs checkout -q -b web && gs commit -q --allow-empty -m "web branch" && gs push -q origin HEAD:refs/heads/bot/promote-stg-web
"$real_git" -C "$work/clone" fetch -q origin
list "backend, web of svp-frontend in stg" 0
check "rescan.sh list: backend leaves web of svp-frontend out" lacks "$work/list.out" "ghcr.io/anhnvcoder/svp-frontend/web"
check "rescan.sh list: backend says why" has "$work/list.err" \
  "skip  web in main of svp-gitops, envs/stg/images/web.yaml: ghcr.io/anhnvcoder/svp-frontend/web is a release of source web, which its own CI rescans"
same "rescan.sh list: backend lists every other release of main" $((2 * ${#services[@]} - 1)) \
  "$(grep -c "main of svp-gitops, envs/" "$work/list.out")"
web_pr='[{"head": "bot/promote-stg-web", "number": 11, "isCrossRepository": false, "author": {"login": "app/svp-web-promoter"}}]'
echo "$web_pr" >"$work/gh/prs.json"
list "web, its pull request open" 0 --source web
same "rescan.sh list --source web: web of stg from main and from its branch, nothing else" \
  "web${tab}ghcr.io/anhnvcoder/svp-frontend/web${tab}$digest_d${tab}main of svp-gitops, envs/stg/images/web.yaml
web${tab}ghcr.io/anhnvcoder/svp-frontend/web${tab}$digest_d${tab}bot/promote-stg-web of svp-gitops (pull request #11), envs/stg/images/web.yaml" \
  "$(cat "$work/list.out")"
same "rescan.sh list --source web: asks for the pull requests of its own branch and of prd" \
  "$(pr_queries bot/promote-stg-web)" "$(cat "$work/gh.log")"
echo '[]' >"$work/gh/prs.json"

# --- After the rename, its retired sources dropped: no source oldweb, and the gateway of stg on main under the former
# prefix of this repository, which no source of the table has any more.
list "--source oldweb" 1 --source oldweb
check "rescan.sh list --source oldweb: no such source" has "$work/list.err" \
  "no release source named oldweb in deploy/helm/svp-policy/files/sources.json"
check "rescan.sh list --source oldweb: lists nothing" test ! -s "$work/list.out"
gs checkout -q main
image_file stg gateway ghcr.io/anhnvcoder/short-video-platform/gateway "${c0:0:12}" "$digest_a"
gs commit -qam "stg: the gateway under the former prefix" && gs push -q origin main
"$real_git" -C "$work/clone" fetch -q origin
list "backend, a release under the former prefix on main" 0
check "rescan.sh list: the release under the former prefix is listed" has "$work/list.out" \
  "gateway${tab}ghcr.io/anhnvcoder/short-video-platform/gateway${tab}$digest_a${tab}main of svp-gitops, envs/stg/images/gateway.yaml"

# --- A new release before its first promote: prd on main, and a commit of this repository, have no file of dlq-replay.
gs rm -q envs/prd/images/dlq-replay.yaml && gs commit -qm "prd: dlq-replay not promoted yet" && gs push -q origin main
"$real_git" -C "$work/clone" fetch -q origin
list "a new release with no image file in prd" 0
check "rescan.sh list: a new release with no file in prd is not listed there" lacks "$work/list.out" \
  "envs/prd/images/dlq-replay.yaml"
check "rescan.sh list: the new release is still listed in stg" has "$work/list.out" \
  "main of svp-gitops, envs/stg/images/dlq-replay.yaml"
check "rescan.sh list: a missing file of a new release is no failure" lacks "$work/list.err" "FAIL"
g rm -q deploy/k8s/values/services/dlq-replay.yaml && g commit -qm "the values without dlq-replay"
newer=$(g rev-parse HEAD)
list "values_ref a commit of this repository with no file of a new release" 0 "$newer"
check "rescan.sh list: that commit's missing file is not listed" lacks "$work/list.out" \
  "deploy/k8s/values/services/dlq-replay.yaml"
check "rescan.sh list: that commit's other releases are" has "$work/list.out" \
  "commit ${newer:0:12} of the code repository, deploy/k8s/values/services/gateway.yaml"

if ((failures)); then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo "all checks passed"
