# Arquitetura e decisões

## Visão geral

```text
host: <raiz-do-repositório>/blackbox/     ambiente versionado, nunca montado
host: pasta do projeto                    um sandbox por projeto (workspace)
                     │
usuário Linux/WSL2   ▼
└── Podman rootless do host
    ├── <nome>-net                        dono do namespace de rede
    │   └── nftables                      internet pública sim; host, LAN e IPv6 não
    ├── <nome>                            container do agente (UID 1000), na rede do -net
    │   ├── /workspace                    somente o projeto escolhido (ou a cópia dele, no modo isolado)
    │   ├── /home/podman                  volume persistente (ferramentas, chaves, config)
    │   ├── OpenCode --standalone         agente e ferramentas
    │   ├── Git / Python / Node
    │   ├── Podman + podman-compose       motor aninhado, não o socket do host
    │   │   └── containers internos       storage do projeto, mesma rede filtrada
    │   └── sockets opcionais             Wayland, PipeWire/PulseAudio, X11, GPU
    ├── <nome>-fwd                        só com `forward`: publica portas em 127.0.0.1
    └── containers auxiliares             efêmeros, sem rede: snapshots e cópia isolada
```

O script [`sandbox`](../sandbox) cria tudo com `podman run`, sem Compose: os argumentos de cada container são montados por perfil nas funções `assemble` e `assemble_forward`, e `./sandbox config` mostra o resultado (`config --gui` mostra os de um perfil gráfico). O `validate --static` confere esses mesmos argumentos, pedidos com `config --argv` em modo offline, em vez de procurar texto no script.

O que o `sandbox` precisa lembrar de cada projeto fica no host, em `~/.config/sandbox-ai/<instância>/`: o caminho da pasta (para o `prune`), a lista de pacotes extras e a marca do modo isolado. Nenhum container monta essa pasta.

Uma trava por projeto (`flock`) serializa os comandos que criam, removem ou copiam: dois `up` ao mesmo tempo não disputam os mesmos containers. A trava é solta antes de a sessão começar, então nunca espera por um agente em execução, e nenhum processo do Podman a herda.

Há dois níveis de user namespaces. No host, o processo continua sem root. O modo `keep-id:uid=1000,gid=1000` mapeia o UID/GID de quem chamou o Podman para o usuário `podman` dentro do container, independentemente de o UID do host ser 1000. Isso preserva a propriedade dos arquivos no bind mount.

O usuário interno já existe na imagem oficial e possui faixas em `/etc/subuid` e `/etc/subgid` que evitam o UID 1000. Assim, o Podman aninhado pode criar seus próprios mapeamentos.

## Um sandbox por projeto

Cada pasta de workspace tem a sua instância: o nome é `<prefixo>-<pasta>-<hash do caminho>`, e os dois containers, o storage do Podman aninhado e os snapshots levam esse identificador. O workspace vem de `-w`, de `WORKSPACE_DIR` ou da pasta atual: dentro do repositório, o projeto de `sandbox/` onde o usuário está (ou o único que existir); fora dele, o projeto Git que contém a pasta atual. Uma pasta que não é um projeto Git nunca é escolhida em silêncio.

Isso limita o estrago de um erro ao projeto em uso e permite manter vários sandboxes ao mesmo tempo. O `HOME` do agente e os volumes do OpenCode são compartilhados entre as instâncias, para que login, chaves e ferramentas instaladas valham em todos os projetos; o storage do Podman aninhado não pode ser compartilhado por dois containers em execução e por isso é de cada projeto.

## Escolha do Podman aninhado

| Estratégia | Vantagem | Custo/risco | Decisão |
|---|---|---|---|
| Montar `podman.sock` do host | Simples e compatível | O agente controla todos os containers e bind mounts disponíveis ao usuário do host | Rejeitada como padrão |
| Podman aninhado com `--privileged` | Menos ajustes | Remove várias barreiras de isolamento | Rejeitada |
| Podman aninhado rootless, `/dev/fuse`, sem `--privileged` | Storage e lifecycle separados; menos privilégios | SELinux externo precisa de exceção; há complexidade de UID e rede | **Adotada** |
| VM dedicada | Forte separação de kernel | Mais recursos e operação | Fora do objetivo |

A imagem deriva de `quay.io/podman/stable:v6.1.3-immutable` pelo digest multi-arquitetura. A configuração oficial dessa imagem já usa `fuse-overlayfs`, usuário UID 1000 e defaults destinados a Podman-em-Podman.

`/dev/fuse` é o único dispositivo do perfil headless. `label=disable` é exigido pela receita oficial para containers aninhados em hosts SELinux e não desativa o SELinux do host. O impacto está documentado em [SECURITY.md](SECURITY.md).

## Shell e ferramentas interativas

O shell de login do usuário no container é fish com starship (binário estático fixado por SHA-256), configurado em `/etc/fish/conf.d/sandbox.fish`; assim o ambiente não depende do shell nem da configuração do host. Os scripts do projeto continuam em Bash.

O distrobox é empacotado pelo Fedora e roda sobre o Podman aninhado. Links em `/usr/local/bin` passam os comandos `distrobox*` por `scripts/distrobox-wrapper.sh`, que coloca o shim `scripts/distrobox-podman.sh` primeiro no `PATH` apenas para o distrobox.

O usuário do container tem `sudo` sem senha ([`config/sudoers`](../config/sudoers)); o root que ele dá existe só no user namespace do container (veja [SECURITY.md](SECURITY.md#sudo-sem-senha-no-container-do-agente)). Ferramentas de usuário vão para o `HOME` persistente (`npm install -g` usa `~/.local`; `~/.local/bin` e `~/.cargo/bin` estão no `PATH`). Pacotes de sistema instalados com `sudo dnf install` duram até o container ser recriado; os permanentes ficam na imagem do projeto, e os de outras distribuições, num distrobox.

### Pacotes por projeto

`./sandbox packages add NOME` grava a lista no host. Na criação do sandbox, `ensure_agent_image` constrói uma imagem derivada (`FROM localhost/sandbox-ai:local`, `dnf install` como root, de volta ao usuário 1000) com a tag `localhost/sandbox-ai:pkg-<hash>`, em que o hash cobre o ID da imagem base e a lista. Reconstruir a base ou mudar a lista gera outra imagem e recria o sandbox. Só o container do agente usa a imagem derivada; o de rede, o de portas e os auxiliares usam sempre a base. O `prune` remove as derivadas que nenhum projeto pede mais.

### Agente em segundo plano

`ai --detach` inicia o agente dentro de uma sessão `tmux` chamada `ai` no container; `attach` volta a ela. O comando do agente vem de `SANDBOX_AI_CMD` (padrão `opencode --standalone /workspace`).

## Rede

A política (o que é liberado, o que é rejeitado e os limites) está em [SECURITY.md](SECURITY.md#rede-de-saída). Aqui fica só o mecanismo.

| Alternativa | Problema | Decisão |
|---|---|---|
| Proxy HTTP com lista de domínios | Quebra a cada ferramenta nova | Abandonada |
| Proxy HTTP que só libera IP público | Só atende clientes que respeitam `HTTP(S)_PROXY`; o `fetch` do Node, UDP e protocolos próprios ficam sem rede; cada distrobox precisa herdar as variáveis | Abandonada |
| Firewall no namespace de rede | Exige um container auxiliar com `NET_ADMIN` | **Adotada** |

O container `<nome>-net` é criado primeiro, com `--network pasta:--ipv4-only`. Ele executa `scripts/netfilter.sh run <redes do host>`, que carrega uma tabela nftables no gancho `output` e fica parado. O `sandbox` espera o healthcheck confirmar as regras e só então cria o container do agente com `--network container:<nome>-net`. O agente entra num namespace que já está filtrado e não tem capability para alterá-lo.

A configuração da imagem oficial define `netns="host"` para o motor aninhado: “host” nesse caso é o namespace do **sandbox**, não o da máquina. Consequências:

- containers internos e distroboxes passam pelo mesmo firewall, sem configuração;
- um serviço de container interno fica em `localhost` do sandbox, na porta em que escuta; o mapeamento de `-p` no motor interno é ignorado e nada é publicado no host real;
- o motor interno não cria redes próprias (`--network bridge`, rede padrão do Compose): o container do agente não tem `/dev/net/tun`. Stacks do Compose usam `network_mode: host`;
- portas abaixo de 1024 são liberadas dentro do namespace (`ip_unprivileged_port_start=0`), para que servidores como nginx subam na porta padrão. Nada disso é exposto ao host;
- nenhuma porta é publicada neste namespace. Para o host alcançar um servidor do sandbox existe o `forward`, descrito abaixo;
- as redes do host mudam com Wi-Fi, VPN e Docker. A cada comando sobre um sandbox em execução, o `sandbox` envia a lista atual com `netfilter sync`: o firewall confirma que as regras estão carregadas e, se a lista mudou, troca-as numa única transação, sem recriar nada.

### Encaminhamento de portas

Publicar uma porta num container exige recriá-lo, e recriar o container de rede derruba o agente. Por isso o `forward` usa um terceiro container, `<nome>-fwd`, que pode ser recriado à vontade:

- o `-fwd` tem rede própria (`pasta`), publica as portas pedidas em `127.0.0.1` do host e roda `scripts/forward.py listen`;
- dentro do sandbox, o entrypoint deixa `scripts/forward.py serve` atendendo um socket Unix em `/run/sandbox-forward`, um volume (`sandbox_forward_<instância>`) montado nos dois containers;
- cada conexão aceita pelo `-fwd` é entregue ao socket com o número da porta, e o `serve` a liga a `127.0.0.1:PORTA` do sandbox.

Mudar a lista de portas recria só o `-fwd`. Recriar o sandbox não mexe nele: o volume é o mesmo, e o novo `serve` recria o socket. As portas publicadas ficam no rótulo `ai.sandbox.ports` do `-fwd`. As garantias estão em [SECURITY.md](SECURITY.md#portas-publicadas-forward).

## Persistência

| Volume | Montado em | Conteúdo |
|---|---|---|
| `sandbox_home` | `/home/podman` | ferramentas de usuário, chaves SSH criadas no sandbox, `~/.gitconfig`, histórico |
| `sandbox_opencode-config`, `-data`, `-cache` | subpastas de `~/.config`, `~/.local/share` e `~/.cache` | configuração, credenciais e sessões do OpenCode |
| `sandbox_podman-storage_<instância>` | `~/.local/share/containers` | imagens, containers e distroboxes do projeto |
| `sandbox_snapshots` | só no container de snapshots | cópias do workspace e das credenciais do `HOME` |
| `sandbox_work_<instância>` | `/workspace` (subpasta `tree`), só no modo isolado | a cópia do projeto; a linha de base fica ao lado, fora do mount |
| `sandbox_forward_<instância>` | `/run/sandbox-forward` (agente e `-fwd`) | o socket do encaminhamento de portas |

O bind mount do workspace é o único acesso a arquivos comuns do host. `Z` aplica um label SELinux privado quando necessário; isso pode exigir novo relabel caso o mesmo diretório seja compartilhado com outro container.

`/run/user/1000` é criado na camada gravável descartável do container, pertence ao UID 1000 e usa modo 0700. Os perfis GUI montam sockets individuais nesse diretório, sem compartilhar o `XDG_RUNTIME_DIR` completo do host. `/var/tmp` e o storage rootful não utilizado são tmpfs para que as declarações `VOLUME` herdadas da imagem base não deixem volumes anônimos a cada recriação.

Os containers são recriados só quando a configuração muda. Um hash dos argumentos do `podman run`, da imagem e dos inodes dos sockets e cookies montados fica no rótulo `ai.sandbox.config-id`; se o hash atual for igual, o `sandbox` reutiliza os containers. As redes do host ficam fora do hash, porque são atualizadas no lugar. Trocar de perfil (`up`, `gui`), reconstruir a imagem, mudar a lista de pacotes ou entrar e sair do modo isolado muda o hash; comandos que só precisam de um shell (`shell`, `ai`, `run`, `verify`, `exec`) reutilizam um sandbox GUI que esteja em execução. Os volumes sobrevivem à recriação; os processos e o que foi instalado fora do `HOME` não. Por isso, antes de recriar um sandbox com sessões abertas (`podman exec` em andamento ou um `tmux` do agente), o `sandbox` pede confirmação, ou `--recreate` quando não há terminal.

## Snapshots do workspace

`shell`, `ai`, `run` e `gui` chamam `scripts/snapshot.sh` num container efêmero da mesma imagem, sem rede, com a raiz somente leitura, o workspace montado somente leitura e o volume `sandbox_snapshots`. O rsync copia o workspace para `/snap/<instância>/<data-hora em UTC>/`; arquivos iguais aos do snapshot anterior viram hard links (`--link-dest`), então um snapshot sem mudanças não ocupa espaço e nem é criado. A cópia roda dentro de um container porque o host pode não ter rsync e porque o volume fica fora do alcance de qualquer processo do agente.

Durante uma sessão interativa, um laço em segundo plano no host repete o snapshot a cada `SANDBOX_SNAPSHOT_INTERVAL` minutos e termina com a sessão. Cada snapshot guarda o motivo (`shell`, `ai`, `periódico`, `manual`, `antes de restaurar`, `antes de aplicar`, `antes de descartar`), mostrado por `snapshots` junto com a hora local. A retenção mantém os N periódicos mais recentes, os N mais recentes dos outros motivos e o primeiro de cada dia dos últimos D dias.

A série `home` usa o mesmo mecanismo sobre os volumes do `HOME` e do OpenCode, com um filtro que só deixa passar `~/.ssh`, a configuração do Git e do `gh` e a configuração e o login do OpenCode. No modo isolado há ainda a série `<instância>.copy`, da cópia em que o agente trabalha: é ela que os snapshots de sessão e os periódicos alimentam, e `--copy` em `snapshots`, `diff` e `restore` age sobre ela.

`diff` compara o workspace com um snapshot (`-p` gera um diff unificado). `restore` mostra o que mudaria, pede confirmação, guarda o estado atual como mais um snapshot (em modo estrito: se algum arquivo não puder ser copiado, para ali) e só então sincroniza o workspace, ou só os caminhos pedidos, com o snapshot escolhido. Garantias e limites estão em [SECURITY.md](SECURITY.md#workspace-e-snapshots).

## Modo isolado

`./sandbox isolate` cria o volume `sandbox_work_<instância>` e copia o projeto para a subpasta `tree`, que passa a ser o `/workspace` do agente (`--mount type=volume,...,subpath=tree`); a pasta do projeto deixa de ser montada nele. Ao lado de `tree`, fora do mount, fica `base.json`: o registro (tipo, tamanho, data de modificação e modo de cada caminho) do estado em que cópia e projeto eram iguais.

[`scripts/workcopy.py`](../scripts/workcopy.py) roda num container auxiliar sem rede e compara três estados, sem ler o conteúdo dos arquivos:

| Comparação | Significado |
|---|---|
| cópia ≠ base | mudança do agente |
| projeto ≠ base | mudança sua, feita no host |
| os dois mudaram e diferem | conflito |

`apply` leva as mudanças do agente para o projeto (o projeto é montado com escrita só nesse comando), traz as do projeto para a cópia e grava a nova base. Um conflito não é aplicado; a base desse caminho passa a ser o estado do projeto, de modo que um segundo `apply` o trata como mudança do agente e o aplica. Uma mudança só é gravada quando as pastas acima dela são pastas de verdade no projeto: se uma delas virou arquivo ou link lá, a mudança fica bloqueada na cópia. A pasta `.git` do topo nunca sai da cópia e é ressincronizada a partir do projeto a cada `apply` ou `discard`. O dono dos arquivos também não sai: o que o `apply` grava no projeto é do usuário do host, mesmo que na cópia pertença ao root do sandbox.

`apply` e `discard` pausam o container do agente (`podman pause`) enquanto comparam e alteram a cópia, e o despausam ao sair; um comando interrompido à força deixa o container pausado, e o próximo `sandbox` que pegar a trava do projeto o retoma. O plano aplicado é calculado com o agente pausado e identificado por um hash: se não for o que foi mostrado antes da confirmação, é mostrado e confirmado de novo. Antes de alterar qualquer coisa, o `apply` guarda um snapshot do projeto (estrito) e outro da cópia; o `discard`, um da cópia.

A marca do modo fica no host, e o rótulo `ai.sandbox.isolated` e a variável `SANDBOX_ISOLATED` informam o container. Se a marca sumir e a cópia continuar existindo, o `sandbox` não inicia o projeto em modo direto: `isolate` retoma a cópia como está (o `init` não refaz uma cópia que já tem linha de base) e `isolate off --discard` a apaga.

## Limites de recursos

O container do agente recebe `--memory`, `--memory-swap` (igual à memória, ou seja, sem swap adicional), `--cpus` e `--pids-limit`, com padrões calculados a partir do host (75% da memória, todas as CPUs menos uma). Memória e CPU dependem, cada uma, do controlador do cgroup v2 estar delegado ao usuário; sem ele, o `sandbox` avisa ao criar o container e segue sem aquele limite. O limite de cada sandbox fica no rótulo `ai.sandbox.memory`, e o `sandbox` avisa quando a soma dos que estão em execução passa da memória do host.

## Reprodutibilidade e atualização

- imagem base: tag imutável **e** digest multi-arquitetura;
- OpenCode: versão 2.4.1, artefato glibc por arquitetura e SHA-256;
- x86_64 usa o artefato `baseline` para não exigir AVX2;
- ARM64 usa o artefato oficial correspondente;
- download por HTTPS, sem `curl | bash`;
- RPMs auxiliares: repositórios Fedora resolvidos durante o build.

A imagem local é sempre `localhost/sandbox-ai:local` (as derivadas com pacotes de um projeto são `localhost/sandbox-ai:pkg-<hash>`); a versão do OpenCode fica só no `Containerfile`. O `build` grava nela o rótulo `ai.sandbox.source`, um hash do `Containerfile` e de tudo o que ele copia (`COPY`) desta pasta. Antes de usar a imagem, o `sandbox` compara o rótulo com os arquivos atuais e a reconstrói se forem diferentes: o script do host e os da imagem trocam argumentos entre si, e uma imagem de outra versão os interpretaria errado (um `restore -- CAMINHO` restauraria tudo, por exemplo). O container `-fwd`, que sobrevive às recriações, também é refeito com a imagem nova. Para atualizar, altere versão, digest e checksums juntos, construa e execute `validate` e `gui-verify`. Tags `latest` não são usadas. O lock garante identidade das duas dependências mais importantes, mas não congela todo o repositório RPM.

## Perfis de GUI

O perfil headless não contém sockets nem dispositivos de desktop. `configure_gui`, no script `sandbox`, detecta a sessão e acrescenta ao container do agente só o que foi encontrado e pedido:

- Wayland: socket e variáveis do compositor;
- PipeWire: API nativa de mídia;
- PulseAudio: protocolo de compatibilidade, inclusive WSLg;
- X11: socket do XWayland e, se existir, somente o cookie `XAUTHORITY` resolvido;
- GPU: somente o render node, ou `/dev/dxg` e as bibliotecas da vGPU no WSLg.

D-Bus de sessão, portals e todo o `/mnt/wslg` não são expostos. Isso reduz integração e alguns recursos de desktop, mas evita ampliar a superfície sem necessidade.

## Agentes e política em camadas

`/etc/opencode/opencode.jsonc` é a configuração gerenciada da imagem: desativa autoatualização, compartilhamento e automações, bloqueia leituras sensíveis e acesso a diretórios externos e define as permissões do fluxo de trabalho. A única instrução carregada em toda sessão é [`config/opencode/SANDBOX.md`](../config/opencode/SANDBOX.md): um resumo curto do que muda dentro do sandbox (arquivos, rede, instalação de ferramentas, containers). A documentação de manutenção deste repositório não vai para a imagem; ela não ajuda um agente que está trabalhando no projeto do usuário e ocuparia contexto em toda sessão.

Os agentes `reviewer` e `security-reviewer` começam negando todas as ações e liberam apenas leitura e inspeção Git. Um projeto do usuário pode acrescentar suas próprias instruções, mas não pode enfraquecer as policies gerenciadas. Nenhuma dessas regras substitui o isolamento do kernel: a fronteira é o container, e as permissões servem para o que sai dele. Veja [SECURITY.md](SECURITY.md#permissões-do-opencode).
