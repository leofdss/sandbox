#!/usr/bin/env bash
# Firewall de saída do sandbox: internet pública sim, rede local nunca.
#
# Roda no container de rede (<nome>-net), dono do namespace de rede que o
# container do agente compartilha. As regras ficam no gancho OUTPUT desse
# namespace, então valem para todo pacote que sai do sandbox: do agente, de
# containers aninhados e de distroboxes, em qualquer porta ou protocolo, com
# ou sem variável de proxy. O agente não tem CAP_NET_ADMIN sobre o namespace
# (nem em user namespaces aninhados) e não consegue ler ou alterar as regras.
#
# Política:
#   - loopback do próprio sandbox: liberado;
#   - DNS (porta 53) somente para os resolvedores do /etc/resolv.conf;
#   - destinos IPv4 não públicos (LOCAL4) e as redes do host: rejeitados;
#   - todo IPv6: rejeitado (o host e a LAN costumam ter IPv6 público,
#     indistinguível de um servidor na internet);
#   - o resto do IPv4 (internet pública): liberado.
# A rejeição responde na hora (ICMP admin-prohibited), sem esperar timeout.
# Cada destino TCP/UDP rejeitado (endereço, protocolo e porta) fica anotado
# com a contagem num set do próprio nftables, para o `sandbox status` dizer
# o que o agente tentou alcançar. Nada é anotado sobre destinos liberados.
#
# Uso (dentro do container de rede):
#   netfilter run [REDE...]      aplica as regras e mantém o container vivo
#   netfilter apply [REDE...]    reaplica com outra lista de redes do host
#   netfilter sync [REDE...]     reaplica só se a lista de redes mudou
#   netfilter healthy            0 se as regras estão carregadas
#   netfilter contains ENDEREÇO  0 se o endereço IPv4 está entre os negados
#   netfilter status             regras e contadores atuais
#   netfilter summary [N]        contadores e os N destinos mais rejeitados (padrão 20)
# Em qualquer lugar (não usa nft):
#   netfilter render "DNS..." [REDE...]   imprime o ruleset
#   netfilter self-test                   testa normalização e renderização
set -euo pipefail

# Destinos IPv4 que nunca são internet pública.
LOCAL4=(
    0.0.0.0/8        # "esta rede"
    10.0.0.0/8       # privada (RFC 1918)
    100.64.0.0/10    # CGNAT
    127.0.0.0/8      # loopback
    169.254.0.0/16   # link-local: metadados de nuvem e o acesso do Podman ao host
    172.16.0.0/12    # privada (RFC 1918), inclui redes de containers
    192.0.0.0/24     # atribuições especiais da IETF
    192.0.2.0/24     # documentação
    192.168.0.0/16   # privada (RFC 1918)
    198.18.0.0/15    # benchmarking
    198.51.100.0/24  # documentação
    203.0.113.0/24   # documentação
    224.0.0.0/3      # multicast, reservado e broadcast
)

# Redes do host da última aplicação (o /run do container é um tmpfs).
STATE=/run/sandbox-netfilter.nets

die() {
    printf 'netfilter: %s\n' "$*" >&2
    exit 1
}

# "A.B.C.D[/N]" -> "REDE/N", com os bits de host zerados. Falha em entrada
# inválida ou em prefixo menor que 8 (negaria a internet inteira).
normalize_cidr() {
    local a b c d prefix n mask
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})(/([0-9]{1,2}))?$ ]] || return 1
    a=$((10#${BASH_REMATCH[1]}))
    b=$((10#${BASH_REMATCH[2]}))
    c=$((10#${BASH_REMATCH[3]}))
    d=$((10#${BASH_REMATCH[4]}))
    prefix=$((10#${BASH_REMATCH[6]:-32}))
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 && prefix >= 8 && prefix <= 32 )) || return 1
    mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    n=$(( ((a << 24) | (b << 16) | (c << 8) | d) & mask ))
    printf '%d.%d.%d.%d/%d\n' $(( n >> 24 )) $(( (n >> 16) & 255 )) $(( (n >> 8) & 255 )) $(( n & 255 )) "${prefix}"
}

# "a b c" -> "a, b, c"
join_elements() {
    local out="" item
    for item in "$@"; do
        out+="${out:+, }${item}"
    done
    printf '%s' "${out}"
}

# render "DNS..." [REDE...]: ruleset completo em stdout. A tabela é recriada
# na mesma transação, então reaplicar troca as regras sem janela aberta.
render() {
    local dns_list="$1" item cidr
    shift
    local dns=() hosts=()
    for item in ${dns_list}; do
        cidr="$(normalize_cidr "${item}")" && [[ "${cidr}" == */32 ]] \
            || die "resolvedor DNS inválido: ${item}"
        dns+=("${cidr%/32}")
    done
    for item in "$@"; do
        cidr="$(normalize_cidr "${item}")" || die "rede do host inválida: ${item}"
        hosts+=("${cidr}")
    done

    printf 'table inet sandbox\n'
    printf 'delete table inet sandbox\n'
    printf 'table inet sandbox {\n'
    printf '    set local4 {\n'
    printf '        type ipv4_addr\n'
    printf '        flags interval\n'
    printf '        elements = { %s }\n' "$(join_elements "${LOCAL4[@]}")"
    printf '    }\n'
    printf '    set host4 {\n'
    printf '        type ipv4_addr\n'
    printf '        flags interval\n'
    printf '        auto-merge\n'
    if [[ "${#hosts[@]}" -gt 0 ]]; then
        printf '        elements = { %s }\n' "$(join_elements "${hosts[@]}")"
    fi
    printf '    }\n'
    # Destinos rejeitados, com contador por elemento. Entradas sem uso expiram;
    # com o set cheio as novas deixam de ser anotadas, mas continuam rejeitadas
    # (a anotação é uma regra separada, sem veredito).
    printf '    set rejected {\n'
    printf '        type ipv4_addr . inet_proto . inet_service\n'
    printf '        size 512\n'
    printf '        flags dynamic,timeout\n'
    printf '        counter\n'
    printf '        timeout 12h\n'
    printf '    }\n'
    printf '    chain output {\n'
    printf '        type filter hook output priority filter; policy drop;\n'
    printf '        oifname "lo" accept\n'
    printf '        meta nfproto ipv6 counter reject with icmpx admin-prohibited\n'
    # Antes das rejeições: o resolvedor costuma ser um endereço local.
    if [[ "${#dns[@]}" -gt 0 ]]; then
        printf '        ip daddr { %s } meta l4proto { tcp, udp } th dport 53 accept\n' \
            "$(join_elements "${dns[@]}")"
    fi
    local set
    for set in host4 local4; do
        printf '        ip daddr @%s meta l4proto { tcp, udp } update @rejected { ip daddr . meta l4proto . th dport }\n' "${set}"
        printf '        ip daddr @%s counter reject with icmpx admin-prohibited\n' "${set}"
    done
    printf '        meta nfproto ipv4 accept\n'
    printf '    }\n'
    printf '}\n'
}

resolvers() {
    awk '$1 == "nameserver" && $2 !~ /:/ { print $2 }' /etc/resolv.conf | sort -u | xargs
}

apply() {
    local dns
    dns="$(resolvers)"
    render "${dns}" "$@" | nft -f - || die "falha ao carregar as regras; o sandbox fica sem rede"
    printf '%s\n' "$*" >"${STATE}" 2>/dev/null || true
    printf 'netfilter: regras aplicadas (DNS: %s; redes do host negadas: %s)\n' \
        "${dns:-nenhum}" "${*:-nenhuma}"
}

healthy() {
    local rules
    rules="$(nft list chain inet sandbox output 2>/dev/null)" || return 1
    [[ "${rules}" == *"policy drop"* ]]
}

# summary: uma linha por contador ("ipv6 N", "host N", "local N") e uma por
# destino rejeitado ("rejected PACOTES ENDEREÇO PROTOCOLO PORTA"), do mais
# tentado ao menos tentado.
summary() {
    local chain max="${1:-20}"
    [[ "${max}" =~ ^[0-9]+$ ]] || max=20
    chain="$(nft list chain inet sandbox output 2>/dev/null)" || return 1
    awk '
        function packets(   i) { for (i = 1; i < NF; i++) if ($i == "packets") return $(i + 1); return 0 }
        / counter packets / && /nfproto ipv6/ { print "ipv6", packets() }
        / counter packets / && /@host4/       { print "host", packets() }
        / counter packets / && /@local4/      { print "local", packets() }
    ' <<<"${chain}"
    nft list set inet sandbox rejected 2>/dev/null | tr ',{}' '\n\n\n' \
        | sed -nE 's/^[^0-9]*(([0-9]{1,3}\.){3}[0-9]{1,3}) \. ([a-z0-9]+) \. ([0-9]+) .*packets ([0-9]+) .*/rejected \5 \1 \3 \4/p' \
        | sort -k2,2nr | sed -n "1,${max}p"
}

# Evita recarregar (e zerar os contadores) quando as redes do host são as
# mesmas da última aplicação.
sync() {
    if healthy && [[ -r "${STATE}" && "$(<"${STATE}")" == "$*" ]]; then
        return 0
    fi
    apply "$@"
}

self_test() {
    local failures=0 out
    expect() {  # expect "descrição" esperado obtido
        if [[ "$2" != "$3" ]]; then
            printf 'self-test FALHOU: %s (esperado "%s", obtido "%s")\n' "$1" "$2" "$3" >&2
            failures=$((failures + 1))
        fi
    }
    expect 'zera bits de host'  '172.20.32.0/20'  "$(normalize_cidr 172.20.37.43/20)"
    expect 'endereço sem prefixo' '8.8.4.4/32'    "$(normalize_cidr 8.8.4.4)"
    expect 'zeros à esquerda'   '10.8.9.0/24'     "$(normalize_cidr 010.008.009.001/24)"
    expect 'prefixo /8'         '10.0.0.0/8'      "$(normalize_cidr 10.200.3.4/8)"
    local bad
    for bad in 256.1.1.1 1.2.3 1.2.3.4/33 1.2.3.4/0 1.2.3.4/7 'fe80::1' '1.2.3.4; drop' ''; do
        if normalize_cidr "${bad}" >/dev/null 2>&1; then
            printf 'self-test FALHOU: aceitou entrada inválida "%s"\n' "${bad}" >&2
            failures=$((failures + 1))
        fi
    done

    out="$(render '169.254.1.1 10.255.255.254' 203.0.113.7/24 172.20.37.43/20)"
    local needle
    for needle in 'policy drop' 'oifname "lo" accept' \
        'meta nfproto ipv6 counter reject' \
        'type ipv4_addr . inet_proto . inet_service' \
        'ip daddr @host4 meta l4proto { tcp, udp } update @rejected { ip daddr . meta l4proto . th dport }' \
        'ip daddr @local4 meta l4proto { tcp, udp } update @rejected { ip daddr . meta l4proto . th dport }' \
        'ip daddr { 169.254.1.1, 10.255.255.254 } meta l4proto { tcp, udp } th dport 53 accept' \
        'elements = { 203.0.113.0/24, 172.20.32.0/20 }' \
        'ip daddr @host4 counter reject' 'ip daddr @local4 counter reject' \
        "${LOCAL4[@]}"; do
        grep -qF -- "${needle}" <<<"${out}" || {
            printf 'self-test FALHOU: ruleset sem "%s"\n' "${needle}" >&2
            failures=$((failures + 1))
        }
    done
    # A liberação do DNS vem antes das rejeições; cada anotação vem antes da
    # rejeição correspondente; o aceite geral é a última regra.
    local order
    order="$(grep -E '^        ' <<<"${out}" | awk '
        /dport 53 accept/        { print "dns"; next }
        /@host4 .*update/        { print "nota-host"; next }
        /@host4 counter reject/  { print "host"; next }
        /@local4 .*update/       { print "nota-local"; next }
        /@local4 counter reject/ { print "local"; next }
        /nfproto ipv4 accept/    { print "accept"; next }' | xargs)"
    expect 'ordem das regras' 'dns nota-host host nota-local local accept' "${order}"
    # Só três aceites (loopback, DNS, IPv4 público): nenhuma regra libera
    # conexões já estabelecidas, porque o sandbox não publica portas.
    expect 'número de aceites' 3 "$(grep -c ' accept$' <<<"${out}")"
    # Sem resolvedor e sem redes do host o ruleset continua válido e fechado.
    out="$(render '')"
    if grep -q 'dport 53' <<<"${out}" || ! grep -q 'policy drop' <<<"${out}"; then
        printf 'self-test FALHOU: ruleset mínimo incorreto\n' >&2
        failures=$((failures + 1))
    fi
    if (render '' 'não-é-rede') >/dev/null 2>&1; then
        printf 'self-test FALHOU: rede do host inválida foi aceita\n' >&2
        failures=$((failures + 1))
    fi

    [[ "${failures}" == 0 ]] || return 1
    printf 'self-test ok: %d faixas locais, normalização e ordem das regras\n' "${#LOCAL4[@]}"
}

command_name="${1:-}"
[[ "$#" -eq 0 ]] || shift
case "${command_name}" in
    run)
        apply "$@"
        exec sleep infinity
        ;;
    apply) apply "$@" ;;
    sync) sync "$@" ;;
    healthy) healthy ;;
    contains)
        if [[ "$#" -ne 1 ]] || ! normalize_cidr "$1" >/dev/null; then
            die "uso: netfilter contains ENDEREÇO"
        fi
        nft get element inet sandbox host4 "{ $1 }" >/dev/null 2>&1 \
            || nft get element inet sandbox local4 "{ $1 }" >/dev/null 2>&1
        ;;
    status) nft list table inet sandbox ;;
    summary) summary "${1:-}" ;;
    render)
        [[ "$#" -ge 1 ]] || die 'uso: netfilter render "DNS..." [REDE...]'
        render "$@"
        ;;
    self-test) self_test ;;
    *)
        sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//' >&2
        exit 2
        ;;
esac
