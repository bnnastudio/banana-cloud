# Versions and GitHub releases

Target repository: **bnnastudio/banana-cloud**, public. No open-source license has been selected. Source publication and release publication are separate: source can be public while a release and its assets remain a draft visible only to authorised maintainers.

## Repository ownership

Public readers cannot push to your repository unless you give them write access. They can view/fork copies and propose pull requests. Only invite collaborators if you intend to give them access. Keep repository administration with the owner and enable GitHub account two-factor authentication.

`CODEOWNERS` names `@bnnastudio` for review. It does not itself enforce branch protection. If collaborators are later added, configure branch/ruleset protection to require owner review, prevent force pushes and restrict direct updates. No release script adds collaborators or changes access settings.

See GitHub's [personal repository permissions](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/repository-access-and-collaboration/permission-levels-for-a-personal-account-repository) and [licensing guidance](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/licensing-a-repository).

## Version policy

Use `major.minor.patch` in `VERSION`, the Xcode `MARKETING_VERSION` and backend `__version__`. Increment Xcode `CURRENT_PROJECT_VERSION` for each distributed iOS build. Add `releases/v<version>.md` and update `CHANGELOG.md` before tagging. Tag names are `v<version>`.

Database schema versions are independent. Changing a release number does not require changing the schema. Document migrations and backward compatibility explicitly.

## Prepare a clean public tree

Run from the private working project or a source checkout:

```bash
python3 scripts/check-release.py
python3 scripts/prepare-release.py --export-only
```

This produces `build/github/banana-cloud` from an explicit allowlist. It excludes local `.env`, accounts, SQLite, media, build logs, SSH helpers, installed-server records, signing files and historical instance-specific notes. The public Xcode copy uses `com.example.bananacloud` with no Apple team. The original working project's identity is not changed.

Never initialise or push an entire private installation folder. Review the exported tree before its first commit. The export helper refuses to overwrite a directory containing `.git`. After committing the export, use it as the publication checkout; create later exports elsewhere and review differences before committing updates.

For a public binary, build the exported project and package its IPA from the original working project:

```bash
./build/github/banana-cloud/scripts/build-ios.sh
python3 scripts/prepare-release.py \
  --export-dir build/github/package-source \
  --ipa build/github/banana-cloud/build/CloudPhotos-unsigned.ipa
```

The default export directory must not already be a Git repository; use a different `--export-dir` when necessary. In a normal clean public checkout, `./scripts/build-ios.sh` followed by `python3 scripts/prepare-release.py` works directly.

Outputs under `build/releases/v<version>`:

| Asset | Purpose |
| --- | --- |
| `BananaCloud-v<version>-build<number>-unsigned.ipa` | Device app requiring Apple re-signing |
| `banana-cloud-source-v<version>.zip` | Curated source and documentation |
| `banana-cloud-backend-v<version>.tar.gz` | Deployable backend/configuration/docs |
| `release.json` | Versions, schema, signing and verification state |
| `SHA256SUMS` | SHA-256 for the other four assets |

Public packaging refuses signed profiles and rejects a private installation's bundle identifier. Keep a separately built private update IPA with its existing identity. Binary signatures are not included; checksums verify consistency, not publisher identity. Dependencies resolve from bounded version ranges, so rebuilding later can produce different bytes even for the same source tag.

## First public source and draft release

Install [GitHub CLI](https://cli.github.com/) from its official source and sign in privately with `gh auth login`. Do not paste credentials into chat or put them in the project.

Inside the reviewed curated tree, initialise Git, use your GitHub privacy/noreply commit email if desired, and commit:

```bash
git init -b main
git config user.name YOUR_GITHUB_NAME
git config user.email YOUR_GITHUB_NOREPLY_ADDRESS
git add .
git diff --cached --stat
git commit -m 'Prepare Banana Cloud 1.10.0'
```

From that curated checkout, supply the already-reviewed asset directory:

```bash
ASSETS=/absolute/path/to/build/releases/v1.10.0 ./scripts/publish-draft.sh
```

This creates the public repository if missing, pushes source and the version tag without force-pushing, and uploads a **draft** release. It refuses to modify a published release or a non-public existing repository. The helper is an explicit publishing action: do not run it before reviewing the source and assets.

For a future release, update versions/notes in the public checkout, build/package, review, commit, tag and push. The tag workflow can also create the draft automatically. Manual workflow dispatch accepts an existing version tag. Both paths always request `--draft`; there is no automatic publish step.

## Workflows and remaining checks

The compile workflow has read-only repository permission. It checks Python syntax/version consistency, compiles the unsigned app and retains packages for review. Pull requests cannot run a privileged release job. Release write permission exists only in the tag/manual draft job; actions use fixed upstream revisions.

Application tests are intentionally deferred. Existing shared-album regression checks are included as source, but are not run by these workflows. Before publishing, the owner should review installation/signing, horizontal swipe completion and cancellation, zoom, video playback/dismissal, account isolation, uploads/background recovery, quotas and deletion on disposable data or a safely backed-up setup. Record actual results in the notes; do not describe compilation as functional verification.

The owner publishes a reviewed draft manually through GitHub Releases. No app-store submission or license choice is implied by publishing a release.

The workflows use the standard `macos-26-intel` image with Xcode 26.5. Earlier 1.10.0 runs could not acquire an ARM runner; the next draft uses the Intel pool. No larger paid runner is requested.

Version [1.10.1](https://github.com/bnnastudio/banana-cloud/releases/tag/v1.10.1) is publicly published with unsigned downloads. Drafts remain the default for future automated releases; publication is an explicit owner action. Use `--release-state published` when packaging metadata for an owner-approved publication. That option does not upload or publish anything by itself.
