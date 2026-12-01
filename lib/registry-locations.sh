# shellcheck shell=bash
# strom-registry-locations: keep HKCU registry keys of a wineprefix's
# user.reg alive across prefix wipes (lib/proton.nix registryLocations).
#
# Usage:
#   strom-registry-locations save    <user.reg> <state.reg> <key>...
#   strom-registry-locations restore <user.reg> <state.reg> <key>...
#   strom-registry-locations launch  <user.reg> <state.reg> <key>...
#
# <key> is an HKCU-relative path in Windows form with single
# backslashes ("Software\Vendor\Game"); the key and every subkey are
# covered. The script edits files only and must run while no
# wineserver owns the prefix.
#
#   save     For each key present in user.reg, copy its sections into
#            state.reg; a key absent from user.reg keeps its previous
#            saved sections. state.reg is replaced atomically and left
#            untouched when there is nothing to record.
#   restore  For each key absent from user.reg, append its saved
#            sections from state.reg. A key present in user.reg is live
#            state and is never overwritten. A missing user.reg (fresh
#            prefix, before proton's first start) is bootstrapped with
#            the registry header, as the existing user.reg seeding
#            recipes do.
#   launch   save, then restore.
#
# A section belongs to a key when its header path equals the key or
# starts with the key plus a separator, compared case-insensitively as
# the registry does. Header paths are compared in wine's escaped form:
# each backslash doubled, "[" and "]" preceded by a backslash.

set -euo pipefail

usage() {
  echo "usage: strom-registry-locations save|restore|launch <user.reg> <state.reg> <key>..." >&2
  exit 2
}

[ "$#" -ge 4 ] || usage
mode=$1
userreg=$2
statereg=$3
shift 3

escape_key() {
  local k=$1
  k=${k//\\/\\\\}
  k=${k//[/\\[}
  k=${k//]/\\]}
  printf '%s' "$k"
}

# Print every section of file $1 that belongs to escaped key $2.
extract() {
  [ -f "$1" ] || return 0
  STROM_REG_KEY=$2 awk '
    BEGIN { k = tolower(ENVIRON["STROM_REG_KEY"]); sep = k "\\\\"; on = 0 }
    /^\[/ {
      h = $0
      sub(/[ \t]+[0-9]+[ \t]*$/, "", h)
      sub(/^\[/, "", h)
      sub(/\]$/, "", h)
      lh = tolower(h)
      on = (lh == k || substr(lh, 1, length(sep)) == sep)
    }
    on { print }
  ' "$1"
}

do_save() {
  local tmp key esc live old wrote=0
  mkdir -p "$(dirname "$statereg")"
  tmp=$(mktemp "$statereg.XXXXXX")
  for key in "$@"; do
    esc=$(escape_key "$key")
    live=$(extract "$userreg" "$esc")
    if [ -n "$live" ]; then
      printf '%s\n\n' "$live" >> "$tmp"
      wrote=1
    else
      old=$(extract "$statereg" "$esc")
      if [ -n "$old" ]; then
        printf '%s\n\n' "$old" >> "$tmp"
        wrote=1
      fi
    fi
  done
  if [ "$wrote" = 1 ]; then
    mv -f "$tmp" "$statereg"
  else
    rm -f "$tmp"
  fi
}

do_restore() {
  [ -f "$statereg" ] || return 0
  local key esc saved add=""
  for key in "$@"; do
    esc=$(escape_key "$key")
    [ -z "$(extract "$userreg" "$esc")" ] || continue
    saved=$(extract "$statereg" "$esc")
    [ -n "$saved" ] || continue
    add+=$saved$'\n\n'
    echo "strom-registry-locations: restoring [$key] into $userreg" >&2
  done
  [ -n "$add" ] || return 0
  if [ ! -f "$userreg" ]; then
    mkdir -p "$(dirname "$userreg")"
    printf 'WINE REGISTRY Version 2\n;; All keys relative to \\\\User\\\\S-1-5-21-0-0-0-1000\n\n' > "$userreg"
  fi
  printf '\n%s' "$add" >> "$userreg"
}

case "$mode" in
  save) do_save "$@" ;;
  restore) do_restore "$@" ;;
  launch)
    do_save "$@"
    do_restore "$@"
    ;;
  *) usage ;;
esac
