#!/bin/sh
# One-command GitHub Release for Awake (wraps scripts/package.sh).
#
# Automates the manual steps in docs/DISTRIBUTION.md:
#   1. verify the working tree is clean and HEAD matches the release branch (main for stable, develop for beta)
#   2. build the ZIP/DMG and the Sparkle appcast via scripts/package.sh
#   3. create and push the annotated tag v<version>
#   4. create a draft GitHub Release with the artifacts attached
#
# The release stays a draft on purpose: SUFeedURL resolves through
# releases/latest, so users see nothing until the draft is published with
# --publish, which also requests regeneration of the stable and beta feeds.
# Beta releases remain outside releases/latest.
#
# Usage:
#   scripts/release.sh <version>              build, tag, and draft a release
#   scripts/release.sh --publish <version>    publish the existing draft release
#   scripts/release.sh --skip-build <version> reuse dist/ artifacts as-is
#   scripts/release.sh --dry-run <version>    print the plan without changing anything
#
# Versions: X.Y.Z for stable releases, X.Y.Z-beta.N for prereleases (N: 1–255).
# Beta releases are never marked as latest; opt-in users get the beta feed.
set -eu

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$PROJECT_DIR/dist"

MODE="create"
SKIP_BUILD=0
DRY_RUN=0
VERSION=""

usage() {
    cat <<'EOF'
Usage:
  scripts/release.sh <version>              build, tag, and draft a release
  scripts/release.sh --publish <version>    publish the existing draft release
  scripts/release.sh --skip-build <version> reuse dist/ artifacts as-is
  scripts/release.sh --dry-run <version>    print the plan without changing anything

Versions: X.Y.Z for stable releases, X.Y.Z-beta.N for prereleases (N: 1–255).
Examples:
  scripts/release.sh 0.6.0-beta.1
  scripts/release.sh --publish 0.6.0-beta.1
EOF
}

die() {
    echo "error: $*" >&2
    exit 1
}

run() {
    if [ "$DRY_RUN" = 1 ]; then
        echo "[dry-run] $*"
    else
        "$@"
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --publish)    MODE="publish" ;;
        --skip-build) SKIP_BUILD=1 ;;
        --dry-run)    DRY_RUN=1 ;;
        -h|--help)    usage; exit 0 ;;
        -*)           usage >&2; die "unknown option: $1" ;;
        *)            VERSION="$1" ;;
    esac
    shift
done

[ -n "$VERSION" ] || { usage >&2; exit 1; }
. "$PROJECT_DIR/scripts/release-version.sh"

RELEASE_BRANCH="main"
if [ "$IS_PRERELEASE" = true ]; then RELEASE_BRANCH="develop"; fi

TAG="v$VERSION"
NOTES="$DIST_DIR/release-notes-$TAG.md"
ZIP="$DIST_DIR/Awake-$VERSION.zip"
APPCAST="$DIST_DIR/appcast.xml"
DMG="$DIST_DIR/Awake-$VERSION.dmg"
SHA="$DIST_DIR/Awake-$VERSION.sha256"

cd "$PROJECT_DIR"

if [ "$DRY_RUN" = 1 ]; then
    # Even a read-only git status may otherwise refresh the index on disk.
    export GIT_OPTIONAL_LOCKS=0
fi

# --- Tooling / repository ----------------------------------------------------
command -v gh >/dev/null 2>&1 || die "GitHub CLI (gh) is not installed: https://cli.github.com"
gh auth status >/dev/null 2>&1 || die "gh is not authenticated; run 'gh auth login' once."
git remote get-url origin >/dev/null 2>&1 || die "no \"origin\" remote is configured."

REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner)" \
    || die "could not determine the GitHub repository for this checkout."

# GitHub's "release by tag" API does not return draft releases, so drafts are
# looked up through the releases list instead.
release_id_for_tag() {
    gh api "repos/$REPO/releases?per_page=100" --paginate \
        --jq ".[] | select(.tag_name == \"$TAG\") | .id" 2>/dev/null \
        | head -n 1
}

release_exists() {
    [ -n "$(release_id_for_tag)" ]
}

release_is_draft() {
    release_id="$(release_id_for_tag)"
    [ -n "$release_id" ] \
        && [ "$(gh api "repos/$REPO/releases/$release_id" --jq '.draft' 2>/dev/null)" = "true" ]
}

check_appcast() {
    candidate="$1"
    shift
    python3 "$PROJECT_DIR/scripts/generate-update-feeds.py" \
        --repository "$REPO" --tag "$TAG" --check-appcast "$candidate" "$@"
}

# --- Publish mode ------------------------------------------------------------
if [ "$MODE" = "publish" ]; then
    release_exists || die "no GitHub Release for $TAG; run scripts/release.sh $VERSION first."
    release_is_draft || die "$TAG is already published."

    release_id="$(release_id_for_tag)"
    # Publishing an appcast for another version would make the feed
    # regeneration fail after the release is already public.
    CHECK_DIR="$(mktemp -d)"
    trap 'rm -rf "$CHECK_DIR"' EXIT
    gh api "repos/$REPO/releases/$release_id" > "$CHECK_DIR/draft.json" \
        || die "could not read the assets attached to draft $TAG."
    gh release download "$TAG" --repo "$REPO" --pattern appcast.xml --dir "$CHECK_DIR" \
        || die "could not download appcast.xml from draft $TAG."
    check_appcast "$CHECK_DIR/appcast.xml" --release-json "$CHECK_DIR/draft.json" \
        || die "the appcast.xml attached to draft $TAG has no signed $VERSION update; re-run scripts/release.sh $VERSION."

    if [ "$IS_PRERELEASE" = true ]; then
        run gh release edit "$TAG" --draft=false --prerelease=true --latest=false
    else
        run gh release edit "$TAG" --draft=false --prerelease=false --latest
    fi
    # Explicit dispatch also works when publishing with GITHUB_TOKEN, whose
    # release events do not start another workflow.
    if ! run gh workflow run update-feeds.yml --ref main --repo "$REPO"; then
        die "$TAG was published, but feed regeneration could not be requested. Retry: gh workflow run update-feeds.yml --ref main --repo $REPO"
    fi
    if [ "$DRY_RUN" = 1 ]; then
        echo "Dry run finished; nothing was changed."
    else
        echo "Published $TAG: https://github.com/$REPO/releases/tag/$TAG"
    fi
    exit 0
fi

# --- Preconditions (create mode) --------------------------------------------
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    die "the working tree has uncommitted changes; commit them first."
fi

run git fetch origin --quiet --tags
if [ "$(git rev-parse HEAD)" != "$(git rev-parse "origin/$RELEASE_BRANCH")" ]; then
    die "HEAD is not origin/$RELEASE_BRANCH; pull or merge first so the tag lands on the released commit."
fi

TAG_TARGET="$(git rev-parse -q --verify "refs/tags/$TAG^{commit}" 2>/dev/null || true)"
if [ -n "$TAG_TARGET" ] && [ "$TAG_TARGET" != "$(git rev-parse HEAD)" ]; then
    die "tag $TAG exists and does not point at HEAD."
fi

draft_id="$(release_id_for_tag)"
if [ -n "$draft_id" ]; then
    release_is_draft || die "$TAG is already published; bump the version instead of reusing it."
    echo "==> Draft release $TAG already exists; its assets will be refreshed."
fi

[ -f "$NOTES" ] || echo "warning: $NOTES not found; the Sparkle update dialog will have no embedded notes." >&2

# --- Build -------------------------------------------------------------------
if [ "$SKIP_BUILD" = 1 ]; then
    echo "==> Skipping scripts/package.sh (--skip-build)."
else
    run scripts/package.sh "$VERSION"
fi

if [ "$DRY_RUN" = 1 ] && [ "$SKIP_BUILD" = 0 ]; then
    # package.sh did not run, so its artifacts cannot be checked yet.
    echo "[dry-run] the build would produce $ZIP and $APPCAST."
else
    for required in "$ZIP" "$APPCAST"; do
        [ -f "$required" ] || die "$required not found; run scripts/package.sh $VERSION first."
    done
    [ -f "$DMG" ] || echo "warning: $DMG not found; the release will have no drag-and-drop DMG." >&2
    [ -f "$SHA" ] || echo "warning: $SHA not found." >&2

    check_appcast "$APPCAST" \
        || die "$APPCAST has no signed $VERSION update; run scripts/package.sh $VERSION again."
fi

# Validate the checksums and preserve the live draft's manually edited body.
# Stage everything before a tag push or an asset overwrite. A dry run never
# writes scratch notes into dist, nor does it need the output of package.sh.
NOTES_FILE="$NOTES"
EDIT_NOTES=0
if [ "$DRY_RUN" = 1 ]; then
    if [ -n "$draft_id" ]; then
        echo "[dry-run] refresh the draft's SHA256 block if needed, preserving its other text."
    elif [ -f "$NOTES" ] && [ -f "$SHA" ]; then
        echo "[dry-run] append SHA256 checksums to a temporary copy of $NOTES."
    fi
else
    STAGE="$(mktemp -d)"
    trap 'rm -rf "$STAGE"' EXIT
    set -- "$ZIP" "$STAGE"
    if [ -n "$draft_id" ]; then
        gh api "repos/$REPO/releases/$draft_id" > "$STAGE/draft.json" \
            || die "could not read the current draft notes for $TAG."
        set -- "$@" --draft-json "$STAGE/draft.json"
    elif [ -f "$NOTES" ]; then
        set -- "$@" --notes "$NOTES"
    fi
    python3 "$PROJECT_DIR/scripts/prepare-release-notes.py" "$@"
    if [ -f "$STAGE/Awake-$VERSION.sha256" ]; then SHA="$STAGE/Awake-$VERSION.sha256"; fi
    if [ -f "$STAGE/notes.md" ]; then
        NOTES_FILE="$STAGE/notes.md"
        EDIT_NOTES=1
    fi
fi

# --- Tag ---------------------------------------------------------------------
if [ -n "$TAG_TARGET" ]; then
    echo "==> Reusing existing tag $TAG."
else
    echo "==> Creating and pushing tag $TAG..."
    run git tag -a "$TAG" -m "Awake $TAG"
    run git push origin "$TAG"
fi

# --- Release -----------------------------------------------------------------
set -- "$TAG" "$ZIP" "$APPCAST"
if [ -f "$DMG" ]; then set -- "$@" "$DMG"; fi
if [ -f "$SHA" ]; then set -- "$@" "$SHA"; fi

if [ -n "$draft_id" ]; then
    echo "==> Uploading assets to the existing draft..."
    run gh release upload "$@" --clobber
    if [ "$EDIT_NOTES" = 1 ]; then
        run gh release edit "$TAG" --notes-file "$NOTES_FILE" \
            || die "assets were uploaded but SHA256 could not be updated. Re-run before publishing."
    fi
else
    echo "==> Creating draft release $TAG..."
    if [ "$IS_PRERELEASE" = true ]; then set -- "$@" --prerelease --latest=false; fi
    if [ -f "$NOTES" ]; then
        run gh release create "$@" --title "Awake $TAG" --notes-file "$NOTES_FILE" --draft --verify-tag
    else
        run gh release create "$@" --title "Awake $TAG" --generate-notes --draft --verify-tag
    fi
fi

echo ""
if [ "$DRY_RUN" = 1 ]; then
    echo "Dry run finished; nothing was changed."
else
    echo "Draft release ready: https://github.com/$REPO/releases/tag/$TAG"
    echo "Check the assets and notes, then publish with:"
    echo "    scripts/release.sh --publish $VERSION"
fi
