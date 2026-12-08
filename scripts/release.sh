#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
  echo "Usage: $0 <version> [--dry-run] [--prerelease] [--notes-file <path>]" >&2
  echo "Example: $0 0.2.2" >&2
  exit 1
}

VERSION=""
DRY_RUN=0
PRERELEASE=0
NOTES_FILE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --prerelease) PRERELEASE=1; shift ;;
    --notes-file)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "Error: --notes-file requires a path argument." >&2
        usage
      fi
      NOTES_FILE="$2"
      shift 2
      ;;
    --notes-file=*)
      NOTES_FILE="${1#--notes-file=}"
      if [ -z "$NOTES_FILE" ]; then
        echo "Error: --notes-file requires a path argument." >&2
        usage
      fi
      shift
      ;;
    -h|--help) usage ;;
    -*) echo "Unknown option: $1" >&2; usage ;;
    *)
      if [ -n "$VERSION" ]; then usage; fi
      VERSION="${1#v}"
      shift
      ;;
  esac
done

[ -n "$VERSION" ] || usage
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.-]+)?$ ]]; then
  echo "Error: invalid version '$VERSION' (expected semver like 0.2.2)" >&2
  exit 1
fi
if [ -n "$NOTES_FILE" ] && [ ! -f "$NOTES_FILE" ]; then
  echo "Error: notes file not found: $NOTES_FILE" >&2
  exit 1
fi

TAG="v$VERSION"
BUILD_NUM=$(git rev-list --count HEAD)
START_TIME=$(date +%s)

if [ "$DRY_RUN" = 0 ]; then
  if ! git diff --quiet || ! git diff --cached --quiet; then
    echo "Error: working tree has uncommitted changes. Commit or stash them first." >&2
    exit 1
  fi
  if git rev-parse "$TAG" >/dev/null 2>&1; then
    echo "Error: tag $TAG already exists." >&2
    exit 1
  fi
  if ! command -v gh >/dev/null 2>&1; then
    echo "Error: GitHub CLI (gh) is not installed." >&2
    exit 1
  fi
  gh auth status >/dev/null 2>&1 || { echo "Error: gh is not authenticated (run: gh auth login)." >&2; exit 1; }
fi

IDENTITY="${GLIDE_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  # Omit -v: the self-signed "Glide Release" cert is intentionally untrusted in Keychain (CSSMERR_TP_NOT_TRUSTED).
  IDENTITY=$(security find-identity -p codesigning 2>/dev/null | awk '/"Glide Release"/ {print $2; exit}')
fi
if [ -z "$IDENTITY" ]; then
  cat >&2 <<'EOF'
Error: "Glide Release" code-signing certificate not found in Keychain.
Import your release .p12 once with:
  security import /path/to/glide-release.p12 -T /usr/bin/codesign
(Or pass GLIDE_SIGN_IDENTITY=<sha1> to override.)
EOF
  exit 1
fi

UPDATE_KEY="${GLIDE_UPDATE_KEY:-}"
KEY_FILE="${GLIDE_UPDATE_KEY_FILE:-$HOME/.config/glide/update.key}"
if [ -z "$UPDATE_KEY" ] && [ -f "$KEY_FILE" ]; then
  UPDATE_KEY=$(tr -d '[:space:]' < "$KEY_FILE")
fi
if [ -z "$UPDATE_KEY" ]; then
  cat >&2 <<EOF
Error: update signing key not found.
Save your base64 Ed25519 private key once with:
  mkdir -p "$(dirname "$KEY_FILE")" && chmod 700 "$(dirname "$KEY_FILE")"
  pbpaste > "$KEY_FILE" && chmod 600 "$KEY_FILE"
(Or pass GLIDE_UPDATE_KEY=<base64>.)
EOF
  exit 1
fi

echo "==> Building Glide $VERSION (build $BUILD_NUM, arm64)..."
GLIDE_VERSION="$VERSION" \
GLIDE_BUILD="$BUILD_NUM" \
GLIDE_SIGN_IDENTITY="$IDENTITY" \
  ./build.sh

echo "==> Verifying signature and running tests..."
codesign --verify --strict build/Glide.app
build/Glide.app/Contents/MacOS/Glide --geotest
build/Glide.app/Contents/MacOS/Glide --sectest
build/Glide.app/Contents/MacOS/Glide --reltest-input
build/Glide.app/Contents/MacOS/Glide --reltest-session
build/Glide.app/Contents/MacOS/Glide --uitest

echo "==> Packaging and signing Glide.zip..."
rm -f build/Glide.zip build/Glide.zip.sig
ditto -c -k --keepParent build/Glide.app build/Glide.zip
GLIDE_UPDATE_KEY="$UPDATE_KEY" swift scripts/updatekey.swift sign build/Glide.zip > build/Glide.zip.sig
PUB=$(grep -o 'publicKey = "[^"]*"' Sources/Glide/Updater.swift | cut -d'"' -f2)
swift scripts/updatekey.swift verify "$PUB" build/Glide.zip build/Glide.zip.sig

if [ "$DRY_RUN" = 1 ]; then
  ELAPSED=$(( $(date +%s) - START_TIME ))
  echo "==> Dry run complete in ${ELAPSED}s: build/Glide.zip + build/Glide.zip.sig ready."
  exit 0
fi

echo "==> Tagging $TAG and publishing GitHub release..."
git tag "$TAG"
git push origin HEAD "$TAG"
GH_ARGS=(
  "$TAG"
  build/Glide.zip
  build/Glide.zip.sig
  --title "Glide $TAG"
)
if [ "$PRERELEASE" = 1 ]; then
  GH_ARGS+=(--prerelease)
fi
if [ -n "$NOTES_FILE" ]; then
  GH_ARGS+=(--notes-file "$NOTES_FILE")
else
  GH_ARGS+=(--generate-notes)
fi

gh release create "${GH_ARGS[@]}"

ELAPSED=$(( $(date +%s) - START_TIME ))
echo "==> Published Glide $TAG in ${ELAPSED}s."
