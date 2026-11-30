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
# Há uma série por projeto (ID = instância), uma série "ID.copy" com a cópia
# em que o agente trabalha no modo isolado (/work/tree no lugar de /src e de
# /dst) e uma série "home", com as credenciais e a configuração do HOME
# compartilhado: chaves SSH, identidade do Git e o login e a configuração do
# OpenCode (veja HOME_FILTER).
#
#   snapshot create ID CARIMBO MANTER DIAS MOTIVO [strict]
#       /src (somente leitura) -> novo snapshot; não cria nada se nada mudou.
#       MANTER > 0 apaga os antigos, preservando os MANTER periódicos mais
#       recentes, os MANTER mais recentes dos outros motivos (uma sessão
#       longa não expulsa o snapshot do início dela) e o primeiro de cada um
#       dos últimos DIAS dias. "strict" falha se algum arquivo não puder ser
#       copiado. Com /home-src montado, guarda também a série "home" (nunca
#       em modo strict).
#   snapshot list ID                    nome, tamanho adicional, data local, motivo
#   snapshot diff ID NOME [CAMINHO...]  o que restaurar NOME mudaria em /dst
#   snapshot patch ID NOME [CAMINHO...] diferenças de conteúdo desde NOME
#   snapshot restore ID NOME [CAMINHO...]
#       deixa /dst (ou só os CAMINHOs, relativos à raiz) idêntico a NOME
#   snapshot remove ID...               apaga todos os snapshots de cada ID
#   snapshot instances                  ID, workspace e quantidade, por série
#   snapshot self-test                  ida e volta completa numa pasta temporária
set -euo pipefail

SNAP_ROOT="${SNAP_ROOT:-/snap}"
# Sem dispositivos/arquivos especiais: sockets e FIFOs são artefatos de
# execução, e mknod não é permitido no user namespace. Eles são pulados sem
# o aviso que o rsync daria a cada cópia (--info=nonreg0).
RSYNC=(rsync -a --no-D -H --numeric-ids --info=nonreg0)

# O que a série "home" guarda. O resto do HOME (ferramentas instaladas,
# caches, histórico de sessões) é grande e pode ser refeito.
HOME_FILTER=(
    --filter='+ /home/'
    --filter='+ /home/.ssh/***'
    --filter='+ /home/.gitconfig'
    --filter='+ /home/.config/'
    --filter='+ /home/.config/git/***'
    --filter='+ /home/.config/gh/***'
    --filter='- /home/.config/*'
    --filter='- /home/*'
    --filter='+ /opencode-config/'
    --filter='- /opencode-config/node_modules/'
    --filter='+ /opencode-config/***'
    --filter='+ /opencode-data/'
    --filter='+ /opencode-data/auth.json'
    --filter='+ /opencode-data/mcp-auth.json'
    --filter='- /opencode-data/*'
    --filter='- /*'
)

# Motivo dos snapshots feitos de tempos em tempos durante uma sessão; eles
# têm a própria cota na retenção.
PERIODIC='periódico'

die() {
    printf 'snapshot: %s\n' "$*" >&2
    exit 1
}

# Define a série em uso: pasta dos snapshots, origem, destino e filtro.
use_series() {
    id="$1"
    [[ "${id}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "identificador de instância inválido: '${id}'"
    dir="${SNAP_ROOT}/${id}"
    if [[ "${id}" == home ]]; then
        SRC="${SNAPSHOT_HOME_SRC:-/home-src}"
        DST="${SNAPSHOT_HOME_DST:-/home-dst}"
        # A raiz do destino não é um volume (os volumes do HOME ficam dentro
        # dela) e é somente leitura: sem isso, ajustar a data dela faria uma
        # restauração bem-sucedida terminar com erro.
        FILTER=("${HOME_FILTER[@]}" --omit-dir-times)
    elif [[ "${id}" == *.copy ]]; then
        SRC="${SNAPSHOT_SRC:-/work/tree}"
        DST="${SNAPSHOT_DST:-/work/tree}"
        FILTER=()
    else
        SRC="${SNAPSHOT_SRC:-/src}"
        DST="${SNAPSHOT_DST:-/dst}"
        FILTER=()
    fi
}

names() {
    [[ -d "${dir}" ]] || return 0
    find "${dir}" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' -printf '%f\n' | sort
}

# Filtra a saída do `rsync -i`. Só as linhas de mudança contam: o aviso de
# que um socket ou FIFO foi pulado não é uma. E uma pasta em que só a data
# mudou (um arquivo temporário criado e apagado) não é uma mudança a guardar
# nem a restaurar.
changed() {
    { grep -E '^([<>ch.*][fdLDS][^ ]{9}|\*deleting  ) ' || true; } | { grep -vE '^\.d\.\.t\.{6} ' || true; }
}

require_snapshot() {
    [[ "$1" =~ ^[0-9]{8}-[0-9]{6}$ && -d "${dir}/$1" ]] || die "snapshot não encontrado: '$1'"
}

# select_paths NOME CAMINHO...: valida os caminhos (relativos à raiz, sem
# "..") e os deixa em `selected`. Cada um precisa existir no snapshot.
selected=()
select_paths() {
    local name="$1" path
    shift
    selected=()
    for path in "$@"; do
        while [[ "${path}" == ./* ]]; do path="${path#./}"; done
        while [[ "${path}" == */ ]]; do path="${path%/}"; done
        [[ -n "${path}" && "${path}" != /* && "${path}" != .. && "/${path}/" != */../* ]] \
            || die "caminho inválido: '${path}' (use caminhos relativos à raiz do projeto)"
        [[ -e "${dir}/${name}/${path}" || -L "${dir}/${name}/${path}" ]] \
            || die "'${path}' não existe no snapshot ${name}; não há o que restaurar"
        selected+=("${path}")
    done
}

# sync_from NOME [opções do rsync...]: snapshot -> destino, inteiro ou só os
# caminhos de `selected`.
sync_from() {
    local name="$1"
    shift
    if [[ "${#selected[@]}" -gt 0 ]]; then
        # Com --files-from o -a não implica recursão. O "./" é para o rsync
        # não tomar por comentário um nome que começa com "#" ou ";".
        printf './%s\0' "${selected[@]}" \
            | "${RSYNC[@]}" -r --delete "${FILTER[@]}" --from0 --files-from=- "$@" "${dir}/${name}/" "${DST}/"
    else
        "${RSYNC[@]}" --delete "${FILTER[@]}" "$@" "${dir}/${name}/" "${DST}/"
    fi
}

# prune ATUAL MANTER DIAS: preserva os MANTER periódicos mais recentes, os
# MANTER mais recentes dos outros motivos (o de antes da sessão, os manuais,
# os de antes de restaurar ou aplicar), o primeiro de cada um dos últimos DIAS
# dias (o estado antes do trabalho daquele dia) e o que acabou de ser criado,
# mesmo que o relógio tenha voltado.
prune() {
    local current="$1" keep="$2" days="$3" all=() name day cutoff="" i reason periodic=0 other=0
    local -A protected=() seen_day=()
    mapfile -t all < <(names)
    protected["${current}"]=1
    for ((i = ${#all[@]} - 1; i >= 0; i--)); do
        reason=""
        [[ ! -r "${dir}/${all[i]}.reason" ]] || reason="$(<"${dir}/${all[i]}.reason")"
        if [[ "${reason}" == "${PERIODIC}" ]]; then
            [[ "${periodic}" -lt "${keep}" ]] || continue
            periodic=$((periodic + 1))
        else
            [[ "${other}" -lt "${keep}" ]] || continue
            other=$((other + 1))
        fi
        protected["${all[i]}"]=1
    done
    if [[ "${days}" -gt 0 ]]; then
        cutoff="$(date -u -d "${current:0:8} -$((days - 1)) days" +%Y%m%d)"
        for name in "${all[@]}"; do
            day="${name:0:8}"
            if [[ ! "${day}" < "${cutoff}" && -z "${seen_day[${day}]:-}" ]]; then
                seen_day["${day}"]=1
                protected["${name}"]=1
            fi
        done
    fi
    for name in "${all[@]}"; do
        if [[ -z "${protected[${name}]:-}" ]]; then
            rm -rf -- "${dir:?}/${name}" "${dir:?}/${name}.reason"
        fi
    done
}

# create_series CARIMBO MANTER DIAS MOTIVO [strict], sobre a série em uso.
create_series() {
    local stamp="$1" keep="$2" days="$3" reason="$4" strict="${5:-}"
    local previous pending partial status=0 note="" label="snapshot"
    local link_dest=()
    [[ "${id}" != home ]] || label="snapshot do HOME"
    [[ -d "${SRC}" ]] || die "${SRC} não montado"
    mkdir -p "${dir}"
    # Restos de um snapshot interrompido.
    find "${dir}" -mindepth 1 -maxdepth 1 -name '.partial-*' -exec rm -rf -- {} +
    [[ "${id}" == home ]] || printf '%s\n' "${SNAPSHOT_WORKSPACE:-?}" >"${dir}/WORKSPACE"
    previous="$(names | tail -1)"
    if [[ -n "${previous}" ]]; then
        # Simulação contra o último snapshot: sem diferença, nada a guardar.
        # Se a simulação falhar, não dá para afirmar isso: a cópia é feita.
        if pending="$("${RSYNC[@]}" --delete "${FILTER[@]}" -n -i "${SRC}/" "${dir}/${previous}/" 2>/dev/null)" \
           && [[ -z "$(changed <<<"${pending}")" ]]; then
            printf '%s: sem mudanças desde %s\n' "${label}" "${previous}"
            return 0
        fi
        link_dest=(--link-dest "${dir}/${previous}")
    fi
    [[ ! -e "${dir}/${stamp}" ]] || die "já existe um snapshot ${stamp}"
    partial="${dir}/.partial-${stamp}"
    rm -rf -- "${partial}"
    "${RSYNC[@]}" "${FILTER[@]}" "${link_dest[@]}" "${SRC}/" "${partial}/" || status=$?
    case "${status}" in
        0) ;;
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
    printf '%s\n' "${reason}" >"${dir}/${stamp}.reason"
    printf '%s: %s criado%s\n' "${label}" "${stamp}" "${note}"
    if [[ "${keep}" -gt 0 ]]; then
        prune "${stamp}" "${keep}" "${days}"
    fi
}

self_test() {
    command -v rsync >/dev/null || { printf 'self-test: rsync indisponível\n' >&2; return 3; }
    local tmp failures=0 out
    tmp="$(mktemp -d)"
    # shellcheck disable=SC2064  # o caminho é fixado agora, de propósito
    trap "rm -rf -- '${tmp}'" EXIT
    mkdir -p "${tmp}/ws/src" "${tmp}/ws/.git" "${tmp}/home/home/.ssh" "${tmp}/home/home/.cache" \
        "${tmp}/home/opencode-data" "${tmp}/home/opencode-config"
    local home_src="${tmp}/home"
    run() {
        SNAP_ROOT="${tmp}/snap" SNAPSHOT_SRC="${tmp}/ws" SNAPSHOT_DST="${tmp}/ws" \
            SNAPSHOT_HOME_SRC="${home_src}" SNAPSHOT_HOME_DST="${tmp}/home" \
            SNAPSHOT_WORKSPACE=/teste bash "${BASH_SOURCE[0]}" "$@"
    }
    expect() {  # expect "descrição" esperado obtido
        if [[ "$2" != "$3" ]]; then
            printf 'self-test FALHOU: %s (esperado "%s", obtido "%s")\n' "$1" "$2" "$3" >&2
            failures=$((failures + 1))
        fi
    }
    count() { find "${tmp}/snap/$1" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' | wc -l; }

    printf 'v1\n' >"${tmp}/ws/src/a.txt"
    printf 'nota\n' >"${tmp}/ws/#nota"
    printf 'fica\n' >"${tmp}/ws/b.txt"
    printf 'ref\n' >"${tmp}/ws/.git/HEAD"
    printf 'chave\n' >"${tmp}/home/home/.ssh/id_test"
    printf 'grande\n' >"${tmp}/home/home/.cache/blob"
    printf 'login\n' >"${tmp}/home/opencode-data/auth.json"
    printf 'sessões\n' >"${tmp}/home/opencode-data/opencode.db"

    run create t 20260101-000001 5 0 teste >/dev/null
    expect 'primeiro snapshot' 1 "$(count t)"
    expect 'série home criada junto' 1 "$(count home)"
    expect 'home guarda a chave' chave "$(<"${tmp}/snap/home/20260101-000001/home/.ssh/id_test")"
    expect 'home guarda o login' login "$(<"${tmp}/snap/home/20260101-000001/opencode-data/auth.json")"
    expect 'home não guarda caches' no "$([[ -e "${tmp}/snap/home/20260101-000001/home/.cache" ]] && echo yes || echo no)"
    expect 'home não guarda sessões' no "$([[ -e "${tmp}/snap/home/20260101-000001/opencode-data/opencode.db" ]] && echo yes || echo no)"
    # Um FIFO no workspace é pulado com um aviso, que não conta como mudança.
    mkfifo "${tmp}/ws/fifo"
    out="$(run create t 20260101-000002 5 0 teste)"
    expect 'nada mudou, nada criado' 1 "$(count t)"
    [[ "${out}" == *'sem mudanças'* ]] || expect 'mensagem sem mudanças' 'sem mudanças' "${out}"
    rm "${tmp}/ws/fifo"

    # O estrago: arquivo sobrescrito, outro apagado, um novo criado.
    printf 'v2 maior\n' >"${tmp}/ws/src/a.txt"
    rm "${tmp}/ws/b.txt" "${tmp}/ws/#nota"
    printf 'novo\n' >"${tmp}/ws/c.txt"
    rm "${tmp}/home/home/.ssh/id_test"
    run create t 20260101-000003 5 0 teste >/dev/null
    expect 'segundo snapshot' 2 "$(count t)"
    expect 'arquivo igual vira hard link' \
        "$(stat -c %i "${tmp}/snap/t/20260101-000001/.git/HEAD")" "$(stat -c %i "${tmp}/snap/t/20260101-000003/.git/HEAD")"
    expect 'motivo gravado' teste "$(<"${tmp}/snap/t/20260101-000003.reason")"
    out="$(run diff t 20260101-000001 | LC_ALL=C sort | cut -c1-3,13- | xargs)"
    expect 'diff lista o que restaurar mudaria' '*dec.txt >f+#nota >f+b.txt >f.src/a.txt' "${out}"
    out="$(run patch t 20260101-000001 src/a.txt | grep -E '^[-+]v' | xargs)"
    expect 'patch mostra o conteúdo' '-v1 +v2 maior' "${out}"
    out="$(run patch t 20260101-000001 | grep -cE '^(---|\+\+\+) ' || true)"
    expect 'patch cobre alterado, apagados e criado' 8 "${out}"

    # Restauração de um caminho só: o resto do trabalho fica como está.
    run restore t 20260101-000001 b.txt '#nota' >/dev/null
    expect 'restauração parcial traz o arquivo' fica "$(<"${tmp}/ws/b.txt")"
    expect 'restauração parcial de nome começado em #' nota "$(cat "${tmp}/ws/#nota" 2>/dev/null)"
    expect 'restauração parcial não toca o resto' 'v2 maior novo' "$(<"${tmp}/ws/src/a.txt") $(<"${tmp}/ws/c.txt")"
    if (run restore t 20260101-000001 ../fora) >/dev/null 2>&1; then
        expect 'caminho com .. recusado' recusado aceito
    fi
    if (run restore t 20260101-000001 c.txt) >/dev/null 2>&1; then
        expect 'caminho ausente do snapshot recusado' recusado aceito
    fi
    # Restauração completa: idêntico ao snapshot, inclusive o que foi criado depois.
    run restore t 20260101-000001 >/dev/null
    expect 'restauração completa' 'v1 fica no' \
        "$(<"${tmp}/ws/src/a.txt") $(<"${tmp}/ws/b.txt") $([[ -e "${tmp}/ws/c.txt" ]] && echo yes || echo no)"
    run restore home 20260101-000001 >/dev/null
    expect 'restauração do HOME traz a chave' chave "$(<"${tmp}/home/home/.ssh/id_test")"
    expect 'restauração do HOME não apaga o que não guarda' grande "$(<"${tmp}/home/home/.cache/blob")"

    # Retenção: os 2 mais recentes e o primeiro de cada um dos últimos 3 dias.
    rm -rf -- "${tmp}/snap/t"
    home_src="${tmp}/sem-home"
    local stamp
    for stamp in 20260101-000001 20260101-120000 20260102-000001 20260102-120000 20260103-000001 20260103-120000 20260103-180000; do
        # O rsync compara tamanho e data em segundos: o tamanho precisa mudar.
        printf '%s\n' "${stamp}" >>"${tmp}/ws/src/a.txt"
        run create t "${stamp}" 2 3 teste >/dev/null
    done
    expect 'retenção por dia' '20260101-000001 20260102-000001 20260103-000001 20260103-120000 20260103-180000' \
        "$(find "${tmp}/snap/t" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' -printf '%f\n' | sort | xargs)"
    expect 'motivos dos apagados removidos' 5 "$(find "${tmp}/snap/t" -maxdepth 1 -name '*.reason' | wc -l)"
    printf 'x\n' >>"${tmp}/ws/src/a.txt"
    run create t 20260110-000001 2 0 teste >/dev/null
    expect 'retenção só por quantidade' '20260103-180000 20260110-000001' \
        "$(find "${tmp}/snap/t" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' -printf '%f\n' | sort | xargs)"
    # Uma sessão longa: os periódicos têm a própria cota e não expulsam os outros.
    for stamp in 20260110-010000 20260110-020000 20260110-030000 20260110-040000; do
        printf '%s\n' "${stamp}" >>"${tmp}/ws/src/a.txt"
        run create t "${stamp}" 2 0 "${PERIODIC}" >/dev/null
    done
    expect 'periódicos não expulsam o snapshot de antes da sessão' \
        '20260103-180000 20260110-000001 20260110-030000 20260110-040000' \
        "$(find "${tmp}/snap/t" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' -printf '%f\n' | sort | xargs)"

    # Modo strict: sem cópia completa, nenhum snapshot (root lê tudo; pulado).
    if [[ "$(id -u)" != 0 ]]; then
        printf 'y\n' >>"${tmp}/ws/src/a.txt"
        printf 'segredo\n' >"${tmp}/ws/ilegivel"
        chmod 000 "${tmp}/ws/ilegivel"
        if (run create t 20260111-000001 0 0 teste strict) >/dev/null 2>&1; then
            expect 'strict falha com arquivo ilegível' falha sucesso
        fi
        expect 'strict não deixa snapshot nem resto' '4 0' \
            "$(count t) $(find "${tmp}/snap/t" -maxdepth 1 -name '.partial-*' | wc -l)"
        run create t 20260111-000002 0 0 teste >/dev/null 2>&1 || true
        expect 'sem strict o snapshot parcial é criado' 5 "$(count t)"
        chmod 600 "${tmp}/ws/ilegivel"
    fi

    expect 'list mostra nome e motivo' '20260103-180000 teste 20260110-000001 teste' \
        "$(run list t | head -2 | cut -f1,4 | xargs)"
    # A série da cópia do modo isolado: mesma mecânica, outra pasta.
    run create t.copy 20260112-000001 0 0 teste >/dev/null
    expect 'instances lista as séries' 'home - t /teste t.copy /teste' "$(run instances | LC_ALL=C sort | cut -f1,2 | xargs)"
    run remove t t.copy >/dev/null
    expect 'remove apaga as séries' 'no no' \
        "$([[ -e "${tmp}/snap/t" ]] && echo yes || echo no) $([[ -e "${tmp}/snap/t.copy" ]] && echo yes || echo no)"

    [[ "${failures}" == 0 ]] || return 1
    printf 'self-test ok: criar, deduplicar, comparar, restaurar (inteiro e por caminho), reter e remover\n'
}

command_name="${1:-}"
case "${command_name}" in
    create)
        stamp="${3:-}"
        keep="${4:-0}"
        days="${5:-0}"
        reason="${6:-manual}"
        strict="${7:-}"
        [[ "${stamp}" =~ ^[0-9]{8}-[0-9]{6}$ ]] || die "carimbo inválido: '${stamp}'"
        [[ "${keep}" =~ ^[0-9]+$ ]] || die "MANTER inválido: '${keep}'"
        [[ "${days}" =~ ^[0-9]+$ ]] || die "DIAS inválido: '${days}'"
        [[ "${reason}" != *$'\n'* ]] || die "MOTIVO inválido"
        keep="$((10#${keep}))"
        days="$((10#${days}))"
        use_series "${2:-}"
        if [[ "${id}" == home || -d "${SRC}" ]]; then
            create_series "${stamp}" "${keep}" "${days}" "${reason}" "${strict}"
        fi
        # As credenciais do HOME compartilhado, junto com a sessão do projeto.
        # Uma falha aqui não invalida o snapshot do workspace.
        if [[ "${id}" != home && -d "${SNAPSHOT_HOME_SRC:-/home-src}" ]]; then
            use_series home
            (create_series "${stamp}" "${keep}" "${days}" "${reason}") \
                || printf 'snapshot: AVISO: o snapshot do HOME falhou\n' >&2
        fi
        ;;
    list)
        use_series "${2:-}"
        mapfile -t all < <(names)
        [[ "${#all[@]}" -gt 0 ]] || exit 0
        # Num único du, cada arquivo conta uma vez: o primeiro snapshot mostra
        # o tamanho total e os seguintes só o que mudou.
        while IFS=$'\t' read -r size name; do
            when="$(date -d "${name:0:4}-${name:4:2}-${name:6:2} ${name:9:2}:${name:11:2}:${name:13:2} UTC" '+%d/%m/%Y %H:%M' 2>/dev/null || echo '?')"
            reason="-"
            [[ ! -r "${dir}/${name}.reason" ]] || reason="$(<"${dir}/${name}.reason")"
            printf '%s\t%s\t%s\t%s\n' "${name}" "${size}" "${when}" "${reason}"
        done < <(cd "${dir}" && du -sh -- "${all[@]}")
        ;;
    diff)
        use_series "${2:-}"
        require_snapshot "${3:-}"
        [[ -d "${DST}" ]] || die "${DST} não montado"
        select_paths "$3" "${@:4}"
        sync_from "$3" -n -i | changed
        ;;
    patch)
        use_series "${2:-}"
        require_snapshot "${3:-}"
        [[ -d "${DST}" ]] || die "${DST} não montado"
        select_paths "$3" "${@:4}"
        # Mesma lista do diff; para cada arquivo, o conteúdo do snapshot (a/)
        # contra o atual (b/). Nomes com caracteres de controle são pulados.
        while IFS= read -r line; do
            path="${line:12}"
            old="${dir}/$3/${path}"
            new="${DST}/${path}"
            case "${line}" in
                '*deleting'*)
                    [[ -f "${new}" && ! -L "${new}" ]] || continue
                    diff -u --label /dev/null --label "b/${path}" /dev/null "${new}" || true ;;
                '>f+++++++++'*)
                    [[ -f "${old}" && ! -L "${old}" ]] || continue
                    diff -u --label "a/${path}" --label /dev/null "${old}" /dev/null || true ;;
                '>f'*)
                    [[ -f "${old}" && -f "${new}" ]] || continue
                    diff -u --label "a/${path}" --label "b/${path}" "${old}" "${new}" || true ;;
            esac
        done < <(sync_from "$3" -n -i | changed)
        ;;
    restore)
        use_series "${2:-}"
        require_snapshot "${3:-}"
        [[ -d "${DST}" ]] || die "${DST} não montado"
        select_paths "$3" "${@:4}"
        sync_from "$3"
        if [[ "${#selected[@]}" -gt 0 ]]; then
            printf 'snapshot: %d caminho(s) restaurado(s) de %s\n' "${#selected[@]}" "$3"
        else
            printf 'snapshot: restaurado para %s\n' "$3"
        fi
        ;;
    remove)
        [[ "$#" -ge 2 ]] || die "informe a série a remover"
        for series in "${@:2}"; do
            use_series "${series}"
            rm -rf -- "${dir:?}"
        done
        ;;
    instances)
        [[ -d "${SNAP_ROOT}" ]] || exit 0
        for entry in "${SNAP_ROOT}"/*/; do
            [[ -d "${entry}" ]] || continue
            dir="${entry%/}"
            workspace="-"
            [[ ! -r "${dir}/WORKSPACE" ]] || workspace="$(<"${dir}/WORKSPACE")"
            printf '%s\t%s\t%s\n' "$(basename -- "${dir}")" "${workspace}" "$(names | wc -l)"
        done
        ;;
    self-test) self_test ;;
    *)
        sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//' >&2
        exit 2
        ;;
esac
