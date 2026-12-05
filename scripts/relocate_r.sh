#!/usr/bin/env bash
# Make a copied R installation run from wherever it is put (macOS and Linux).
#
#   scripts/relocate_r.sh <bundled R home> <original R home> [<original R home> ...]
#
# Called by scripts/build_r_bundle.sh after the packages are installed. An R
# installation knows the folder it was installed in, and an app bundle puts it
# somewhere else, so:
#
# * bin/R (the shell script Rscript starts, via $RHOME/bin/R) works out R_HOME
#   from its own location instead of the build machine's path;
# * on macOS, every library and program that links R's own libraries
#   (/Library/Frameworks/R.framework/.../lib/libR.dylib and friends) is pointed
#   at @rpath, the R program gets an rpath to the bundled lib/ folder, and the
#   changed files are signed again (ad hoc), which Apple silicon requires.
#
# It fails if any reference to the original installation is left, so a bundle
# that would quietly use the build machine's R never ships.
set -euo pipefail

TARGET="$(cd "$1" && pwd -P)"; shift
[[ $# -ge 1 ]] || { echo "usage: relocate_r.sh <bundled R home> <original R home>..." >&2; exit 2; }
ORIGINS=()
for o in "$@"; do
  ORIGINS+=("${o%/}")
  [[ -d "$o" ]] && ORIGINS+=("$(cd "$o" && pwd -P)")
done
# Longest first, so a path is never replaced by the prefix of another. (R homes
# have no spaces; macOS's bash 3.2 has no mapfile.)
ORIGINS=($(printf '%s\n' "${ORIGINS[@]}" | awk '{print length "\t" $0}' | sort -rn -u | cut -f2-))

sed_inplace() { if [[ "$(uname -s)" == Darwin ]]; then sed -i '' "$@"; else sed -i "$@"; fi; }

# ── 1. bin/R finds its own home ─────────────────────────────────────────────
RSCRIPT_SH="$TARGET/bin/R"
[[ -f "$RSCRIPT_SH" ]] || { echo "not an R home: $TARGET (bin/R missing)" >&2; exit 1; }
sed_inplace 's|^R_HOME_DIR=.*|R_HOME_DIR="$(cd "$(dirname "$0")/.." \&\& pwd -P)"|' "$RSCRIPT_SH"
# On Linux, bin/R then checks whether R_HOME_DIR is the folder R was installed
# in and, if so, switches to <prefix>/lib64/R or <prefix>/lib/R when that exists:
# the build machine's R. Turn that check off.
sed_inplace 's|^if test "${R_HOME_DIR}" = .*; then$|if false; then|' "$RSCRIPT_SH"
for o in "${ORIGINS[@]}"; do
  sed_inplace "s|$o|\${R_HOME_DIR}|g" "$RSCRIPT_SH"
done
# The same paths in R's start-up files (R_SHARE_DIR, R_INCLUDE_DIR, ...).
for f in "$TARGET"/etc/Renviron "$TARGET"/etc/ldpaths "$TARGET"/etc/*/Renviron "$TARGET"/etc/*/ldpaths; do
  [[ -f "$f" ]] || continue
  for o in "${ORIGINS[@]}"; do sed_inplace "s|$o|\${R_HOME}|g" "$f"; done
done

# ── 2. macOS: R's own libraries through @rpath ──────────────────────────────
if [[ "$(uname -s)" == Darwin ]]; then
  changed=()
  while IFS= read -r -d '' f; do
    file -b "$f" | grep -q 'Mach-O' || continue
    did=0
    id="$(otool -D "$f" | sed -n 2p)"
    for o in "${ORIGINS[@]}" /Library/Frameworks/R.framework; do
      if [[ -n "$id" && "$id" == "$o"* ]]; then
        install_name_tool -id "@rpath/$(basename "$id")" "$f"; did=1; break
      fi
    done
    while read -r dep; do
      for o in "${ORIGINS[@]}" /Library/Frameworks/R.framework; do
        if [[ "$dep" == "$o"* ]]; then
          base="$(basename "$dep")"
          [[ -f "$TARGET/lib/$base" ]] || { echo "$f needs $dep, which is not in $TARGET/lib" >&2; exit 1; }
          install_name_tool -change "$dep" "@rpath/$base" "$f"; did=1; break
        fi
      done
    done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
    [[ "$did" == 1 ]] && changed+=("$f")
  done < <(find "$TARGET" -type f \( -name '*.dylib' -o -name '*.so' -o -perm -u+x \) -print0)

  # Everything that loads R's libraries runs inside bin/exec/R, so one rpath there
  # covers the packages too; Rscript itself does not link them.
  for exe in "$TARGET/bin/exec/R" "$TARGET"/bin/exec/*; do
    [[ -f "$exe" ]] || continue
    otool -l "$exe" | grep -q '@executable_path/../../lib' || install_name_tool -add_rpath '@executable_path/../../lib' "$exe"
    changed+=("$exe")
  done
  # Libraries in lib/ that load each other.
  for lib in "$TARGET"/lib/*.dylib; do
    otool -l "$lib" | grep -q '@loader_path' || { install_name_tool -add_rpath '@loader_path' "$lib" 2>/dev/null && changed+=("$lib"); } || true
  done

  printf '%s\0' "${changed[@]}" | sort -zu | xargs -0 -n 50 codesign --force --sign - 2>&1 | grep -v 'replacing existing signature' || true
  echo "relocate_r: re-linked and signed ${#changed[@]} files"

  left="$(find "$TARGET" -type f \( -name '*.dylib' -o -name '*.so' -o -perm -u+x \) -exec sh -c \
    'file -b "$1" | grep -q Mach-O && otool -L "$1" | tail -n +2 | grep -q "/Library/Frameworks/R.framework" && echo "$1"' _ {} \; | head -5)"
  [[ -z "$left" ]] || { echo "still linked to /Library/Frameworks/R.framework:" >&2; echo "$left" >&2; exit 1; }
  x11="$(find "$TARGET/library" -name '*.so' -exec sh -c 'otool -L "$1" | grep -q /opt/X11 && echo "$1"' _ {} \; | head -3)"
  [[ -z "$x11" ]] || echo "relocate_r: note: some packages link XQuartz (/opt/X11), which users must install: $x11"
fi

# ── 3. No reference to the build machine's R is left in the start-up scripts ─
for o in "${ORIGINS[@]}"; do
  if grep -l -- "$o" "$RSCRIPT_SH" "$TARGET"/etc/Renviron "$TARGET"/etc/ldpaths 2>/dev/null; then
    echo "relocate_r: $o is still named in the files above" >&2; exit 1
  fi
done
echo "relocate_r: $TARGET is relocatable"
