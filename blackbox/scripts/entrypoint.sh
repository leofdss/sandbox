#!/usr/bin/env bash
set -euo pipefail

umask 077

if [[ "$(id -u)" != "1000" ]]; then
    echo "sandbox: expected UID 1000, got $(id -u)." >&2
    echo "Use the ./sandbox command; do not run this image as root." >&2
    exit 1
fi

export HOME="${HOME:-/home/podman}"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-${HOME}/.config}"
export XDG_DATA_HOME="${XDG_DATA_HOME:-${HOME}/.local/share}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-${HOME}/.cache}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/1000}"

mkdir -p \
    "${XDG_CONFIG_HOME}/opencode" \
    "${XDG_DATA_HOME}/opencode" \
    "${XDG_DATA_HOME}/containers" \
    "${XDG_CACHE_HOME}/opencode" \
    "${XDG_RUNTIME_DIR}/containers" \
    "${XDG_RUNTIME_DIR}/pulse"
chmod 0700 "${XDG_RUNTIME_DIR}" "${XDG_RUNTIME_DIR}/pulse"

# Lets "sandbox forward" reach servers of this sandbox without recreating it.
# It only connects to this sandbox's own loopback (see scripts/forward.py).
# Restarted when it dies: a "pkill python" meant for a dev server would take
# it down too.
if [[ -d /run/sandbox-forward && -w /run/sandbox-forward ]]; then
    (
        while :; do
            /usr/local/libexec/sandbox/forward serve || true
            sleep 2
        done
    ) </dev/null >/dev/null 2>&1 &
fi

if [[ "$#" -eq 0 ]]; then
    set -- fish --login
fi

exec "$@"
