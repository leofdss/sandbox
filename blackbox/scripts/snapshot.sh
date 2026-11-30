#!/usr/bin/env bash
# Snapshots do workspace, para desfazer estragos de um agente (rm -rf,
# git reset --hard, arquivos sobrescritos).
#
# Roda num container auxiliar descartável e sem rede, iniciado pelo `sandbox`
# no host. Os snapshots ficam no volume sandbox_snapshots (/snap), que nunca é
# montado no container do agente. Cada snapshot é uma árvore completa
# (inclusive .git e arquivos ignorados pelo Git); arquivos iguais aos do
# snapshot anterior viram hard links e não ocupam espaço de novo.
#
#   snapshot create ID CARIMBO MANTER [strict]
#                                       /src (somente leitura) -> novo snapshot;
#                                       não cria nada se nada mudou; MANTER > 0
#                                       apaga os mais antigos além desse número;
#                                       "strict" falha se algum arquivo não
#                                       puder ser copiado
#   snapshot list ID                    nomes e espaço adicional de cada um
#   snapshot diff ID NOME               o que restaurar NOME mudaria em /dst
#   snapshot restore ID NOME            deixa /dst idêntico ao snapshot NOME
set -euo pipefail

SNAP_ROOT=/snap
# Sem dispositivos/arquivos especiais: sockets e FIFOs são artefatos de
# execução, e mknod não é permitido no user namespace.
RSYNC=(rsync -a --no-D -H --numeric-ids)

die() {
    printf 'snapshot: %s\n' "$*" >&2
    exit 1
}

command_name="${1:-}"
id="${2:-}"
[[ "${id}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "identificador de instância inválido: '${id}'"
dir="${SNAP_ROOT}/${id}"

names() {
    [[ -d "${dir}" ]] || return 0
    find "${dir}" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' -printf '%f\n' | sort
}

# Filtra a saída do `rsync -i`: uma pasta em que só a data mudou (um arquivo
# temporário criado e apagado) não é uma mudança a guardar nem a restaurar.
changed() {
    grep -vE '^\.d\.\.t\.{6} ' || true
}

require_snapshot() {
    [[ "$1" =~ ^[0-9]{8}-[0-9]{6}$ && -d "${dir}/$1" ]] || die "snapshot não encontrado: '$1'"
}

case "${command_name}" in
    create)
        stamp="${3:-}"
        keep="${4:-0}"
        strict="${5:-}"
        [[ "${stamp}" =~ ^[0-9]{8}-[0-9]{6}$ ]] || die "carimbo inválido: '${stamp}'"
        [[ "${keep}" =~ ^[0-9]+$ ]] || die "MANTER inválido: '${keep}'"
        keep="$((10#${keep}))"
        [[ -d /src ]] || die "/src não montado"
        mkdir -p "${dir}"
        # Restos de um snapshot interrompido.
        find "${dir}" -mindepth 1 -maxdepth 1 -name '.partial-*' -exec rm -rf -- {} +
        printf '%s\n' "${SNAPSHOT_WORKSPACE:-?}" >"${dir}/WORKSPACE"
        previous="$(names | tail -1)"
        link_dest=()
        if [[ -n "${previous}" ]]; then
            # Simulação contra o último snapshot: sem diferença, nada a guardar.
            # Se a simulação falhar, não dá para afirmar isso: a cópia é feita.
            if pending="$("${RSYNC[@]}" --delete -n -i /src/ "${dir}/${previous}/" 2>/dev/null)" \
               && [[ -z "$(changed <<<"${pending}")" ]]; then
                printf 'snapshot: sem mudanças desde %s\n' "${previous}"
                exit 0
            fi
            link_dest=(--link-dest "${dir}/${previous}")
        fi
        [[ ! -e "${dir}/${stamp}" ]] || die "já existe um snapshot ${stamp}"
        partial="${dir}/.partial-${stamp}"
        rm -rf -- "${partial}"
        status=0
        "${RSYNC[@]}" "${link_dest[@]}" /src/ "${partial}/" || status=$?
        case "${status}" in
            0) note="" ;;
            # 23/24: alguns arquivos ilegíveis ou sumiram durante a cópia.
            23|24)
                if [[ "${strict}" == strict ]]; then
                    rm -rf -- "${partial}"
                    die "alguns arquivos não puderam ser copiados (rsync ${status}); nenhum snapshot criado"
                fi
                note=" (parcial: alguns arquivos não puderam ser copiados)"
                ;;
            *) rm -rf -- "${partial}"; die "rsync falhou (código ${status}); nenhum snapshot criado" ;;
        esac
        mv -- "${partial}" "${dir}/${stamp}"
        printf 'snapshot: %s criado%s\n' "${stamp}" "${note}"
        if [[ "${keep}" -gt 0 ]]; then
            # Os mais antigos além de MANTER; nunca o que acabou de ser criado,
            # mesmo que o relógio tenha voltado.
            names | { grep -vxF -- "${stamp}" || true; } | head -n "-$((keep - 1))" | while IFS= read -r old; do
                rm -rf -- "${dir:?}/${old}"
            done
        fi
        ;;
    list)
        mapfile -t all < <(names)
        [[ "${#all[@]}" -gt 0 ]] || exit 0
        # Num único du, cada arquivo conta uma vez: o primeiro snapshot mostra
        # o tamanho total e os seguintes só o que mudou.
        (cd "${dir}" && du -sh -- "${all[@]}") | awk '{ printf "%s\t%s\n", $2, $1 }'
        ;;
    diff)
        require_snapshot "${3:-}"
        [[ -d /dst ]] || die "/dst não montado"
        "${RSYNC[@]}" --delete -n -i "${dir}/$3/" /dst/ | changed
        ;;
    restore)
        require_snapshot "${3:-}"
        [[ -d /dst ]] || die "/dst não montado"
        "${RSYNC[@]}" --delete "${dir}/$3/" /dst/
        printf 'snapshot: workspace restaurado para %s\n' "$3"
        ;;
    *)
        sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//' >&2
        exit 2
        ;;
esac
