# Instruções para agentes — Sandbox AI

Este arquivo é para quem **altera o ambiente** (pessoas e agentes), no host. Ele não vai para a imagem: o agente que trabalha dentro do sandbox, num projeto do usuário, recebe apenas [`config/opencode/SANDBOX.md`](config/opencode/SANDBOX.md).

## Objetivo

O repositório (clonado em qualquer pasta do host; aqui chamada de `<raiz>`) contém o ambiente em `<raiz>/blackbox/`. Não presuma um caminho absoluto fixo no host. O diretório `blackbox/` constrói um ambiente de desenvolvimento reproduzível com OpenCode V2, Git, Podman e podman-compose. O container do agente é rootless e o Podman interno usa armazenamento próprio. Wayland, áudio e GPU são perfis opcionais.

**Propósito:** executar agentes de IA e fazer experimentos sem prejudicar o computador host. O agente acessa a internet, mas nunca o PC (arquivos fora de `/workspace`, motor de containers, credenciais, serviços do host e da LAN). O modelo de ameaça é **erro, não malícia**: o ambiente protege o host de um agente confiável que erra, não de um agente hostil. Veja `docs/SECURITY.md`, seção "Objetivo de proteção".

A separação é obrigatória: o ambiente fica em `<raiz>/blackbox/` e nunca é montado num container; cada projeto do usuário (em `<raiz>/sandbox/` ou em qualquer outra pasta) tem o seu próprio sandbox e aparece como `/workspace`.

**Onde você está?** Se o diretório atual é `/workspace` e existe `/etc/opencode`, você está **dentro do container**: só o projeto do usuário está visível, `blackbox/` não existe e o ambiente não pode ser alterado daí. Caso contrário, você está no host, com acesso ao repositório completo.

## Como o ambiente é montado

- [`sandbox`](sandbox) é o único ponto de entrada. Ele cria os containers com `podman run`, sem Compose: a função `assemble` monta os argumentos e `./sandbox config` os mostra.
- Cada workspace tem dois containers: `<nome>-net`, dono do namespace de rede, que carrega o firewall de [`scripts/netfilter.sh`](scripts/netfilter.sh); e `<nome>`, o container do agente, que entra nesse namespace sem nenhuma capability de rede.
- [`scripts/snapshot.sh`](scripts/snapshot.sh) roda num container auxiliar, efêmero e sem rede, e copia o workspace (e as credenciais do `HOME` do sandbox) para o volume `sandbox_snapshots`.
- [`scripts/workcopy.py`](scripts/workcopy.py) roda no mesmo tipo de container auxiliar e implementa o modo isolado: o agente recebe uma cópia do projeto num volume, e só o `apply` escreve na pasta real.
- [`scripts/forward.py`](scripts/forward.py) encaminha portas: um container `<nome>-fwd`, criado por `assemble_forward`, publica em `127.0.0.1` e fala com o sandbox por um socket Unix num volume próprio. O namespace do agente não publica portas.
- O que o `sandbox` anota sobre cada projeto (pasta, pacotes extras, modo isolado) fica no host, em `~/.config/sandbox-ai/`, e nunca é montado.
- A política de rede está descrita **somente** em `docs/SECURITY.md`, seção "Rede de saída". Os outros documentos apontam para lá; não a repita.

## Comandos úteis

Execute no host, a partir de `<raiz>/blackbox/` (ou use `./sandbox.sh <comando>` a partir de `<raiz>/`):

```bash
./sandbox doctor
./sandbox build
./sandbox config
./sandbox validate --static
./sandbox validate
./sandbox shell
./sandbox ai
./sandbox gui-verify
./sandbox status
./sandbox down
```

Dentro do container:

```bash
sandbox-verify
distrobox list
podman info
podman-compose --version
opencode --version
```

Use `VERIFY_PULL=0 sandbox-verify` para verificações sem baixar a imagem BusyBox de teste.

## Limites de segurança

- Não montar `/run/user/*/podman/podman.sock`, `/var/run/docker.sock`, o `HOME` completo, chaves SSH ou sockets de agentes do host.
- Não adicionar `--privileged`, namespaces do host (`--network host`, `--pid host`...), `--cap-add SYS_ADMIN`, `seccomp=unconfined` ou `--user 0` ao container do agente como solução de problema.
- O agente nunca pode alcançar o PC do usuário nem a rede local. Não dar rede própria ao container do agente, não adicionar capabilities a ele, não mover o firewall para dentro dele, não afrouxar as faixas de `scripts/netfilter.sh` nem reativar IPv6. `NET_ADMIN` existe só no container de rede, que não monta nada. Se um destino necessário for rejeitado, informar o usuário.
- O volume `sandbox_snapshots` nunca é montado no container do agente. No modo isolado, a pasta do projeto também não: só a subpasta `tree` do volume da cópia.
- Portas só pelo container `<nome>-fwd`, só em `127.0.0.1`. Ele tem rede própria e por isso não recebe capabilities, mounts além do volume do socket, nem nada do host. Não publicar portas no container de rede nem no do agente, e não fazer o `-fwd` abrir conexões de saída.
- O limite de memória vai sempre com `--memory-swap` igual: não remover.
- Não usar `no-new-privileges` no container do agente: `newuidmap` e `newgidmap` são necessários para o rootless aninhado, e o `sudo` também depende disso.
- `/dev/fuse`, `label=disable` e `NET_ADMIN` no container de rede são exceções deliberadas. Explicar qualquer alteração em `docs/SECURITY.md`.
- Não montar todo o `XDG_RUNTIME_DIR`. Expor somente os sockets necessários.
- PipeWire/PulseAudio pode conceder acesso a microfone e outras fontes de mídia; não ativá-lo no perfil headless.
- GPU, X11 e WSLg são opt-in. Preferir Wayland a X11.
- O `sudo` sem senha do container do agente (`config/sudoers`) é uma exceção deliberada, pedida pelo usuário: dá root só dentro do user namespace do container. O que mantém esse root contido é o bounding set sem `SYS_ADMIN` nem `NET_ADMIN` e o fato de o firewall, os snapshots e a cópia isolada rodarem em outros containers: não adicionar capabilities ao agente, não trocar o `sudo` por `--user 0` e não mover essas funções para dentro dele. As políticas em `/etc/opencode` passam a ser alteráveis pelo agente; não contar com elas como barreira. Veja `docs/SECURITY.md`, "`sudo` sem senha no container do agente".
- Não incluir tokens, cookies, chaves de provedores ou credenciais em arquivos versionados, `Containerfile`, logs ou prompts.
- O repositório é **público**. Não usar `git commit --no-verify`, não desativar `core.hooksPath` e não remover regras de `.githooks/pre-commit`, `.gitignore` ou `.github/workflows/secret-scan.yml` para fazer um commit passar. Se o hook bloquear, parar e informar o usuário; usar `gitleaks:allow`, ou uma entrada em `.gitleaksignore` para um achado que já está num commit publicado, somente para falso positivo confirmado pelo usuário.
- Não executar `git push`, `sudo`, `doas`, `podman system reset`, `./sandbox reset`, `./sandbox rm`, `./sandbox prune` ou a remoção de volumes sem decisão explícita do usuário. O `reset` apaga as credenciais do OpenCode, o `HOME` persistente e os armazenamentos aninhados; `rm` e `prune` apagam os snapshots e a cópia isolada de um projeto.
- Nas permissões do OpenCode, o que sai do sandbox (`git push`, publicação de pacotes e imagens) continua em `ask`. Não transformar essas regras em `allow` nem recomendar `--auto` como padrão. O shell geral é `allow` de propósito: a barreira é o container (veja `docs/SECURITY.md`, "Permissões do OpenCode").

## Convenções do repositório

- Documentação e instruções em português do Brasil; identificadores e comandos em inglês.
- YAML e JSONC com dois espaços; shell com quatro espaços e `set -euo pipefail`. Os scripts passam no `shellcheck --severity=warning`.
- Manter compatibilidade com OpenCode V2: usar `permissions`, `shell`, `subagent` e frontmatter V2, não os campos V1 `permission`, `bash` ou `task`.
- A imagem é Arch Linux (só x86_64). Fixar o digest da imagem base, o dia do snapshot dos repositórios (`ARCH_SNAPSHOT`, nunca anterior à base; os dois mudam juntos) e as versões e checksums do OpenCode, do starship e do yay. Não introduzir `latest` nem apontar o `Server` do `pacman` para um espelho comum: sem o snapshot, `pacman -S` numa imagem com alguns dias vira upgrade parcial (S-24). No `packages`, só `aur/NOME` vai ao AUR; não fazer um nome sem prefixo cair lá (S-25). A imagem local é sempre `localhost/sandbox-ai:local`; as derivadas com pacotes de um projeto são `localhost/sandbox-ai:pkg-<hash>` e só o container do agente as usa.
- O shell interativo é fish + starship (`config/sandbox.fish`); scripts continuam em Bash. Não remover o shim do distrobox (`scripts/distrobox-podman.sh`) nem contorná-lo liberando seccomp, `SYS_ADMIN` ou cgroups no container do agente.
- Não executar scripts de instalação remotos diretamente no shell. Downloads devem usar HTTPS e verificação SHA-256.
- Preservar os rótulos `ai.sandbox.*` dos containers e os caminhos internos `/workspace`, `/home/podman` e `/run/user/1000`, salvo mudança coordenada em todos os arquivos (`sandbox`, `scripts/validate.sh`, documentação).
- Não colocar código do ambiente em `<raiz>/sandbox/` nem projetos do usuário em `<raiz>/blackbox/`. Alterações no ambiente são feitas no host e entram no container por novo build.
- Manter o perfil padrão sem portas publicadas e sem acesso a GUI, áudio ou GPU.
- `config/opencode/SANDBOX.md` é lido pelo agente em toda sessão: mantê-lo curto, verdadeiro e sem detalhes de manutenção. Ao mudar rede, instalação de ferramentas ou containers aninhados, conferir se ele continua correto.
- Atualizar o `README.md` da raiz (guia de uso), `docs/` e `AGENTS.md` quando comandos ou arquitetura mudarem. O `blackbox/README.md` é só um índice.

## Mensagens de commit

Usar [Conventional Commits](https://www.conventionalcommits.org/pt-br/v1.0.0/):

```text
<tipo>(<escopo opcional>): <descrição>

<corpo opcional: o que mudou e por quê>

<rodapé opcional: BREAKING CHANGE: ..., Refs: #123>
```

- `tipo` em inglês e minúsculo: `feat` (funcionalidade), `fix` (correção), `docs` (somente documentação), `refactor` (sem mudar comportamento), `test`, `build` (imagem, Containerfile, dependências), `ci`, `chore` (manutenção), `perf`, `style`, `revert`.
- `escopo` opcional, curto e em minúsculas. Neste repositório, prefira: `image` (Containerfile), `cli` (`sandbox`/`sandbox.sh`), `network` (firewall), `snapshot`, `gui`, `opencode`, `security`, `docs`.
- `descrição` em português do Brasil, no imperativo, sem ponto final e com até 72 caracteres na primeira linha. Exemplo: `fix(cli): resolver WORKSPACE_DIR relativo a partir da raiz`.
- Mudança incompatível: `!` após o tipo/escopo (`feat(cli)!: ...`) **e** rodapé `BREAKING CHANGE: <explicação>`.
- Um commit por mudança lógica; não misturar refatoração com correção.
- Em projetos do usuário que já tenham convenção própria de commits, seguir a do projeto.

## Ao modificar

1. Ler `docs/ARCHITECTURE.md` e `docs/SECURITY.md` antes de alterar privilégios, mounts ou rede.
2. Fazer a menor alteração que atenda ao pedido; não sobrescrever trabalho do usuário.
3. Rodar `./sandbox validate` **antes e depois** de mudanças em imagem, rede, mounts, permissões ou no script `sandbox`. O `scripts/validate.sh` é o contrato de saúde e isolamento: cada checagem tem um ID e o motivo. Nunca enfraquecer, pular ou remover uma checagem para fazê-la passar; corrigir a mudança. Se o usuário pedir explicitamente para mudar um requisito, alterar a checagem, o motivo e `docs/SECURITY.md` no mesmo commit. Requisito novo = checagem nova com ID novo; IDs aposentados não são reutilizados.
4. Sem Podman disponível, rodar ao menos `./sandbox validate --static` e declarar que a validação em runtime não foi executada.
5. Mudanças no `Containerfile` ou no que ele copia (`scripts/`, `config/`, `.opencode/agents/`) só valem numa imagem nova. O `sandbox` grava na imagem um identificador desses arquivos (rótulo `ai.sandbox.source`) e a reconstrói sozinho no próximo comando quando eles mudam: o script e a imagem trocam argumentos entre si (snapshots, modo isolado, firewall, encaminhador) e precisam ser da mesma versão. O `validate` confere o resultado nos containers em execução, inclusive o `-fwd` (H-04 e H-07). Depois de mexer no firewall, conferir também `./scripts/netfilter.sh self-test`. Os autotestes de `snapshot.sh` e `workcopy.py` (`self-test`) precisam de rsync: sem ele no host, o `validate --static` os marca como ignorados e o `validate` completo os roda dentro da imagem (H-08).
6. As checagens estáticas leem os argumentos reais dos containers (`SANDBOX_OFFLINE=1 ./sandbox config --argv`, um perfil por vez) e, onde importa que nada mais exista, também o texto do script: um único `--cap-add`, os quatro modos de `--network`, um único `--publish` e as quatro chamadas de `podman run`, cada uma com um dos arrays conferidos e nada mais na linha (S-23). Ao criar um container novo ou um perfil novo, inclua-o na saída do `config --argv` e nas checagens; não acrescente opções direto numa chamada de `podman run`.
7. Quando a GUI for alterada, rodar `./sandbox gui-verify` e `./sandbox validate` com o perfil GUI ativo; se não houver sessão gráfica, declarar que o teste não foi executado em vez de afirmar que passou.
8. Depois de uma mudança grande (imagem base, rede, mounts, formato de estado), disparar também o workflow `runtime` (`gh workflow run runtime.yml --ref <branch>`): ele repete o build, o `validate` e um teste de ponta a ponta de cada comando em Ubuntu, Fedora (SELinux), Debian e Arch, fora do WSL.
9. Revisar o diff e procurar segredos antes de concluir. Não fazer commit ou push automaticamente; quando o usuário pedir um commit, seguir a seção "Mensagens de commit".

## Agentes especializados

- `reviewer`: revisão somente leitura de corretude, regressões e testes.
- `security-reviewer`: revisão somente leitura de isolamento, segredos, supply chain e permissões.

O agente principal deve acionar o revisor adequado para mudanças não triviais. Achados precisam citar arquivo e linha, priorizar riscos reais e evitar alterações automáticas durante a revisão.
