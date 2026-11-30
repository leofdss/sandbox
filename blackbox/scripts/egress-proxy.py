#!/usr/bin/env python3
"""Proxy de egress do sandbox: libera a internet pública, nunca a rede local.

Roda no container egress-proxy, ligado à rede interna (onde está o agente) e
à rede de saída. Para cada pedido o proxy resolve o destino UMA vez, recusa o
pedido se QUALQUER endereço resolvido não for público e conecta no endereço já
verificado. Assim um nome que aponta para a rede local, um IP literal privado
ou um DNS que muda de resposta entre a checagem e a conexão (DNS rebinding)
não alcançam o host, a LAN nem os outros containers.

A saída é só IPv4. Em IPv6 o PC e os aparelhos da LAN costumam ter endereços
públicos (globais), indistinguíveis de um servidor na internet; sem IPv6 eles
não são alcançáveis. Os IPs e sub-redes IPv4 do próprio host (por exemplo, um
servidor com IP público) chegam em EGRESS_DENY, preenchida pelo `sandbox`.

Pedidos aceitos:
  CONNECT host:443          túnel TLS (HTTPS, git, registros, provedores de IA)
  CONNECT host:22           túnel SSH (git@github.com etc.)
  GET http://host[:80]/...  HTTP simples, reescrito e com "Connection: close"

Uso:
  egress-proxy               escuta em 0.0.0.0:8888, log no stdout
                             EGRESS_DENY="203.0.113.7/24 ..." nega também
                             essas redes (as do host; CIDR separados por espaço)
  egress-proxy --self-test   testa a classificação de endereços e sai
"""

import asyncio
import ipaddress
import os
import socket
import sys
import urllib.parse

LISTEN_HOST = "0.0.0.0"
LISTEN_PORT = 8888
# Portas de destino. CONNECT só para TLS (443) e SSH (22): impede túneis para
# SMTP, SMB, bancos de dados etc. HTTP simples só na porta 80.
CONNECT_PORTS = frozenset({22, 443})
HTTP_PORTS = frozenset({80})
MAX_CLIENTS = 100
HEADER_TIMEOUT = 30
CONNECT_TIMEOUT = 15
IDLE_TIMEOUT = 600
MAX_HEADER_BYTES = 64 * 1024

# Clientes aceitos: as redes privadas do Podman (rede interna do agente) e o
# loopback do healthcheck. Destinos nessas faixas são sempre negados.
CLIENT_NETS = tuple(
    ipaddress.ip_network(n)
    for n in ("127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")
)

# Cabeçalhos hop-by-hop ou destinados ao proxy, nunca repassados ao destino.
HOP_HEADERS = frozenset({
    "connection", "keep-alive", "proxy-connection", "proxy-authorization",
    "proxy-authenticate", "te", "trailer", "upgrade",
})

# Redes extras negadas (as do host), carregadas de EGRESS_DENY no início.
EXTRA_DENY = ()

_active = 0


def log(*parts):
    print(*parts, flush=True)


def is_public(addr):
    """True somente para endereços unicast roteáveis na internet pública.

    `is_global` exclui loopback, RFC 1918, CGNAT (100.64/10), link-local
    (169.254/16, metadados de nuvem e o host do pasta), ULA fc00::/7,
    documentação, benchmarking e faixas reservadas. Endereços IPv6 que
    embutem um IPv4 (mapeado, 6to4, Teredo) valem pelo IPv4 embutido.
    """
    ip = ipaddress.ip_address(addr)
    if any(ip.version == n.version and ip in n for n in EXTRA_DENY):
        return False
    if ip.version == 6:
        if ip.scope_id:
            return False
        for embedded in (ip.ipv4_mapped, ip.sixtofour, ip.teredo and ip.teredo[1]):
            if embedded is not None:
                return is_public(embedded)
        if ip in ipaddress.ip_network("64:ff9b::/96"):  # NAT64
            return is_public(ipaddress.IPv4Address(int(ip) & 0xFFFFFFFF))
    return ip.is_global and not ip.is_multicast and not ip.is_unspecified


async def resolve_public(host, port):
    """Endereços (family, sockaddr) do destino, ou ValueError se algum não for público."""
    try:
        literal = ipaddress.ip_address(host)
    except ValueError:
        literal = None
    if literal is not None and literal.version == 6:
        raise ValueError(f"{host}: IPv6 desativado (o host e a LAN têm IPv6 público)")
    loop = asyncio.get_running_loop()
    try:
        # Só IPv4: nomes com A e AAAA usam o A; nomes só com AAAA falham.
        infos = await asyncio.wait_for(
            loop.getaddrinfo(host, port, family=socket.AF_INET, type=socket.SOCK_STREAM),
            CONNECT_TIMEOUT,
        )
    except (OSError, asyncio.TimeoutError) as exc:
        raise LookupError(f"falha ao resolver {host}: {exc}") from None
    addrs = []
    for family, _type, _proto, _name, sockaddr in infos:
        if family != socket.AF_INET:
            continue
        if not is_public(sockaddr[0]):
            raise ValueError(f"{host} resolve para endereço não público {sockaddr[0]}")
        if (family, sockaddr) not in addrs:
            addrs.append((family, sockaddr))
    if not addrs:
        raise LookupError(f"{host} sem endereço IP")
    return addrs


async def open_upstream(host, port):
    addrs = await resolve_public(host, port)
    last = None
    for family, sockaddr in addrs:
        try:
            # Conecta no IP já verificado; o nome não é resolvido de novo.
            return await asyncio.wait_for(
                asyncio.open_connection(sockaddr[0], sockaddr[1], family=family),
                CONNECT_TIMEOUT,
            )
        except (OSError, asyncio.TimeoutError) as exc:
            last = exc
    raise ConnectionError(f"sem conexão com {host}:{port}: {last}")


async def pipe(reader, writer):
    try:
        while True:
            data = await asyncio.wait_for(reader.read(65536), IDLE_TIMEOUT)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except (OSError, asyncio.TimeoutError):
        pass
    finally:
        try:
            if writer.can_write_eof():
                writer.write_eof()
        except OSError:
            pass


async def relay(c_reader, c_writer, u_reader, u_writer):
    tasks = [
        asyncio.create_task(pipe(c_reader, u_writer)),
        asyncio.create_task(pipe(u_reader, c_writer)),
    ]
    # Termina quando o destino fecha; o lado do cliente pode ficar meio aberto.
    await tasks[1]
    tasks[0].cancel()
    await asyncio.gather(*tasks, return_exceptions=True)
    u_writer.close()


async def reply(writer, status, reason, body=""):
    payload = body.encode() + (b"\n" if body else b"")
    writer.write(
        f"HTTP/1.1 {status} {reason}\r\nContent-Type: text/plain; charset=utf-8\r\n"
        f"Content-Length: {len(payload)}\r\nConnection: close\r\n\r\n".encode() + payload
    )
    try:
        await writer.drain()
    except OSError:
        pass


def split_host_port(authority, default_port):
    url = urllib.parse.urlsplit("//" + authority)
    if not url.hostname or url.username or url.password:
        raise ValueError(f"destino inválido: {authority!r}")
    return url.hostname, url.port or default_port


async def handle(c_reader, c_writer):
    global _active
    peer = c_writer.get_extra_info("peername") or ("?", 0)
    try:
        client_ip = ipaddress.ip_address(peer[0])
        client_ip = getattr(client_ip, "ipv4_mapped", None) or client_ip
        if not any(client_ip in net for net in CLIENT_NETS):
            log("DENY", peer[0], "cliente fora das redes privadas do Podman")
            return
        if _active >= MAX_CLIENTS:
            await reply(c_writer, 503, "Service Unavailable", "egress-proxy: conexões demais")
            return
        _active += 1
        try:
            await serve(peer[0], c_reader, c_writer)
        finally:
            _active -= 1
    except Exception as exc:  # nunca derrubar o servidor por um cliente
        log("ERROR", peer[0], repr(exc))
    finally:
        c_writer.close()


async def serve(client, c_reader, c_writer):
    try:
        head = await asyncio.wait_for(c_reader.readuntil(b"\r\n\r\n"), HEADER_TIMEOUT)
    except asyncio.LimitOverrunError:
        await reply(c_writer, 431, "Request Header Fields Too Large")
        return
    except (asyncio.IncompleteReadError, asyncio.TimeoutError, OSError):
        return

    lines = head.decode("latin-1").split("\r\n")
    try:
        method, target, version = lines[0].split(" ")
    except ValueError:
        await reply(c_writer, 400, "Bad Request")
        return

    try:
        if method.upper() == "CONNECT":
            host, port = split_host_port(target, None)
            allowed = CONNECT_PORTS
        else:
            url = urllib.parse.urlsplit(target)
            if url.scheme.lower() != "http":
                await reply(c_writer, 400, "Bad Request", "egress-proxy: use http:// ou CONNECT")
                return
            host, port = split_host_port(url.netloc, 80)
            allowed = HTTP_PORTS
    except ValueError as exc:
        await reply(c_writer, 400, "Bad Request", f"egress-proxy: {exc}")
        return

    label = f"{method} {host}:{port}"
    if port not in allowed:
        log("DENY", client, label, "porta não permitida")
        await reply(c_writer, 403, "Forbidden", f"egress-proxy: porta {port} não permitida")
        return
    try:
        u_reader, u_writer = await open_upstream(host, port)
    except ValueError as exc:
        log("DENY", client, label, exc)
        await reply(c_writer, 403, "Forbidden", f"egress-proxy: {exc}")
        return
    except (LookupError, ConnectionError) as exc:
        log("FAIL", client, label, exc)
        await reply(c_writer, 502, "Bad Gateway", f"egress-proxy: {exc}")
        return

    log("ALLOW", client, label)
    if method.upper() == "CONNECT":
        c_writer.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
        await c_writer.drain()
    else:
        path = urllib.parse.urlunsplit(("", "", url.path or "/", url.query, ""))
        out = [f"{method} {path} {version}"]
        for line in lines[1:]:
            if line and line.split(":", 1)[0].strip().lower() not in HOP_HEADERS:
                out.append(line)
        out.append("Connection: close")
        u_writer.write(("\r\n".join(out) + "\r\n\r\n").encode("latin-1"))
    await relay(c_reader, c_writer, u_reader, u_writer)


def load_extra_deny(value):
    """Redes de EGRESS_DENY; entrada inválida derruba o proxy (falha fechada)."""
    return tuple(ipaddress.ip_network(n, strict=False) for n in value.split())


def self_test():
    global EXTRA_DENY
    # Um IP público do host (ex.: servidor) entra em EGRESS_DENY com a sub-rede.
    EXTRA_DENY = load_extra_deny("8.8.4.4/24")
    if is_public("8.8.4.200") or not is_public("8.8.8.8"):
        print("self-test FALHOU: EGRESS_DENY", file=sys.stderr)
        return 1
    EXTRA_DENY = ()
    denied = [
        "127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1",
        "100.64.0.1", "169.254.169.254", "169.254.1.2", "0.0.0.0", "0.1.2.3",
        "224.0.0.1", "255.255.255.255", "240.0.0.1", "198.18.0.1", "192.0.2.1",
        "::", "::1", "fe80::1", "fc00::1", "fd12:3456::1", "ff02::1",
        "::ffff:192.168.0.1", "::ffff:127.0.0.1", "2002:c0a8:0101::1",
        "2001:0:4136:e378:8000:63bf:f5ff:fefe", "64:ff9b::a00:1", "2001:db8::1",
    ]
    allowed = ["1.1.1.1", "8.8.8.8", "140.82.112.3", "2606:4700:4700::1111", "::ffff:1.1.1.1"]
    bad = [a for a in denied if is_public(a)] + [a for a in allowed if not is_public(a)]
    if bad:
        print("self-test FALHOU:", ", ".join(bad), file=sys.stderr)
        return 1
    print(f"self-test ok: {len(denied)} negados, {len(allowed)} liberados")
    return 0


async def main():
    global EXTRA_DENY
    EXTRA_DENY = load_extra_deny(os.environ.get("EGRESS_DENY", ""))
    server = await asyncio.start_server(
        handle, LISTEN_HOST, LISTEN_PORT, limit=MAX_HEADER_BYTES, reuse_address=True
    )
    log(f"egress-proxy escutando em {LISTEN_HOST}:{LISTEN_PORT}: só IPs públicos, "
        f"CONNECT {sorted(CONNECT_PORTS)}, HTTP {sorted(HTTP_PORTS)}, só IPv4, "
        f"redes do host negadas: {' '.join(map(str, EXTRA_DENY)) or 'nenhuma'}")
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(self_test())
    if sys.argv[1:]:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
