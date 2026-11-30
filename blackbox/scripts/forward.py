#!/usr/bin/env python3
"""Encaminha portas do host para o sandbox sem recriar containers.

O namespace de rede do sandbox não publica portas. Quem publica é um
container à parte (<nome>-fwd), que só fala com o sandbox por um socket Unix
num volume próprio (/run/sandbox-forward):

  navegador do host -> 127.0.0.1:PORTA (container -fwd, `listen`)
                    -> /run/sandbox-forward/connect.sock
                    -> `serve`, dentro do sandbox -> 127.0.0.1:PORTA do sandbox

O sentido é sempre do host para o sandbox: `listen` só aceita conexões e as
entrega ao socket; `serve` só conecta no loopback do próprio sandbox. Nada
aqui abre um caminho do agente para o host.

  forward serve              (sandbox) atende o socket; cada conexão começa
                             com "PORTA\\n" e é ligada a essa porta local
  forward listen PORTA...    (container -fwd) escuta as portas e repassa
  forward ping               0 se o `serve` deste sandbox responde
"""
import os
import signal
import socket
import sys
import threading

SOCKET_PATH = os.environ.get("SANDBOX_FORWARD_SOCKET", "/run/sandbox-forward/connect.sock")
BUFFER = 65536


def pump(source, target):
    try:
        while True:
            data = source.recv(BUFFER)
            if not data:
                break
            target.sendall(data)
    except OSError:
        pass
    finally:
        try:
            target.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def join(left, right):
    """Liga dois sockets nos dois sentidos e fecha os dois ao terminar."""
    back = threading.Thread(target=pump, args=(right, left), daemon=True)
    back.start()
    pump(left, right)
    back.join()
    left.close()
    right.close()


def read_line(connection, limit=16):
    data = b""
    while not data.endswith(b"\n") and len(data) < limit:
        chunk = connection.recv(1)
        if not chunk:
            break
        data += chunk
    return data.strip().decode("ascii", "replace")


def serve_one(connection):
    try:
        connection.settimeout(10)
        request = read_line(connection)
        if request == "ping":
            connection.sendall(b"ok\n")
            connection.close()
            return
        port = int(request)
        if not 1 <= port <= 65535:
            raise ValueError(request)
        target = None
        for host in ("127.0.0.1", "::1"):
            try:
                target = socket.create_connection((host, port), timeout=5)
                break
            except OSError:
                continue
        if target is None:
            connection.close()
            return
        connection.settimeout(None)
        target.settimeout(None)
        join(connection, target)
    except (OSError, ValueError):
        connection.close()


def serve():
    os.makedirs(os.path.dirname(SOCKET_PATH), exist_ok=True)
    try:
        os.unlink(SOCKET_PATH)
    except FileNotFoundError:
        pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(SOCKET_PATH)
    os.chmod(SOCKET_PATH, 0o600)
    server.listen(64)
    while True:
        connection, _ = server.accept()
        threading.Thread(target=serve_one, args=(connection,), daemon=True).start()


def listen_one(server, port):
    while True:
        connection, _ = server.accept()
        try:
            relay = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            relay.connect(SOCKET_PATH)
            relay.sendall(f"{port}\n".encode("ascii"))
        except OSError:
            # O sandbox está parado ou sendo recriado: recusa esta conexão.
            connection.close()
            continue
        threading.Thread(target=join, args=(connection, relay), daemon=True).start()


def listen(ports):
    for port in ports:
        server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        server.bind(("0.0.0.0", port))
        server.listen(64)
        threading.Thread(target=listen_one, args=(server, port), daemon=True).start()
    signal.pause()


def ping():
    try:
        probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        probe.settimeout(3)
        probe.connect(SOCKET_PATH)
        probe.sendall(b"ping\n")
        return 0 if probe.recv(8).strip() == b"ok" else 1
    except OSError:
        return 1


def main(arguments):
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    if arguments[:1] == ["serve"]:
        serve()
    elif arguments[:1] == ["listen"] and len(arguments) > 1:
        listen([int(port) for port in arguments[1:]])
    elif arguments[:1] == ["ping"]:
        return ping()
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
