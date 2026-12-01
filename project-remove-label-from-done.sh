#!/usr/bin/env bash
#
# project-remove-label-from-done.sh -- remove the `triage` label from every
# ISSUE sitting in a project board's Done column.
#
# `triage` means "this needs a decision". Once the decision is made and the work
# is done, the label stays behind, so the triage queue only ever grows and
# people stop filtering on it. Nothing else removes it; this does.
#
#   --apply         actually remove labels. WITHOUT THIS NOTHING IS CHANGED.
#   --org ORG       the organization to sweep (repeatable, REQUIRED). There is
#                   no default list: the caller names the orgs, so this script
#                   holds none and one copy serves any of them.
#   --label NAME    the label to remove (default: triage)
#   --limit N       items per board AND boards per org, closed ones included
#                   (default: 1000). A board holding
#                   more than this is reported as TRUNCATED rather than quietly
#                   half-swept.
#   -h, --help
#
# PreReqs: gh, jq.
#
# ONE TOKEN PER ORGANIZATION, in GH_TOKEN_<ORG> with the org uppercased and
# dashes turned into underscores, so `my-org` is GH_TOKEN_MY_ORG. Each needs
# read on projects and WRITE on issues for its own org.
#
# EXITS NON-ZERO, so a missing credential cannot read as "nothing to do": an
# org with no token, a listing that failed, an org that listed successfully and
# returned ZERO boards, an issue that could not be read, an item in Done that
# could not be IDENTIFIED at all, a removal that failed.
#
# Logged and skipped WITHOUT failing the run: closed boards, boards whose title
# contains "roadmap", issues in a readable repository outside the org being
# swept, and a board larger than --limit. Only the last is not repaired by the
# next run.
#
# Normal sequence: run it with --org ORG and read the report, then re-run with
# --org ORG --apply.
#

# BACKGROUND
#
# An item in Done whose repository is not readable fails the run even if it is
# in fact foreign: an unreadable foreign repo cannot be told from an in-org one
# this token has lost access to, and the second is a scoping fault.
#
# WHY ONE TOKEN PER ORG rather than per family: an App installation token is
# scoped to ONE organization, and our Apps are private, so each org owns its
# own App -- the same App cannot be installed across a family. Where an org
# still uses a PAT that is the exception being migrated away from.
#
# A token present but lacking issues:write makes every removal fail; those are
# counted and exit non-zero for the same reason, so the condition reaches Slack
# instead of producing a green run that changed nothing.
#
# A roadmap board holds planning items rather than triaged work, and Done there
# does not mean the same thing.
#
# A cross-org issue is left alone because the org's token cannot edit it and no
# other org's sweep will see it, so it keeps its label until someone acts.
#
# Why a sweep and not an event: ProjectsV2 emits no webhook for a single-select
# field change that the issue's own repository can act on, and the move to Done
# is usually made in the board UI rather than by closing the issue. A sweep is
# also self-correcting, EXCEPT for truncation: a skipped or failed run is
# repaired by the next one, because removing an absent label is a no-op, but a
# board larger than --limit re-fetches the same first N items every time.
#
# Why `gh project item-list --format json` rather than the text form the sibling
# GitHubProjectCleanDependabotPRs.sh parses with grep/cut: the JSON carries the
# Status single-select value directly, which removes the whole
# fields(first:100) GraphQL lookup and the assumption that `Done` is the option
# name on every board. A board that calls the column something else simply
# matches nothing instead of erroring.

set -euo pipefail

usage() {
  awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
  exit "${1:-2}"
}

ORGANIZATIONS=()
LABEL="triage"
APPLY=0
LIMIT=1000
SELECTED=()

while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --org | --label | --limit)
      # `shift 2` on a trailing flag fails, and `set -e` would kill the run
      # before this said why.
      [ $# -ge 2 ] || { echo "[ERROR] $1 needs a value" >&2; usage 2; }
      case "$1" in
        --org) SELECTED+=("$2") ;;
        --label) LABEL="$2" ;;
        --limit) LIMIT="$2" ;;
      esac
      shift 2
      ;;
    -h|--help) usage 0 ;;
    *) echo "[ERROR] unknown argument '$1'" >&2; usage 2 ;;
  esac
done

for t in gh jq; do
  command -v "$t" >/dev/null 2>&1 || { echo "[ERROR] $t is not on PATH" >&2; exit 1; }
done

# No default list on purpose. A sweep that invents its own scope cannot be
# split across two repositories, and one named org per run makes the
# all-skipped guard below fire for THAT org instead of being masked by a
# sibling that happened to have a token.
if [ ${#SELECTED[@]} -eq 0 ]; then
  echo "[ERROR] --org is required; name at least one organization" >&2
  usage 2
fi
ORGANIZATIONS=("${SELECTED[@]}")

# An unset `vars.*` in a caller resolves to the empty string, not an error, so
# an empty label would sweep every board and remove nothing, green.
if [ -z "$LABEL" ]; then
  echo "[ERROR] --label must not be empty" >&2
  usage 2
fi

# Without this, gh rejects the empty value and the org is reported as a
# credential failure, which blames the token.
case "$LIMIT" in
  '' | *[!0-9]* | ??????????*) echo "[ERROR] --limit must be a positive integer of at most 9 digits" >&2; usage 2 ;;
esac
# gh parses --limit with base 0, where `0010` is octal and `08` is an error it
# reports as a failed listing. Strip the padding before gh ever sees it.
LIMIT=$((10#$LIMIT))
[ "$LIMIT" -gt 0 ] || { echo "[ERROR] --limit must be a positive integer" >&2; usage 2; }

# F6: the action validates this before building the variable name; the script
# is also run directly, where an invalid name is a raw bash error under set -e.
for ORG_NAME in ${SELECTED+"${SELECTED[@]}"}; do
  case "$ORG_NAME" in
    '' | *[!A-Za-z0-9-]* | -*) echo "[ERROR] not an organization name: '$ORG_NAME'" >&2; usage 2 ;;
  esac
done

# GH_TOKEN_<ORG>, looked up by name so adding an organization is one more --org
# and one more secret in the workflow -- there is no second list here to forget.
tokenFor() {
  local var
  var="GH_TOKEN_$(echo "$1" | tr '[:lower:]-' '[:upper:]_')"
  printf '%s' "${!var:-}"
}

SCANNED=0
MATCHED=0
CHANGED=0
EDIT_FAILURES=0
UNREADABLE=0
UNIDENTIFIED=0
SKIPPED_ORGS=""
FAILED_ORGS=""
FAILED_BOARDS=""
NO_BOARDS=""
TRUNCATED_ORGS=""
TRUNCATED_BOARDS=""

[ "$APPLY" -eq 1 ] || echo "[INFO] DRY RUN -- no label will be removed. Re-run with --apply."

for ORGANIZATION in "${ORGANIZATIONS[@]}"; do
  GH_TOKEN="$(tokenFor "$ORGANIZATION")"
  if [ -z "$GH_TOKEN" ]; then
    echo "[WARN] no token for organization $ORGANIZATION -- SKIPPING it entirely." >&2
    SKIPPED_ORGS="${SKIPPED_ORGS} ${ORGANIZATION}"
    continue
  fi
  export GH_TOKEN

  echo "[INFO] organization: $ORGANIZATION"

  # The listing and the filtering are separate on purpose. Folding them into
  # one pipeline makes an auth failure and a genuinely empty organization
  # print the same line, which is the failure this whole script is meant not
  # to have: a credential problem that reads as "nothing to do".
  if ! RAW=$(gh project list --owner "$ORGANIZATION" --limit "$LIMIT" --closed --format json 2>&1 </dev/null); then
    echo "[ERROR]   could not list project boards for $ORGANIZATION -- treating as a FAILURE, not as zero boards:" >&2
    while IFS= read -r line; do echo "[ERROR]     $line" >&2; done <<< "$RAW"
    FAILED_ORGS="${FAILED_ORGS} ${ORGANIZATION}"
    continue
  fi

  # gh can write to stderr while exiting 0, and `2>&1` above folds that into
  # the JSON. Without this, jq dies mid-run with no [ERROR] and no summary.
  if ! jq -e . >/dev/null 2>&1 <<< "$RAW"; then
    echo "[ERROR]   $ORGANIZATION: board listing was not JSON -- treating as a FAILURE:" >&2
    while IFS= read -r line; do echo "[ERROR]     $line" >&2; done <<< "$RAW"
    FAILED_ORGS="${FAILED_ORGS} ${ORGANIZATION}"
    continue
  fi

  # gh defaults to 30 boards and stops at --limit; totalCount is the real
  # number. Same check the item listing below does, for the same reason.
  ORG_TOTAL=$(jq -r '.totalCount // 0' <<< "$RAW")
  ORG_FETCHED=$(jq -r '(.projects // []) | length' <<< "$RAW")
  if [ "$ORG_TOTAL" -gt "$ORG_FETCHED" ]; then
    echo "[WARN]   $ORGANIZATION has $ORG_TOTAL boards but only $ORG_FETCHED were fetched (--limit $LIMIT) -- NOT fully swept. Re-run with a higher --limit." >&2
    TRUNCATED_ORGS="${TRUNCATED_ORGS} ${ORGANIZATION}"
  fi

  # `--closed` above makes .projects and .totalCount cover the same population;
  # without it an org that had ever closed a board read as permanently truncated.
  BOARDS=$(jq -r '.projects[]? | select(.closed | not)
                  | select((.title | ascii_downcase | contains("roadmap")) | not)
                  | "\(.number)\t\(.title | gsub("\\s+"; " "))"' <<< "$RAW")

  jq -r '.projects[]? | select(.closed | not) | select(.title | ascii_downcase | contains("roadmap")) | "[INFO]   skipping roadmap board \(.number): \(.title)"' <<< "$RAW"
  jq -r '[.projects[]? | select(.closed)] | length | select(. > 0) | "[INFO]   skipping \(.) closed board(s)"' <<< "$RAW"

  # AN EMPTY LISTING IS A FAILURE, NOT AN EMPTY ORGANIZATION: a token without
  # organization-projects read gets HTTP 200 and an empty list. Test the
  # UNFILTERED count -- an org whose only board is a roadmap is healthy.
  if [ "$ORG_FETCHED" -eq 0 ]; then
    echo "[ERROR]   $ORGANIZATION: listed successfully but returned no boards at all -- check the token can read organization projects." >&2
    NO_BOARDS="${NO_BOARDS} ${ORGANIZATION}"
    continue
  fi
  if [ -z "$BOARDS" ]; then
    WHY=$(jq -r 'if ([.projects[]? | select(.closed | not)] | length) == 0
                 then "every board is closed"
                 else "every open board is a roadmap" end' <<< "$RAW")
    echo "[INFO]    $ORGANIZATION: $WHY, nothing to sweep."
    continue
  fi

  while IFS=$'\t' read -r BOARD_NUMBER BOARD_TITLE; do
    [ -n "$BOARD_NUMBER" ] || continue
    echo "[INFO]   board $BOARD_NUMBER: $BOARD_TITLE"

    # Fetch and filter separately, for the same reason the board listing above
    # does: folding them into one pipeline makes an auth or API failure print
    # the same "nothing to do" line as a genuinely empty board, which is the
    # exact failure this script exists not to have.
    if ! RAW_ITEMS=$(gh project item-list "$BOARD_NUMBER" --owner "$ORGANIZATION" --limit "$LIMIT" --format json 2>&1 </dev/null); then
      echo "[ERROR]     could not list items for board $BOARD_NUMBER -- treating as a FAILURE, not as an empty board:" >&2
      while IFS= read -r line; do echo "[ERROR]       $line" >&2; done <<< "$RAW_ITEMS"
      FAILED_BOARDS="${FAILED_BOARDS} ${ORGANIZATION}/${BOARD_NUMBER}"
      continue
    fi

    # gh can write to stderr while exiting 0, and `2>&1` above folds that into
    # the JSON. Without this, jq dies mid-run with no [ERROR] and no summary.
    if ! jq -e . >/dev/null 2>&1 <<< "$RAW_ITEMS"; then
      echo "[ERROR]     board $BOARD_NUMBER: item listing was not JSON -- treating as a FAILURE:" >&2
      while IFS= read -r line; do echo "[ERROR]     $line" >&2; done <<< "$RAW_ITEMS"
      FAILED_BOARDS="${FAILED_BOARDS} ${ORGANIZATION}/${BOARD_NUMBER}"
      continue
    fi

    # gh pages at 100 and stops at --limit, so a board with more items than the
    # limit is silently half-read. totalCount is the board's real size: compare.
    BOARD_TOTAL=$(jq -r '.totalCount // 0' <<< "$RAW_ITEMS")
    BOARD_FETCHED=$(jq -r '(.items // []) | length' <<< "$RAW_ITEMS")
    if [ "$BOARD_TOTAL" -gt "$BOARD_FETCHED" ]; then
      echo "[WARN]     board $BOARD_NUMBER holds $BOARD_TOTAL items but only $BOARD_FETCHED were fetched (--limit $LIMIT) -- NOT fully swept. Re-run with a higher --limit." >&2
      TRUNCATED_BOARDS="${TRUNCATED_BOARDS} ${ORGANIZATION}/${BOARD_NUMBER}"
    fi

    # `status` is the Status single-select, lowercased by gh. A RENAMED Done
    # option also matches nothing, so the skip below names what it did see.
    ITEMS=$(jq -r --arg org "$ORGANIZATION" '.items[]? | select(.content.type == "Issue") | select((.status // "") == "Done")
                   | select((.content.repository // "" | ascii_downcase) | startswith(($org | ascii_downcase) + "/"))
                   | "\(.content.repository)\t\(.content.number)"' <<< "$RAW_ITEMS")

    jq -r --arg org "$ORGANIZATION" '.items[]? | select(.content.type == "Issue") | select((.status // "") == "Done")
           | select((.content.repository // "") != "")
           | select(((.content.repository | ascii_downcase) | startswith(($org | ascii_downcase) + "/")) | not)
           | "[WARN]     \(.content.repository)#\(.content.number) is outside \($org), leaving it alone -- nothing else will remove its label"' <<< "$RAW_ITEMS"

    # An item with NO repository is an issue we cannot IDENTIFY, not one we
    # know to be foreign -- same uncertainty as a missing `labels` array below.
    # An item with NO resolvable content is redacted: ProjectsV2 returns null
    # for an issue the viewer cannot read. Counted here rather than falling
    # through every `.content.type == "Issue"` filter and vanishing.
    NO_REPO=$(jq -r '[.items[]? | select((.status // "") == "Done")
                     | select((.content.type // "") == "" or
                              ((.content.type == "Issue") and ((.content.repository // "") == "")))] | length' <<< "$RAW_ITEMS")
    if [ "$NO_REPO" -gt 0 ]; then
      echo "[WARN]     $NO_REPO item(s) in Done cannot be identified (no readable repository) -- leaving them alone" >&2
      UNIDENTIFIED=$((UNIDENTIFIED + NO_REPO))
    fi

    if [ -z "$ITEMS" ]; then
      SEEN=$(jq -r '[.items[]? | select(.content.type == "Issue") | .status // "(none)"] | unique | join(", ")' <<< "$RAW_ITEMS")
      if [ "$NO_REPO" -gt 0 ]; then
        echo "[INFO]     no IDENTIFIABLE issues in Done, skipping. Issue status values seen: ${SEEN:-(none readable)}"
      else
        echo "[INFO]     no issues in Done, skipping. Issue status values seen: ${SEEN:-(no issues on board)}"
      fi
      continue
    fi

    while IFS=$'\t' read -r REPO NUMBER; do
      [ -n "$NUMBER" ] || continue
      SCANNED=$((SCANNED + 1))

      # Fetch, then filter with `jq --arg`. `gh --jq` takes no argument flag,
      # so the label could only be interpolated into the program text -- where
      # a quote or backslash breaks the filter, and a broken filter is
      # indistinguishable from an issue that could not be read.
      if LABELS=$(gh issue view "$NUMBER" --repo "$REPO" --json labels 2>&1 </dev/null); then
        # A missing `labels` array means we do not KNOW the labels. Reading
        # that as "no label, nothing to do" would skip the issue and go green.
        HAS=$(jq -r --arg label "$LABEL" \
                'if (.labels | type) == "array"
                 then ([.labels[].name] | index($label) != null)
                 else "error" end' <<< "$LABELS") || HAS=error
      else
        HAS="error"
      fi
      case "$HAS" in
        true) ;;
        false) echo "[INFO]     $REPO#$NUMBER in Done, no $LABEL label, nothing to do"; continue ;;
        *) echo "[WARN]     $REPO#$NUMBER could not be read -- leaving it alone: ${LABELS:-no output from gh}" >&2
           UNREADABLE=$((UNREADABLE + 1)); continue ;;
      esac

      MATCHED=$((MATCHED + 1))
      if [ "$APPLY" -eq 0 ]; then
        echo "[INFO]     WOULD remove $LABEL from $REPO#$NUMBER"
        continue
      fi

      if EDIT_ERR=$(gh issue edit "$NUMBER" --repo "$REPO" --remove-label "$LABEL" 2>&1 >/dev/null </dev/null); then
        echo "[INFO]     removed $LABEL from $REPO#$NUMBER"
        CHANGED=$((CHANGED + 1))
      else
        echo "[WARN]     FAILED to remove $LABEL from $REPO#$NUMBER: ${EDIT_ERR:-no output from gh}" >&2
        EDIT_FAILURES=$((EDIT_FAILURES + 1))
      fi
    done <<< "$ITEMS"
  done <<< "$BOARDS"

  unset GH_TOKEN
done

echo "[INFO] ----------------------------------------------------------------"
echo "[INFO] issues in Done examined: $SCANNED"
echo "[INFO] carrying '$LABEL':       $MATCHED"
if [ "$APPLY" -eq 1 ]; then
  echo "[INFO] labels removed:          $CHANGED"
else
  echo "[INFO] labels removed:          0 (dry run)"
fi
[ "$UNREADABLE" -eq 0 ] || echo "[WARN] issues in Done that could not be read and were left alone: $UNREADABLE" >&2
[ "$UNIDENTIFIED" -eq 0 ] || echo "[WARN] items in Done that could not be identified at all and were left alone: $UNIDENTIFIED" >&2
[ -z "$TRUNCATED_ORGS" ] || echo "[WARN] organizations with more boards than --limit and therefore only partly swept:${TRUNCATED_ORGS}" >&2
[ -z "$TRUNCATED_BOARDS" ] || echo "[WARN] boards larger than --limit and therefore only partly swept:${TRUNCATED_BOARDS}" >&2

# The job log ages out; the run page does not.
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "#### ${ORGANIZATIONS[*]}"
    echo ""
    echo "| metric | value |"
    echo "| --- | --- |"
    echo "| issues in Done examined | $SCANNED |"
    echo "| carrying \`$LABEL\` | $MATCHED |"
    echo "| labels removed | $([ "$APPLY" -eq 1 ] && echo "$CHANGED" || echo "0 (dry run)") |"
    echo "| could not be read | $UNREADABLE |"
    echo "| could not be identified | $UNIDENTIFIED |"
    echo "| removals that failed | $EDIT_FAILURES |"
    echo "| organizations skipped |${SKIPPED_ORGS:- none} |"
    echo "| organizations that failed |${FAILED_ORGS:- none} |"
    echo "| boards that failed |${FAILED_BOARDS:- none} |"
    TRUNCATED_ALL="${TRUNCATED_ORGS}${TRUNCATED_BOARDS}"
    echo "| only partly swept (raise --limit) |${TRUNCATED_ALL:- none} |"
  } >> "$GITHUB_STEP_SUMMARY"
fi

RC=0
# ANY skipped organization fails the run, not only all of them. Failing just
# on all-skipped meant one org with a working token masked every sibling whose
# credential had died -- a green run that swept a fraction of what was asked.
if [ -n "$SKIPPED_ORGS" ]; then
  echo "[ERROR] organizations skipped for want of a token:${SKIPPED_ORGS}" >&2
  RC=1
fi
if [ "$UNREADABLE" -ne 0 ]; then
  echo "[ERROR] $UNREADABLE issue(s) in Done could not be read, so the sweep is incomplete" >&2
  RC=1
fi
if [ "$UNIDENTIFIED" -ne 0 ]; then
  echo "[ERROR] $UNIDENTIFIED item(s) in Done could not be identified, so the sweep is incomplete" >&2
  RC=1
fi
if [ -n "$NO_BOARDS" ]; then
  echo "[ERROR] organizations that returned zero boards:${NO_BOARDS}" >&2
  RC=1
fi
if [ -n "$FAILED_ORGS" ]; then
  echo "[ERROR] organizations whose boards could not be listed:${FAILED_ORGS}" >&2
  RC=1
fi
if [ -n "$FAILED_BOARDS" ]; then
  echo "[ERROR] boards whose items could not be listed:${FAILED_BOARDS}" >&2
  RC=1
fi
# A token that can read boards but not write issues fails every single removal.
# Without this the job stays green forever while changing nothing, which is the
# one outcome a daily unattended sweep must never have.
if [ "$EDIT_FAILURES" -gt 0 ]; then
  echo "[ERROR] label removals that FAILED: $EDIT_FAILURES (see the per-issue reason above: a missing issues:write, or an archived repository)" >&2
  RC=1
fi
exit "$RC"
