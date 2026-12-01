# github-action-project-remove-label-from-done

Composite action that removes a label from every issue sitting in a project
board's Done column.

## Overview

A `triage` label means "this needs a decision". Once the decision is made and
the work is done, nothing takes the label off again, so the triage queue only
ever grows and people stop filtering on it. This action sweeps an
organization's project boards and removes the label from the issues that have
reached Done.

Nothing else about an issue is touched: not its state, not its other labels,
not its column. A wrong label removal is trivially reversible; a wrong close is
not.

Boards whose title contains `roadmap` are skipped. They hold planning items
rather than triaged work, and Done there does not mean the same thing. Closed
boards are skipped too — they are fetched only so that the board count and the
truncation warning cover the same population.

### Why its own repository

Its consumer set is a pair of devops repositories, not the whole fleet, so it
gets its own `github-action-*` repository rather than becoming a composite
inside `build-resources`. A breaking change here must not force a
`build-resources` major bump on every repository that never called it. Where a
shared action lives is decided by version blast radius, not by size.

It is public because a private action cannot be consumed across organizations:
GitHub permits internal action sharing only within one organization or
enterprise.

### Why a sweep rather than an event

ProjectsV2 emits no webhook for a single-select field change that the issue's
own repository can act on, and the move to Done is usually made in the board UI
rather than by closing the issue. A sweep is also self-correcting: a skipped or
failed run is repaired by the next one, because removing an absent label is a
no-op. Truncation is the exception — a board larger than `limit` re-fetches the
same first N items every run, so raise the limit rather than wait it out.

## Usage

One organization per **job**, as a matrix. An App installation token is scoped
to a single organization, so several organizations means several tokens — and
they must not share a job. A composite action that exits non-zero fails its
step, which fails the job and skips every step after it, so one organization's
missing token would leave the rest unswept indefinitely. `fail-fast: false`
plus one leg per organization gives each its own red or green, and lets the
failure notification name which one.

```yaml
name: Remove triage from done

on:
  schedule:
    - cron: "0 19 * * *"
  workflow_dispatch:

# A board update must run to completion; cancelling one leaves the sweep
# half-applied with nobody watching. So there is deliberately no concurrency
# block here.

permissions: {}

jobs:
  remove-triage-from-done:
    permissions: {}
    runs-on: ubuntu-latest
    timeout-minutes: 30

    strategy:
      fail-fast: false
      matrix:
        include:
          - org: example-org
            secret: EXAMPLE_ORG
          - org: example-other
            secret: EXAMPLE_OTHER

    steps:
      - name: Sweep ${{ matrix.org }}
        uses: senzing-factory/github-action-project-remove-label-from-done@v1
        with:
          apply: "true"
          org: ${{ matrix.org }}
          token: ${{ secrets[format('{0}_TOKEN', matrix.secret)] }}
```

This is a composite action rather than a reusable workflow deliberately: a
reusable workflow cannot be a step, so it could not sit inside a matrix leg
beside a failure notification that names the organization.

The calling job needs `permissions: {}`. The action never touches the calling
repository, so the job's `GITHUB_TOKEN` needs no scopes; every write is made
with the `token` input instead.

## Inputs

| Name    | Default   | Description                                               |
| ------- | --------- | --------------------------------------------------------- |
| `org`   | required  | Organization whose project boards are swept               |
| `label` | `triage`  | Label to remove from issues in Done                       |
| `limit` | `1000`    | Items per board and boards per organization               |
| `apply` | `"false"` | Remove labels; anything but `true` or `false` is an error |
| `token` | required  | Token for `org`, read on projects and write on issues     |

`token` must carry **write on issues** as well as read on projects, and must
reach **every repository that can appear on the organization's boards**. A
token that can read boards but not edit issues fails every removal; those are
counted and the run exits non-zero rather than going green having changed
nothing. An App installed on selected repositories will meet an unreadable
issue on every run, which is a permanently red job and not a transient one.

`apply` defaults to `"false"`, so a caller that forgets it gets a report of what
would change and no changes. A value that is neither `true` nor `false` — a
capitalized `"True"`, say — is rejected, because treating it as false would be a
green daily sweep that removes nothing.

The token reaches the sweep through the environment under a name derived from
`org`, never through a command line or a file.

## Exit status

The run exits non-zero on any of these, so an unattended schedule goes red in
the notification channel rather than reporting success:

- an organization named with no token available;
- an organization whose boards could not be listed, or that returned **zero**
  boards — `gh project list` exits 0 with an empty list when the token simply
  cannot read organization projects, so an empty list is indistinguishable from
  a scoping mistake;
- a board whose items could not be listed;
- an issue in Done that could not be read, which leaves the sweep incomplete;
- an item in Done that could not be **identified** at all — ProjectsV2 returns
  no content for an item whose repository the token cannot see, and such an
  item cannot be told from an in-org one this token has lost access to;
- any label removal that failed — which an archived repository also produces,
  so read the per-issue reason rather than assuming a missing `issues: write`.

An issue in a **readable** repository outside the organization being swept is
logged and skipped without failing the run; so are closed and roadmap boards.

A board holding more items than `limit` is reported as truncated and does not
on its own fail the run — `gh` pages the Projects API at 100 per request and
stops at the limit without saying so.

**Two cases cannot be detected and are not claimed to be**, because zero
removals is also the healthy steady state and nothing inside the run can tell
them apart. An empty `label` is rejected, but a label that exists and is simply
the wrong one — a `vars.*` renamed, or a typo — sweeps every board, removes
nothing, and exits 0; `carrying '<label>': 0` is the only tell, so check it
says the label you meant. Likewise a board whose Status option is no longer
spelled `Done`, or that has no Status field at all: the run names the status
values it did see, so read `Issue status values seen:` when a board reports
nothing to do.

## Testing

`tests/run-tests.sh` drives the sweep end to end against a stubbed `gh`, with
no network and no credentials, and asserts on exit codes and on the calls the
stub recorded. It needs only `bash` and `jq`:

```console
tests/run-tests.sh
```

[.github/workflows/project-remove-label-from-done-test.yaml] runs it on every
pull request, alongside a job that goes through the composite action itself so
`action.yaml`'s own wiring is covered: the `apply` mapping, `$GITHUB_ACTION_PATH`
resolution, and the token variable name derived from the `org` input. That
derivation is the part a unit test cannot reach, and getting it wrong gives a
sweep that silently finds no token.

[.github/workflows/project-remove-label-from-done-test.yaml]: .github/workflows/project-remove-label-from-done-test.yaml
