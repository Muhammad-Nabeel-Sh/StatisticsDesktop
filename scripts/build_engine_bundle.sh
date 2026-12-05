#!/usr/bin/env bash
# Stage the Python engine for a macOS or Linux installer and (optionally) build it.
# The Windows counterpart is scripts/build_engine_bundle.ps1; both stage the same
# layout under desktop/src-tauri/bundle-resources/:
#
#   python/<platform>/   a relocatable CPython from python-build-standalone,
#                        with engine/requirements.txt installed into it
#   engine/              the engine sources and data (no .venv, tests, R
#                        runtime, caches or local DuckDB files)
#
# desktop/src-tauri/tauri.bundle.conf.json maps these, and the generated
# tauri.r-resources.conf.json maps engine/r/<platform>, into the app's resource directory, where the Tauri shell finds them
# (lib.rs::engine_layout). The bundled R runtime must already exist and be
# relocatable (scripts/build_r_bundle.sh).
#
# Usage:
#   scripts/build_engine_bundle.sh --python-url <install_only .tar.gz URL> \
#       --python-sha256 <hash> [--platform macos-arm64] [--skip-installer]
set -euo pipefail

PY_URL=""
PY_SHA=""
PLATFORM=""
SKIP_INSTALLER=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --python-url) PY_URL="$2"; shift 2 ;;
    --python-sha256) PY_SHA="$2"; shift 2 ;;
    --platform) PLATFORM="$2"; shift 2 ;;
    --skip-installer) SKIP_INSTALLER=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$PY_URL" && -n "$PY_SHA" ]] || { echo "--python-url and --python-sha256 are required" >&2; exit 2; }
if [[ -z "$PLATFORM" ]]; then
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) PLATFORM="macos-arm64" ;;
    Darwin-*) PLATFORM="macos-x64" ;;
    *) PLATFORM="linux-x64" ;;
  esac
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENGINE_SRC="$REPO_ROOT/engine"
TAURI_DIR="$REPO_ROOT/desktop/src-tauri"
STAGE="$TAURI_DIR/bundle-resources"
PY_TARGET="$STAGE/python/$PLATFORM"
ENGINE_TARGET="$STAGE/engine"

[[ -x "$ENGINE_SRC/r/$PLATFORM/bin/Rscript" ]] || {
  echo "Bundled R runtime missing: engine/r/$PLATFORM (run scripts/build_r_bundle.sh first)" >&2; exit 1; }
# Tauri's resource copy skips symbolic links without a warning.
if [[ -n "$(find "$ENGINE_SRC/r/$PLATFORM" -type l -print -quit)" ]]; then
  echo "engine/r/$PLATFORM contains symbolic links; rebuild it with scripts/build_r_bundle.sh:" >&2
  find "$ENGINE_SRC/r/$PLATFORM" -type l | head -10 >&2
  exit 1
fi

echo "==> Cleaning $STAGE"
rm -rf "$STAGE"
mkdir -p "$PY_TARGET" "$ENGINE_TARGET"

# ── 1. Relocatable CPython ──────────────────────────────────────────────────
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
ARCHIVE="$TMP/python.tar.gz"
echo "==> Downloading $PY_URL"
curl -fsSL --retry 3 -o "$ARCHIVE" "$PY_URL"
if command -v sha256sum >/dev/null; then ACTUAL="$(sha256sum "$ARCHIVE" | cut -d' ' -f1)"
else ACTUAL="$(shasum -a 256 "$ARCHIVE" | cut -d' ' -f1)"; fi
if [[ "$ACTUAL" != "$(echo "$PY_SHA" | tr 'A-F' 'a-f' | tr -d '[:space:]')" ]]; then
  echo "SHA-256 mismatch for $PY_URL (expected $PY_SHA, got $ACTUAL)" >&2; exit 1
fi
tar -xzf "$ARCHIVE" -C "$TMP"
# install_only archives unpack to a single python/ folder.
cp -R "$TMP/python/." "$PY_TARGET/"

PY="$PY_TARGET/bin/python3"
echo "==> Installing engine requirements into $PY"
"$PY" -m pip install --no-cache-dir --no-warn-script-location \
  -r "$ENGINE_SRC/requirements.txt" -c "$ENGINE_SRC/requirements.lock"

# ── 2. Engine sources ───────────────────────────────────────────────────────
echo "==> Staging engine sources"
rsync -a \
  --exclude '/.venv/' --exclude '/r/*/' --exclude 'tests_auto/' \
  --exclude '__pycache__/' --exclude '.pytest_cache/' \
  --exclude '*.pyc' --exclude '*.duckdb' --exclude '*.duckdb.wal' --exclude '*.log' \
  "$ENGINE_SRC/" "$ENGINE_TARGET/"
# Files the engine reads from the repository's shared/ folder at run time
# (summary_input.py looks in engine/shared/ first).
mkdir -p "$ENGINE_TARGET/shared"
cp "$REPO_ROOT/shared/summary_tests.json" "$ENGINE_TARGET/shared/"

# Record the source revision: an installed app has no git checkout to ask.
SHA="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
[[ -z "$(git -C "$REPO_ROOT" status --porcelain)" ]] || SHA="$SHA-dirty"
printf '{\n  "git_sha": "%s"\n}\n' "$SHA" > "$ENGINE_TARGET/build_info.json"

# ── 3. Smoke tests: the staged interpreter imports the engine, and the bundled
#      R starts from where it is (no reference to the folder it was built in) ──
echo "==> Smoke test"
( cd "$ENGINE_TARGET" && "$PY" -I -c "import sys; sys.path.insert(0, '.'); import main, analyzer; n = len(analyzer.list_tests()); print('engine OK:', n, 'analyses listed')" )
RHOME="$ENGINE_SRC/r/$PLATFORM" R_HOME="$ENGINE_SRC/r/$PLATFORM" \
  R_LIBS="$ENGINE_SRC/r/$PLATFORM/library" R_LIBS_USER="$ENGINE_SRC/r/$PLATFORM/library" \
  "$ENGINE_SRC/r/$PLATFORM/bin/Rscript" --vanilla -e 'cat("R OK:", R.home(), "\n"); library(jsonlite)
    if (normalizePath(R.home()) != normalizePath(Sys.getenv("RHOME"))) stop("Rscript started the R in ", R.home(), ", not the bundled one")'

# Linux: the .deb must pull in the system libraries R and Python load.
if [[ "$(uname -s)" == Linux ]]; then
  bash "$REPO_ROOT/scripts/linux_deb_depends.sh" "$ENGINE_SRC/r/$PLATFORM" "$PY_TARGET"
fi

# ── 4. Installer ────────────────────────────────────────────────────────────
if [[ "$SKIP_INSTALLER" == 0 ]]; then
  echo "==> Building installer"
  # Only this platform's R goes in: anything else under engine/r (another
  # platform, an old copy kept while rebuilding) would ship too.
  cat > "$TAURI_DIR/tauri.r-resources.conf.json" <<EOF
{
  "bundle": {
    "resources": {
      "../../engine/r/$PLATFORM": "r/$PLATFORM",
      "../../engine/r/licenses": "r/licenses",
      "../../engine/r/manifest.json": "r/manifest.json",
      "../../engine/r/r-lock.json": "r/r-lock.json"
    }
  }
}
EOF
  CONFIGS=(--config src-tauri/tauri.bundle.conf.json --config src-tauri/tauri.r-resources.conf.json)
  # Linux: the generated overlay lists the system libraries R and Python need
  # (scripts/linux_deb_depends.sh).
  [[ -f "$TAURI_DIR/tauri.linux-deps.conf.json" ]] && CONFIGS+=(--config src-tauri/tauri.linux-deps.conf.json)
  ( cd "$REPO_ROOT/desktop" && npm run tauri -- build "${CONFIGS[@]}" )
  # The installer is made from the resources staged next to the release binary:
  # check that R, Python and the engine all reached it.
  REL="$TAURI_DIR/target/release"
  # macOS puts them inside the .app instead.
  if [[ "$(uname -s)" == Darwin ]]; then
    REL="$(ls -d "$TAURI_DIR"/target/release/bundle/macos/*.app | head -1)/Contents/Resources"
  fi
  for need in "r/$PLATFORM/bin/Rscript" "python/$PLATFORM/bin/python3" \
              engine/main.py engine/build_info.json engine/shared/summary_tests.json; do
    [[ -e "$REL/$need" ]] || { echo "installer resources incomplete: $need missing" >&2; exit 1; }
  done
  echo "==> Installer resources verified (R, Python, engine)"
  find "$TAURI_DIR/target/release/bundle" -maxdepth 2 -type f \( -name '*.dmg' -o -name '*.deb' -o -name '*.AppImage' -o -name '*.rpm' \) -print
fi

echo "==> Staged $(du -sh "$STAGE" | cut -f1) in $STAGE"
