#!/usr/bin/env bash
# Set up confluence to run as a systemd service on this Pi (or any
# systemd-based Linux node): creates a venv, installs requirements,
# scaffolds credentials.py if missing, and renders
# confluence.service.template with THIS machine's user and paths into
# /etc/systemd/system/confluence.service. Nothing in the repo is modified
# apart from creating credentials.py.
#
# Usage (from the confluence repo root, or pass --repo-dir):
#   sudo ./scripts/setup_confluence_service.sh [options]
#
# Options:
#   --user USER        System user to run the service as (default: the
#                       owner of the repo directory).
#   --repo-dir DIR      Path to the confluence repo (default: parent of
#                       this script's own directory).
#   --venv DIR          Path to create/reuse a venv at (default:
#                       ~USER/.confluence-venv).
#   --python PATH       Run the service with this existing interpreter (for
#                       example another project's venv) instead of creating
#                       a venv. Nothing is installed into it; it must already
#                       have requirements.txt installed. Not with --venv.
#   --dry-run           Print the unit file that would be installed and exit.
#                       Needs no root and changes nothing.
#   --start             Start the service immediately after enabling it
#                       (default: enabled for next boot, not started now —
#                       review `systemctl status confluence` first).
#   --remote-broker      This node does NOT run its own Mosquitto broker
#                       (the common case per the README's network
#                       topology — nodes are typically separate machines
#                       from the broker). Drops the
#                       After=/Requires=mosquitto.service lines so the
#                       service doesn't wait on/require a broker that will
#                       never start here. Default assumes mosquitto runs
#                       on this same machine.
#   -h, --help          Show this help.
#
# What this does NOT do: write confluence_config.json or set up udev
# device aliases (see setup_udev_aliases.sh for that) or install/configure
# Mosquitto (see mosquitto_raspberry_pi_setup.md) — those are
# per-deployment/per-hardware decisions, not safe to automate blindly.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
SERVICE_USER=""
VENV_DIR=""
PYTHON_BIN=""
DRY_RUN=0
START_NOW=0
REMOTE_BROKER=0

usage() {
    # Print only the header comment block (line 2 up to the first non-comment).
    sed -n '2,${/^#/!q;s/^# \{0,1\}//;p}' "$0"
    exit "${1:-1}"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --user) SERVICE_USER="$2"; shift 2 ;;
        --repo-dir) REPO_DIR="$(cd "$2" && pwd)"; shift 2 ;;
        --venv) VENV_DIR="$2"; shift 2 ;;
        --python) PYTHON_BIN="$2"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --start) START_NOW=1; shift ;;
        --remote-broker) REMOTE_BROKER=1; shift ;;
        -h|--help) usage 0 ;;
        *) echo "Unknown argument: $1" >&2; usage 1 ;;
    esac
done

if [ -n "$PYTHON_BIN" ] && [ -n "$VENV_DIR" ]; then
    echo "--python and --venv are mutually exclusive." >&2
    exit 1
fi

if [ "$DRY_RUN" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
    echo "Run as root (sudo ./scripts/setup_confluence_service.sh ...)" >&2
    exit 1
fi

TEMPLATE="$REPO_DIR/confluence.service.template"
if [ ! -f "$TEMPLATE" ]; then
    echo "confluence.service.template not found in $REPO_DIR — pass the correct --repo-dir." >&2
    exit 1
fi

if [ ! -f "$REPO_DIR/confluence_daemon.py" ]; then
    echo "confluence_daemon.py not found in $REPO_DIR — pass the correct --repo-dir." >&2
    exit 1
fi

if [ -z "$SERVICE_USER" ]; then
    SERVICE_USER="$(stat -c '%U' "$REPO_DIR")"
    echo "No --user given; defaulting to $REPO_DIR's owner: $SERVICE_USER" >&2
fi
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    echo "User '$SERVICE_USER' does not exist on this system." >&2
    exit 1
fi
USER_HOME="$(getent passwd "$SERVICE_USER" | cut -d: -f6)"

# systemd needs absolute paths. Don't resolve symlinks: a venv's python is one,
# and following it would silently drop the venv.
absolute() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *) printf '%s/%s' "$PWD" "$1" ;;
    esac
}

if [ -n "$PYTHON_BIN" ]; then
    PYTHON_BIN="$(absolute "$PYTHON_BIN")"
    if [ ! -x "$PYTHON_BIN" ]; then
        echo "--python: $PYTHON_BIN is not an executable file." >&2
        exit 1
    fi
else
    VENV_DIR="$(absolute "${VENV_DIR:-$USER_HOME/.confluence-venv}")"
    PYTHON_BIN="$VENV_DIR/bin/python"
fi

if [ "$REMOTE_BROKER" -eq 1 ]; then
    BROKER_UNIT_LINES="After=network-online.target
Wants=network-online.target"
else
    BROKER_UNIT_LINES="After=network-online.target mosquitto.service
Wants=network-online.target
Requires=mosquitto.service"
fi

UNIT="$(<"$TEMPLATE")"
# Drop the template's own header comment; everything from [Unit] on is installed.
UNIT="[Unit]${UNIT#*$'\n'\[Unit\]}"
UNIT="${UNIT//@BROKER_UNIT_LINES@/"$BROKER_UNIT_LINES"}"
UNIT="${UNIT//@USER@/"$SERVICE_USER"}"
UNIT="${UNIT//@REPO_DIR@/"$REPO_DIR"}"
UNIT="${UNIT//@PYTHON@/"$PYTHON_BIN"}"

if [ "$DRY_RUN" -eq 1 ]; then
    printf '%s\n' "$UNIT"
    exit 0
fi

echo "Repo dir:     $REPO_DIR"
echo "Service user: $SERVICE_USER"
echo "Python:       $PYTHON_BIN"
echo

if [ -n "$VENV_DIR" ]; then
    if [ ! -d "$VENV_DIR" ]; then
        echo "Creating venv at $VENV_DIR..."
        sudo -u "$SERVICE_USER" python3 -m venv "$VENV_DIR"
    else
        echo "Venv already exists at $VENV_DIR, reusing it."
    fi

    echo "Installing requirements..."
    sudo -u "$SERVICE_USER" "$PYTHON_BIN" -m pip install --quiet --upgrade pip
    sudo -u "$SERVICE_USER" "$PYTHON_BIN" -m pip install --quiet -r "$REPO_DIR/requirements.txt"
elif ! sudo -u "$SERVICE_USER" "$PYTHON_BIN" -c 'import apscheduler' 2>/dev/null; then
    echo "$SERVICE_USER cannot import apscheduler with $PYTHON_BIN." >&2
    echo "Install the requirements first: $PYTHON_BIN -m pip install -r $REPO_DIR/requirements.txt" >&2
    exit 1
fi

if [ ! -f "$REPO_DIR/credentials.py" ]; then
    echo "No credentials.py found — copying credentials_example.py."
    echo "EDIT $REPO_DIR/credentials.py with your MQTT broker's address/port before starting the service."
    sudo -u "$SERVICE_USER" cp "$REPO_DIR/credentials_example.py" "$REPO_DIR/credentials.py"
else
    echo "credentials.py already exists, leaving it as-is."
fi

if [ ! -f "$REPO_DIR/confluence_config.json" ]; then
    echo "WARNING: $REPO_DIR/confluence_config.json does not exist — the service will fail to" >&2
    echo "         start until it's created (see README.md's 'Running confluence' section)." >&2
fi

UNIT_FILE=/etc/systemd/system/confluence.service
echo "Writing $UNIT_FILE..."
printf '%s\n' "$UNIT" > "$UNIT_FILE"

systemctl daemon-reload
systemctl enable confluence

if [ "$START_NOW" -eq 1 ]; then
    systemctl restart confluence
    echo
    echo "Started. Status:"
    systemctl status confluence --no-pager || true
else
    echo
    echo "Enabled for next boot but not started (pass --start to start it now)."
    echo "Review the config above, then: sudo systemctl start confluence"
fi
