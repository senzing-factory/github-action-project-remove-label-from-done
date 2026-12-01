# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog], [markdownlint], and this project
adheres to [Semantic Versioning].

## [Unreleased]

-

## [1.0.0] - 2026-12-01

### Added to 1.0.0

- Initial release. Composite action wrapping a sweep that removes a label from
  every issue in a project board's Done column, so the repositories that run it
  share one copy of the script instead of each holding their own.
- One organization per invocation, with its token supplied as an input: an App
  installation token is scoped to a single organization, so a shared action
  cannot hold a list of them.
- Every silent-success path exits non-zero: a missing token, an organization or
  board whose listing failed, an organization that returns zero boards, an
  unreadable issue, an item in Done that could not be identified at all, and
  any failed label removal.
- Test suite driving the sweep against a stubbed `gh`, plus a CI job that
  exercises the composite action itself to cover the `GH_TOKEN_<ORG>` name
  derived from the `org` input.

[Keep a Changelog]: https://keepachangelog.com/en/1.0.0/
[markdownlint]: https://github.com/DavidAnson/markdownlint
[Semantic Versioning]: https://semver.org/spec/v2.0.0.html
