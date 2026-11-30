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
# Itens de um array Bash "nome=( ... )" do script sandbox, um por linha.
array_block() { awk -v start="    $1=(" '$0 == start {p=1; next} p && /^    \)$/ {exit} p' <<<"${SANDBOX_CODE}"; }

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

# S-02: as opções abaixo anulam o isolamento inteiro; nenhum perfil as usa.
# A única capability adicionada é NET_ADMIN, e só no container de rede, que
# não monta nada do host (exceção documentada em docs/SECURITY.md).
s02() {
    local hits
    hits="$(grep -nEi \
        -e '--privileged' \
        -e '--(network|net|pid|ipc|uts|userns|cgroupns)[= ]"?host' \
        -e 'SYS_ADMIN|SYS_MODULE|SYS_PTRACE' \
        -e '(seccomp|apparmor)[=:]unconfined' \
        -e 'docker\.sock|podman\.sock|SSH_AUTH_SOCK|/\.ssh' <<<"${SANDBOX_CODE}")"
    [[ -z "${hits}" ]] || { printf '%s\n' "${hits}"; return 1; }
    hits="$(grep -E -- '--cap-add' <<<"${SANDBOX_CODE}" | xargs)"
    [[ "${hits}" == "--cap-add NET_ADMIN" ]] || { echo "cap-add inesperado: ${hits:-<nenhum>}"; return 1; }
    ! array_block dev_args | grep -E -- '--cap-add|NET_ADMIN' \
        || { echo 'o agente não pode receber capabilities'; return 1; }
}
check S-02 'sandbox sem privileged, namespaces do host, unconfined, sockets do host ou cap-add além de NET_ADMIN' s02

# S-09: o agente não tem rede própria: só existe o namespace do container de
# rede, onde o firewall já está carregado. Os únicos modos de rede usados são
# pasta (container de rede), container:<rede> (agente) e none (snapshots).
s09() {
    local modes
    modes="$(grep -oE -- '--network [^ ]+' <<<"${SANDBOX_CODE}" | LC_ALL=C sort -u | paste -sd ' ' -)"
    [[ "${modes}" == '--network "container:${NET_NAME}" --network none --network pasta:--ipv4-only' ]] \
        || { echo "modos de rede: ${modes}"; return 1; }
    array_block dev_args | grep -qxF -- '        --network "container:${NET_NAME}"' \
        || { echo 'dev_args sem --network container:<rede>'; return 1; }
    ! array_block dev_args | grep -E -- '--publish|-p ' \
        || { echo 'o agente não publica portas; quem publica é o container de rede'; return 1; }
}
check S-09 'agente sem rede própria: entra no namespace do container de rede' s09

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
    local block need
    block="$(array_block net_args)"
    [[ -n "${block}" ]] || { echo 'net_args não encontrado no script sandbox'; return 1; }
    for need in '--read-only' '--image-volume ignore' '--security-opt no-new-privileges' \
                '--cap-drop ALL' '--pids-limit 64' '--network pasta:--ipv4-only'; do
        grep -qxF -- "        ${need}" <<<"${block}" || { echo "net_args sem ${need}"; return 1; }
    done
    ! grep -E -- '--volume|--mount|--device|--tmpfs|--publish' <<<"${block}" \
        || { echo 'o container de rede não monta nada nem publica portas por padrão'; return 1; }
}
check S-12 'container de rede: somente leitura, sem mounts, sem novos privilégios' s12

# S-13: as redes IPv4 do host chegam ao firewall na criação e a cada comando,
# para serem negadas mesmo quando são públicas (um servidor, por exemplo).
s13() {
    grep -qF -- '"${IMAGE}" run ${nets}' <<<"${SANDBOX_CODE}" \
        || { echo 'o container de rede não recebe as redes do host na criação'; return 1; }
    grep -qF -- 'netfilter" sync ${nets}' <<<"${SANDBOX_CODE}" \
        || { echo 'o firewall não é atualizado quando o host muda de rede'; return 1; }
}
check S-13 'firewall recebe as redes do host na criação e quando elas mudam' s13

# S-14: os snapshots do workspace são a rede de segurança contra o próprio
# agente; o volume deles só entra no container auxiliar sem rede.
s14() {
    ! { array_block dev_args; array_block net_args; } | grep -E 'SNAPSHOT_VOLUME|sandbox_snapshots' \
        || { echo 'o volume de snapshots não pode ser montado no agente'; return 1; }
    grep -qF -- 'podman run --rm --network none --read-only' <<<"${SANDBOX_CODE}" \
        || { echo 'o container de snapshots deve rodar sem rede e somente leitura'; return 1; }
}
check S-14 'volume de snapshots fora do alcance do agente' s14

if [[ "${static_only}" == 1 ]]; then
    printf '\nresultado: %d passou, %d falhou, %d ignorado (modo --static)\n' "${passed}" "${failed}" "${skipped}"
    [[ "${failed}" == 0 ]] || { printf 'falhas: %s\n' "${failures[*]}"; exit 1; }
    exit 0
fi

NAME="${SANDBOX_DEV_CONTAINER:-}"
NET_NAME="${SANDBOX_NET_CONTAINER:-}"
IMAGE="${SANDBOX_IMAGE:-}"
STORAGE_VOLUME="${SANDBOX_STORAGE_VOLUME:-}"
if [[ -z "${NAME}" || -z "${NET_NAME}" || -z "${IMAGE}" || -z "${STORAGE_VOLUME}" ]]; then
    printf '\nA validação em execução precisa saber qual sandbox avaliar: use ./sandbox validate.\n' >&2
    exit 2
fi
# Volumes nomeados permitidos no container do agente.
DEV_VOLUMES="sandbox_home sandbox_opencode-config sandbox_opencode-data sandbox_opencode-cache ${STORAGE_VOLUME}"

# ---------------------------------------------------------------------------
section 'Saúde'
# ---------------------------------------------------------------------------

check H-01 "imagem ${IMAGE} existe" podman image exists "${IMAGE}"
image_id="$(podman image inspect --format '{{.Id}}' "${IMAGE}" 2>/dev/null || true)"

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
    if [[ "$(inspect "${c}" '{{.Image}}')" == "${image_id}" ]]; then
        pass H-04 "${c} usa a imagem atual"
    else
        fail H-04 "${c} usa a imagem atual" 'rode ./sandbox up para recriar'
    fi
done

if ! podman container exists "${NAME}" || ! podman container exists "${NET_NAME}"; then
    printf '\nresultado: %d passou, %d falhou — containers ausentes, isolamento não avaliado\n' "${passed}" "${failed}"
    exit 1
fi

# H-07: o firewall, os snapshots, os testes e as políticas do OpenCode em
# execução são os do repositório (a imagem não ficou velha em relação aos
# arquivos).
h07() {
    local container in_image in_repo
    while read -r container in_image in_repo; do
        cmp -s <(podman exec "${container}" cat "${in_image}") "${ROOT_DIR}/${in_repo}" \
            || { echo "${in_image} da imagem difere de ${in_repo}; rode ./sandbox build"; return 1; }
    done <<LIST
${NET_NAME} ${LIBEXEC}/netfilter scripts/netfilter.sh
${NAME} ${LIBEXEC}/snapshot scripts/snapshot.sh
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

check I-08 'configuração do OpenCode, firewall e script de snapshots não são graváveis pelo agente' \
    in_dev "! test -w /etc/opencode && ! test -w /etc/opencode/opencode.jsonc && ! test -w ${LIBEXEC}/netfilter && ! test -w ${LIBEXEC}/snapshot"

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

# ---------------------------------------------------------------------------
section 'Isolamento: arquivos, sockets e dispositivos'
# ---------------------------------------------------------------------------

workspace="$(inspect "${NAME}" '{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}')"

# I-10: /workspace é o projeto do usuário; nunca HOME, /, a raiz do repo ou
# algo que contenha o blackbox (o agente poderia reescrever o próprio sandbox).
i10() {
    [[ -n "${workspace}" ]] || { echo '/workspace não montado'; return 1; }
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
i11() {
    local type name src dst rw bad=()
    while IFS='|' read -r type name src dst rw; do
        [[ -n "${type}" ]] || continue
        case "${type}:${dst}" in
            bind:/workspace) ;;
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

# I-23: portas só em loopback (perfil ports) e só pelo container de rede.
i23() {
    local line bad=()
    while read -r line; do
        [[ -n "${line}" ]] || continue
        [[ "${line#*=}" == 127.0.0.1 || "${line#*=}" == ::1 ]] || bad+=("porta ${line}")
    done < <(inspect "${NET_NAME}" '{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{$p}}={{.HostIP}}{{"\n"}}{{end}}{{end}}')
    [[ "${profile}" == *ports* || -z "$(inspect "${NET_NAME}" '{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{$p}}{{end}}{{end}}')" ]] \
        || bad+=("portas publicadas fora do perfil ports")
    [[ "${#bad[@]}" == 0 ]] || { printf '%s\n' "${bad[@]}"; return 1; }
}
check I-23 'portas publicadas apenas em loopback e apenas no perfil ports' i23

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
i57() {
    local rule allowed resolvers
    rule="$(podman exec "${NET_NAME}" "${LIBEXEC}/netfilter" status | grep 'dport 53 accept')"
    [[ "$(grep -c . <<<"${rule}")" == 1 ]] || { echo "esperada uma regra de DNS, encontradas: ${rule:-nenhuma}"; return 1; }
    allowed="$(grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' <<<"${rule}" | sort -u | xargs)"
    resolvers="$(in_net "awk '\$1 == \"nameserver\" && \$2 !~ /:/ {print \$2}' /etc/resolv.conf | sort -u | xargs")"
    [[ -n "${allowed}" && "${allowed}" == "${resolvers}" ]] || { echo "DNS liberado para '${allowed}', resolvedores '${resolvers}'"; return 1; }
    [[ "$(podman exec "${NET_NAME}" "${LIBEXEC}/netfilter" status | grep -c ' accept$')" == 4 ]] \
        || { echo 'regras de aceite além de loopback, respostas, DNS e IPv4 público'; return 1; }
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
