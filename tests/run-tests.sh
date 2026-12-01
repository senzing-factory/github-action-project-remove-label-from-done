#!/usr/bin/env bash
#
# run-tests.sh -- exercise project-remove-label-from-done.sh end to end against
# a stubbed `gh`, with no network and no credentials.
#
#   -h, --help
#
# PreReqs: bash, jq. Nothing else -- deliberately, so the suite runs in a bare
# container and in CI without an install step.
#
# Each case builds a fixture directory, puts tests/stub-gh on PATH as `gh`, runs
# the sweep, and asserts on its exit code, its output and the calls the stub
# recorded. The cases that matter most are the ones asserting a NON-ZERO exit:
# an unattended daily sweep whose credential has lost `issues: write` must go
# red rather than report a green run that changed nothing.
#
# Normal sequence: `tests/run-tests.sh` from anywhere; it exits non-zero on the
# first failure count above zero and prints one line per case.

set -uo pipefail

usage() {
  awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
  exit "${1:-2}"
}

case "${1:-}" in
  -h | --help) usage 0 ;;
  "") ;;
  *)
    echo "[ERROR] unknown argument '$1'" >&2
    usage 2
    ;;
esac

TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
SWEEP="${TESTS_DIR}/../project-remove-label-from-done.sh"
PASSED=0
FAILED=0

# A board list holding one real board and one roadmap, which must be skipped.
BOARDS_JSON='{"projects":[{"number":7,"title":"Devops"},{"number":8,"title":"Roadmap"},{"number":9,"title":"Platform"}],"totalCount":3}'
# Two issues in Done, one elsewhere, and a pull request in Done that is not an
# issue and must be ignored.
ITEMS_JSON='{"items":[
  {"status":"Done","content":{"type":"Issue","repository":"example-org/widget","number":10}},
  {"status":"Done","content":{"type":"Issue","repository":"example-org/widget","number":11}},
  {"status":"In Progress","content":{"type":"Issue","repository":"example-org/widget","number":12}},
  {"status":"Done","content":{"type":"PullRequest","repository":"example-org/widget","number":13}}
],"totalCount":4}'
LABELLED='{"labels":[{"name":"triage"},{"name":"bug"}]}'
UNLABELLED='{"labels":[{"name":"bug"}]}'

FIXTURES=()
cleanup() { [ ${#FIXTURES[@]} -eq 0 ] || rm -rf "${FIXTURES[@]}"; }
trap cleanup EXIT

newFixture() {
  STUB_DIR="$(mktemp -d)"
  FIXTURES+=("${STUB_DIR}")
  export STUB_DIR
  mkdir -p "${STUB_DIR}/bin"
  ln -s "${TESTS_DIR}/stub-gh" "${STUB_DIR}/bin/gh"
  : >"${STUB_DIR}/calls.log"
  printf '%s' "${BOARDS_JSON}" >"${STUB_DIR}/project-list.out"
  printf '%s' "${ITEMS_JSON}" >"${STUB_DIR}/item-list.out"
  printf '%s' "${LABELLED}" >"${STUB_DIR}/issue-view.out"
  # Board 9 is empty by default, so adding it to BOARDS_JSON does not silently
  # double every other case's expected edit count.
  printf '%s' '{"items":[],"totalCount":0}' >"${STUB_DIR}/item-list-9.out"
}

# Runs the sweep with the stub first on PATH. Output and exit code land in
# ${OUT} and ${RC} for the assertions.
runSweep() {
  OUT="$(PATH="${STUB_DIR}/bin:${PATH}" bash "${SWEEP}" "$@" 2>&1)"
  RC=$?
}

check() {
  local name="$1" ok="$2" detail="${3:-}"
  if [ "$ok" = "yes" ]; then
    echo "[PASS] ${name}"
    PASSED=$((PASSED + 1))
  else
    echo "[FAIL] ${name} -- ${detail}"
    FAILED=$((FAILED + 1))
  fi
}

expectRc() {
  local name="$1" want="$2"
  if [ "${RC}" -eq "${want}" ]; then
    check "${name}" yes
  else
    check "${name}" no "exit ${RC}, wanted ${want}; output: ${OUT}"
  fi
}

expectOut() {
  local name="$1" needle="$2"
  if grep -qF -- "${needle}" <<<"${OUT}"; then
    check "${name}" yes
  else
    check "${name}" no "output does not contain '${needle}'; output: ${OUT}"
  fi
}

noOut() {
  local name="$1" needle="$2"
  if grep -qF -- "${needle}" <<<"${OUT}"; then
    check "${name}" no "output contains '${needle}'; output: ${OUT}"
  else
    check "${name}" yes
  fi
}

expectEdits() {
  local name="$1" want="$2" got
  got="$(grep -c '^issue edit ' "${STUB_DIR}/calls.log")"
  if [ "${got}" -eq "${want}" ]; then
    check "${name}" yes
  else
    check "${name}" no "${got} edit calls, wanted ${want}"
  fi
}

expectCall() {
  local name="$1" needle="$2"
  if grep -qF -- "${needle}" "${STUB_DIR}/calls.log"; then
    check "${name}" yes
  else
    check "${name}" no "no call matching '${needle}'; calls: $(cat "${STUB_DIR}/calls.log")"
  fi
}

noCall() {
  local name="$1" needle="$2"
  if grep -qF -- "${needle}" "${STUB_DIR}/calls.log"; then
    check "${name}" no "unexpected call matching '${needle}'"
  else
    check "${name}" yes
  fi
}

# --- the sweep refuses to invent its own scope -----------------------------
newFixture
runSweep
expectRc "no --org exits 2" 2
expectOut "no --org says why" "--org is required"

newFixture
runSweep --help
expectRc "--help exits 0" 0
expectOut "--help prints the header" "remove the"

# --- a missing token is loud, never a quiet nothing-to-do ------------------
newFixture
runSweep --org example-org
expectRc "missing token exits non-zero" 1
expectOut "missing token is named" "no token for organization example-org"

# --- dry run is the default ------------------------------------------------
newFixture
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "dry run succeeds" 0
expectOut "dry run says so" "DRY RUN"
expectOut "dry run reports the issue it would change" "WOULD remove triage from example-org/widget#10"
expectEdits "dry run edits nothing" 0

# --- apply removes the label, and only from issues in Done -----------------
newFixture
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "apply succeeds" 0
expectEdits "apply edits both issues in Done" 2
expectCall "apply removes the label from #10" "issue edit 10 repo=example-org/widget remove-label=triage"
noCall "an issue not in Done is untouched" "issue edit 12"
noCall "a pull request in Done is untouched" "issue edit 13"
noCall "a roadmap board is skipped" "item-list 8"

# --- an issue in Done without the label is a no-op -------------------------
newFixture
printf '%s' "${UNLABELLED}" >"${STUB_DIR}/issue-view.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "nothing to remove still succeeds" 0
expectEdits "nothing to remove edits nothing" 0

# --- --label is honoured ---------------------------------------------------
newFixture
printf '%s' '{"labels":[{"name":"needs-decision"}]}' >"${STUB_DIR}/issue-view.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply --label needs-decision
expectRc "custom label succeeds" 0
expectCall "custom label is the one removed" "remove-label=needs-decision"

# --- every silent-success path exits non-zero ------------------------------
newFixture
echo 1 >"${STUB_DIR}/issue-edit-11.rc"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "a failed removal fails the run" 1
expectOut "a failed removal names the likely cause" "issues:write"

newFixture
printf '%s' '{"projects":[],"totalCount":0}' >"${STUB_DIR}/project-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "zero boards fails the run" 1
expectOut "zero boards is not read as nothing to do" "returned no boards at all"

newFixture
echo 1 >"${STUB_DIR}/project-list.rc"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "an org whose boards cannot be listed fails the run" 1
expectOut "an org whose boards cannot be listed is named" "could not list project boards"

newFixture
echo 1 >"${STUB_DIR}/item-list.rc"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "a board whose items cannot be listed fails the run" 1
expectOut "a board whose items cannot be listed is named" "could not list items for board"

newFixture
echo 1 >"${STUB_DIR}/issue-view.rc"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "an unreadable issue fails the run" 1
expectOut "an unreadable issue is left alone" "could not be read"
expectEdits "an unreadable issue is not edited" 0

# --- truncation is reported, not swallowed ---------------------------------
newFixture
printf '%s' "$(jq -c '.totalCount = 99' <<<"${ITEMS_JSON}")" >"${STUB_DIR}/item-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "a truncated board still completes" 0
expectOut "a truncated board is reported" "NOT fully swept"

newFixture
printf '%s' "$(jq -c '.totalCount = 99' <<<"${BOARDS_JSON}")" >"${STUB_DIR}/project-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "a truncated board list still completes" 0
expectOut "a truncated board list is reported" "boards but only"

# --- the token variable name is derived from the org, dashes included ------
newFixture
printf '%s' "${ITEMS_JSON//example-org\/widget/example-sub-org\/widget}" >"${STUB_DIR}/item-list.out"
STUB_EXPECT_TOKEN=dashed-token \
  GH_TOKEN_EXAMPLE_SUB_ORG=dashed-token runSweep --org example-sub-org --apply
expectRc "a dashed org name resolves its token" 0
expectCall "the dashed org's token reached gh" "token-match=yes"
noCall "no call ran with the wrong token" "token-match=no"

# --- more than one org in one run ------------------------------------------
newFixture
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --org example-other
expectRc "one org without a token fails the whole run" 1
expectOut "the org without a token is named" "organizations skipped for want of a token: example-other"

# --org must ACCUMULATE. Asserted on the FIRST org named, which an overwriting
# `SELECTED=("$2")` would drop entirely while the case above still passed.
newFixture
GH_TOKEN_EXAMPLE_ORG=t GH_TOKEN_EXAMPLE_OTHER=t runSweep --org example-org --org example-other
expectRc "two orgs with tokens both sweep" 0
expectOut "the first org named is swept" "organization: example-org"
expectOut "the second org named is swept" "organization: example-other"
expectCall "the first org reached gh" "project list --owner example-org"

# --- an item from another organization is skipped, not written to -----------
newFixture
jq -c '.items += [{"status":"Done","content":{"type":"Issue","repository":"other-org/their-repo","number":99}}]' \
  <<< "${ITEMS_JSON}" >"${STUB_DIR}/item-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "a cross-org board item does not fail the run" 0
expectOut "the cross-org item is named" "other-org/their-repo#99 is outside example-org"
noCall "the cross-org item is never read" "issue view 99"
noCall "the cross-org item is never edited" "issue edit 99"

# --- a roadmap board says it was skipped ------------------------------------
newFixture
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectOut "a skipped roadmap board is named" "skipping roadmap board 8"

# --- --limit actually reaches gh --------------------------------------------
newFixture
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --limit 5
expectCall "--limit reaches the board listing" "project list --owner example-org --limit 5"
expectCall "--limit reaches the item listing" "item-list 7 --owner example-org --limit 5"

# --- an org name that is not a legal variable fragment is rejected ----------
newFixture
GH_TOKEN_EXAMPLE_ORG=t runSweep --org "foo.bar"
expectRc "an invalid org name exits 2" 2
expectOut "the invalid org name is named" "not an organization name: 'foo.bar'"

# --- gh writing to stderr while exiting 0 must not read as valid JSON -------
newFixture
printf 'gh: a notice on stderr
' >"${STUB_DIR}/project-list.err"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "a non-JSON board listing fails the run" 1
expectOut "a non-JSON board listing says so" "board listing was not JSON"

# --- an empty label would sweep everything and remove nothing, green -------
newFixture
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --label "" --apply
expectRc "an empty label is rejected" 2
expectOut "the empty label is named" "--label must not be empty"
expectEdits "an empty label edits nothing" 0

# --- a RENAMED Done option matches nothing; say what was seen --------------
newFixture
jq -c '.items |= map(if .status == "Done" then .status = "Finished" else . end)' \
  <<< "${ITEMS_JSON}" >"${STUB_DIR}/item-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "a renamed Done option still completes" 0
expectEdits "a renamed Done option edits nothing" 0
expectOut "the status values actually seen are named" "Issue status values seen: Finished"

# --- a flag given last must say so, not die silently under set -e ---------
for FLAG in --org --label --limit; do
  newFixture
  GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org "$FLAG"
  expectRc "a trailing $FLAG exits 2" 2
  expectOut "a trailing $FLAG says which flag" "$FLAG needs a value"
done

# --- an unset vars.* reaching --limit must not read as a credential failure --
for BAD in "" abc 0; do
  newFixture
  GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --limit "$BAD"
  expectRc "--limit '$BAD' is rejected" 2
  expectOut "--limit '$BAD' is named as the problem" "--limit must be a positive integer"
  noCall "--limit '$BAD' never reaches gh" "project list"
done

# --- a pull request in Done must not appear in the status diagnostic --------
newFixture
jq -c '.items |= map(if .content.type == "Issue" then .status = "Finished" else . end)' \
  <<< "${ITEMS_JSON}" >"${STUB_DIR}/item-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "a PR-only Done still completes" 0
expectEdits "a PR-only Done edits nothing" 0
noOut "the diagnostic does not report Done when only a PR is there" "status values seen: Done"

# --- the item listing gets the same JSON guard as the board listing --------
newFixture
printf 'gh: a notice on stderr\n' >"${STUB_DIR}/item-list.err"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "a non-JSON item listing fails the run" 1
expectOut "a non-JSON item listing says so" "item listing was not JSON"

# --- owner names are canonical on output; --org is whatever the caller typed
newFixture
printf '%s' "${ITEMS_JSON//example-org\/widget/Example-Org\/widget}" >"${STUB_DIR}/item-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "a differently-cased owner still sweeps" 0
expectEdits "a differently-cased owner is not treated as cross-org" 2

# --- gh parses --limit base 0, so padding must be stripped before it sees it
newFixture
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --limit 0010
expectCall "a zero-padded --limit reaches gh as decimal" "--limit 10"
newFixture
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --limit 08
expectCall "--limit 08 reaches gh as 8, not a parse error" "--limit 8"
newFixture
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --limit 99999999999999999999
expectRc "an absurd --limit is rejected" 2
noOut "an absurd --limit does not leak a bash error" "integer expression expected"

# --- a shape surprise from gh must land in UNREADABLE, not abort the sweep --
newFixture
printf '{}' >"${STUB_DIR}/issue-view-10.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "an issue with no labels field fails the run" 1
expectOut "it is counted as unreadable, not crashed on" "could not be read"
expectOut "the summary still prints" "issues in Done examined:"

# --- a failed removal reports what gh said, not a guess --------------------
newFixture
printf '1' >"${STUB_DIR}/issue-edit-10.rc"
printf 'gh: HTTP 404 Not Found\n' >"${STUB_DIR}/issue-edit-10.err"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectOut "a failed removal quotes gh" "HTTP 404 Not Found"

# --- the run page keeps a record after the job log ages out ----------------
newFixture
SUMMARY_FILE="${STUB_DIR}/step-summary.md"
GITHUB_STEP_SUMMARY="${SUMMARY_FILE}" GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
if grep -qF 'issues in Done examined' "${SUMMARY_FILE}" 2>/dev/null; then
  check "the step summary is written when running in Actions" yes
else
  check "the step summary is written when running in Actions" no "no summary at ${SUMMARY_FILE}"
fi

# --- an issue we cannot IDENTIFY is unreadable, not "another org's problem" --
newFixture
jq -c '.items = [{"status":"Done","content":{"type":"Issue","number":77}}] + .items' \
  <<< "${ITEMS_JSON}" >"${STUB_DIR}/item-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "an issue naming no repository fails the run" 1
expectOut "it is reported as unidentifiable" "cannot be identified"
noOut "it is NOT reported as belonging to another organization" "is outside example-org"

# --- a newline in a board title must not split one board into two -----------
newFixture
jq -c '.projects[0].title = "Dev\nops"' <<< "${BOARDS_JSON}" >"${STUB_DIR}/project-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "a newline in a board title does not fail the run" 0
noCall "no phantom second board is listed" "item-list ops"

# --- a failed read quotes gh rather than leaving the cause blank ------------
newFixture
printf '1' >"${STUB_DIR}/issue-view-10.rc"
printf 'gh: HTTP 403 Forbidden\n' >"${STUB_DIR}/issue-view-10.err"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "an unreadable issue fails the run" 1
expectOut "the read failure quotes gh" "HTTP 403 Forbidden"

# --- the durable artefact carries the durable problems ----------------------
newFixture
jq -c '.totalCount = 50000' <<< "${ITEMS_JSON}" >"${STUB_DIR}/item-list.out"
SUMMARY_FILE="${STUB_DIR}/summary2.md"
GITHUB_STEP_SUMMARY="${SUMMARY_FILE}" GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
if grep -qF 'only partly swept (raise --limit) | example-org/7' "${SUMMARY_FILE}" 2>/dev/null; then
  check "the step summary names the truncated board" yes
else
  check "the step summary names the truncated board" no "summary: $(cat "${SUMMARY_FILE}" 2>&1)"
fi

# --- org-level truncation alone must not render a value AND "none" ----------
newFixture
jq -c '.totalCount = 99' <<< "${BOARDS_JSON}" >"${STUB_DIR}/project-list.out"
SUMMARY_FILE="${STUB_DIR}/summary4.md"
GITHUB_STEP_SUMMARY="${SUMMARY_FILE}" GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
if grep -qE 'only partly swept .* example-org \|' "${SUMMARY_FILE}" 2>/dev/null; then
  check "org truncation alone renders without a stray none" yes
else
  check "org truncation alone renders without a stray none" no "summary: $(cat "${SUMMARY_FILE}" 2>&1)"
fi

# --- every sweepable board is swept, not just the first --------------------
newFixture
jq -c '.items = [{"status":"Done","content":{"type":"Issue","repository":"example-org/gadget","number":21}}]' \
  <<< "${ITEMS_JSON}" >"${STUB_DIR}/item-list-9.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "sweeping several boards succeeds" 0
expectCall "the first sweepable board is swept" "issue edit 10"
expectCall "the second sweepable board is swept" "issue edit 21"

# --- the `/` boundary matters here: our org names prefix one another --------
newFixture
jq -c '.items += [{"status":"Done","content":{"type":"Issue","repository":"example-org-archive/widget","number":31}}]' \
  <<< "${ITEMS_JSON}" >"${STUB_DIR}/item-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "a prefix-colliding org does not fail the run" 0
expectOut "an org whose name merely starts with ours is foreign" "example-org-archive/widget#31 is outside example-org"
noCall "it is never read with our token" "issue view 31"
noCall "it is never edited with our token" "issue edit 31"

# --- the FIRST org failing must not abort the ones after it -----------------
newFixture
printf '1' >"${STUB_DIR}/project-list.rc"
GH_TOKEN_EXAMPLE_ORG=t GH_TOKEN_EXAMPLE_OTHER=t runSweep --org example-org --org example-other
expectRc "a first-org failure fails the run" 1
expectOut "the org after the failed one is still swept" "organization: example-other"

# --- a redacted board item is counted, not invisible ------------------------
newFixture
jq -c '.items += [{"status":"Done","content":null}]' <<< "${ITEMS_JSON}" >"${STUB_DIR}/item-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectRc "a redacted Done item fails the run" 1
expectOut "a redacted Done item is counted" "cannot be identified"

# a board whose ONLY Done item is redacted must not then report "no issues in
# Done", which reads as a denial of the warning two lines above it
newFixture
printf '%s' '{"projects":[{"number":7,"title":"Devops"}],"totalCount":1}' >"${STUB_DIR}/project-list.out"
printf '%s' '{"items":[{"status":"Done","content":null}],"totalCount":1}' >"${STUB_DIR}/item-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectOut "the board says no IDENTIFIABLE issues" "no IDENTIFIABLE issues in Done"
noOut "the board line does not deny the warning above it" "no issues in Done, skipping. Issue status values seen: (no issues on board)"

# --- each matrix leg's step summary says which org it covered ---------------
newFixture
SUMMARY_FILE="${STUB_DIR}/summary3.md"
GITHUB_STEP_SUMMARY="${SUMMARY_FILE}" GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
if grep -qF 'example-org' "${SUMMARY_FILE}" 2>/dev/null; then
  check "the step summary names the organization" yes
else
  check "the step summary names the organization" no "summary: $(cat "${SUMMARY_FILE}" 2>&1)"
fi

# --- an org whose ONLY board is a roadmap is healthy, not a credential fault -
newFixture
printf '%s' '{"projects":[{"number":8,"title":"Roadmap"}],"totalCount":1}' >"${STUB_DIR}/project-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "a roadmap-only org succeeds" 0
expectOut "a roadmap-only org says why there was nothing to do" "every open board is a roadmap"
noOut "a roadmap-only org does not blame the token" "check the token can read organization projects"

# --- the unreadable count is the number of items, not merely non-zero -------
newFixture
jq -c '.items += [{"status":"Done","content":null},{"status":"Done","content":null},{"status":"Done","content":null}]' \
  <<< "${ITEMS_JSON}" >"${STUB_DIR}/item-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectOut "every unidentifiable item is named" "3 item(s) in Done cannot be identified"
expectOut "every unidentifiable item reaches the summary count" "could not be identified at all and were left alone: 3"

# --- a CLOSED board is excluded from .projects but counted in .totalCount ---
newFixture
printf '%s' '{"projects":[{"number":7,"title":"Devops","closed":false},{"number":8,"title":"Old","closed":true}],"totalCount":2}' >"${STUB_DIR}/project-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "an org with a closed board succeeds" 0
noOut "a closed board is not reported as truncation" "NOT fully swept"
expectOut "the closed board is named as skipped" "skipping 1 closed board"
expectCall "the board listing asks for closed boards too" "--closed"
noCall "a closed board is never swept" "item-list 8"

# --- an org whose boards are ALL closed is healthy, not a credential fault ---
newFixture
printf '%s' '{"projects":[{"number":8,"title":"Old","closed":true}],"totalCount":1}' >"${STUB_DIR}/project-list.out"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org
expectRc "an all-closed org succeeds" 0
expectOut "an all-closed org says the boards are closed, not roadmaps" "every board is closed"
noOut "an all-closed org is not called a roadmap org" "every open board is a roadmap"
noOut "an all-closed org does not blame the token" "check the token can read organization projects"
noOut "an all-closed org is not reported as truncation" "NOT fully swept"

# --- each org's calls must carry THAT org's token --------------------------
newFixture
STUB_RECORD_TOKEN=1 GH_TOKEN_EXAMPLE_ORG=token-a GH_TOKEN_EXAMPLE_OTHER=token-b \
  runSweep --org example-org --org example-other
expectRc "two orgs with distinct tokens both sweep" 0
expectCall "the first org used its own token" "token=token-a"
expectCall "the second org used its own token" "token=token-b"
noCall "no call ran with an unset token" "token=(unset)"

# --- unreadable and unidentifiable are counted separately ------------------
newFixture
jq -c '.items += [{"status":"Done","content":null}]' <<< "${ITEMS_JSON}" >"${STUB_DIR}/item-list.out"
printf '1' >"${STUB_DIR}/issue-view-10.rc"
GH_TOKEN_EXAMPLE_ORG=t runSweep --org example-org --apply
expectOut "unreadable issues are counted on their own" "could not be read and were left alone: 1"
expectOut "unidentifiable items are counted on their own" "could not be identified at all and were left alone: 1"

echo "----------------------------------------------------------------"
echo "passed: ${PASSED}  failed: ${FAILED}"
[ "${FAILED}" -eq 0 ]
