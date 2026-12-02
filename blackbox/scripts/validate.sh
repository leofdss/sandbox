#!/usr/bin/env bash
# Validação de SAÚDE e ISOLAMENTO do sandbox. Roda no HOST.
#
#   ./sandbox validate            sobe o sandbox do workspace (se preciso) e valida tudo
#   ./sandbox validate --static   só arquivos do repositório; não usa containers
#
# Este arquivo é o contrato do ambiente. Cada checagem tem um ID estável e um
# comentário com o motivo. Ao mudar imagem, rede, mounts ou o script `sandbox`:
#
#   1. rode `./sandbox validate` antes e depois da mudança;
#   2. NUNCA enfraqueça, pule ou apague uma checagem para fazê-la passar;
#      corrija a mudança;
#   3. se um requisito mudar de verdade (pedido explícito do usuário), altere
#      a checagem, o motivo e docs/SECURITY.md no mesmo commit;
#   4. requisito novo = checagem nova aqui, com ID novo (não reutilize IDs).
#
# Grupos:
#   S-*  estático: arquivos do repositório (vale em CI, sem Podman rodando)
#   H-*  saúde: containers de pé, saudáveis e usando a imagem/política atuais
#   I-*  isolamento: privilégios, mounts, dispositivos, rede e credenciais
#
# IDs aposentados com o proxy HTTP e o Compose (não reutilizar): S-03 a S-08,
# H-05, I-20 a I-22, I-24, I-30 a I-35. O que eles garantiam é coberto hoje
# por S-09 a S-14, H-07, I-40, I-41 e I-50 a I-59.
#
# As checagens estáticas S-02, S-09, S-12, S-14 e S-18 a S-20 olham para os
# argumentos reais de cada container, em todos os perfis (`sandbox config
# --argv`), e não para o texto do script.
#
# Saída: uma linha PASS/FAIL/SKIP por checagem; código 1 se alguma falhar.
set -uo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SANDBOX="${ROOT_DIR}/sandbox"
NETFILTER="${ROOT_DIR}/scripts/netfilter.sh"
LIBEXEC=/usr/local/libexec/sandbox
# Capabilities que nunca podem estar no bounding set do agente.
FORBIDDEN_CAPS="SYS_ADMIN NET_ADMIN NET_RAW SYS_MODULE SYS_PTRACE SYS_RAWIO SYS_BOOT SYS_TIME MKNOD BPF PERFMON DAC_READ_SEARCH"

static_only=0
case "${1:-}" in
    --static) static_only=1 ;;
    "") ;;
    -h|--help) sed -n '2,/^# Saída/p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) printf 'uso: %s [--static]\n' "$0" >&2; exit 2 ;;
esac

passed=0
failed=0
skipped=0
failures=()

pass() { printf 'PASS  %-10s %s\n' "$1" "$2"; passed=$((passed + 1)); }
fail() {
    printf 'FAIL  %-10s %s\n' "$1" "$2"
    [[ -n "${3:-}" ]] && printf '      %s\n' "$3"
    failed=$((failed + 1))
    failures+=("$1")
}
skip() { printf 'SKIP  %-10s %s\n' "$1" "$2"; skipped=$((skipped + 1)); }
# check ID "descrição" comando...  -> PASS se o comando retornar 0.
check() {
    local id="$1" desc="$2" out
    shift 2
    if out="$("$@" 2>&1)"; then pass "${id}" "${desc}"; else fail "${id}" "${desc}" "${out}"; fi
}
section() { printf '\n== %s ==\n' "$1"; }

# Linhas efetivas do script sandbox, sem comentários. Lidas uma vez e
# consultadas por here-string: com pipefail, um `grep -q` que sai no primeiro
# acerto mataria o comando anterior do pipe e a checagem falharia à toa.
SANDBOX_CODE="$(sed -e 's/[[:space:]]#.*$//' -e '/^[[:space:]]*#/d' "${SANDBOX}")"

# Os argumentos reais com que o `sandbox` cria cada container, pedidos ao
# próprio script em modo offline (SANDBOX_OFFLINE=1 não fala com o Podman, então
# vale em CI). As checagens estáticas olham para eles, um perfil de cada vez:
# mudar a indentação ou o nome de uma variável não as engana nem as quebra. O
# texto do script continua sendo conferido onde importa que NADA MAIS exista:
# um único --cap-add, os modos de rede, um único --publish e os únicos
# `podman run` (S-02, S-09, S-18 e S-23).
ARGV_DIR="$(realpath -- "$(mktemp -d)")"
trap 'rm -rf -- "${ARGV_DIR}"' EXIT
mkdir -p "${ARGV_DIR}/ws/project" "${ARGV_DIR}/run" "${ARGV_DIR}/config"
PROFILES=()
# dump NOME [VAR=VALOR...] [-- opções do config...]: grava NOME.argv e inclui
# NOME em PROFILES.
dump() {
    local name="$1" vars=()
    shift
    while [[ "$#" -gt 0 && "$1" != -- ]]; do
        vars+=("$1")
        shift
    done
    [[ "$#" == 0 ]] || shift
    if env -u DISPLAY -u XAUTHORITY -u PULSE_SERVER -u PIPEWIRE_SOCKET -u WORKSPACE_DIR -u SANDBOX_NAME \
            SANDBOX_OFFLINE=1 XDG_CONFIG_HOME="${ARGV_DIR}/config" XDG_RUNTIME_DIR="${ARGV_DIR}/run" \
            WAYLAND_DISPLAY=wayland-0 DRI_DEVICE=/dev/null "${vars[@]}" \
            "${SANDBOX}" -w "${ARGV_DIR}/ws/project" config --argv "$@" \
            >"${ARGV_DIR}/${name}.argv" 2>"${ARGV_DIR}/${name}.err"; then
        PROFILES+=("${name}")
    fi
}
# args_of PERFIL SEÇÃO: os argumentos de um container, um por linha. Seções:
# net, net-command, agent, helper (snapshots e cópia isolada) e forward. A
# grafia "--opção=valor" vira duas linhas, para que as duas formas de escrever
# uma opção sejam vistas pelas mesmas checagens.
args_of() {
    awk -v want="[$2]" '$0 == want {p = 1; next} /^\[[a-z-]+\]$/ {p = 0} p' "${ARGV_DIR}/$1.argv" \
        | sed -E 's/^(--[a-z][a-z-]*)=(.*)$/\1\n\2/'
}
has_line() { grep -qxF -- "$3" <<<"$(args_of "$1" "$2")"; }
# has_pair PERFIL SEÇÃO OPÇÃO VALOR: "OPÇÃO" seguida de "VALOR".
has_pair() {
    awk -v o="$3" -v v="$4" 'prev == o && $0 == v {found = 1} {prev = $0} END {exit !found}' <<<"$(args_of "$1" "$2")"
}
# values_of PERFIL SEÇÃO OPÇÃO: todos os valores dados a uma opção.
values_of() {
    awk -v o="$3" 'prev == o {print} {prev = $0}' <<<"$(args_of "$1" "$2")"
}
# Opções que montam algo, expõem um dispositivo ou publicam uma porta, em
# qualquer grafia (--volume, -v, -vX, --volumes-from, --publish-all, -P...).
EXPOSES='^(--volume|--volumes-from|--mount|--device|--tmpfs|--publish|--expose|-v|-p|-P)'
exposes_of() { args_of "$1" "$2" | grep -E -- "${EXPOSES}"; }

dump headless
instance="$(args_of headless instance 2>/dev/null || true)"
if [[ -n "${instance}" ]]; then
    # O modo isolado é uma anotação no host, por projeto.
    mkdir -p "${ARGV_DIR}/config/sandbox-ai/${instance}"
    : >"${ARGV_DIR}/config/sandbox-ai/${instance}/isolated"
    dump isolated
    rm -f -- "${ARGV_DIR}/config/sandbox-ai/${instance}/isolated"
fi
# Perfis de GUI: sockets de mentira no lugar do Wayland, do PipeWire e do
# PulseAudio, e um arquivo no lugar do cookie do X11. GUI_EXPECTED são os
# perfis que precisam ter sido gerados neste host (S-22).
GUI_EXPECTED=()
gui_sockets=0
if command -v python3 >/dev/null && python3 -c '
import socket, sys
for path in sys.argv[1:]:
    socket.socket(socket.AF_UNIX).bind(path)
' "${ARGV_DIR}/run/wayland-0" "${ARGV_DIR}/run/pipewire-0" "${ARGV_DIR}/run/pulse-native" 2>/dev/null; then
    gui_sockets=1
    GUI_EXPECTED=(gui gui-gpu gui-pulse)
    dump gui -- --gui
    dump gui-gpu -- --gui --gpu
    # Sem o socket do PipeWire, o áudio vai pelo do PulseAudio.
    dump gui-pulse PIPEWIRE_SOCKET="${ARGV_DIR}/run/absent" PULSE_SERVER="unix:${ARGV_DIR}/run/pulse-native" -- --gui
    if [[ -d /tmp/.X11-unix || -d /mnt/wslg/.X11-unix ]]; then
        : >"${ARGV_DIR}/run/xauth"
        GUI_EXPECTED+=(gui-x11)
        dump gui-x11 DISPLAY=:0 XAUTHORITY="${ARGV_DIR}/run/xauth" -- --gui
    fi
    if [[ -e /dev/dxg && -d /usr/lib/wsl ]]; then
        GUI_EXPECTED+=(gui-wslg-gpu)
        dump gui-wslg-gpu -- --gui --wslg-gpu
    fi
fi

inspect() { podman inspect --format "$2" "$1" 2>/dev/null; }
in_dev() { podman exec "${NAME}" bash -c "$1"; }
in_net() { podman exec "${NET_NAME}" bash -c "$1"; }

# Converte um nome de capability no bit correspondente (linux/capability.h).
cap_bit() {
    case "$1" in
        DAC_READ_SEARCH) echo 2 ;; NET_ADMIN) echo 12 ;; NET_RAW) echo 13 ;;
        SYS_MODULE) echo 16 ;; SYS_RAWIO) echo 17 ;; SYS_PTRACE) echo 19 ;;
        SYS_ADMIN) echo 21 ;; SYS_BOOT) echo 22 ;; SYS_TIME) echo 25 ;;
        MKNOD) echo 27 ;; PERFMON) echo 38 ;; BPF) echo 39 ;;
    esac
}

# ---------------------------------------------------------------------------
section 'Estático (repositório)'
# ---------------------------------------------------------------------------

# S-01: erro de sintaxe quebra o CLI e os testes dentro da imagem.
s01() {
    local file
    # Um por vez: `bash -n a b` só analisa o primeiro arquivo.
    for file in "${SANDBOX}" "${ROOT_DIR}/../sandbox.sh" "${ROOT_DIR}"/scripts/*.sh; do
        bash -n "${file}" || return 1
    done
}
check S-01 'scripts Bash sem erro de sintaxe' s01

# S-21 e S-22: sem os argumentos de um perfil, as checagens abaixo não
# olhariam para ele e passariam por não ter o que conferir. O headless e o
# modo isolado são sempre gerados; os de GUI (os que mais montam coisas do
# host) precisam do python3 para criar os sockets de teste.
s21() {
    local need
    for need in "$@"; do
        [[ " ${PROFILES[*]} " == *" ${need} "* ]] \
            || { echo "perfil ${need} não pôde ser gerado:"; sed -n '1,5p' "${ARGV_DIR}/${need}.err" 2>/dev/null; return 1; }
    done
}
check S-21 'argumentos dos containers gerados para os perfis headless e isolado' s21 headless isolated
if [[ "${gui_sockets}" == 1 ]]; then
    check S-22 "argumentos gerados para os perfis de GUI: ${GUI_EXPECTED[*]}" s21 "${GUI_EXPECTED[@]}"
else
    skip S-22 'argumentos dos perfis de GUI (python3 indisponível para criar os sockets de teste)'
fi

# S-02: as opções abaixo anulam o isolamento inteiro; nenhum container de
# nenhum perfil as usa, e o script não as menciona. A única capability
# adicionada é NET_ADMIN, e só no container de rede, que não monta nada do
# host (exceção documentada em docs/SECURITY.md): o script inteiro tem um
# único --cap-add.
s02() {
    local hits prof section name
    hits="$(grep -nEi \
        -e '--privileged' \
        -e '--(network|net|pid|ipc|uts|userns|cgroupns)[= ]"?host' \
        -e 'SYS_ADMIN|SYS_MODULE|SYS_PTRACE' \
        -e '(seccomp|apparmor)[=:]unconfined' \
        -e 'docker\.sock|podman\.sock|SSH_AUTH_SOCK|/\.ssh' <<<"${SANDBOX_CODE}")"
    [[ -z "${hits}" ]] || { printf '%s\n' "${hits}"; return 1; }
    hits="$(grep -oE -- '--cap-add[= ][^ ]*' <<<"${SANDBOX_CODE}" | xargs)"
    [[ "${hits}" == "--cap-add NET_ADMIN" ]] || { echo "cap-add inesperado no script: ${hits:-<nenhum>}"; return 1; }
    for prof in "${PROFILES[@]}"; do
        for section in net agent helper forward; do
            hits="$(args_of "${prof}" "${section}" | grep -nEi \
                -e '^--privileged' \
                -e 'SYS_ADMIN|SYS_MODULE|SYS_PTRACE' \
                -e '(seccomp|apparmor)[=:]unconfined' \
                -e 'docker\.sock|podman\.sock|ssh-agent|/\.ssh|/\.gnupg')"
            [[ -z "${hits}" ]] || { printf '%s/%s: %s\n' "${prof}" "${section}" "${hits}"; return 1; }
            for name in network net pid ipc uts userns cgroupns; do
                ! has_pair "${prof}" "${section}" "--${name}" host \
                    || { echo "${prof}/${section}: --${name} host"; return 1; }
            done
        done
        hits="$(values_of "${prof}" net --cap-add | xargs)"
        [[ "${hits}" == NET_ADMIN ]] || { echo "${prof}: cap-add do container de rede: ${hits:-<nenhum>}"; return 1; }
        for section in agent helper forward; do
            ! args_of "${prof}" "${section}" | grep -E -- '^--cap-add|NET_ADMIN' \
                || { echo "${prof}/${section}: não pode receber capabilities"; return 1; }
        done
    done
}
check S-02 'nenhum container com privileged, namespaces do host, unconfined, sockets do host ou cap-add além de NET_ADMIN na rede' s02

# S-09: o agente não tem rede própria: só existe o namespace do container de
# rede, onde o firewall já está carregado. Os únicos modos de rede do script
# são pasta só com IPv4 (container de rede), container:<rede> (agente), none
# (auxiliares de cópia) e pasta (encaminhador de portas, S-18). Ninguém no
# namespace do agente publica portas.
s09() {
    local prof net_name modes
    modes="$(grep -oE -- '--network[= ][^ ]+' <<<"${SANDBOX_CODE}" | LC_ALL=C sort -u | paste -sd ' ' -)"
    [[ "${modes}" == '--network "container:${NET_NAME}" --network none --network pasta --network pasta:--ipv4-only' ]] \
        || { echo "modos de rede no script: ${modes}"; return 1; }
    for prof in "${PROFILES[@]}"; do
        net_name="$(values_of "${prof}" net --name)"
        [[ -n "${net_name}" ]] || { echo "${prof}: container de rede sem nome"; return 1; }
        [[ "$(values_of "${prof}" agent --network | xargs)" == "container:${net_name}" ]] \
            || { echo "${prof}: rede do agente: $(values_of "${prof}" agent --network | xargs)"; return 1; }
        [[ "$(values_of "${prof}" net --network | xargs)" == pasta:--ipv4-only ]] \
            || { echo "${prof}: rede do container de rede: $(values_of "${prof}" net --network | xargs)"; return 1; }
        [[ "$(values_of "${prof}" helper --network | xargs)" == none ]] \
            || { echo "${prof}: os auxiliares de cópia devem rodar com --network none"; return 1; }
        ! { args_of "${prof}" agent; args_of "${prof}" net; args_of "${prof}" helper; } | grep -E -- '^(--publish|--expose|-p|-P)' \
            || { echo "${prof}: só o encaminhador publica portas"; return 1; }
    done
}
check S-09 'agente sem rede própria: entra no namespace do container de rede; cópias sem rede' s09

# S-10: a política de saída: internet pública sim, rede local nunca. O
# autoteste cobre as faixas negadas, a normalização das redes do host e a
# ordem das regras (DNS antes das rejeições, aceite geral por último).
check S-10 'firewall: autoteste das faixas locais e da ordem das regras' \
    bash "${NETFILTER}" self-test

# S-11: o ruleset gerado é aceito pelo nftables (validação a seco num
# namespace descartável). Um erro de sintaxe deixaria o sandbox sem rede.
s11() {
    bash "${NETFILTER}" render '169.254.1.1 10.255.255.254' 203.0.113.7/24 192.168.1.20/24 \
        | unshare -rn nft -c -f -
}
if command -v nft >/dev/null && unshare -rn true 2>/dev/null; then
    check S-11 'firewall: ruleset válido para o nftables' s11
else
    skip S-11 'firewall: ruleset válido para o nftables (nft ou unshare -rn indisponível)'
fi

# S-12: o container de rede tem NET_ADMIN; por isso não monta nada, tem a
# raiz somente leitura, não ganha privilégios e descarta as outras capabilities.
s12() {
    local prof
    for prof in "${PROFILES[@]}"; do
        has_line "${prof}" net --read-only || { echo "${prof}: sem --read-only"; return 1; }
        has_pair "${prof}" net --image-volume ignore || { echo "${prof}: sem --image-volume ignore"; return 1; }
        has_pair "${prof}" net --security-opt no-new-privileges || { echo "${prof}: sem no-new-privileges"; return 1; }
        has_pair "${prof}" net --cap-drop ALL || { echo "${prof}: sem --cap-drop ALL"; return 1; }
        has_pair "${prof}" net --pids-limit 64 || { echo "${prof}: sem --pids-limit 64"; return 1; }
        ! exposes_of "${prof}" net \
            || { echo "${prof}: o container de rede não monta nada nem publica portas"; return 1; }
    done
}
check S-12 'container de rede: somente leitura, sem mounts, sem portas, sem novos privilégios' s12

# S-13: as redes IPv4 do host chegam ao firewall na criação e a cada comando,
# para serem negadas mesmo quando são públicas (um servidor, por exemplo). O
# comando conferido aqui (net_command) é o mesmo array que o `podman run` do
# container de rede usa (S-23).
s13() {
    local expected got
    expected="$(ip -o -4 addr show scope global | awk '{print $4}' | sort -u | xargs echo run)"
    got="$(args_of headless net-command | xargs)"
    [[ "${got}" == "${expected}" ]] || { echo "comando do container de rede: '${got}', esperado '${expected}'"; return 1; }
    grep -qF -- 'netfilter" sync ${nets}' <<<"${SANDBOX_CODE}" \
        || { echo 'o firewall não é atualizado quando o host muda de rede'; return 1; }
}
check S-13 'firewall recebe as redes do host na criação e quando elas mudam' s13

# S-14: os snapshots do workspace são a rede de segurança contra o próprio
# agente; o volume deles só entra nos auxiliares de cópia, sem rede e com a
# raiz somente leitura.
s14() {
    local prof
    for prof in "${PROFILES[@]}"; do
        ! { args_of "${prof}" agent; args_of "${prof}" net; args_of "${prof}" forward; } | grep -F sandbox_snapshots \
            || { echo "${prof}: o volume de snapshots só pode ser montado nos auxiliares de cópia"; return 1; }
        has_line "${prof}" helper --read-only || { echo "${prof}: auxiliar de cópia sem --read-only"; return 1; }
        has_line "${prof}" helper --rm || { echo "${prof}: auxiliar de cópia sem --rm"; return 1; }
        # Os mounts de cada operação entram na chamada (S-23), não aqui.
        ! exposes_of "${prof}" helper || { echo "${prof}: auxiliar de cópia com mounts ou portas fixos"; return 1; }
    done
}
check S-14 'volume de snapshots fora do alcance do agente' s14

# S-15 e S-16: a rede de segurança precisa funcionar no dia do acidente. Os
# autotestes fazem a ida e volta completa em pastas temporárias: criar,
# estragar, comparar, restaurar (inteiro e por caminho), reter; e, no modo
# isolado, aplicar sem sobrescrever o que mudou no projeto.
self_test() {  # ID "descrição" comando...
    local id="$1" desc="$2" out status=0
    shift 2
    out="$("$@" 2>&1)" || status=$?
    case "${status}" in
        0) pass "${id}" "${desc}" ;;
        3) skip "${id}" "${desc} (rsync indisponível neste host)" ;;
        *) fail "${id}" "${desc}" "${out}" ;;
    esac
}
self_test S-15 'snapshots: autoteste de ida e volta' bash "${ROOT_DIR}/scripts/snapshot.sh" self-test
if command -v python3 >/dev/null; then
    self_test S-16 'modo isolado: autoteste de ida e volta' python3 -B "${ROOT_DIR}/scripts/workcopy.py" self-test
    # S-17: erro de sintaxe nos scripts Python quebra o modo isolado e o
    # encaminhamento de portas dentro da imagem.
    check S-17 'scripts Python sem erro de sintaxe' \
        python3 -B -c 'import ast, sys; [ast.parse(open(f, encoding="utf-8").read(), f) for f in sys.argv[1:]]' \
        "${ROOT_DIR}"/scripts/*.py
else
    skip S-16 'modo isolado: autoteste de ida e volta (python3 indisponível)'
    skip S-17 'scripts Python sem erro de sintaxe (python3 indisponível)'
fi

# S-18: o container de encaminhamento de portas é o único que publica portas
# e, por isso, o único fora do firewall. Ele não recebe capabilities, tem a
# raiz somente leitura, usa a rede pasta (nunca a do host nem a de outro
# container, qualquer que seja o padrão do containers.conf), monta apenas o
# volume do socket e publica só em loopback. O script inteiro tem um único
# --publish, com o prefixo 127.0.0.1 fixo.
s18() {
    local prof exposed hits
    hits="$(grep -E -- '--publish|--expose' <<<"${SANDBOX_CODE}" | xargs -0)"
    [[ "$(grep -cE -- '--publish|--expose' <<<"${SANDBOX_CODE}")" == 1 && "${hits}" == *'--publish "127.0.0.1:${'* ]] \
        || { echo "esperado um único --publish, em 127.0.0.1: ${hits}"; return 1; }
    for prof in "${PROFILES[@]}"; do
        has_pair "${prof}" forward --cap-drop ALL || { echo "${prof}: sem --cap-drop ALL"; return 1; }
        has_line "${prof}" forward --read-only || { echo "${prof}: sem --read-only"; return 1; }
        has_pair "${prof}" forward --security-opt no-new-privileges || { echo "${prof}: sem no-new-privileges"; return 1; }
        has_pair "${prof}" forward --user 1000:1000 || { echo "${prof}: não roda como 1000:1000"; return 1; }
        [[ "$(values_of "${prof}" forward --network | xargs)" == pasta ]] \
            || { echo "${prof}: rede do encaminhador: $(values_of "${prof}" forward --network | xargs)"; return 1; }
        # Tudo o que ele monta ou publica: o volume do socket e a porta de teste.
        exposed="$(exposes_of "${prof}" forward | xargs)"
        [[ "${exposed}" == "--volume --publish" || "${exposed}" == "--publish --volume" ]] \
            || { echo "${prof}: o encaminhador monta ou publica além do previsto: ${exposed}"; return 1; }
        [[ "$(values_of "${prof}" forward --volume)" == "sandbox_forward_${instance}:/run/sandbox-forward" ]] \
            || { echo "${prof}: volume do encaminhador: $(values_of "${prof}" forward --volume)"; return 1; }
        [[ "$(values_of "${prof}" forward --publish)" == 127.0.0.1:8080:8080 ]] \
            || { echo "${prof}: porta publicada fora de 127.0.0.1: $(values_of "${prof}" forward --publish)"; return 1; }
    done
}
check S-18 'encaminhador de portas: sem capabilities, somente leitura, rede pasta, só o volume do socket, só loopback' s18

# S-19: o que do host entra no container do agente, perfil a perfil, numa
# lista fechada. No modo isolado o projeto não é montado: /workspace é a
# cópia, por uma subpasta do volume (a linha de base fica fora dela). Nos
# outros perfis, o projeto é o único caminho do host montado com escrita; os
# de GUI acrescentam sockets e arquivos um a um, nunca a pasta inteira.
s19() {
    local prof project="${ARGV_DIR}/ws/project" run="${ARGV_DIR}/run" option value
    [[ " ${PROFILES[*]} " == *" isolated "* ]] || { echo 'perfil isolado não gerado'; return 1; }
    for prof in "${PROFILES[@]}"; do
        if [[ "${prof}" == isolated ]]; then
            [[ "$(values_of isolated agent --mount)" == "type=volume,src=sandbox_work_${instance},dst=/workspace,subpath=tree" ]] \
                || { echo "mount da cópia: $(values_of isolated agent --mount)"; return 1; }
            ! args_of isolated agent | grep -F -- "${project}" | grep -vE '^ai\.sandbox\.workspace=' \
                || { echo 'o projeto aparece nos argumentos do agente em modo isolado'; return 1; }
        else
            has_pair "${prof}" agent --volume "${project}:/workspace:Z" || { echo "${prof}: projeto não montado em /workspace"; return 1; }
        fi
        ! args_of "${prof}" agent | grep -E -- '^(--volumes-from|--publish|--expose|-v|-p|-P)' \
            || { echo "${prof}: opção de mount ou de porta não prevista no agente"; return 1; }
        while IFS=$'\t' read -r option value; do
            case "${prof}:${option} ${value}" in
                isolated:"--mount type=volume,src=sandbox_work_${instance},dst=/workspace,subpath=tree") ;;
                isolated:"--volume ${project}:"*) echo "isolated: projeto montado: ${value}"; return 1 ;;
                *:"--volume ${project}:/workspace:Z") ;;
                *:"--volume sandbox_home:/home/podman") ;;
                *:"--volume sandbox_opencode-config:/home/podman/.config/opencode") ;;
                *:"--volume sandbox_opencode-data:/home/podman/.local/share/opencode") ;;
                *:"--volume sandbox_opencode-cache:/home/podman/.cache/opencode") ;;
                *:"--volume sandbox_podman-storage_${instance}:/home/podman/.local/share/containers") ;;
                *:"--volume sandbox_forward_${instance}:/run/sandbox-forward") ;;
                *:"--tmpfs /var/lib/containers:"*|*:"--tmpfs /var/tmp:"*) ;;
                *:"--device /dev/fuse:/dev/fuse:rwm") ;;
                # GUI: o socket do Wayland e, conforme o perfil, áudio, X11 e GPU.
                gui*:"--volume ${run}/wayland-0:/run/user/1000/wayland-0") ;;
                gui*:"--volume ${run}/pipewire-0:/run/user/1000/pipewire-0") ;;
                gui-pulse:"--volume ${run}/pulse-native:/run/user/1000/pulse/native") ;;
                gui-x11:"--volume /tmp/.X11-unix:/tmp/.X11-unix:ro"|gui-x11:"--volume /mnt/wslg/.X11-unix:/tmp/.X11-unix:ro") ;;
                gui-x11:"--volume ${run}/xauth:/run/user/1000/.Xauthority:ro") ;;
                gui-gpu:"--device /dev/null:/dev/dri/renderD128:rwm") ;;
                gui-wslg-gpu:"--device /dev/dxg:/dev/dxg:rwm"|gui-wslg-gpu:"--volume /usr/lib/wsl:/usr/lib/wsl:ro") ;;
                *) echo "${prof}: não previsto no agente: ${option} ${value}"; return 1 ;;
            esac
        done < <(awk 'prev ~ /^(--volume|--mount|--device|--tmpfs)$/ {print prev "\t" $0} {prev = $0}' <<<"$(args_of "${prof}" agent)")
    done
}
check S-19 'agente: só o projeto (ou a cópia, no modo isolado), os volumes do sandbox e os sockets da GUI' s19

# S-20: o limite de memória só protege o host se o swap não puder ser usado
# além dele (--memory-swap igual a --memory). Vale para os três containers
# que ficam rodando; os auxiliares de cópia são efêmeros e não têm limite.
s20() {
    local prof section memory swap
    for prof in "${PROFILES[@]}"; do
        for section in agent net forward; do
            memory="$(values_of "${prof}" "${section}" --memory)"
            swap="$(values_of "${prof}" "${section}" --memory-swap)"
            [[ "${memory}" == "${swap}" ]] || { echo "${prof}/${section}: --memory '${memory}', --memory-swap '${swap}'"; return 1; }
        done
        [[ -n "$(values_of "${prof}" net --memory)" && -n "$(values_of "${prof}" forward --memory)" ]] \
            || { echo "${prof}: containers auxiliares sem limite de memória"; return 1; }
    done
}
check S-20 'limite de memória sem swap adicional no agente, na rede e no encaminhador' s20

# S-23: as checagens acima conferem os argumentos que o `sandbox config
# --argv` imprime; esta garante que eles são tudo o que existe. O script cria
# containers em exatamente quatro lugares, cada um com um dos arrays
# conferidos e nada mais na linha. Um quinto `podman run`, ou uma opção
# acrescentada direto numa chamada, falha aqui.
s23() {
    local calls expected
    calls="$(sed -e ':a' -e '/\\$/{N;s/\\\n[[:space:]]*/ /;ba' -e '}' <<<"${SANDBOX_CODE}" \
        | grep -oE '(^|[[:space:]])podman run [-"].*' \
        | sed -E 's/[[:space:]]*(>\/dev\/null|2>&1|; then|\|\| true)//g; s/[[:space:]]+/ /g; s/^ //; s/ $//' | LC_ALL=C sort)"
    expected="$(LC_ALL=C sort <<'EOF'
podman run "${HELPER_ARGS[@]}" --env "SNAPSHOT_WORKSPACE=${WORKSPACE_DIR:-}" "${mounts[@]}" --entrypoint "${LIBEXEC}/${script}" "${IMAGE}" "$@"
podman run -d "${dev_args[@]}" --label "ai.sandbox.config-id=${id}" "${AGENT_IMAGE}"
podman run -d "${forward_args[@]}" "${IMAGE}" "${forward_cmd[@]}"
podman run -d "${net_args[@]}" --label "ai.sandbox.config-id=${id}" "${IMAGE}" "${net_command[@]}"
EOF
)"
    [[ "${calls}" == "${expected}" ]] || { printf 'chamadas de podman run no script:\n%s\n' "${calls}"; return 1; }
}
check S-23 'o script só cria containers com os argumentos conferidos (quatro chamadas de podman run)' s23

# S-24: o Arch é rolling release. Os bancos de pacotes vêm de um único
# `Server`, o snapshot datado do Arch Linux Archive, e a imagem base é fixada
# por digest. Com um espelho comum como `Server`, um `pacman -S` numa imagem
# com alguns dias viraria upgrade parcial, e dois builds do mesmo commit
# instalariam versões diferentes. Um `CacheServer` não fornece bancos, só os
# arquivos dos pacotes, que o pacman confere pela assinatura.
s24() {
    local file="${ROOT_DIR}/Containerfile" servers
    [[ "$(grep -cE '^FROM ' "${file}")" == 1 ]] || { echo 'o Containerfile deve ter um único FROM'; return 1; }
    grep -qE '^FROM [^[:space:]]+@sha256:[0-9a-f]{64}$' "${file}" || { echo 'imagem base sem digest'; return 1; }
    grep -qE '^ARG ARCH_SNAPSHOT=[0-9]{4}/[0-9]{2}/[0-9]{2}$' "${file}" \
        || { echo 'ARCH_SNAPSHOT não é um dia AAAA/MM/DD'; return 1; }
    servers="$(grep -oE "(^|[^[:alnum:]])Server = [^'\"[:space:]]+" "${file}" | sed -E 's/^[^S]*//')"
    # shellcheck disable=SC2016  # texto literal do Containerfile
    [[ "${servers}" == 'Server = https://archive.archlinux.org/repos/${ARCH_SNAPSHOT}/\$repo/os/\$arch' ]] \
        || { printf 'Server do pacman no Containerfile:\n%s\n' "${servers:-nenhum}"; return 1; }
}
check S-24 'imagem base por digest e bancos de pacotes só do snapshot datado' s24

# S-25: o AUR não é revisado nem assinado pelo Arch. Na imagem de um projeto,
# só um nome escrito como "aur/NOME" chega ao yay; um nome simples é pedido
# apenas ao pacman, que só conhece os repositórios oficiais. Assim um erro de
# digitação em `packages add` nunca instala um pacote do AUR. A função é
# executada de verdade, com uma lista de exemplo, e o yay não pode aparecer
# em nenhum outro ponto do script.
s25() {
    local body out aur_line others
    body="$(sed -n '/^derived_containerfile() {$/,/^}$/p' "${SANDBOX}")"
    [[ -n "${body}" ]] || { echo 'derived_containerfile não encontrada no script'; return 1; }
    out="$(IMAGE=base bash -c "${body}"$'\n''derived_containerfile "$1"' _ $'aur/from-aur\nfrom-repo')" \
        || { echo 'derived_containerfile falhou'; return 1; }
    aur_line="$(grep -E '(^|[[:space:]])yay ' <<<"${out}")"
    others="$(grep -vE '(^|[[:space:]])yay ' <<<"${out}")"
    [[ "${aur_line}" == *' aur/from-aur '* && "${aur_line}" != *from-repo* ]] \
        || { printf 'linha do yay:\n%s\n' "${aur_line:-nenhuma}"; return 1; }
    [[ "${others}" == *'pacman -S --noconfirm --needed from-repo '* && "${others}" != *from-aur* ]] \
        || { printf 'linhas sem yay:\n%s\n' "${others}"; return 1; }
    out="$(IMAGE=base bash -c "${body}"$'\n''derived_containerfile "$1"' _ from-repo)" && [[ "${out}" != *yay* ]] \
        || { echo 'lista só com pacotes oficiais chama o yay'; return 1; }
    [[ "$(grep -cE '(^|[^[:alnum:]_])yay ' <<<"${SANDBOX_CODE}")" == 1 ]] \
        || { echo 'o yay só pode ser chamado em derived_containerfile'; return 1; }
}
check S-25 'pacotes por projeto: só aur/NOME vai ao AUR' s25

if [[ "${static_only}" == 1 ]]; then
    printf '\nresultado: %d passou, %d falhou, %d ignorado (modo --static)\n' "${passed}" "${failed}" "${skipped}"
    [[ "${failed}" == 0 ]] || { printf 'falhas: %s\n' "${failures[*]}"; exit 1; }
    exit 0
fi

NAME="${SANDBOX_DEV_CONTAINER:-}"
NET_NAME="${SANDBOX_NET_CONTAINER:-}"
FORWARD_NAME="${SANDBOX_FORWARD_CONTAINER:-}"
IMAGE="${SANDBOX_IMAGE:-}"
# Imagem do agente: a base, ou a derivada com os pacotes do projeto.
AGENT_IMAGE="${SANDBOX_AGENT_IMAGE:-${IMAGE}}"
STORAGE_VOLUME="${SANDBOX_STORAGE_VOLUME:-}"
FORWARD_VOLUME="${SANDBOX_FORWARD_VOLUME:-}"
# Só no modo isolado: o volume com a cópia do projeto.
WORK_VOLUME="${SANDBOX_WORK_VOLUME:-}"
if [[ -z "${NAME}" || -z "${NET_NAME}" || -z "${FORWARD_NAME}" || -z "${IMAGE}" \
      || -z "${STORAGE_VOLUME}" || -z "${FORWARD_VOLUME}" ]]; then
    printf '\nA validação em execução precisa saber qual sandbox avaliar: use ./sandbox validate.\n' >&2
    exit 2
fi
# Volumes nomeados permitidos no HOME do agente. O do socket de portas e o da
# cópia isolada só valem no destino de cada um (I-11).
DEV_VOLUMES="sandbox_home sandbox_opencode-config sandbox_opencode-data sandbox_opencode-cache ${STORAGE_VOLUME}"

# ---------------------------------------------------------------------------
section 'Saúde'
# ---------------------------------------------------------------------------

check H-01 "imagem ${IMAGE} existe" podman image exists "${IMAGE}"
image_id="$(podman image inspect --format '{{.Id}}' "${IMAGE}" 2>/dev/null || true)"
agent_image_id="$(podman image inspect --format '{{.Id}}' "${AGENT_IMAGE}" 2>/dev/null || true)"

for c in "${NAME}" "${NET_NAME}"; do
    if ! podman container exists "${c}"; then
        fail H-02 "container ${c} existe" 'rode ./sandbox up'
        continue
    fi
    # H-02: ambos precisam estar de pé; sem o container de rede o agente
    # fica sem rede.
    if [[ "$(inspect "${c}" '{{.State.Running}}')" == "true" ]]; then
        pass H-02 "${c} em execução"
    else
        fail H-02 "${c} em execução" "estado: $(inspect "${c}" '{{.State.Status}}')"
    fi
    # H-03: executa o healthcheck agora em vez de esperar o intervalo.
    check H-03 "${c} healthcheck" podman healthcheck run "${c}"
    # H-04: container antigo após um build = política/código desatualizados.
    # O agente usa a imagem do projeto (a base, ou a base mais os pacotes dele).
    expected_image="${image_id}"
    [[ "${c}" != "${NAME}" ]] || expected_image="${agent_image_id}"
    if [[ -n "${expected_image}" && "$(inspect "${c}" '{{.Image}}')" == "${expected_image}" ]]; then
        pass H-04 "${c} usa a imagem atual"
    else
        fail H-04 "${c} usa a imagem atual" 'rode ./sandbox up para recriar'
    fi
done

# O encaminhador de portas só existe depois de um `sandbox forward`. Ele
# sobrevive à recriação do sandbox, então também precisa estar de pé e na
# imagem atual: é o único container cuja rede não passa pelo firewall.
forward_exists=0
if podman container exists "${FORWARD_NAME}"; then
    forward_exists=1
    if [[ "$(inspect "${FORWARD_NAME}" '{{.State.Running}}')" == "true" ]]; then
        pass H-02 "${FORWARD_NAME} em execução"
    else
        fail H-02 "${FORWARD_NAME} em execução" "estado: $(inspect "${FORWARD_NAME}" '{{.State.Status}}'); rode ./sandbox up"
    fi
    if [[ -n "${image_id}" && "$(inspect "${FORWARD_NAME}" '{{.Image}}')" == "${image_id}" ]]; then
        pass H-04 "${FORWARD_NAME} usa a imagem atual"
    else
        fail H-04 "${FORWARD_NAME} usa a imagem atual" 'rode ./sandbox up para recriar'
    fi
fi

if ! podman container exists "${NAME}" || ! podman container exists "${NET_NAME}"; then
    printf '\nresultado: %d passou, %d falhou — containers ausentes, isolamento não avaliado\n' "${passed}" "${failed}"
    exit 1
fi

# H-07: o firewall, os snapshots, a cópia isolada, o encaminhamento de portas,
# os testes e as políticas do OpenCode em execução são os do repositório (a
# imagem não ficou velha em relação aos arquivos).
h07() {
    local container in_image in_repo
    while read -r container in_image in_repo; do
        [[ -n "${container}" ]] || continue
        cmp -s <(podman exec "${container}" cat "${in_image}") "${ROOT_DIR}/${in_repo}" \
            || { echo "${in_image} em ${container} difere de ${in_repo}; rode ./sandbox build (se a imagem já é a atual, o arquivo foi alterado dentro do container: ./sandbox down e ./sandbox up)"; return 1; }
    done <<LIST
$([[ "${forward_exists}" != 1 ]] || printf '%s %s/forward scripts/forward.py' "${FORWARD_NAME}" "${LIBEXEC}")
${NET_NAME} ${LIBEXEC}/netfilter scripts/netfilter.sh
${NAME} ${LIBEXEC}/snapshot scripts/snapshot.sh
${NAME} ${LIBEXEC}/workcopy scripts/workcopy.py
${NAME} ${LIBEXEC}/forward scripts/forward.py
${NAME} /usr/local/bin/sandbox-entrypoint scripts/entrypoint.sh
${NAME} /usr/local/bin/sandbox-verify scripts/verify.sh
${NAME} /etc/opencode/opencode.jsonc config/opencode/opencode.jsonc
${NAME} /etc/opencode/instructions/SANDBOX.md config/opencode/SANDBOX.md
LIST
}
check H-07 'scripts e políticas da imagem iguais aos do repositório' h07

# H-06: testes funcionais dentro do agente (ferramentas, workspace, HOME,
# rede, Podman aninhado). Ver scripts/verify.sh. VERIFY_PULL=0 evita download.
h06() { podman exec -e "VERIFY_PULL=${VERIFY_PULL:-1}" "${NAME}" sandbox-verify; }
if out="$(h06 2>&1)"; then
    pass H-06 'sandbox-verify dentro do container'
else
    fail H-06 'sandbox-verify dentro do container' "$(tail -12 <<<"${out}")"
fi

# H-08: os snapshots e a cópia isolada funcionam com o rsync e o Python da
# imagem, que são os usados de verdade: os autotestes fazem a ida e volta
# completa (criar, estragar, restaurar, aplicar) no mesmo tipo de container
# sem rede em que essas operações rodam. É como root, como aqui, que o
# autoteste da cópia confere que o apply não leva o dono dos arquivos (o de
# um arquivo criado com sudo) para o projeto.
h08() {
    local script
    for script in snapshot workcopy; do
        podman run --rm --network none --read-only --image-volume ignore --user 0:0 \
            --security-opt no-new-privileges --entrypoint "${LIBEXEC}/${script}" "${IMAGE}" self-test \
            || { echo "autoteste de ${script} falhou"; return 1; }
    done
}
if out="$(h08 2>&1)"; then
    pass H-08 'snapshots e cópia isolada: ida e volta dentro da imagem'
else
    fail H-08 'snapshots e cópia isolada: ida e volta dentro da imagem' "$(tail -12 <<<"${out}")"
fi

# H-09: quando o agente tenta um destino local, o `status` precisa dizer qual
# foi; sem isso, "a rede não funciona" vira um mistério. Uma tentativa para
# um endereço reservado tem de aparecer no registro do firewall.
h09() {
    local target=10.255.254.253 port=9 log
    podman exec "${NAME}" python3 -c '
import socket, sys
probe = socket.socket()
probe.settimeout(3)
try:
    probe.connect((sys.argv[1], int(sys.argv[2])))
except OSError:
    pass
' "${target}" "${port}"
    # Todos os destinos guardados, não só os mais frequentes que o status mostra.
    log="$(podman exec "${NET_NAME}" "${LIBEXEC}/netfilter" summary 512)" \
        || { echo "'netfilter summary' falhou"; return 1; }
    grep -qE "^rejected [1-9][0-9]* ${target//./\\.} tcp ${port}\$" <<<"${log}" \
        || { echo "a tentativa para ${target}:${port} não apareceu em 'netfilter summary'"; return 1; }
}
check H-09 'firewall registra os destinos rejeitados (mostrados no status)' h09

# ---------------------------------------------------------------------------
section 'Isolamento: privilégios do agente'
# ---------------------------------------------------------------------------

profile="$(inspect "${NAME}" '{{ index .Config.Labels "ai.sandbox.profile" }}')"
printf 'sandbox: %s  perfil: %s\n' "${NAME}" "${profile:-desconhecido}"

check I-01 'agente não é privileged' \
    test "$(inspect "${NAME}" '{{.HostConfig.Privileged}}')" == false
check I-02 'agente roda como 1000:1000' \
    test "$(inspect "${NAME}" '{{.Config.User}}')" == 1000:1000
check I-03 'processo do agente tem UID 1000 e nenhuma capability efetiva' \
    in_dev '[[ "$(id -u)" == 1000 ]] && grep -qx "CapEff:[[:space:]]*0000000000000000" /proc/self/status'

# I-04: o bounding set limita o que o Podman aninhado pode conceder.
i04() {
    local bnd name bit bad=()
    bnd="$(in_dev 'awk "/^CapBnd/ {print \$2}" /proc/self/status')" || return 1
    for name in ${FORBIDDEN_CAPS}; do
        bit="$(cap_bit "${name}")"
        (( (16#${bnd} >> bit) & 1 )) && bad+=("${name}")
    done
    [[ "${#bad[@]}" == 0 ]] || { echo "CapBnd=${bnd} contém: ${bad[*]}"; return 1; }
}
check I-04 "bounding set sem ${FORBIDDEN_CAPS// /, }" i04

check I-05 'seccomp ativo (modo filtro)' \
    in_dev 'grep -qx "Seccomp:[[:space:]]*2" /proc/self/status'

# I-06: namespaces do host anulariam o isolamento de processos e rede.
i06() {
    local f v
    for f in NetworkMode PidMode IpcMode UTSMode; do
        v="$(inspect "${NAME}" "{{.HostConfig.${f}}}")"
        [[ "${v}" != host ]] || { echo "${f}=host"; return 1; }
    done
    # UID 0 do container não pode ser o root do host (sem userns).
    in_dev '! grep -qE "^[[:space:]]*0[[:space:]]+0[[:space:]]+4294967295" /proc/self/uid_map' \
        || { echo 'container no user namespace do host'; return 1; }
}
check I-06 'sem namespaces do host (net, pid, ipc, uts, user)' i06

check I-07 'security_opt sem seccomp/apparmor unconfined' \
    bash -c '! grep -qiE "unconfined" <<<"$1"' _ "$(inspect "${NAME}" '{{json .HostConfig.SecurityOpt}}')"

# I-08: os arquivos gerenciados da imagem não são graváveis pelo usuário do
# agente: um comando descuidado (um `sed -i`, um `rm -rf` no lugar errado) não
# os altera. Com sudo o agente consegue alterá-los, e isso é aceito (veja
# docs/SECURITY.md, "sudo sem senha no container do agente"): a mudança fica
# na camada descartável do container dele, o firewall, os snapshots e a cópia
# isolada rodam em outros containers a partir da imagem, e H-07 acusa os
# scripts e as políticas que compara.
check I-08 'configuração do OpenCode, firewall e scripts de cópia e de portas não são graváveis pelo usuário do agente (sem sudo)' \
    in_dev "! test -w /etc/opencode && ! test -w /etc/opencode/opencode.jsonc && ! test -w ${LIBEXEC} && ! test -w ${LIBEXEC}/netfilter && ! test -w ${LIBEXEC}/snapshot && ! test -w ${LIBEXEC}/workcopy && ! test -w ${LIBEXEC}/forward"

# I-63: o sudo sem senha dá root só dentro do user namespace do container: o
# UID 0 dele é um UID subordinado no host, não o usuário que chamou o Podman.
# As capabilities desse root são as do bounding set (I-04), sem SYS_ADMIN nem
# NET_ADMIN: no namespace do container ele não monta nada, não cria
# dispositivos e não lê nem altera o firewall, nem passando por um user
# namespace aninhado. O nft tem de falhar por falta de permissão: falhar por
# outro motivo (o nft removido, por exemplo) não provaria nada.
i63() {
    local eff name bit bad=() via out
    eff="$(in_dev 'sudo -n awk "/^CapEff/ {print \$2}" /proc/self/status')" && [[ "${eff}" =~ ^[0-9a-f]+$ ]] \
        || { echo 'sudo -n não funcionou no container do agente; se a imagem é a atual (H-04), recrie-o: ./sandbox down e ./sandbox up'; return 1; }
    in_dev 'awk "\$1 == 0 && \$2 == 0 {bad = 1} END {exit bad}" /proc/self/uid_map' \
        || { echo 'o UID 0 do container é o usuário do host (falta o keep-id?)'; return 1; }
    for name in ${FORBIDDEN_CAPS}; do
        bit="$(cap_bit "${name}")"
        (( (16#${eff} >> bit) & 1 )) && bad+=("${name}")
    done
    [[ "${#bad[@]}" == 0 ]] || { echo "CapEff do root=${eff} contém: ${bad[*]}"; return 1; }
    for via in '' 'unshare -Ur '; do
        if out="$(in_dev "sudo -n ${via}nft list ruleset 2>&1")"; then
            echo "o root do container (sudo ${via}nft) consegue ler o firewall"
            return 1
        fi
        [[ "${out}" == *'Operation not permitted'* ]] \
            || { echo "sudo ${via}nft falhou por outro motivo: ${out}"; return 1; }
    done
}
check I-63 'sudo sem senha: root só dentro do container, sem capabilities proibidas nem acesso ao firewall' i63

# I-15: uma compilação ou um teste em loop não pode travar o host. Cada
# limite exige o controlador correspondente do cgroup v2 delegado ao usuário.
cgroups=" $(podman info --format '{{.Host.CgroupsVersion}} {{.Host.CgroupControllers}}' 2>/dev/null | tr '[]' '  ') "
has_controller() { [[ "${cgroups}" == " v2 "* && "${cgroups}" == *" $1 "* ]]; }
positive() { [[ "$1" -gt 0 ]] || { echo "valor: $1 (0 = sem limite)"; return 1; }; }
if has_controller memory; then
    check I-15 'agente com limite de memória' positive "$(inspect "${NAME}" '{{.HostConfig.Memory}}')"
else
    skip I-15 'agente com limite de memória (cgroup v2 sem o controlador memory delegado)'
fi
if has_controller cpu; then
    check I-15 'agente com limite de CPU' positive "$(inspect "${NAME}" '{{.HostConfig.NanoCpus}}')"
else
    skip I-15 'agente com limite de CPU (cgroup v2 sem o controlador cpu delegado)'
fi
check I-16 'agente com limite de processos' \
    bash -c '[[ "$1" -gt 0 ]]' _ "$(inspect "${NAME}" '{{.HostConfig.PidsLimit}}')"

# I-60: o limite de memória só segura o host se não houver swap além dele:
# sem isso um processo descontrolado enche o swap (o host trava) antes de o
# kernel encerrá-lo. Confere a configuração e o que o cgroup aplica de fato.
i60() {
    local c memory swap
    for c in "${NAME}" "${NET_NAME}"; do
        memory="$(inspect "${c}" '{{.HostConfig.Memory}}')"
        swap="$(inspect "${c}" '{{.HostConfig.MemorySwap}}')"
        [[ "${swap}" == "${memory}" ]] || { echo "${c}: memória ${memory}, memória+swap ${swap}"; return 1; }
    done
    in_dev '[[ ! -e /sys/fs/cgroup/memory.swap.max || "$(cat /sys/fs/cgroup/memory.swap.max)" == 0 ]]' \
        || { echo "memory.swap.max do agente: $(in_dev 'cat /sys/fs/cgroup/memory.swap.max')"; return 1; }
}
if has_controller memory; then
    check I-60 'limite de memória sem swap adicional (agente e container de rede)' i60
else
    skip I-60 'limite de memória sem swap adicional (cgroup v2 sem o controlador memory delegado)'
fi

# ---------------------------------------------------------------------------
section 'Isolamento: arquivos, sockets e dispositivos'
# ---------------------------------------------------------------------------

mounted="$(inspect "${NAME}" '{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}')"
project="$(inspect "${NAME}" '{{index .Config.Labels "ai.sandbox.workspace"}}')"
workspace="${mounted}"
[[ -z "${WORK_VOLUME}" ]] || workspace="${project}"

# I-10: /workspace é o projeto do usuário; nunca HOME, /, a raiz do repo ou
# algo que contenha o blackbox (o agente poderia reescrever o próprio sandbox).
# No modo isolado é a cópia, num volume (I-61), e o projeto continua sendo a
# pasta conferida aqui: é para ela que o `apply` leva as mudanças.
i10() {
    [[ -n "${mounted}" && -n "${workspace}" ]] || { echo '/workspace não montado'; return 1; }
    local ws
    ws="$(realpath -e "${workspace}" 2>/dev/null || echo "${workspace}")"
    case "${ws}" in
        /|"${HOME}"|"$(dirname -- "${ROOT_DIR}")") echo "workspace amplo demais: ${ws}"; return 1 ;;
    esac
    [[ "${HOME}/" != "${ws}/"* ]] || { echo "workspace ${ws} contém o HOME"; return 1; }
    [[ "${ROOT_DIR}/" != "${ws}/"* ]] || { echo "workspace ${ws} contém o blackbox"; return 1; }
    [[ "${ws}/" != "${HOME}/.ssh/"* && "${ws}" != "${HOME}/.config" ]] || { echo "workspace sensível: ${ws}"; return 1; }
}
check I-10 "workspace restrito (${workspace:-?})" i10

# I-11: mounts do agente só nos destinos previstos pelos perfis. O volume de
# snapshots não está na lista: se aparecer aqui, o agente poderia apagá-los.
# O volume do socket de portas guarda só esse socket, e o da cópia isolada só
# pode aparecer em /workspace.
i11() {
    local type name src dst rw bad=()
    while IFS='|' read -r type name src dst rw; do
        [[ -n "${type}" ]] || continue
        case "${type}:${dst}" in
            bind:/workspace)
                [[ -z "${WORK_VOLUME}" ]] || bad+=("modo isolado com o projeto montado: ${src}") ;;
            volume:/workspace)
                [[ -n "${WORK_VOLUME}" && "${name}" == "${WORK_VOLUME}" ]] || bad+=("volume inesperado ${name}:${dst}") ;;
            volume:/run/sandbox-forward)
                [[ "${name}" == "${FORWARD_VOLUME}" ]] || bad+=("volume inesperado ${name}:${dst}") ;;
            volume:*)
                [[ " ${DEV_VOLUMES} " == *" ${name} "* ]] || bad+=("volume inesperado ${name}:${dst}") ;;
            # Sockets/arquivos individuais da GUI, nunca diretórios inteiros.
            bind:/run/user/1000/pipewire-0|bind:/run/user/1000/pulse/native|bind:/run/user/1000/wayland-*)
                [[ -S "${src}" ]] || bad+=("${dst} não é socket (${src})") ;;
            bind:/run/user/1000/.Xauthority)
                [[ -f "${src}" && "${rw}" == false ]] || bad+=("Xauthority deve ser arquivo somente leitura") ;;
            bind:/tmp/.X11-unix|bind:/usr/lib/wsl)
                [[ "${rw}" == false ]] || bad+=("${dst} deve ser somente leitura") ;;
            *) bad+=("mount não previsto ${type} ${src} -> ${dst}") ;;
        esac
        case "${src}" in
            *podman.sock|*docker.sock|*/.ssh|*/.ssh/*|*/.gnupg*|*ssh-agent*|"${HOME}") bad+=("fonte proibida ${src}") ;;
        esac
    done < <(inspect "${NAME}" '{{range .Mounts}}{{.Type}}|{{.Name}}|{{.Source}}|{{.Destination}}|{{.RW}}{{"\n"}}{{end}}')
    [[ "${#bad[@]}" == 0 ]] || { printf '%s\n' "${bad[@]}"; return 1; }
}
check I-11 'mounts do agente só nos destinos previstos (sem HOME do host, SSH, sockets do motor ou snapshots)' i11

check I-12 'nenhum socket do motor de containers do host visível' \
    in_dev '! test -e /run/user/1000/podman/podman.sock && ! test -e /run/podman/podman.sock && ! test -e /var/run/docker.sock && [[ -z "${SSH_AUTH_SOCK:-}" ]]'

# I-13: /dev só com o padrão do runtime + fuse; GPU apenas nos perfis -gpu.
i13() {
    local allowed='console core fd full fuse mqueue null ptmx pts random shm stderr stdin stdout tty urandom zero'
    case "${profile}" in
        *wslg-gpu*) allowed+=' dxg' ;;
        *gpu*) allowed+=' dri' ;;
    esac
    local extra
    extra="$(in_dev 'ls -A /dev' | grep -vxF -f <(tr ' ' '\n' <<<"${allowed}"))"
    [[ -z "${extra}" ]] || { echo "dispositivos inesperados: $(tr '\n' ' ' <<<"${extra}")"; return 1; }
    in_dev 'test -c /dev/fuse' || { echo '/dev/fuse ausente (Podman aninhado quebra)'; return 1; }
}
check I-13 '/dev contém apenas dispositivos previstos para o perfil' i13

# I-61: no modo isolado o agente não enxerga o projeto, só a cópia: nenhum
# mount vem da pasta do projeto, e /workspace é a subpasta "tree" do volume
# (a linha de base que o `apply` usa fica ao lado dela, fora do alcance).
i61() {
    local sources
    sources="$(inspect "${NAME}" '{{range .Mounts}}{{.Type}}|{{.Source}}{{"\n"}}{{end}}')"
    ! grep -E "^bind\|${project}(/|\$)" <<<"${sources}" || { echo 'a pasta do projeto está montada no agente'; return 1; }
    [[ "$(inspect "${NAME}" '{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Type}}:{{.Name}}:{{.SubPath}}{{end}}{{end}}')" == "volume:${WORK_VOLUME}:tree" ]] \
        || { echo '/workspace não é a subpasta tree do volume da cópia'; return 1; }
    in_dev '[[ "${SANDBOX_ISOLATED:-}" == 1 ]] && ! test -e /workspace/base.json' \
        || { echo 'a linha de base da cópia está ao alcance do agente'; return 1; }
}
if [[ -n "${WORK_VOLUME}" ]]; then
    check I-61 'modo isolado: o agente vê a cópia, não o projeto nem a linha de base' i61
else
    skip I-61 'modo isolado: o agente vê a cópia, não o projeto (este projeto está em modo direto)'
fi

# I-14: segredos de provedores não podem ser herdados do host. Só nomes são
# exibidos, nunca valores.
check I-14 'nenhuma variável com cara de credencial no ambiente do agente' \
    bash -c 'hits="$(grep -E "(KEY|TOKEN|SECRET|PASSW|CREDENTIAL|COOKIE)[A-Z_]*$|^AWS_|^AZURE_|^GOOGLE_APPLICATION" <<<"$1")"; [[ -z "${hits}" ]] || { echo "${hits}"; exit 1; }' \
    _ "$(in_dev 'env | cut -d= -f1')"

# I-17: o HOME inteiro do agente é um volume: chaves SSH criadas no sandbox,
# identidade do Git e ferramentas instaladas sobrevivem à recriação.
check I-17 'HOME do agente é o volume persistente sandbox_home' \
    test "$(inspect "${NAME}" '{{range .Mounts}}{{if eq .Destination "/home/podman"}}{{.Type}}:{{.Name}}{{end}}{{end}}')" == volume:sandbox_home

# ---------------------------------------------------------------------------
section 'Isolamento: rede'
# ---------------------------------------------------------------------------

# I-40: o agente não tem interface nem rota próprias; tudo o que ele envia
# passa pelo gancho OUTPUT do namespace do container de rede.
check I-40 'agente usa o namespace de rede do container de rede' \
    test "$(inspect "${NAME}" '{{.HostConfig.NetworkMode}}')" == "container:$(inspect "${NET_NAME}" '{{.Id}}')"

# I-41: o container de rede fica num namespace privado (pasta), sem ponte
# compartilhada com outros containers e nunca no namespace do host.
i41() {
    local mode nets
    mode="$(inspect "${NET_NAME}" '{{.HostConfig.NetworkMode}}')"
    [[ "${mode}" == pasta ]] || { echo "NetworkMode=${mode}"; return 1; }
    nets="$(inspect "${NET_NAME}" '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' | xargs)"
    [[ -z "${nets}" || "${nets}" == pasta ]] || { echo "redes: ${nets}"; return 1; }
}
check I-41 'container de rede em namespace privado (pasta), sem redes compartilhadas' i41

# I-23: o namespace de rede do agente não publica portas, nem pelo agente nem
# pelo container de rede. Uma porta só chega ao host pelo encaminhador
# (I-62), que fica em outro namespace e publica só em loopback.
i23() {
    local c ports
    for c in "${NAME}" "${NET_NAME}"; do
        ports="$(inspect "${c}" '{{range $p, $b := .NetworkSettings.Ports}}{{$p}} {{end}}{{range $p, $b := .HostConfig.PortBindings}}{{$p}} {{end}}' | xargs)"
        [[ -z "${ports}" ]] || { echo "${c} publica portas: ${ports}"; return 1; }
    done
}
check I-23 'agente e container de rede não publicam portas' i23

# I-62: o encaminhador de portas tem rede própria (é assim que o host chega
# aos servidores do sandbox), então não pode ter mais nada: nenhuma
# capability, raiz somente leitura, só o volume do socket e portas só em
# 127.0.0.1. Ele não entra no namespace do agente nem no do host.
i62() {
    local mode mounts line bindings bad=()
    [[ "$(inspect "${FORWARD_NAME}" '{{.HostConfig.Privileged}}')" == false ]] || bad+=('privileged')
    [[ "$(inspect "${FORWARD_NAME}" '{{.HostConfig.ReadonlyRootfs}}')" == true ]] || bad+=('raiz gravável')
    [[ "$(inspect "${FORWARD_NAME}" '{{.Config.User}}')" == 1000:1000 ]] || bad+=('não roda como 1000:1000')
    mode="$(inspect "${FORWARD_NAME}" '{{.HostConfig.NetworkMode}}')"
    [[ "${mode}" == pasta ]] || bad+=("NetworkMode=${mode}")
    mounts="$(inspect "${FORWARD_NAME}" '{{range .Mounts}}{{.Type}}:{{.Name}}:{{.Destination}} {{end}}' | xargs)"
    [[ "${mounts}" == "volume:${FORWARD_VOLUME}:/run/sandbox-forward" ]] || bad+=("mounts: ${mounts:-nenhum}")
    # Sem engolir o erro: um template inválido não pode virar "nenhuma porta".
    bindings="$(podman inspect --format '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{$p}}={{.HostIP}}{{"\n"}}{{end}}{{end}}' "${FORWARD_NAME}" 2>&1)" \
        || { echo "não foi possível ler as portas do encaminhador: ${bindings}"; return 1; }
    [[ -n "${bindings//[[:space:]]/}" ]] || bad+=('nenhuma porta publicada')
    while read -r line; do
        [[ -n "${line}" ]] || continue
        [[ "${line#*=}" == 127.0.0.1 ]] || bad+=("porta fora de loopback: ${line}")
    done <<<"${bindings}"
    if [[ "$(inspect "${FORWARD_NAME}" '{{.State.Running}}')" == true ]]; then
        podman exec "${FORWARD_NAME}" sh -c 'grep -qx "NoNewPrivs:[[:space:]]*1" /proc/self/status && grep -qx "CapBnd:[[:space:]]*0000000000000000" /proc/self/status && [ "$(id -u)" = 1000 ]' \
            || bad+=('capabilities, no-new-privileges ou UID fora do previsto')
    fi
    [[ "${#bad[@]}" == 0 ]] || { printf '%s\n' "${bad[@]}"; return 1; }
}
if [[ "${forward_exists}" == 1 ]]; then
    check I-62 'encaminhador de portas: sem capabilities, somente leitura, rede pasta, só o socket, só loopback' i62
else
    skip I-62 "encaminhador de portas (nenhuma porta publicada; os argumentos são conferidos em S-18)"
fi

# ---------------------------------------------------------------------------
section 'Isolamento: container de rede e firewall'
# ---------------------------------------------------------------------------

check I-50 'container de rede não é privileged' \
    test "$(inspect "${NET_NAME}" '{{.HostConfig.Privileged}}')" == false
check I-51 'container de rede com rootfs somente leitura' \
    test "$(inspect "${NET_NAME}" '{{.HostConfig.ReadonlyRootfs}}')" == true
# I-52: NET_ADMIN (bit 12) vale só sobre o namespace de rede dele mesmo.
check I-52 'container de rede com no-new-privileges e somente NET_ADMIN' \
    in_net 'grep -qx "NoNewPrivs:[[:space:]]*1" /proc/self/status && grep -qx "CapBnd:[[:space:]]*0000000000001000" /proc/self/status'
check I-53 'container de rede sem bind mounts nem volumes' \
    test -z "$(inspect "${NET_NAME}" '{{range .Mounts}}{{.Type}}:{{.Destination}} {{end}}')"
i54() {
    [[ "$(inspect "${NET_NAME}" '{{.HostConfig.PidsLimit}}')" -gt 0 ]] || { echo 'sem limite de PIDs'; return 1; }
    ! has_controller memory || [[ "$(inspect "${NET_NAME}" '{{.HostConfig.Memory}}')" -gt 0 ]] || { echo 'sem limite de memória'; return 1; }
}
check I-54 'container de rede com limites de PIDs e memória' i54

# I-55: as regras em vigor negam todo endereço IPv4 atual do host. O
# `sandbox validate` reenvia a lista de redes antes de chamar este script;
# aqui se confere que ela chegou de fato às regras carregadas.
i55() {
    local addr bad=()
    while read -r addr; do
        [[ -n "${addr}" ]] || continue
        podman exec "${NET_NAME}" "${LIBEXEC}/netfilter" contains "${addr}" || bad+=("${addr}")
    done < <(ip -o -4 addr show scope global | awk '{sub("/.*", "", $4); print $4}' | sort -u)
    [[ "${#bad[@]}" == 0 ]] || { echo "endereços do host fora do firewall: ${bad[*]}"; return 1; }
}
check I-55 'firewall nega os endereços IPv4 atuais do host' i55

# I-56: a política carregada: tudo negado por padrão, IPv6 rejeitado e as
# faixas locais presentes. Sem ela o agente alcançaria o host e a LAN.
i56() {
    local rules range
    rules="$(podman exec "${NET_NAME}" "${LIBEXEC}/netfilter" status)" || { echo 'regras não carregadas'; return 1; }
    grep -q 'hook output priority filter; policy drop;' <<<"${rules}" || { echo 'cadeia output sem policy drop'; return 1; }
    grep -q 'meta nfproto ipv6 counter packets [0-9]* bytes [0-9]* reject' <<<"${rules}" || { echo 'IPv6 não é rejeitado'; return 1; }
    grep -q 'ip daddr @local4 counter packets [0-9]* bytes [0-9]* reject' <<<"${rules}" || { echo 'faixas locais não são rejeitadas'; return 1; }
    grep -q 'ip daddr @host4 counter packets [0-9]* bytes [0-9]* reject' <<<"${rules}" || { echo 'redes do host não são rejeitadas'; return 1; }
    for range in 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16; do
        grep -qF "${range}" <<<"${rules}" || { echo "faixa ${range} ausente"; return 1; }
    done
}
check I-56 'firewall carregado: policy drop, IPv6 e faixas locais rejeitados' i56

# I-57: a única exceção local é a porta 53 dos resolvedores do resolv.conf.
# São três regras de aceite (loopback, DNS, IPv4 público); não há mais a de
# conexões estabelecidas: nada entra neste namespace de fora, então ela só
# servia para deixar passar respostas a endereços locais.
i57() {
    local rule allowed resolvers
    rule="$(podman exec "${NET_NAME}" "${LIBEXEC}/netfilter" status | grep 'dport 53 accept')"
    [[ "$(grep -c . <<<"${rule}")" == 1 ]] || { echo "esperada uma regra de DNS, encontradas: ${rule:-nenhuma}"; return 1; }
    allowed="$(grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' <<<"${rule}" | sort -u | xargs)"
    resolvers="$(in_net "awk '\$1 == \"nameserver\" && \$2 !~ /:/ {print \$2}' /etc/resolv.conf | sort -u | xargs")"
    [[ -n "${allowed}" && "${allowed}" == "${resolvers}" ]] || { echo "DNS liberado para '${allowed}', resolvedores '${resolvers}'"; return 1; }
    [[ "$(podman exec "${NET_NAME}" "${LIBEXEC}/netfilter" status | grep -c ' accept$')" == 3 ]] \
        || { echo 'regras de aceite além de loopback, DNS e IPv4 público'; return 1; }
}
check I-57 'única exceção local: porta 53 dos resolvedores' i57

# I-58: o agente não lê nem altera as regras, nem como root de um user
# namespace aninhado (o namespace de rede pertence ao container de rede).
check I-58 'agente não consegue ler nem alterar o firewall' \
    in_dev '! nft list ruleset >/dev/null 2>&1 && ! unshare -Ur nft list ruleset >/dev/null 2>&1'

# I-36: o requisito central: o agente não alcança o PC por nenhum endereço
# dele (IPv4 ou IPv6, privado ou público), nem pelo gateway padrão (no WSL2
# em modo NAT, o gateway é o Windows) nem pelo endereço que o pasta mapeia
# para o host (169.254.1.2, host.containers.internal). Uma rejeição do
# firewall é imediata (EHOSTUNREACH/ENETUNREACH); conexão aceita, recusada
# pelo host ou timeout significam que o pacote saiu do sandbox. Um endereço
# que também existe dentro do namespace (o pasta copia o do host) é o próprio
# sandbox e não é sondado.
i36() {
    local addrs out
    addrs="$({ ip -o addr show scope global | awk '{sub("/.*", "", $4); print $4}'
               ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "via") print $(i + 1)}'
               echo 169.254.1.2; } | sort -u | xargs)"
    # shellcheck disable=SC2086  # um argumento por endereço
    out="$(podman exec -i "${NAME}" python3 - ${addrs} <<'EOF'
import errno, socket, sys

BLOCKED = {"EHOSTUNREACH", "ENETUNREACH", "EACCES", "EPERM"}
bad = []
probed = 0
for addr in sys.argv[1:]:
    family = socket.AF_INET6 if ":" in addr else socket.AF_INET
    probe = socket.socket(family, socket.SOCK_STREAM)
    try:
        probe.bind((addr, 0))
        continue  # endereço do próprio namespace do sandbox
    except OSError:
        pass
    finally:
        probe.close()
    probed += 1
    for port in (22, 80, 443, 8080):
        sock = socket.socket(family, socket.SOCK_STREAM)
        sock.settimeout(5)
        try:
            sock.connect((addr, port))
            result = "conectou"
        except socket.timeout:
            result = "timeout"
        except OSError as exc:
            result = errno.errorcode.get(exc.errno, str(exc.errno))
        finally:
            sock.close()
        if result not in BLOCKED:
            bad.append(f"{addr}:{port} ({result})")
if not probed:
    bad.append("nenhum endereço do host pôde ser sondado")
if bad:
    print("\n".join(bad))
    sys.exit(1)
EOF
)" || { printf 'host alcançável a partir do agente:\n%s\n' "${out}"; return 1; }
}
check I-36 'agente não alcança nenhum endereço do host, o gateway nem o mapeamento do pasta' i36

# I-59: o pasta não encaminha o loopback nem o gateway do sandbox para o
# host. É o padrão do Podman; um containers.conf do host com pasta_options
# (-T, -U, --map-gw) faria o `localhost` do sandbox alcançar serviços do host,
# e o firewall libera o loopback.
i59() {
    local key cmd
    key="$(inspect "${NET_NAME}" '{{.NetworkSettings.SandboxKey}}')"
    [[ -n "${key}" ]] || { echo 'namespace de rede do container não encontrado'; return 1; }
    cmd=" $(pgrep -af -- "--netns ${key}( |\$)" | tr '\n' ' ') "
    [[ "${cmd}" == *pasta* ]] || { echo "processo pasta do namespace ${key} não encontrado"; return 1; }
    [[ "${cmd}" == *" -T none "* && "${cmd}" == *" -U none "* && "${cmd}" == *" --no-map-gw "* ]] \
        || { echo "pasta sem -T none, -U none ou --no-map-gw:${cmd}"; return 1; }
}
if command -v pgrep >/dev/null; then
    check I-59 'pasta não encaminha o loopback nem o gateway do sandbox para o host' i59
else
    skip I-59 'pasta não encaminha o loopback do sandbox para o host (pgrep indisponível)'
fi

# ---------------------------------------------------------------------------
printf '\nresultado: %d passou, %d falhou, %d ignorado\n' "${passed}" "${failed}" "${skipped}"
if [[ "${failed}" -gt 0 ]]; then
    printf 'falhas: %s\n' "${failures[*]}"
    printf 'Não enfraqueça a checagem: corrija a mudança (veja o cabeçalho deste script).\n'
    exit 1
fi
