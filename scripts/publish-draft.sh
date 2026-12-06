#!/bin/bash
# Publishes curated source only when explicitly run by the repository owner.
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="${REPO:-bnnastudio/banana-cloud}"
VERSION="$(cat "$TASK_ROOT/VERSION")"
TAG="v$VERSION"
ASSETS="${ASSETS:-$TASK_ROOT/build/releases/$TAG}"
if [[ ! -d "$TASK_ROOT/.git" || ! -f "$TASK_ROOT/.banana-cloud-export" ]]; then
    printf 'Run this helper only in the curated publication checkout, after making its first commit.\n' >&2
    exit 1
fi
if [[ -n "$(git -C "$TASK_ROOT" status --porcelain)" ]]; then
    printf 'Commit the reviewed publication files first.\n' >&2
    exit 1
fi
command -v gh >/dev/null || { printf 'Install GitHub CLI from cli.github.com first.\n' >&2; exit 1; }
gh auth status
if [[ ! -f "$ASSETS/SHA256SUMS" || ! -f "$ASSETS/release.json" ]]; then
    printf 'Prepare and review the versioned assets first.\n' >&2
    exit 1
fi
(cd "$ASSETS" && shasum -a 256 -c SHA256SUMS)
BUILD="$(python3 -c 'import json,sys; print(int(json.load(open(sys.argv[1]))["ios_build"]))' "$ASSETS/release.json")"
release_files=(
    "$ASSETS/BananaCloud-v$VERSION-build$BUILD-unsigned.ipa"
    "$ASSETS/banana-cloud-source-v$VERSION.zip"
    "$ASSETS/banana-cloud-backend-v$VERSION.tar.gz"
    "$ASSETS/release.json" "$ASSETS/SHA256SUMS"
)
for asset in "${release_files[@]}"; do
    [[ -f "$asset" ]] || { printf 'A required release asset is missing.\n' >&2; exit 1; }
done
if ! gh repo view "$REPO" >/dev/null 2>&1; then
    gh repo create "$REPO" --public --description 'Native iOS photos, family library and files on your own server'
fi
if [[ "$(gh repo view "$REPO" --json visibility --jq .visibility)" != "PUBLIC" ]]; then
    printf 'The target repository is not public; review its settings before continuing.\n' >&2
    exit 1
fi
if ! git -C "$TASK_ROOT" remote get-url origin >/dev/null 2>&1; then
    git -C "$TASK_ROOT" remote add origin "https://github.com/$REPO.git"
fi
ORIGIN="$(git -C "$TASK_ROOT" remote get-url origin)"
if [[ "$ORIGIN" != "https://github.com/$REPO.git" && "$ORIGIN" != "git@github.com:$REPO.git" ]]; then
    printf 'Origin does not match the requested repository.\n' >&2
    exit 1
fi
# Source is public. Releases created here remain drafts; no force pushes.
git -C "$TASK_ROOT" push -u origin HEAD:main
if ! git -C "$TASK_ROOT" rev-parse "$TAG" >/dev/null 2>&1; then
    git -C "$TASK_ROOT" tag -a "$TAG" -m "Banana Cloud $VERSION"
fi
if [[ "$(git -C "$TASK_ROOT" rev-parse HEAD)" != "$(git -C "$TASK_ROOT" rev-parse "$TAG^{commit}")" ]]; then
    printf 'The version tag points to another commit. Use a new version instead of replacing it.\n' >&2
    exit 1
fi
git -C "$TASK_ROOT" push origin "$TAG"
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    [[ "$(gh release view "$TAG" --repo "$REPO" --json isDraft --jq .isDraft)" == true ]] || { printf 'Refusing to change an already-published release.\n' >&2; exit 1; }
    gh release upload "$TAG" "${release_files[@]}" --repo "$REPO" --clobber
else
    gh release create "$TAG" "${release_files[@]}" --repo "$REPO" --draft --verify-tag \
      --title "Banana Cloud $VERSION" --notes-file "$TASK_ROOT/releases/$TAG.md"
fi
printf 'Source is public. The release remains a draft. No collaborators were added.\n'
