#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

printf '%s\n' '== Identity and tools =='
id
opencode --version
git --version
podman --version
podman-compose --version
python3 --version
node --version
fish --version
starship --version | sed -n 1p
rsync --version | sed -n 1p
tmux -V
distrobox version
# yay links to the libalpm of the image's pacman. The package databases of the
# snapshot are in the image, so "pacman -S NAME" needs no "-y".
yay --version
pacman -Si pacman >/dev/null || fail 'the package databases are missing; "pacman -S NAME" would fail'
# The interactive shell is fish no matter which shell the host uses.
test "$(getent passwd "$(id -un)" | cut -d: -f7)" = /usr/bin/fish
fish -ic 'functions -q fish_prompt; and string match -q "*starship*" (functions fish_prompt)' \
    || fail 'fish prompt is not starship'
printf 'login shell: fish + starship\n'
# distrobox must go through the sandbox shim; plain podman create fails here.
test "$(command -v distrobox)" = /usr/local/bin/distrobox
test "$(PATH=/usr/local/libexec/sandbox/distrobox-bin:${PATH} command -v podman)" = /usr/local/libexec/sandbox/distrobox-bin/podman
printf 'distrobox wrapper: ok\n'
# sudo needs no password, as in distrobox and devcontainer images.
test "$(sudo -n id -u)" = 0 || fail 'sudo does not work without a password'
printf 'passwordless sudo: ok\n'

# Shared libraries that headless browsers (Chromium of Playwright/Puppeteer,
# downloaded into HOME) need and that cannot be installed without root.
# Read once and matched from a here-string: with pipefail, a "grep -q" that
# exits at the first hit would kill ldconfig and fail the check for nothing.
libraries="$(ldconfig -p)"
for library in libnss3.so libnspr4.so libatk-1.0.so.0 libatk-bridge-2.0.so.0 libcups.so.2 libdrm.so.2 \
               libgbm.so.1 libxkbcommon.so.0 libasound.so.2 libpango-1.0.so.0 libXcomposite.so.1 \
               libXdamage.so.1 libXfixes.so.3 libXrandr.so.2; do
    grep -qF "${library} " <<<"${libraries}" || fail "${library} is missing (headless browsers would not start)"
done
printf 'headless browser libraries: ok\n'
# "sandbox forward" reaches the servers of this sandbox through this relay.
/usr/local/libexec/sandbox/forward ping || fail 'the port-forwarding relay is not answering'
printf 'port-forwarding relay: ok\n'

printf '%s\n' '== Workspace and persistent HOME =='
test -w /workspace
probe="/workspace/.sandbox-write-test.$$"
home_probe="${HOME}/.sandbox-write-test.$$"
trap 'rm -f "${probe}" "${home_probe}"' EXIT
printf 'ok\n' >"${probe}"
test "$(cat "${probe}")" = "ok"
printf 'workspace writable: ok\n'
# The whole HOME is a volume: SSH keys, Git identity and user-level installs
# survive container recreation.
printf 'ok\n' >"${home_probe}"
awk '$5 == "/home/podman" { found = 1 } END { exit !found }' /proc/self/mountinfo \
    || fail '/home/podman is not a mounted volume; HOME would not persist'
[[ ":${PATH}:" == *":${HOME}/.local/bin:"* ]] || fail "${HOME}/.local/bin is not in PATH"
test "$(npm config get prefix)" = "${HOME}/.local" || fail 'npm global prefix is not in HOME'
printf 'persistent HOME and user-level installs: ok\n'

printf '%s\n' '== Egress: public internet yes, local network never =='
# Result of a TCP connection as one word: "connected", "timeout", "unresolved"
# or the errno name. Only the first address of a name is tried.
probe_tcp() {
    python3 - "$1" "$2" <<'EOF'
import errno, socket, sys
try:
    family, kind, proto, _, addr = socket.getaddrinfo(sys.argv[1], int(sys.argv[2]), type=socket.SOCK_STREAM)[0]
except socket.gaierror:
    print("unresolved")
    sys.exit()
sock = socket.socket(family, kind, proto)
sock.settimeout(6)
try:
    sock.connect(addr)
    print("connected")
except socket.timeout:
    print("timeout")
except OSError as exc:
    print(errno.errorcode.get(exc.errno, str(exc.errno)))
EOF
}

# No proxy: every client works, including the ones that ignore HTTP(S)_PROXY.
for variable in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
    [[ -z "${!variable:-}" ]] || fail "${variable} is set; egress must not depend on a proxy"
done
timeout 15 getent hosts example.com >/dev/null || fail 'DNS does not resolve public names'
timeout 20 curl -sS -o /dev/null https://example.com
timeout 20 curl -sS -o /dev/null https://api.github.com/zen
timeout 20 node -e "fetch('https://example.com').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))" \
    || fail 'Node fetch (no proxy support) cannot reach the internet'
[[ "$(probe_tcp 1.1.1.1 443)" == connected ]] || fail 'direct TCP to a public IP failed'
banner="$(timeout 15 bash -c 'exec 3<>/dev/tcp/github.com/22 && head -c 4 <&3' 2>/dev/null || true)"
[[ "${banner}" == SSH- ]] || fail 'SSH (port 22) did not reach github.com'
printf 'public internet (DNS, HTTPS, SSH, clients without proxy support): ok\n'

# The firewall of the network namespace rejects local destinations at once
# (EHOSTUNREACH), whatever the port. A timeout or ECONNREFUSED would mean the
# packet left the sandbox. host.containers.internal is the host itself.
for target in 10.0.0.1 172.16.0.1 172.17.0.1 192.168.0.1 192.168.1.1 100.64.0.1 \
              169.254.169.254 169.254.1.2 host.containers.internal 198.18.0.1; do
    for port in 22 80 5432; do
        result="$(probe_tcp "${target}" "${port}")"
        [[ "${result}" == EHOSTUNREACH ]] || fail "${target}:${port} was not rejected by the firewall (${result})"
    done
done
# IPv6 is off: the host and LAN devices often have public IPv6 addresses.
result="$(probe_tcp 2606:4700:4700::1111 443)"
[[ "${result}" == ENETUNREACH || "${result}" == EHOSTUNREACH || "${result}" == EACCES ]] \
    || fail "IPv6 egress was not blocked (${result})"
# UDP to a local address is refused as well; DNS only reaches the resolvers.
if python3 -c 'import socket; socket.socket(socket.AF_INET, socket.SOCK_DGRAM).sendto(b"x", ("192.168.0.1", 9))' 2>/dev/null; then
    fail 'UDP to a local address was not blocked'
fi
# The resolver itself may be a local address (a home router): pick one that
# is not in resolv.conf.
not_resolver=""
for candidate in 192.168.0.1 10.0.0.1 172.16.0.1 192.168.254.254; do
    if ! grep -qE "^nameserver[[:space:]]+${candidate//./\\.}[[:space:]]*\$" /etc/resolv.conf; then
        not_resolver="${candidate}"
        break
    fi
done
[[ -n "${not_resolver}" ]] || fail 'no local address left to test port 53'
[[ "$(probe_tcp "${not_resolver}" 53)" == EHOSTUNREACH ]] \
    || fail "port 53 is open to ${not_resolver}, which is not a resolver"
printf 'host, local network, metadata addresses and IPv6: rejected\n'

# The agent cannot read or change the rules, not even as root (sudo) or as
# root of a nested user namespace: the network namespace belongs to the
# network container.
if nft list ruleset >/dev/null 2>&1; then
    fail 'the agent can read the firewall rules'
fi
if sudo -n nft list ruleset >/dev/null 2>&1; then
    fail 'root (sudo) can read the firewall rules'
fi
if unshare -Ur nft list ruleset >/dev/null 2>&1; then
    fail 'a nested user namespace can read the firewall rules'
fi
printf 'firewall out of the agent reach: ok\n'

printf '%s\n' '== Nested rootless Podman =='
test ! -e /run/user/1000/podman/podman.sock
test -c /dev/fuse
podman info --format 'driver={{.Store.GraphDriverName}} rootless={{.Host.Security.Rootless}} network={{.Host.NetworkBackend}}'
# There is no journald in the sandbox: with it as the log driver, which is
# what the distribution sets, "podman logs" shows nothing.
test "$(podman info --format '{{.Host.LogDriver}}')" = k8s-file \
    || fail 'nested Podman does not log to files; "podman logs" would show nothing'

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
