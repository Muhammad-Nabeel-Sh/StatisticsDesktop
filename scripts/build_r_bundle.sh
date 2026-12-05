#!/usr/bin/env bash
# Build the bundled R runtime for Mishkah Stats (macOS / Linux).
#
# Copies a local R installation into engine/r/<platform>/ and installs the
# packages from engine/r/manifest.json into its library/ from the dated CRAN
# snapshot in the manifest (scripts/install_r_packages.R). The build fails
# unless the library matches engine/r/r-lock.json exactly; --write-lock
# regenerates the lock instead (after changing the snapshot or package list).
#
# Usage:
#   scripts/build_r_bundle.sh --r-home /Library/Frameworks/R.framework/Resources \
#                             --platform macos-arm64 [--write-lock]
set -euo pipefail

R_HOME_SRC=""
PLATFORM=""
MODE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --r-home) R_HOME_SRC="$2"; shift 2 ;;
    --platform) PLATFORM="$2"; shift 2 ;;
    --write-lock) MODE="write"; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$R_HOME_SRC" ]]; then echo "--r-home is required" >&2; exit 2; fi
if [[ -z "$PLATFORM" ]]; then
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) PLATFORM="macos-arm64" ;;
    Darwin-*) PLATFORM="macos-x64" ;;
    *) PLATFORM="linux-x64" ;;
  esac
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$REPO_ROOT/engine/r/$PLATFORM"
MANIFEST="$REPO_ROOT/engine/r/manifest.json"
LOCK="$REPO_ROOT/engine/r/r-lock.json"
if [[ -z "$MODE" ]]; then
  if [[ -f "$LOCK" ]]; then MODE="check"; else MODE="write"; fi
fi

if [[ -d "$TARGET" ]]; then rm -rf "$TARGET"; fi
mkdir -p "$TARGET"

echo "Copying R runtime -> $TARGET"
# -L: copy what symbolic links point to (macOS's R.framework is full of them),
# because Tauri's resource copy skips links without a warning.
cp -RL "$R_HOME_SRC"/. "$TARGET"/

for d in doc tests html po; do
  [[ -d "$TARGET/$d" ]] && rm -rf "$TARGET/$d"
done

echo "Installing packages from the CRAN snapshot ($MODE lock)..."
"$TARGET/bin/Rscript" --vanilla "$REPO_ROOT/scripts/install_r_packages.R" \
  "$MANIFEST" "$TARGET/library" "$MODE" "$LOCK"

if [[ "$MODE" == "write" ]]; then
  python3 "$REPO_ROOT/scripts/sync_r_manifest.py"
fi

# Installed packages can bring their own symbolic links; Tauri would leave them
# out of the installer. Replace each with a copy of what it points to (a link
# inside a copied folder is copied again, so repeat until none are left).
while links="$(find "$TARGET" -type l)"; [[ -n "$links" ]]; do
  while IFS= read -r l; do
    if [[ -e "$l" ]]; then
      echo "  replacing link with a copy: ${l#$TARGET/} -> $(readlink "$l")"
      cp -RL "$l" "$l.copy" && rm "$l" && mv "$l.copy" "$l"
    else
      echo "  removing broken link: ${l#$TARGET/} -> $(readlink "$l")"
      rm "$l"
    fi
  done <<<"$links"
done

# Make the copy run from inside the app bundle (bin/R, and on macOS the
# libraries' install names); fails if any path to the original is left.
bash "$REPO_ROOT/scripts/relocate_r.sh" "$TARGET" "$R_HOME_SRC"

BUILT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
read -r R_VERSION SNAPSHOT < <(python3 -c "import json,sys;l=json.load(open(sys.argv[1]));print(l['r_version'],l['snapshot'])" "$LOCK")
printf 'built=%s\nplatform=%s\nr=%s\nsnapshot=%s\n' "$BUILT" "$PLATFORM" "$R_VERSION" "$SNAPSHOT" > "$TARGET/VERSION"

echo "Done: $TARGET"
