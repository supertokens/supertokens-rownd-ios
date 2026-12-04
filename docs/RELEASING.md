# Releasing Rownd for iOS

## Setup

Add these GitHub Actions repository secrets:

- `ROWND_HUB_REPOSITORY_TOKEN`: a fine-grained GitHub token with resource owner `supertokens`, restricted to `supertokens-rownd-hub`, with read-only Contents permission. GitHub grants read-only Metadata permission automatically.

The Hub token may instead be an organization Actions secret restricted to this repository. The built-in `GITHUB_TOKEN` handles SDK checkout and release operations, but it cannot read another private repository.

## Release

Every push to `main` starts `.github/workflows/release.yml`. The workflow runs package, unit, and full E2E tests before releasing. Conventional commits determine whether a release is needed and whether the next version is a major, minor, or patch release.

E2E checks build and run `supertokens-rownd-hub` locally from pinned commit `2146e7ad6f67473d7d5aadab2f94cc5373c5ff0b`. Update that revision only after validating the normal and Safari handoff E2E suites against the replacement commit.

The workflow can also be started manually from the Actions tab on `main`. Enable **Skip E2E tests for this release** to run the package and unit tests but bypass E2E tests. Manual releases from other branches are not allowed.

The workflow bumps `VERSION` and `Sources/Rownd/framework/Version.swift`, then creates a release commit, a `vX.Y.Z` tag for Swift Package Manager, and a GitHub release.

Before releasing, the workflow verifies that `VERSION` matches the latest tag and that the tag belongs to the `main` branch history. This prevents stale branches from recreating an existing version.

The existing `v0.1.9` and `v0.1.10` release commits must be merged into `main` before enabling the workflow. Do not recreate or move those published tags.

## Verify

After release, confirm the GitHub release exists for the expected tag.

If the tag was pushed but the GitHub release failed, inspect the logs and fix the underlying issue. Run **Release** from the Actions tab on `main` and set `recover_tag` to the existing `vX.Y.Z` tag. Recovery skips tests and version bumps, verifies the tag is in `main` history and matches its `VERSION`, and uses the tagged changelog for the release notes. If the GitHub release already exists, recovery leaves it unchanged. Do not recreate or move an existing release tag.
