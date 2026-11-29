#!/usr/bin/env bash
# Install udev rules that give this node's serial devices memorable
# /dev symlinks (e.g. /dev/teknic_clearcore) instead of raw /dev/ttyUSB*
# names that can shuffle across reboots/re-enumeration.
#
# Unlike a rules file hardcoded to one hub's cable serial numbers, this
# takes the alias->device mapping as command-line arguments, so the same
# script ports to a new confluence node without editing anything — just
# pass that node's own serial numbers (see --list below to find them).
#
# Usage:
#   sudo ./setup_udev_aliases.sh <alias>=<ID_SERIAL_SHORT>[:<IF_NUM>] ...
#   sudo ./setup_udev_aliases.sh --remove <alias> ...
#   sudo ./setup_udev_aliases.sh --replace <alias>=<ID_SERIAL_SHORT>[:<IF_NUM>] ...
#   ./setup_udev_aliases.sh --list
#
# Aliases are added to the ones already configured. Passing an existing
# alias again updates it. Giving a new alias to a port that already has one
# renames it.
#
#   --remove   Delete the named aliases and keep the rest.
#   --replace  Delete every configured alias, then install only these.
#   --list     Show connected serial devices and configured aliases
#              (no sudo needed).
#
# Examples:
#   # Single-port cable (e.g. a dedicated USB-RS485 adapter):
#   sudo ./setup_udev_aliases.sh massa_ultrasonic=AV0K9L0C
#
#   # Multi-port FTDI hub — same serial number shared across ports,
#   # disambiguated by USB interface number (00/01/02/...):
#   sudo ./setup_udev_aliases.sh \
#     teknic_clearcore=FT9DZBFK:00 \
#     massa_ultrasonic=FT9DZBFK:01 \
#     fuji_vfd=FT9DZBFK:02

set -euo pipefail

# The two overrides exist for the tests.
RULES_FILE="${CONFLUENCE_RULES_FILE:-/etc/udev/rules.d/99-confluence-serial.rules}"
DEV_DIR="${CONFLUENCE_DEV_DIR:-/dev}"

usage() {
    # Print only the header comment block (line 2 up to the first non-comment).
    sed -n '2,${/^#/!q;s/^# \{0,1\}//;p}' "$0"
    exit "${1:-1}"
}

die() {
    echo "$*" >&2
    exit 1
}

# Configured aliases, in file order: alias_order holds the names,
# alias_spec maps each name to SERIAL or SERIAL:IFNUM.
alias_order=()
declare -A alias_spec=()

set_alias() {
    local name=$1 spec=$2
    if [ -z "${alias_spec[$name]:-}" ]; then
        alias_order+=("$name")
    fi
    alias_spec[$name]=$spec
}

unset_alias() {
    local name=$1 other kept=()
    for other in "${alias_order[@]}"; do
        [ "$other" = "$name" ] || kept+=("$other")
    done
    alias_order=("${kept[@]}")
    unset "alias_spec[$name]"
}

load_rules() {
    [ -f "$RULES_FILE" ] || return 0
    local line name spec
    local name_re='SYMLINK\+="([^"]+)"'
    local serial_re='ENV\{ID_SERIAL_SHORT\}=="([^"]+)"'
    local ifnum_re='ENV\{ID_USB_INTERFACE_NUM\}=="([^"]+)"'
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" != \#* ]] || continue
        [[ "$line" =~ $name_re ]] || continue
        name=${BASH_REMATCH[1]}
        [[ "$line" =~ $serial_re ]] || continue
        spec=${BASH_REMATCH[1]}
        if [[ "$line" =~ $ifnum_re ]]; then
            spec+=":${BASH_REMATCH[1]}"
        fi
        set_alias "$name" "$spec"
    done < "$RULES_FILE"
}

write_rules() {
    local tmp name spec match
    # Write beside the target and rename, so a failure never leaves half a file.
    tmp=$(mktemp "$RULES_FILE.XXXXXX")
    {
        echo "# Managed by confluence/scripts/setup_udev_aliases.sh — do not edit by hand."
        echo "# Use the script to add, change or remove aliases."
        for name in "${alias_order[@]}"; do
            spec=${alias_spec[$name]}
            match="ENV{ID_SERIAL_SHORT}==\"${spec%%:*}\""
            if [[ "$spec" == *:* ]]; then
                match+=", ENV{ID_USB_INTERFACE_NUM}==\"${spec#*:}\""
            fi
            echo "SUBSYSTEM==\"tty\", $match, SYMLINK+=\"$name\""
        done
    } > "$tmp"
    chmod 644 "$tmp"  # mktemp creates 0600; --list reads this without sudo
    mv "$tmp" "$RULES_FILE"
}

# Where /dev/<alias> currently points, or nothing if it doesn't exist.
alias_target() {
    if [ -e "$DEV_DIR/$1" ]; then
        readlink -f "$DEV_DIR/$1"
    fi
}

list_candidates() {
    load_rules
    echo "Serial devices currently visible on this machine:"
    echo
    shopt -s nullglob
    local found=0 dev props serial ifnum name line
    for dev in "$DEV_DIR"/ttyUSB* "$DEV_DIR"/ttyACM*; do
        found=1
        props=$(udevadm info -q property -n "$dev" 2>/dev/null || true)
        serial=$(sed -n 's/^ID_SERIAL_SHORT=//p' <<< "$props")
        ifnum=$(sed -n 's/^ID_USB_INTERFACE_NUM=//p' <<< "$props")
        line="  $dev  ID_SERIAL_SHORT=${serial:-<none>}"
        if [ -n "$ifnum" ]; then
            line+="  ID_USB_INTERFACE_NUM=$ifnum"
        fi
        for name in "${alias_order[@]}"; do
            if [ "$(alias_target "$name")" = "$(readlink -f "$dev")" ]; then
                line+="  alias=$name"
            fi
        done
        echo "$line"
    done
    if [ "$found" -eq 0 ]; then
        echo "  (none found — is anything plugged in?)"
    fi

    echo
    echo "Configured aliases ($RULES_FILE):"
    echo
    local target
    for name in "${alias_order[@]}"; do
        target=$(alias_target "$name")
        echo "  $DEV_DIR/$name  =  ${alias_spec[$name]}  ->  ${target:-not present}"
    done
    if [ "${#alias_order[@]}" -eq 0 ]; then
        echo "  (none configured)"
    fi
    echo
    echo "Pass ALIAS=SERIAL or ALIAS=SERIAL:IFNUM pairs to add aliases for the devices above."
}

mode=add
case "${1:-}" in
    -h|--help) usage 0 ;;
    -l|--list) list_candidates; exit 0 ;;
    --remove) mode=remove; shift ;;
    --replace) mode=replace; shift ;;
    -*) echo "Unknown option: $1" >&2; usage ;;
esac

if [ "$#" -eq 0 ]; then
    usage
fi

if [ "$(id -u)" -ne 0 ]; then
    die "Run as root (sudo ./setup_udev_aliases.sh ...) — use --list without sudo to discover devices first."
fi

if [ "$mode" != replace ]; then
    load_rules
fi

changed=()
if [ "$mode" = remove ]; then
    for name in "$@"; do
        [ -n "$name" ] && [ -n "${alias_spec[$name]:-}" ] ||
            die "No configured alias named '$name' — see --list. Nothing was changed."
        unset_alias "$name"
    done
else
    arg_re='^([A-Za-z0-9_.-]+)=([^":= ]+(:[0-9A-Fa-f]+)?)$'
    existing=("${alias_order[@]}")
    for arg in "$@"; do
        [[ "$arg" =~ $arg_re ]] ||
            die "Invalid argument '$arg' — expected ALIAS=SERIAL or ALIAS=SERIAL:IFNUM. Nothing was changed."
        name=${BASH_REMATCH[1]}
        spec=${BASH_REMATCH[2]}
        # A previously configured alias for this same port is being renamed.
        for other in "${existing[@]}"; do
            if [ "$other" != "$name" ] && [ "${alias_spec[$other]:-}" = "$spec" ]; then
                echo "Note: '$name' replaces '$other', which pointed at the same port ($spec)."
                unset_alias "$other"
            fi
        done
        set_alias "$name" "$spec"
        changed+=("$name")
    done
fi

write_rules

echo "Wrote $RULES_FILE:"
cat "$RULES_FILE"
echo

udevadm control --reload-rules
udevadm trigger --subsystem-match=tty
udevadm settle  # trigger only queues events; wait for udevd to finish processing them

echo "Reloaded udev rules. Configured aliases:"
for name in "${alias_order[@]}"; do
    ls -l "$DEV_DIR/$name" 2>/dev/null || echo "  $DEV_DIR/$name: not present — check the serial/interface number against --list"
done
if [ "${#alias_order[@]}" -eq 0 ]; then
    echo "  (none)"
fi
