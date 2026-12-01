#!/usr/bin/env python3
"""Modo isolado: o agente trabalha numa cópia do projeto.

Roda num container auxiliar sem rede, iniciado pelo `sandbox` no host:

  /src   o projeto real (somente leitura, exceto em `apply`)
  /work  o volume da cópia: /work/tree é o /workspace do agente;
         /work/base.json, que o agente não enxerga, é a linha de base

A linha de base é o estado da cópia na última vez em que ela ficou igual ao
projeto. Com ela dá para separar o que o agente mudou (cópia != base) do que
mudou no projeto (projeto != base):

  - só o agente mudou: `apply` leva a mudança para o projeto;
  - só o projeto mudou: `apply` traz a mudança para a cópia;
  - os dois mudaram (conflito): nada é sobrescrito. O caminho fica pendente,
    e um novo `apply` leva a versão da cópia, agora por decisão explícita.

Um caminho só é apagado ou sobrescrito no projeto quando o projeto não mudou
desde a linha de base, e só é gravado quando as pastas acima dele são pastas
de verdade no projeto (nunca através de um link). Só os arquivos voltam: o
.git da raiz nunca sai da cópia (os commits feitos nela não chegam ao projeto)
e é refeito a partir do projeto a cada `apply`. O dono também não volta: o que
o `apply` grava no projeto é de quem o roda, mesmo que na cópia seja do root
do sandbox (um arquivo criado com sudo).

Quem chama garante que nada escreve na cópia durante `apply` e `discard`: o
`sandbox` pausa o container do agente. O que fosse gravado nesse intervalo
seria tomado por diferença a desfazer.

  workcopy init                           copia o projeto e grava a linha de base;
                                          uma cópia que já existe é mantida
  workcopy status [--patch] [--digest] [CAMINHO...]
                                          o que `apply` faria; sai com 10 se há
                                          mudanças do agente a aplicar. --digest
                                          termina com a linha "workcopy-plan ID"
  workcopy apply [--expect=ID] [CAMINHO...]
                                          aplica e ressincroniza a cópia; com
                                          --expect, só se o plano ainda for o ID
  workcopy discard                        joga fora as mudanças do agente
  workcopy self-test                      ida e volta numa pasta temporária
"""
import errno
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile

SRC = os.environ.get("WORKCOPY_SRC", "/src")
WORK = os.environ.get("WORKCOPY_WORK", "/work")
# Sem dispositivos/arquivos especiais, como nos snapshots.
RSYNC = ["rsync", "-a", "--no-D", "-H", "--numeric-ids", "--info=nonreg0"]
# Da cópia para o projeto vai o conteúdo, não o dono. O root do sandbox é, no
# host, um UID subordinado: um arquivo dele no projeto ficaria fora do alcance
# do usuário.
TO_PROJECT = ["--no-owner", "--no-group"]
GIT_DIR = ".git"
LIST_LIMIT = 15
PENDING = 10


class Failure(Exception):
    pass


def tree():
    return os.path.join(WORK, "tree")


def base_file():
    return os.path.join(WORK, "base.json")


def show(path):
    return path.encode("utf-8", "backslashreplace").decode("utf-8")


def manifest(root):
    """{caminho: registro} de arquivos, links e pastas, sem o .git da raiz.

    A data das pastas não entra: ela muda com qualquer arquivo temporário.
    """
    entries = {}
    stack = [""]
    while stack:
        rel = stack.pop()
        try:
            with os.scandir(os.path.join(root, rel) if rel else root) as iterator:
                children = list(iterator)
        except OSError:
            continue
        for child in children:
            path = f"{rel}/{child.name}" if rel else child.name
            if path == GIT_DIR:
                continue
            try:
                info = child.stat(follow_symlinks=False)
            except OSError:
                continue
            mode = stat.S_IMODE(info.st_mode)
            if stat.S_ISDIR(info.st_mode):
                entries[path] = ["d", mode]
                stack.append(path)
            elif stat.S_ISREG(info.st_mode):
                entries[path] = ["f", info.st_size, info.st_mtime_ns, mode]
            elif stat.S_ISLNK(info.st_mode):
                try:
                    target = os.readlink(os.path.join(root, path))
                except OSError:
                    target = ""
                entries[path] = ["l", target]
    return entries


def load_base():
    try:
        with open(base_file(), encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        raise Failure("a cópia não tem linha de base; refaça com 'sandbox isolate off --discard' e 'sandbox isolate'")
    return data["entries"], set(data.get("conflicted", []))


def save_base(entries, conflicted):
    temporary = base_file() + ".tmp"
    with open(temporary, "w", encoding="utf-8") as handle:
        json.dump({"entries": entries, "conflicted": sorted(conflicted)}, handle)
    os.replace(temporary, base_file())


def normalize_scope(paths):
    scope = []
    for path in paths:
        if path in (".", "./"):
            # A raiz do projeto: tudo.
            return []
        while path.startswith("./"):
            path = path[2:]
        path = path.rstrip("/")
        if not path or path.startswith("/") or ".." in path.split("/"):
            raise Failure(f"caminho inválido: '{path}' (use caminhos relativos à raiz do projeto)")
        scope.append(path)
    return scope


def in_scope(path, scope):
    return not scope or any(path == item or path.startswith(item + "/") for item in scope)


def ancestors(path):
    parts = path.split("/")
    return ["/".join(parts[:count]) for count in range(1, len(parts))]


class Plan:
    def __init__(self, scope):
        self.base, self.conflicted = load_base()
        self.copy = manifest(tree())
        self.project = manifest(SRC)
        keys = set(self.base) | set(self.copy) | set(self.project)
        agent = {p for p in keys if self.base.get(p) != self.copy.get(p)}
        host = {p for p in keys if self.base.get(p) != self.project.get(p)}
        # O que a cópia tem de diferente do projeto por obra do agente.
        self.pending = {p for p in agent if self.copy.get(p) != self.project.get(p)}
        self.conflicts = self.pending & host
        candidates = {p for p in self.pending - self.conflicts if in_scope(p, scope)}
        self.unselected = self.pending - self.conflicts - candidates
        # Um caminho só vai para o projeto se as pastas acima dele forem
        # pastas lá, ou forem trocadas neste mesmo apply. Do contrário o
        # rsync falharia ou, pior, gravaria através de um link do projeto.
        # Em ordem, as pastas de cima são decididas antes do que está nelas.
        self.chosen, self.blocked = set(), {}
        for path in sorted(candidates):
            obstacle = next((a for a in ancestors(path)
                             if a not in self.chosen and self.project.get(a, ["d"])[0] != "d"), None)
            if obstacle is None:
                self.chosen.add(path)
            else:
                self.blocked[path] = obstacle
        self.incoming = {p for p in host - self.pending if self.copy.get(p) != self.project.get(p)}

    def digest(self):
        """Identifica o que este plano levaria ao projeto, e por cima de quê."""
        payload = [[p, self.copy.get(p), self.project.get(p)] for p in sorted(self.chosen)]
        return hashlib.sha256(json.dumps(payload).encode("ascii")).hexdigest()

    def action(self, path):
        if path not in self.copy:
            return "apagar"
        if path in self.conflicted:
            return "sobrescrever"
        return "alterar" if path in self.project else "criar"


def list_paths(title, paths, label):
    print(f"{title}: {len(paths)}")
    ordered = sorted(paths)
    for path in ordered[:LIST_LIMIT]:
        print(f"    {label(path):<12} {show(path)}")
    if len(ordered) > LIST_LIMIT:
        print(f"    ... e mais {len(ordered) - LIST_LIMIT}")


def report(plan):
    if plan.chosen:
        list_paths("mudanças do agente a aplicar no projeto", plan.chosen, plan.action)
        overwritten = plan.chosen & plan.conflicted
        if overwritten:
            print(f"    ({len(overwritten)} em 'sobrescrever' também mudaram no projeto; a versão da cópia vai prevalecer)")
    else:
        print("mudanças do agente a aplicar no projeto: 0")
    if plan.unselected:
        print(f"mudanças do agente fora dos caminhos escolhidos (continuam na cópia): {len(plan.unselected)}")
    if plan.blocked:
        list_paths("mudanças do agente que não dá para aplicar (continuam na cópia)", plan.blocked, lambda _: "bloqueada")
        obstacles = ", ".join(show(o) for o in sorted(set(plan.blocked.values()))[:5])
        print(f"    No projeto, não é uma pasta: {obstacles}. Resolva no projeto, ou aplique")
        print("    primeiro a pasta de cima se ela aparecer nos conflitos.")
    if plan.conflicts:
        list_paths("conflitos (mudaram no projeto e na cópia; nada é sobrescrito agora)", plan.conflicts, lambda _: "conflito")
        print("    Depois deste apply, rode 'sandbox apply' de novo para levar a versão da cópia,")
        print("    ou 'sandbox discard' para ficar com a do projeto.")
    if plan.incoming:
        print(f"mudanças do projeto a trazer para a cópia: {len(plan.incoming)}")


def patch(plan):
    for path in sorted(plan.chosen):
        old, new = plan.project.get(path), plan.copy.get(path)
        if (old and old[0] != "f") or (new and new[0] != "f"):
            continue
        left = os.path.join(SRC, path) if old else "/dev/null"
        right = os.path.join(tree(), path) if new else "/dev/null"
        sys.stdout.flush()
        subprocess.run(
            ["diff", "-u", "--label", f"a/{show(path)}" if old else "/dev/null",
             "--label", f"b/{show(path)}" if new else "/dev/null", left, right],
            check=False,
        )


def transfer(source_root, target_root, paths, source, target, options=()):
    """Deixa os caminhos dados em target iguais aos de source.

    Devolve os que não puderam ser aplicados, inclusive o que fica dentro de
    um caminho que falhou. Uma pasta que o outro lado encheu depois não é
    apagada: fica com o que tem. options são argumentos a mais para o rsync.
    """
    wanted = set(paths)
    failed = set()
    for path in sorted((p for p in paths if p not in source), reverse=True):
        full = os.path.join(target_root, path)
        try:
            if target.get(path, ["f"])[0] == "d":
                os.rmdir(full)
            else:
                os.unlink(full)
        except FileNotFoundError:
            pass
        except OSError as error:
            if error.errno not in (errno.ENOTEMPTY, errno.EEXIST):
                failed.add(path)
    copies = sorted(p for p in paths if p in source)
    for path in copies:
        # Abre caminho quando o tipo mudou (arquivo <-> pasta <-> link).
        old = target.get(path)
        if old and old[0] != source[path][0]:
            full = os.path.join(target_root, path)
            try:
                if old[0] == "d":
                    os.rmdir(full)
                else:
                    os.unlink(full)
            except FileNotFoundError:
                pass
            except OSError:
                failed.add(path)

    def obstructed(path):
        # Uma pasta de cima que falhou, ou que no destino é um arquivo ou um
        # link que não será trocado agora: nada é gravado através dela.
        for parent in ancestors(path):
            if parent in failed:
                return True
            entry = target.get(parent)
            if entry is not None and entry[0] != "d" and parent not in wanted:
                return True
        return False

    failed |= {p for p in copies if obstructed(p)}
    copies = [p for p in copies if p not in failed]
    if copies:
        # -I: a lista já diz o que mudou; o rsync só compararia em segundos.
        # O "./" é para o rsync não tomar por comentário um nome que começa
        # com "#" ou ";".
        result = subprocess.run(
            RSYNC + list(options) + ["-I", "--no-implied-dirs", "--from0", "--files-from=-",
                                     source_root + "/", target_root + "/"],
            input=b"".join(b"./" + os.fsencode(p) + b"\0" for p in copies),
            check=False,
        )
        if result.returncode != 0:
            raise Failure(f"o rsync falhou (código {result.returncode}); a cópia e a linha de base não foram atualizadas")
    return failed


def sync_git():
    """O .git da cópia acompanha o do projeto; nunca o contrário."""
    source = os.path.join(SRC, GIT_DIR)
    target = os.path.join(tree(), GIT_DIR)
    if os.path.isdir(source) and not os.path.islink(source):
        if os.path.lexists(target) and (os.path.islink(target) or not os.path.isdir(target)):
            os.unlink(target)
        subprocess.run(RSYNC + ["--delete", "--modify-window=-1", source + "/", target + "/"], check=False)
    elif os.path.lexists(source):
        if os.path.isdir(target) and not os.path.islink(target):
            shutil.rmtree(target)
        subprocess.run(RSYNC + ["-I", source, target], check=False)


def resync(held):
    """Cópia igual ao projeto, exceto nos caminhos pendentes; nova linha de base."""
    copy, project = manifest(tree()), manifest(SRC)
    differing = {p for p in set(copy) | set(project) if copy.get(p) != project.get(p)}
    held = {p for p in held if p in differing}
    failed = transfer(SRC, tree(), differing - held, project, copy)
    sync_git()
    entries = manifest(tree())
    # Para o que ficou pendente, a base é o projeto: continua contando como
    # mudança do agente e deixa de contar como mudança do projeto. O que não
    # pôde ser trazido fica com a base da cópia e é tentado de novo depois.
    for path in held:
        if path in project:
            entries[path] = project[path]
        else:
            entries.pop(path, None)
    return entries, len(differing - held - failed)


def command_init():
    if os.path.exists(base_file()):
        # Uma cópia de antes (a marca do modo isolado se perdeu no host):
        # refazê-la apagaria o que o agente fez e ainda não foi aplicado.
        plan = Plan([])
        print(f"workcopy: a cópia que já existia foi mantida ({len(plan.pending)} mudança(s) do agente não aplicada(s))")
        return
    os.makedirs(tree(), exist_ok=True)
    result = subprocess.run(RSYNC + ["--delete", SRC + "/", tree() + "/"], check=False)
    if result.returncode in (23, 24):
        # Sem uma cópia completa, nenhum `apply` terminaria depois: o snapshot
        # de antes dele exige o projeto inteiro legível.
        raise Failure("alguns arquivos do projeto não puderam ser lidos (veja acima). O modo isolado precisa "
                      "copiar o projeto inteiro: ajuste as permissões ou tire esses arquivos da pasta")
    if result.returncode != 0:
        raise Failure(f"o rsync falhou (código {result.returncode}); a cópia não foi criada")
    entries = manifest(tree())
    save_base(entries, set())
    print(f"workcopy: cópia criada ({len(entries)} itens)")


def command_status(arguments):
    flags = {a for a in arguments if a in ("--patch", "--digest")}
    plan = Plan(normalize_scope([a for a in arguments if a not in flags]))
    report(plan)
    if "--patch" in flags:
        patch(plan)
    if "--digest" in flags:
        sys.stdout.flush()
        print(f"workcopy-plan {plan.digest()}")
    return PENDING if plan.chosen else 0


def command_apply(arguments):
    expected = None
    if arguments and arguments[0].startswith("--expect="):
        expected, arguments = arguments[0].split("=", 1)[1], arguments[1:]
    plan = Plan(normalize_scope(arguments))
    if expected is not None and plan.digest() != expected:
        raise Failure("a cópia ou o projeto mudaram depois da lista mostrada; nada foi aplicado. "
                      "Rode 'sandbox apply' de novo")
    failed = transfer(tree(), SRC, plan.chosen, plan.copy, plan.project, TO_PROJECT)
    applied = plan.chosen - failed
    held = plan.pending - applied
    entries, brought = resync(held)
    # Conflitos de agora viram "sobrescrever" no próximo apply.
    save_base(entries, ((plan.conflicted & plan.pending) - applied) | plan.conflicts)
    print(f"workcopy: {len(applied)} mudança(s) do agente aplicada(s) no projeto; "
          f"{brought} do projeto trazida(s) para a cópia")
    if failed:
        list_paths("não puderam ser aplicadas (continuam na cópia)", failed, lambda _: "falhou")
    if plan.conflicts:
        print(f"workcopy: {len(plan.conflicts)} conflito(s) ficaram na cópia; rode 'sandbox apply' de novo "
              "para levar a versão da cópia, ou 'sandbox discard'")
    if plan.blocked:
        print(f"workcopy: {len(plan.blocked)} mudança(s) bloqueada(s) ficaram na cópia (veja 'sandbox apply -n')")
    return 1 if failed else 0


def command_discard():
    entries, restored = resync(set())
    save_base(entries, set())
    print(f"workcopy: cópia igual ao projeto de novo ({restored} item(ns) refeito(s))")


def self_test():
    global SRC, WORK
    if shutil.which("rsync") is None:
        print("self-test: rsync indisponível", file=sys.stderr)
        return 3
    failures = []

    def expect(what, wanted, got):
        if wanted != got:
            failures.append(f"{what}: esperado {wanted!r}, obtido {got!r}")

    def write(root, path, text):
        full = os.path.join(root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as handle:
            handle.write(text)

    def read(root, path):
        try:
            with open(os.path.join(root, path), encoding="utf-8") as handle:
                return handle.read()
        except OSError:
            return None

    def owner(root, path):
        info = os.lstat(os.path.join(root, path))
        return info.st_uid, info.st_gid

    def quiet(function, *arguments):
        saved = sys.stdout
        sys.stdout = open(os.devnull, "w", encoding="utf-8")
        try:
            return function(*arguments)
        finally:
            sys.stdout.close()
            sys.stdout = saved

    with tempfile.TemporaryDirectory() as temporary:
        SRC, WORK = os.path.join(temporary, "project"), os.path.join(temporary, "work")
        copy = tree()
        os.makedirs(WORK)
        write(SRC, "a.txt", "1")
        write(SRC, "dir/b.txt", "b")
        write(SRC, "keep.txt", "k")
        write(SRC, ".git/HEAD", "ref")
        quiet(command_init)
        expect("cópia inicial", ("1", "b", "ref"), (read(copy, "a.txt"), read(copy, "dir/b.txt"), read(copy, ".git/HEAD")))
        expect("nada pendente após init", 0, quiet(command_status, []))

        # O agente e o usuário mexem em arquivos diferentes.
        write(copy, "a.txt", "agente")
        write(copy, "new/c.txt", "c")
        os.unlink(os.path.join(copy, "keep.txt"))
        write(copy, ".git/HEAD", "commit do agente")
        write(SRC, "dir/b.txt", "usuário")
        write(SRC, "host.txt", "h")
        expect("mudanças do agente pendentes", PENDING, quiet(command_status, []))
        expect("status não altera nada", ("1", "k"), (read(SRC, "a.txt"), read(SRC, "keep.txt")))
        quiet(command_apply, [])
        expect("apply leva as mudanças do agente", ("agente", "c", None), (read(SRC, "a.txt"), read(SRC, "new/c.txt"), read(SRC, "keep.txt")))
        expect("apply preserva as do projeto", ("usuário", "h"), (read(SRC, "dir/b.txt"), read(SRC, "host.txt")))
        expect("apply traz as do projeto para a cópia", ("usuário", "h"), (read(copy, "dir/b.txt"), read(copy, "host.txt")))
        expect("o .git não sai da cópia e é refeito", ("ref", "ref"), (read(SRC, ".git/HEAD"), read(copy, ".git/HEAD")))
        expect("nada pendente após apply", 0, quiet(command_status, []))

        # Conflito: nada é sobrescrito; o segundo apply leva a versão da cópia.
        write(copy, "a.txt", "agente 2")
        write(SRC, "a.txt", "usuário 2")
        expect("conflito não conta como mudança a aplicar", 0, quiet(command_status, []))
        quiet(command_apply, [])
        expect("conflito preserva os dois lados", ("usuário 2", "agente 2"), (read(SRC, "a.txt"), read(copy, "a.txt")))
        expect("conflito fica pendente", PENDING, quiet(command_status, []))
        plan = Plan([])
        expect("conflito marcado para sobrescrever", "sobrescrever", plan.action("a.txt"))
        quiet(command_apply, [])
        expect("segundo apply leva a versão da cópia", "agente 2", read(SRC, "a.txt"))

        # Só os caminhos pedidos.
        write(copy, "a.txt", "agente 3")
        write(copy, "dir/b.txt", "agente b")
        quiet(command_apply, ["dir"])
        expect("apply por caminho", ("agente 2", "agente b"), (read(SRC, "a.txt"), read(SRC, "dir/b.txt")))
        expect("o resto continua pendente", PENDING, quiet(command_status, []))

        # Pasta apagada pelo agente em que o usuário criou um arquivo.
        shutil.rmtree(os.path.join(copy, "dir"))
        write(SRC, "dir/novo.txt", "n")
        quiet(command_apply, [])
        expect("pasta apagada pelo agente mantém o arquivo novo do usuário", (None, "n"), (read(SRC, "dir/b.txt"), read(SRC, "dir/novo.txt")))

        # Arquivo trocado por pasta.
        os.unlink(os.path.join(copy, "host.txt"))
        write(copy, "host.txt/dentro", "d")
        quiet(command_apply, [])
        expect("arquivo trocado por pasta", "d", read(SRC, "host.txt/dentro"))

        # A raiz como caminho é tudo; um nome começado em "#" não é comentário.
        write(copy, "#notas.md", "n")
        quiet(command_apply, ["."])
        expect("apply . aplica tudo, inclusive nome começado em #", ("agente 3", "n"), (read(SRC, "a.txt"), read(SRC, "#notas.md")))
        expect("nada pendente após apply .", 0, quiet(command_status, []))

        # O plano mostrado é o plano aplicado: se a cópia mudou, nada é feito.
        write(copy, "a.txt", "agente 4")
        shown = Plan([]).digest()
        write(copy, "a.txt", "agente 5!")
        try:
            quiet(command_apply, [f"--expect={shown}"])
            failures.append("apply aceitou um plano diferente do mostrado")
        except Failure:
            pass
        expect("plano diferente não aplica nada", "agente 3", read(SRC, "a.txt"))
        quiet(command_apply, [f"--expect={Plan([]).digest()}"])
        expect("plano igual ao mostrado é aplicado", "agente 5!", read(SRC, "a.txt"))

        # Pasta que virou link no projeto: nada é gravado através dele.
        write(SRC, "lib/real.js", "r")
        write(SRC, "vendor/v.js", "v")
        quiet(command_apply, [])
        shutil.rmtree(os.path.join(SRC, "vendor"))
        os.symlink("lib", os.path.join(SRC, "vendor"))
        write(copy, "vendor/real.js", "do agente")
        write(copy, "vendor/novo.js", "novo")
        expect("caminho sob um link do projeto é bloqueado", ["vendor/novo.js", "vendor/real.js"], sorted(Plan([]).blocked))
        quiet(command_apply, [])
        expect("nada é gravado através do link", ("r", None), (read(SRC, "lib/real.js"), read(SRC, "lib/novo.js")))
        expect("o bloqueado continua na cópia", "novo", read(copy, "vendor/novo.js"))
        os.unlink(os.path.join(SRC, "vendor"))
        quiet(command_apply, [])
        expect("sem o link, o bloqueado é aplicado", "novo", read(SRC, "vendor/novo.js"))

        # Arquivo editado pelo usuário e trocado por pasta pelo agente: a pasta
        # e o que há nela esperam o segundo apply.
        write(SRC, "f", "usuário")
        quiet(command_apply, [])
        os.unlink(os.path.join(copy, "f"))
        write(copy, "f/x", "x")
        write(SRC, "f", "usuário de novo")
        quiet(command_apply, [])
        expect("conflito de tipo preserva o arquivo do usuário", "usuário de novo", read(SRC, "f"))
        expect("conflito de tipo preserva a pasta do agente", "x", read(copy, "f/x"))
        quiet(command_apply, [])
        expect("segundo apply troca o arquivo pela pasta", "x", read(SRC, "f/x"))

        # Pasta trocada por arquivo pelo agente, com arquivo novo do usuário
        # nela: os dois lados ficam como estão e o apply termina.
        write(SRC, "d/old", "o")
        quiet(command_apply, [])
        shutil.rmtree(os.path.join(copy, "d"))
        write(copy, "d", "agora é arquivo")
        write(SRC, "d/do-usuario", "u")
        quiet(command_apply, [])
        expect("pasta com arquivo novo do usuário não é trocada", "u", read(SRC, "d/do-usuario"))
        expect("a troca do agente continua na cópia", "agora é arquivo", read(copy, "d"))
        os.unlink(os.path.join(SRC, "d/do-usuario"))
        quiet(command_apply, [])
        expect("sem o arquivo do usuário, a troca é aplicada", "agora é arquivo", read(SRC, "d"))

        # Arquivo criado com sudo no sandbox: na cópia é de outro usuário; no
        # projeto fica de quem aplica. Só o root monta esse caso, e é como
        # root que o apply roda no container auxiliar.
        write(copy, "sudo/criado.txt", "s")
        write(copy, "a.txt", "do root")
        touched = ("sudo", "sudo/criado.txt", "a.txt")
        foreign = os.geteuid() == 0
        if foreign:
            for path in touched:
                os.chown(os.path.join(copy, path), 1, 1)
        quiet(command_apply, [])
        expect("apply leva o conteúdo do que é de outro usuário", ("s", "do root"), (read(SRC, "sudo/criado.txt"), read(SRC, "a.txt")))
        # lib/real.js foi gravado no projeto por este processo.
        expect("apply não leva o dono da cópia", [owner(SRC, "lib/real.js")] * 3, [owner(SRC, path) for path in touched])
        expect("nada pendente após apply de outro dono", 0, quiet(command_status, []))

        # init não refaz uma cópia que já existe.
        write(copy, "a.txt", "não aplicado")
        quiet(command_init)
        expect("init mantém a cópia existente", "não aplicado", read(copy, "a.txt"))
        quiet(command_apply, [])

        # O acidente: rm -rf na cópia. O projeto fica intacto e discard refaz.
        for name in os.listdir(copy):
            if name != GIT_DIR:
                target = os.path.join(copy, name)
                shutil.rmtree(target) if os.path.isdir(target) else os.unlink(target)
        expect("rm -rf na cópia fica pendente", PENDING, quiet(command_status, []))
        expect("rm -rf na cópia não toca o projeto", "não aplicado", read(SRC, "a.txt"))
        quiet(command_discard)
        expect("discard refaz a cópia", ("não aplicado", "c"), (read(copy, "a.txt"), read(copy, "new/c.txt")))
        expect("nada pendente após discard", 0, quiet(command_status, []))

        try:
            normalize_scope(["../fora"])
            failures.append("caminho com .. foi aceito")
        except Failure:
            pass

    for failure in failures:
        print(f"self-test FALHOU: {failure}", file=sys.stderr)
    if failures:
        return 1
    print("self-test ok: copiar, aplicar, preservar o projeto, conflito, caminho, link, plano, discard"
          + (", dono" if foreign else " (dono: só como root)"))
    return 0


def main(arguments):
    if not arguments:
        print(__doc__, file=sys.stderr)
        return 2
    command, rest = arguments[0], arguments[1:]
    try:
        if command == "init":
            command_init()
        elif command == "status":
            return command_status(rest)
        elif command == "apply":
            return command_apply(rest)
        elif command == "discard":
            command_discard()
        elif command == "self-test":
            return self_test()
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except Failure as failure:
        print(f"workcopy: {failure}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
