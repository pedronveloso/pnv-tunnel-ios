# AGENTS.md

PNV Tunnel, an iPhone client for Cisco AnyConnect gateways built on OpenConnect.
`README.md` covers what it does, how to build and test it, and TestFlight.

## Versioning

The app follows [semantic versioning](https://semver.org). Every change a user
can notice, visual or otherwise, bumps `MARKETING_VERSION` in `project.yml`, in
the same pull request:

- MAJOR: something the user relies on is removed or stops being compatible, such
  as profiles that have to be set up again.
- MINOR: a new feature or a noticeable change in behaviour.
- PATCH: a bug fix, including a visible fix that comes with a dependency update.

Refactoring, tests, CI and documentation leave the version alone. A pull request
with several changes takes one bump, the largest that applies.

`MARKETING_VERSION` is `MAJOR.MINOR.PATCH`, and the app and both extensions share
it. The build number is separate: every TestFlight upload needs an unused one,
passed to `scripts/testflight.sh`, so a version bump doesn't set
`CURRENT_PROJECT_VERSION`.
