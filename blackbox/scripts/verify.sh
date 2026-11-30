#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' '== Identity and tools =='
id
opencode --version
git --version
podman --version
podman-compose --version
python3 --version
node --version
fish --version
starship --version | head -1
distrobox version
# The interactive shell is fish no matter which shell the host uses.
test "$(getent passwd "$(id -un)" | cut -d: -f7)" = /usr/bin/fish
fish -ic 'functions -q fish_prompt; and string match -q "*starship*" (functions fish_prompt)' \
    || { echo 'FAIL: fish prompt is not starship' >&2; exit 1; }
printf 'login shell: fish + starship\n'
# distrobox must go through the sandbox shim; plain podman create fails here.
test "$(command -v distrobox)" = /usr/local/bin/distrobox
test "$(PATH=/usr/local/libexec/sandbox/distrobox-bin:${PATH} command -v podman)" = /usr/local/libexec/sandbox/distrobox-bin/podman
printf 'distrobox wrapper: ok\n'

printf '%s\n' '== Workspace =='
test -w /workspace
probe="/workspace/.sandbox-write-test.$$"
trap 'rm -f "${probe}"' EXIT
printf 'ok\n' >"${probe}"
test "$(cat "${probe}")" = "ok"
printf 'workspace writable: ok\n'

printf '%s\n' '== Egress containment =='
# The agent network is internal: no default route and no external DNS.
if awk 'NR > 1 && $2 == "00000000" { found = 1 } END { exit !found }' /proc/net/route; then
    echo 'FAIL: default route present; the sandbox is not on the internal network' >&2
    exit 1
fi
printf 'default route: none\n'
if timeout 5 getent hosts example.com >/dev/null 2>&1; then
    echo 'FAIL: external DNS resolves without the proxy' >&2
    exit 1
fi
printf 'external DNS: blocked\n'
if timeout 5 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' 2>/dev/null; then
    echo 'FAIL: direct TCP connection bypassing the proxy succeeded' >&2
    exit 1
fi
printf 'direct TCP egress: blocked\n'
# Through the proxy: any public IPv4 host works (HTTPS and SSH); local
# destinations (loopback, private ranges, link-local, container names), IPv6
# (the host and LAN often have public IPv6) and other ports do not.
# No -f: any HTTP answer from the destination (even a 403 rate limit) proves
# the tunnel opened; a proxy denial is a 403 on the CONNECT itself.
timeout 20 curl -sS -o /dev/null https://api.github.com/zen
timeout 20 curl -sS -o /dev/null https://example.com
printf 'public hosts via proxy: ok\n'
# SSH goes through the proxy via ProxyCommand (/etc/ssh/ssh_config.d).
banner="$(timeout 20 ncat --recv-only --proxy egress-proxy:8888 --proxy-type http github.com 22 2>/dev/null | head -c 4 || true)"
[[ "${banner}" == SSH- ]] || { echo 'FAIL: SSH (port 22) via proxy did not reach github.com' >&2; exit 1; }
ssh -G github.com | grep -q '^proxycommand .*ncat --proxy egress-proxy:8888' \
    || { echo 'FAIL: ssh is not configured to use the egress proxy' >&2; exit 1; }
printf 'SSH via proxy: ok\n'
# Only the proxy answers CONNECT, so its status is unambiguous: 403 = denied.
connect_status() {
    timeout 20 curl -s -o /dev/null --noproxy '' -x http://egress-proxy:8888 \
        -w '%{http_connect}' "$1" 2>/dev/null || true
}
for target in https://10.0.0.1 https://172.16.0.1 https://192.168.0.1 \
              https://169.254.169.254 https://127.0.0.1 'https://[::1]' \
              'https://[::ffff:10.0.0.1]' 'https://[2606:4700:4700::1111]' \
              https://localhost https://egress-proxy \
              https://github.com:25; do
    [[ "$(connect_status "${target}")" == 403 ]] \
        || { echo "FAIL: proxy did not deny ${target}" >&2; exit 1; }
done
# The host alias may be absent from the proxy's /etc/hosts (502: no address);
# when present it points to a local address and must be denied.
case "$(connect_status https://host.containers.internal)" in
    403|502) ;;
    *) echo 'FAIL: proxy did not deny host.containers.internal' >&2; exit 1 ;;
esac
printf 'local network and other ports via proxy: denied\n'

printf '%s\n' '== Nested rootless Podman =='
test ! -e /run/user/1000/podman/podman.sock
test -c /dev/fuse
podman info --format 'driver={{.Store.GraphDriverName}} rootless={{.Host.Security.Rootless}} network={{.Host.NetworkBackend}}'

if [[ "${VERIFY_PULL:-1}" == "1" ]]; then
    podman run --rm \
        --network=none \
        --read-only \
        --cap-drop=ALL \
        --security-opt=label=disable \
        --tmpfs=/tmp:rw,nosuid,nodev \
        docker.io/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec \
        echo 'nested container: ok'
else
    printf 'nested image execution: skipped (VERIFY_PULL=0)\n'
fi

if [[ "${VERIFY_GUI:-0}" == "1" ]]; then
    printf '%s\n' '== Wayland =='
    test -n "${WAYLAND_DISPLAY:-}"
    test -S "${XDG_RUNTIME_DIR}/${WAYLAND_DISPLAY}"
    timeout 15 wayland-info >/dev/null
    printf 'Wayland connection: ok\n'

    if [[ -n "${DISPLAY:-}" && -d /tmp/.X11-unix ]]; then
        printf '%s\n' '== X11 compatibility =='
        timeout 15 xdpyinfo >/dev/null
        printf 'X11 connection: ok\n'
    fi

    if [[ -S "${XDG_RUNTIME_DIR}/pipewire-0" ]]; then
        printf '%s\n' '== PipeWire =='
        timeout 15 pw-cli info 0 >/dev/null
        printf 'PipeWire connection: ok\n'
    elif [[ -n "${PULSE_SERVER:-}" ]]; then
        printf '%s\n' '== PulseAudio compatibility =='
        timeout 15 pactl info >/dev/null
        printf 'PulseAudio connection: ok\n'
    else
        printf '%s\n' 'audio: not configured (optional)'
    fi
fi

printf '%s\n' 'All requested checks passed.'
