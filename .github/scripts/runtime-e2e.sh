#!/usr/bin/env bash
# Teste de ponta a ponta do sandbox numa máquina Linux convencional (fora do
# WSL). Chamado pelo workflow "runtime", direto no runner ou dentro de uma VM;
# também roda à mão, a partir de um clone:
#
#   bash .github/scripts/runtime-e2e.sh
#
# Constrói a imagem, roda o contrato (./sandbox.sh validate) e exercita cada
# comando num projeto descartável (E2E_PROJECT, padrão ~/e2e-proj), que é
# apagado e recriado. No fim remove o sandbox desse projeto; a imagem e os
# volumes compartilhados (HOME e credenciais do sandbox) ficam.
#
# E2E_GUI=1 inclui os perfis gráficos: o roteiro sobe um compositor Wayland
# sem tela (sway; na falta dele, weston), com Xwayland, e o PipeWire do
# usuário, que precisam estar instalados. /dev/dri/renderD128, quando existe,
# entra no teste de --gpu.
#
# Cada etapa imprime "ok" ou "FALHOU" e o roteiro segue até o fim, para um
# erro não esconder os outros; o código de saída é 1 se alguma falhou.
set -uo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
PROJECT="${E2E_PROJECT:-${HOME}/e2e-proj}"
LOG_DIR="$(mktemp -d)"
failures=()
step_no=0
compositor_pid=""

# --recreate: não há terminal para confirmar a recriação do sandbox quando o
# perfil, a imagem ou o modo isolado mudam.
sb() { "${ROOT}/sandbox.sh" -w "${PROJECT}" --recreate "$@" </dev/null; }

# step "descrição" função: a saída inteira fica num grupo do log do Actions.
step() {
    local desc="$1" rc log
    shift
    step_no=$((step_no + 1))
    log="${LOG_DIR}/step-${step_no}.log"
    printf '::group::%02d %s\n' "${step_no}" "${desc}"
    # Sem "||": numa lista o Bash ignoraria o "set -e" de dentro da etapa.
    "$@" >"${log}" 2>&1
    rc=$?
    sed -e 's/^::/: :/' "${log}"
    printf '::endgroup::\n'
    if [[ "${rc}" == 0 ]]; then
        printf 'ok      %02d %s\n' "${step_no}" "${desc}"
    else
        printf 'FALHOU  %02d %s (código %s)\n' "${step_no}" "${desc}" "${rc}"
        failures+=("$(printf '%02d %s' "${step_no}" "${desc}")")
    fi
}

# As etapas rodam num subshell com "set -e": qualquer comando que falhe
# encerra a etapa. Saídas conferidas com grep passam por uma variável: com
# pipefail, um "grep -q" que sai no primeiro acerto mataria o comando anterior
# do pipe.
host_info() (
    set -e
    uname -srm
    sed -n -e 's/^PRETTY_NAME=//p' /etc/os-release
    printf 'usuário: %s\n' "$(id)"
    podman --version
    podman info --format 'runtime OCI: {{.Host.OCIRuntime.Name}}  armazenamento: {{.Store.GraphDriverName}}  cgroups: {{.Host.CgroupManager}} v{{.Host.CgroupsVersion}}'
    printf 'WSL: %s\n' "$([[ -e /proc/sys/fs/binfmt_misc/WSLInterop || "$(uname -r)" == *[Mm]icrosoft* ]] && echo sim || echo não)"
    printf 'SELinux: %s\n' "$(getenforce 2>/dev/null || echo ausente)"
    printf 'AppArmor: %s\n' "$(sed -n 1p /sys/module/apparmor/parameters/enabled 2>/dev/null || echo ausente)"
    printf 'sistema de arquivos do HOME: %s\n' "$(stat -f -c %T "${HOME}")"
    printf 'XDG_RUNTIME_DIR: %s\n' "${XDG_RUNTIME_DIR:-não definido}"
    grep -H "^$(id -un):" /etc/subuid /etc/subgid
    df -h "${HOME}" | sed -n 2p
)

make_project() (
    set -e
    rm -rf -- "${PROJECT}"
    mkdir -p "${PROJECT}/src"
    cd "${PROJECT}"
    printf 'hello\n' > a.txt
    printf 'print("ok")\n' > src/app.py
    git init -q .
    git add -A
    git -c user.name=e2e -c user.email=e2e@example.invalid commit -q -m init
    git log --oneline
)

t_doctor() (
    set -e
    out="$(sb doctor)"
    printf '%s\n' "${out}"
    grep -q '^rootless: true$' <<<"${out}"
    grep -q '^rede rootless: .*pasta' <<<"${out}"
    grep -q '^/dev/fuse: ok$' <<<"${out}"
    if grep -q 'indisponível' <<<"${out}"; then
        echo 'limite de memória ou de CPU indisponível neste host'
        exit 1
    fi
)

t_build() (
    set -e
    sb build
)

# O contrato inteiro; $1, quando dado, é uma expressão que a saída precisa
# conter (checagens que só valem com um modo ou perfil ativo).
t_validate() (
    set -e
    rc=0
    out="$(sb validate 2>&1)" || rc=$?
    printf '%s\n' "${out}"
    [[ "${rc}" == 0 ]]
    grep -qE '^resultado: [0-9]+ passou, 0 falhou' <<<"${out}"
    for expected in "$@"; do
        grep -qE "${expected}" <<<"${out}" || { printf 'faltou na saída: %s\n' "${expected}"; exit 1; }
    done
)

t_tools() (
    set -e
    sb exec bash -lc '
        set -euo pipefail
        test "$(id -u):$(id -g)" = 1000:1000
        grep -q "^ID=arch" /etc/os-release
        for c in git node npm python pip gcc make rg fd jq tmux vi nano fish starship opencode yay pacman \
                 podman podman-compose distrobox rsync curl ssh pw-play foot wayland-info xdpyinfo zip unzip sudo; do
            command -v "$c" >/dev/null || { echo "faltando na imagem: $c"; exit 1; }
        done
        test "$(sudo -n id -u)" = 0
        test "$(stat -c %u:%g /workspace/a.txt)" = 1000:1000
        echo from-sandbox > /workspace/owner.txt
    '
    # O usuário do host, qualquer que seja o UID dele, é o dono do que o
    # agente cria no projeto.
    test "$(stat -c %u:%g "${PROJECT}/owner.txt")" = "$(id -u):$(id -g)"
    rm "${PROJECT}/owner.txt"
)

t_install() (
    set -e
    sb exec bash -lc '
        set -euo pipefail
        sudo pacman -S --noconfirm --needed tree >/dev/null
        tree --version
        pip install --user --quiet cowsay
        python -c "import cowsay"
        pip uninstall -y --quiet cowsay
        npm install -g --silent cowsay
        cowsay ok
        npm uninstall -g --silent cowsay
    '
)

t_nested() (
    set -e
    sb exec bash -lc '
        set -euo pipefail
        podman info --format "driver={{.Store.GraphDriverName}} log={{.Host.LogDriver}}"
        podman run -d --name e2e-logs busybox:1.37.0 sh -c "echo hello-from-nested; sleep 2" >/dev/null
        sleep 5
        test "$(podman logs e2e-logs)" = hello-from-nested
        podman rm -f e2e-logs >/dev/null
        mkdir -p /tmp/e2e-build
        printf "FROM busybox:1.37.0\nRUN echo built > /built\nCMD cat /built\n" > /tmp/e2e-build/Containerfile
        podman build -q -t e2e-built /tmp/e2e-build >/dev/null
        test "$(podman run --rm e2e-built)" = built
    '
)

t_compose() (
    set -e
    sb exec bash -lc '
        set -euo pipefail
        mkdir -p /tmp/e2e-compose && cd /tmp/e2e-compose
        printf "services:\n  web:\n    image: busybox:1.37.0\n    network_mode: host\n    command: sh -c \"echo compose-ok; httpd -f -p 8099 -h /etc\"\n" > compose.yaml
        podman-compose up -d
        sleep 4
        logs="$(podman-compose logs 2>&1)"
        grep -q compose-ok <<<"${logs}"
        test "$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:8099/hostname)" = 200
        podman-compose down
    '
)

t_distrobox() (
    set -e
    sb exec bash -lc '
        set -euo pipefail
        distrobox create --yes -n e2e -i docker.io/library/ubuntu:24.04
        out="$(distrobox enter e2e -- sh -c ". /etc/os-release; echo \"distro=\$ID\"; ls /workspace/a.txt; echo \"root=\$(sudo -n id -u)\"")"
        printf "%s\n" "${out}"
        grep -q "^distro=ubuntu" <<<"${out}"
        grep -q "^root=0" <<<"${out}"
        distrobox rm --force --yes e2e
    '
)

t_snapshots() (
    set -e
    out="$(sb snapshot 2>&1)"
    printf '%s\n' "${out}"
    name="$(sed -n -E 's/^snapshot: .*([0-9]{8}-[0-9]{6}).*/\1/p' <<<"${out}" | sed -n 1p)"
    [[ -n "${name}" ]]
    printf 'changed\n' > "${PROJECT}/a.txt"
    printf 'new\n' > "${PROJECT}/new.txt"
    rm "${PROJECT}/src/app.py"
    sb snapshots
    out="$(sb diff "${name}" 2>&1)"
    printf '%s\n' "${out}"
    grep -qE 'criado +new\.txt' <<<"${out}"
    grep -qE 'alterado +a\.txt' <<<"${out}"
    grep -qE 'apagado +src/app\.py' <<<"${out}"
    out="$(sb diff "${name}" -p -- a.txt 2>&1)"
    grep -q '^+changed' <<<"${out}"
    sleep 1
    sb restore "${name}" --yes -- src/app.py
    test -f "${PROJECT}/src/app.py"
    test "$(sed -n 1p "${PROJECT}/a.txt")" = changed
    sleep 1
    sb restore "${name}" --yes
    test ! -e "${PROJECT}/new.txt"
    test -z "$(git -C "${PROJECT}" status --porcelain)"
)

t_forward() (
    set -e
    sb exec bash -lc '
        set -euo pipefail
        cd /workspace
        (setsid python -m http.server 8123 >/tmp/e2e-http.log 2>&1 &)
        sleep 2
        test "$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:8123/a.txt)" = 200
    '
    sb forward 18123:8123
    sleep 2
    test "$(curl -s -m 10 http://127.0.0.1:18123/a.txt)" = hello
    listening="$(ss -ltnH)"
    grep -E ':18123\b' <<<"${listening}"
    grep -qE '127\.0\.0\.1:18123\b' <<<"${listening}"
    elsewhere="$(grep -E ':18123\b' <<<"${listening}" | grep -v '127\.0\.0\.1:18123' || true)"
    [[ -z "${elsewhere}" ]] || { echo 'a porta foi publicada fora do loopback'; exit 1; }
    sb forward
)

t_isolate() (
    set -e
    sb isolate
    sb exec bash -lc '
        set -euo pipefail
        cd /workspace
        echo from-agent > iso.txt
        echo edited >> a.txt
        sudo sh -c "echo root-owned > /workspace/root.txt"
    '
    # Nada chegou ao projeto.
    test ! -e "${PROJECT}/iso.txt"
    test "$(wc -l < "${PROJECT}/a.txt")" = 1
    out="$(sb apply -n 2>&1)"
    printf '%s\n' "${out}"
    grep -qE 'criar +iso\.txt' <<<"${out}"
    grep -qE 'alterar +a\.txt' <<<"${out}"
    sb apply --yes iso.txt root.txt
    test "$(sed -n 1p "${PROJECT}/iso.txt")" = from-agent
    # O arquivo que o root do container criou chega ao projeto com o dono do host.
    test "$(stat -c %u:%g "${PROJECT}/root.txt")" = "$(id -u):$(id -g)"
    test "$(wc -l < "${PROJECT}/a.txt")" = 1
    sb discard --yes
    out="$(sb exec bash -lc 'wc -l < /workspace/a.txt')"
    test "${out}" = 1
)

t_isolate_off() (
    set -e
    sb forward --off
    listening="$(ss -ltnH)"
    if grep -qE ':18123\b' <<<"${listening}"; then
        echo 'a porta continua publicada'
        exit 1
    fi
    sb isolate off
    sb exec bash -lc 'test "$(findmnt -no TARGET /workspace)" = /workspace && test -f /workspace/iso.txt'
)

t_packages() (
    set -e
    if sb packages add 'bad;name'; then
        echo 'um nome de pacote inválido foi aceito'
        exit 1
    fi
    sb packages add tree aur/shellcheck-bin
    out="$(sb packages)"
    printf '%s\n' "${out}"
    grep -q 'aur/shellcheck-bin' <<<"${out}"
    sb exec bash -lc '
        set -euo pipefail
        tree --version
        shellcheck --version
        pacman -Q tree shellcheck-bin
        test ! -e /tmp/aur
    '
    sb packages remove tree aur/shellcheck-bin
    sb exec bash -lc 'if command -v shellcheck; then echo "o pacote removido continua na imagem"; exit 1; fi'
)

t_detach() (
    set -e
    sb ai --detach
    sleep 10
    out="$(sb exec bash -lc 'tmux ls; pgrep -a opencode')"
    printf '%s\n' "${out}"
    grep -q '^ai:' <<<"${out}"
    grep -q 'opencode' <<<"${out}"
    sb exec bash -lc 'tmux kill-server'
)

t_status() (
    set -e
    out="$(sb status 2>&1)"
    printf '%s\n' "${out}"
    grep -q 'healthy' <<<"${out}"
    grep -q 'firewall: pacotes rejeitados' <<<"${out}"
    sb config >/dev/null
)

wayland_sockets() { find "${XDG_RUNTIME_DIR}" -maxdepth 1 -type s -name 'wayland-*' -printf '%f\n' 2>/dev/null | sort; }
x11_sockets() { find /tmp/.X11-unix -maxdepth 1 -type s -name 'X*' -printf '%f\n' 2>/dev/null | sort; }

# Sem subshell: as variáveis da sessão gráfica valem para as etapas seguintes.
# O socket Wayland e o display X11 são os que apareceram depois que o
# compositor subiu. O sway sem tela tem um output virtual, desenha por
# software e mantém o seat padrão, que clientes como o foot exigem; o weston
# sem tela não tem seat.
gui_session() {
    local socket="" display="" wayland_before x11_before
    [[ -n "${XDG_RUNTIME_DIR:-}" && -d "${XDG_RUNTIME_DIR}" ]] \
        || { echo 'XDG_RUNTIME_DIR não existe: não há sessão de usuário'; return 1; }
    unset WAYLAND_DISPLAY DISPLAY XAUTHORITY PULSE_SERVER
    wayland_before="$(wayland_sockets)"
    x11_before="$(x11_sockets)"
    if command -v sway >/dev/null; then
        WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman \
            sway --config /dev/null --verbose >"${LOG_DIR}/compositor.log" 2>&1 &
    elif command -v weston >/dev/null; then
        weston --backend=headless --xwayland --idle-time=0 >"${LOG_DIR}/compositor.log" 2>&1 &
    else
        echo 'nem o sway nem o weston estão instalados'
        return 1
    fi
    compositor_pid=$!
    for _ in $(seq 1 30); do
        socket="$(comm -13 <(printf '%s\n' "${wayland_before}") <(wayland_sockets) | sed -n 1p)"
        [[ -z "${socket}" ]] || break
        sleep 1
    done
    for _ in $(seq 1 10); do
        display="$(comm -13 <(printf '%s\n' "${x11_before}") <(x11_sockets) | sed -n 1p)"
        [[ -z "${display}" ]] || break
        sleep 1
    done
    sed -n '1,80p' "${LOG_DIR}/compositor.log"
    [[ -n "${socket}" ]] || { echo 'o compositor não criou um socket Wayland'; return 1; }
    export WAYLAND_DISPLAY="${socket}"
    if [[ -n "${display}" ]]; then
        export DISPLAY=":${display#X}"
    else
        echo 'AVISO: o Xwayland não subiu; o X11 fica fora do teste'
    fi
    systemctl --user daemon-reload || true
    systemctl --user start pipewire.socket || echo 'AVISO: pipewire.socket não iniciou'
    for _ in $(seq 1 10); do
        [[ ! -S "${XDG_RUNTIME_DIR}/pipewire-0" ]] || break
        sleep 1
    done
    printf 'WAYLAND_DISPLAY=%s DISPLAY=%s PipeWire=%s render node=%s\n' "${WAYLAND_DISPLAY}" "${DISPLAY:-ausente}" \
        "$([[ -S "${XDG_RUNTIME_DIR}/pipewire-0" ]] && echo sim || echo não)" \
        "$([[ -e /dev/dri/renderD128 ]] && echo sim || echo não)"
}

# $@: opções do perfil (--gpu, ...).
t_gui_verify() (
    set -e
    out="$(sb gui-verify "$@" 2>&1)"
    printf '%s\n' "${out}"
    grep -q '^Wayland connection: ok' <<<"${out}"
    if [[ -n "${DISPLAY:-}" ]]; then
        grep -q '^X11 connection: ok' <<<"${out}"
    fi
    if [[ -S "${XDG_RUNTIME_DIR}/pipewire-0" ]]; then
        grep -q '^PipeWire connection: ok' <<<"${out}"
    fi
    grep -q '^All requested checks passed' <<<"${out}"
)

# Clientes de verdade: o foot abre uma janela no compositor e sai; o xeyes
# (X11) fica aberto até o timeout encerrá-lo.
t_gui_apps() (
    set -e
    sb gui -- bash -lc '
        set -uo pipefail
        globals="$(wayland-info 2>/dev/null)"
        if grep -q wl_seat <<<"${globals}"; then
            timeout 20 foot -e true || { echo "o foot não abriu uma janela Wayland"; exit 1; }
            echo "foot: janela Wayland aberta e fechada"
        else
            echo "AVISO: o compositor de teste não tem seat; o foot fica fora do teste"
        fi
        if [[ -n "${DISPLAY:-}" ]]; then
            rc=0
            timeout 5 xeyes || rc=$?
            [[ "${rc}" == 124 ]] || { echo "o xeyes saiu com ${rc}"; exit 1; }
            echo "xeyes: janela X11 aberta até o timeout"
        fi
    '
)

t_gui_gpu() (
    set -e
    ls -l /dev/dri/renderD128
    t_gui_verify --gpu
    sb exec bash -lc '
        set -euo pipefail
        id
        ls -l /dev/dri
        test -c /dev/dri/renderD128
        test -r /dev/dri/renderD128
        test -w /dev/dri/renderD128
    '
)

t_cleanup() (
    set -e
    sb down
    sb rm --yes
    left="$(podman ps -a --filter label=ai.sandbox.role --format '{{.Names}}')"
    [[ -z "${left}" ]] || { printf 'containers que sobraram:\n%s\n' "${left}"; exit 1; }
)

step 'host' host_info
step 'projeto descartável' make_project
step 'doctor' t_doctor
step 'build da imagem' t_build
step 'validate (perfil headless)' t_validate
step 'ferramentas da imagem, sudo e dono dos arquivos' t_tools
step 'pacman, pip --user e npm -g' t_install
step 'Podman aninhado: run, logs e build' t_nested
step 'podman-compose' t_compose
step 'distrobox' t_distrobox
step 'snapshot, diff e restore' t_snapshots
step 'forward' t_forward
step 'modo isolado: apply e discard' t_isolate
step 'validate (modo isolado e porta publicada)' t_validate '^PASS +I-61 ' '^PASS +I-62 '
step 'forward --off e isolate off' t_isolate_off
step 'packages: repositórios oficiais e AUR' t_packages
step 'ai --detach' t_detach
step 'status e config' t_status
if [[ "${E2E_GUI:-0}" == 1 ]]; then
    step 'sessão gráfica de teste (compositor sem tela, Xwayland, PipeWire)' gui_session
    step 'gui-verify' t_gui_verify
    step 'validate (perfil gui)' t_validate 'perfil: gui$'
    step 'aplicativos gráficos (foot e xeyes)' t_gui_apps
    if [[ -e /dev/dri/renderD128 ]]; then
        step 'gui-verify --gpu' t_gui_gpu
        step 'validate (perfil gui-gpu)' t_validate 'perfil: gui-gpu$'
    else
        printf 'SKIP    gui-verify --gpu (este host não tem /dev/dri/renderD128)\n'
    fi
    [[ -z "${compositor_pid}" ]] || kill "${compositor_pid}" 2>/dev/null || true
fi
step 'down e rm' t_cleanup

printf '\n%d etapa(s), %d com falha\n' "${step_no}" "${#failures[@]}"
if [[ "${#failures[@]}" -gt 0 ]]; then
    printf '    %s\n' "${failures[@]}"
    exit 1
fi
