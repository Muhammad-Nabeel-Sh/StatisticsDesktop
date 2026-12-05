#!/usr/bin/env bash
# List the Debian/Ubuntu packages the bundled R and Python need at run time and
# write them into desktop/src-tauri/tauri.linux-deps.conf.json (bundle.linux.deb.depends),
# an overlay that scripts/build_engine_bundle.sh passes to `tauri build`.
#
#   scripts/linux_deb_depends.sh <dir> [<dir> ...]
#
# Every ELF file in the folders is run through ldd (with R's lib/ on the library
# path, as bin/R sets it); each system library it resolves to is mapped to its
# package with dpkg -S. A library that does not resolve at all fails the build:
# the .deb would install an R or Python that cannot start.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$REPO_ROOT/desktop/src-tauri/tauri.linux-deps.conf.json"
[[ $# -ge 1 ]] || { echo "usage: linux_deb_depends.sh <dir>..." >&2; exit 2; }

LIBPATH=""
for d in "$@"; do
  for l in "$d"/lib "$d"/lib/R/lib; do [[ -d "$l" ]] && LIBPATH="$LIBPATH:$(cd "$l" && pwd)"; done
done
BUNDLED=()
for d in "$@"; do BUNDLED+=("$(cd "$d" && pwd -P)"); done

declare -A LIBS=()
missing=0
while IFS= read -r -d '' f; do
  head -c 4 "$f" 2>/dev/null | grep -q $'\x7fELF' || continue
  while read -r line; do
    if [[ "$line" == *"not found"* ]]; then
      echo "unresolved: $f -> $line" >&2; missing=1; continue
    fi
    path="$(awk '/=>/ {print $3}' <<<"$line")"
    [[ -n "$path" && -e "$path" ]] || continue
    real="$(readlink -f "$path")"
    inside=0
    for b in "${BUNDLED[@]}"; do [[ "$real" == "$b"/* ]] && inside=1; done
    [[ "$inside" == 1 ]] || LIBS["$path"]=1
  # The file's own folder too: a package's libraries can load others shipped
  # beside them (RcppParallel's TBB).
  done < <(LD_LIBRARY_PATH="$(dirname "$f")$LIBPATH" ldd "$f" 2>/dev/null || true)
done < <(find "$@" -type f \( -name '*.so' -o -name '*.so.*' -o -perm -u+x \) -print0)
[[ "$missing" == 0 ]] || { echo "some libraries are missing on this machine; install them and rerun" >&2; exit 1; }

declare -A PKGS=()
for lib in "${!LIBS[@]}"; do
  pkg=""
  # usr-merged systems register files under /usr/lib, ldd may report /lib.
  for cand in "$lib" "$(readlink -f "$lib")" "/usr$lib" "${lib#/usr}"; do
    pkg="$(dpkg -S "$cand" 2>/dev/null | head -1 | cut -d: -f1)" && [[ -n "$pkg" ]] && break
  done
  if [[ -z "$pkg" ]]; then echo "no package owns $lib" >&2; exit 1; fi
  PKGS["$pkg"]=1
done

sorted="$(printf '%s\n' "${!PKGS[@]}" | sort)"
json="$(printf '%s\n' "$sorted" | sed 's/.*/        "&"/' | paste -sd, - | sed 's/,/,\n/g')"
cat > "$OUT" <<EOF
{
  "\$schema": "https://schema.tauri.app/config/2",
  "bundle": {
    "linux": {
      "deb": {
        "depends": [
$json
        ]
      }
    }
  }
}
EOF
echo "linux_deb_depends: $(wc -l <<<"$sorted") packages -> $OUT"
printf '%s\n' "$sorted"
