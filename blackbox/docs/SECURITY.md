# Segurança, ameaças e limites

## Objetivo de proteção

O propósito do projeto é executar agentes de IA e fazer experimentos sem prejudicar o computador onde eles rodam. O agente pode acessar a internet pública, mas não o PC: o acesso ao filesystem, ao motor de containers do host, a dispositivos, a credenciais e aos serviços do host e da rede local é bloqueado.

**Modelo de ameaça: erro, não malícia.** O adversário considerado é um agente bem-intencionado que erra: roda um comando destrutivo, apaga o que não devia, instala algo indevido, consome toda a memória ou acessa um serviço local por engano. Só são usados agentes open source, com comunidade grande e boa reputação. Os controles fecham tudo o que um agente descuidado alcançaria por acidente; os limites listados em [Rede de saída](#rede-de-saída) e em [Riscos dos overlays de desktop](#riscos-dos-overlays-de-desktop) só seriam explorados por um agente deliberadamente hostil e são aceitos conscientemente. Ao propor endurecimentos, priorize o que reduz danos por erro; não troque usabilidade por defesa contra malícia sem pedido explícito.

O projeto **não** promete conter um exploit de kernel, um adversário com controle total do host ou todo código deliberadamente hostil. Containers compartilham o kernel. Para execução de malware ou cargas de altíssimo risco, prefira uma VM, microVM ou hardware dedicado.

## Controles adotados

| Camada | Controle |
|---|---|
| Host | Podman rootless; execução como usuário comum. |
| Filesystem | Somente o projeto escolhido em `/workspace`; nenhum `HOME` do host. Um sandbox por projeto. |
| Workspace | Snapshot automático antes de cada sessão, num volume que o agente não monta. |
| Containers | Podman aninhado com storage dedicado por projeto; nenhum socket do motor do host. |
| Privilégios | Sem `--privileged`, `SYS_ADMIN` ou root como usuário de execução; `NET_RAW` removido. |
| Recursos | Limites de memória, CPU e processos no container do agente. |
| GUI | Wayland e mídia opcionais; somente os sockets necessários; GPU opt-in. |
| Rede | Firewall no namespace de rede: internet pública IPv4 liberada; host, rede local e IPv6 rejeitados. Nenhuma porta publicada por padrão. |
| Credenciais | Nenhuma variável de provedor herdada; volumes separados e `.env` no `.gitignore`. |
| OpenCode | Servidor privado; leituras sensíveis negadas; confirmação para o que sai do sandbox. |
| Supply chain | Digest multi-arquitetura da base e SHA-256 dos binários OpenCode e starship. |

Cada controle acima é verificado em execução por `./sandbox validate` ([`scripts/validate.sh`](../scripts/validate.sh)), que inspeciona os containers de fora (`podman inspect`) e de dentro (`/proc`, `/dev`, rede). Uma mudança que faça alguma checagem falhar quebra um requisito; altere este documento e a checagem juntos apenas quando o requisito mudar de propósito.

## Rede de saída

Este é o único lugar onde a política de rede é descrita; os outros documentos apontam para cá.

O requisito: o agente acessa a internet, mas **não alcança o PC nem a rede local por nenhum caminho**.

O container do agente não tem rede própria. Um container auxiliar (`<nome>-net`) é o dono do namespace de rede, em modo `pasta` e só com IPv4. Ele carrega as regras nftables de [`scripts/netfilter.sh`](../scripts/netfilter.sh) no gancho de saída (`output`) desse namespace, e só depois o container do agente é criado dentro dele (`--network container:`). Todo pacote que sai do sandbox passa por essas regras: do agente, de containers aninhados e de distroboxes, em qualquer porta ou protocolo, com ou sem variável de proxy.

| Destino | Decisão |
|---|---|
| Loopback do próprio sandbox | liberado |
| Porta 53 dos resolvedores DNS do `/etc/resolv.conf` | liberado |
| Redes IPv4 do host, lidas com `ip addr` a cada comando que inicia ou usa o sandbox | rejeitado, mesmo quando são públicas (um servidor, por exemplo) |
| IPv4 não público: `0.0.0.0/8`, `10.0.0.0/8`, `100.64.0.0/10` (CGNAT), `127.0.0.0/8`, `169.254.0.0/16` (link-local: metadados de nuvem e o acesso do Podman ao host), `172.16.0.0/12`, `192.0.0.0/24`, `192.0.2.0/24`, `192.168.0.0/16`, `198.18.0.0/15`, `198.51.100.0/24`, `203.0.113.0/24`, `224.0.0.0/3` | rejeitado |
| Todo IPv6 | rejeitado: o PC e os aparelhos da LAN costumam ter IPv6 público, indistinguível de um servidor na internet |
| Resto do IPv4 (internet pública), em qualquer porta e protocolo | liberado |

A rejeição responde na hora: `No route to host` em TCP e `Operation not permitted` em UDP, nunca um timeout.

Por que a contenção se sustenta:

- a decisão é do kernel, pelo IP de destino de cada pacote. Um nome que aponta para a rede local, um IP literal privado ou um DNS que muda de resposta (rebinding) caem na mesma regra;
- o agente não tem `CAP_NET_ADMIN`, e o namespace de rede pertence ao user namespace do container de rede. Nem o root de um user namespace aninhado (Podman interno, distrobox com `--privileged`) consegue ler ou alterar as regras (checagens I-04 e I-58);
- a falha é fechada. O container do agente só é criado depois que as regras estão carregadas; se o container de rede morrer, o agente fica sem rede;
- o `localhost` do sandbox é dele mesmo: o `pasta` não encaminha o loopback nem o gateway para o host (padrão do Podman, conferido pela checagem I-59);
- quando o host muda de rede (Wi-Fi, VPN, Docker), o próximo comando do `sandbox` recarrega as regras no lugar, sem recriar containers nem encerrar sessões.

Limites que permanecem:

- **toda a internet pública, em qualquer porta**, pode receber dados: não há lista de domínios nem de portas, então código comprometido pode exfiltrar para qualquer servidor público, e um agente com credenciais de um serviço público (um banco gerenciado, por exemplo) consegue usá-las;
- o **resolvedor DNS** do host ou da LAN é o único serviço local alcançável, e só na porta 53. Nomes da rede local continuam resolvendo, mas a conexão é rejeitada;
- o IP público do **roteador** (WAN) não é conhecido pelo host e é liberado como qualquer IP público: num roteador com NAT loopback, ele pode encaminhar de volta para portas redirecionadas ao PC ou expor a página de administração;
- no WSL2 em modo NAT, um IPv4 público atribuído diretamente ao Windows não aparece no `ip addr` do WSL e não entra na lista de redes do host;
- se o host mudar de rede com o sandbox em execução, a lista só é atualizada no próximo comando do `sandbox` sobre ele. Isso só importa para redes do host com IP público; as privadas já estão sempre negadas;
- sites que só têm IPv6 não funcionam;
- não há registro por destino: `./sandbox status` mostra apenas contadores de pacotes rejeitados.

Para projetos não confiáveis, use credenciais de escopo mínimo, uma conta de usuário dedicada e, se precisar limitar destinos, uma VM ou firewall externo.

## Workspace e snapshots

O workspace é a única parte do computador que o agente pode estragar, e é o acidente mais provável: um `rm -rf` no lugar errado, um `git reset --hard`, arquivos sobrescritos. Duas medidas reduzem o dano:

- **um projeto por sandbox.** O `sandbox` monta só a pasta do projeto escolhido. Ele recusa `/` e as pastas logo abaixo dela, pastas do sistema, o `HOME`, uma unidade inteira ou a pasta de usuário do Windows (WSL), pastas de credenciais, o armazenamento do Podman e qualquer pasta que os contenha ou que contenha o `blackbox`. Sem `-w`, só um projeto Git (ou um projeto de `sandbox/`) é escolhido automaticamente: uma pasta comum, que pode conter vários projetos, precisa ser indicada. Um agente que erra no projeto A não toca o projeto B;
- **snapshot antes de cada sessão.** `shell`, `ai`, `run` e `gui` copiam o workspace para o volume `sandbox_snapshots` antes de começar, por um container auxiliar sem rede que monta o workspace somente leitura ([`scripts/snapshot.sh`](../scripts/snapshot.sh)). A cópia inclui `.git` e arquivos ignorados pelo Git; arquivos iguais aos do snapshot anterior viram hard links. Esse volume nunca é montado no container do agente (checagens S-14 e I-11). `./sandbox restore` volta o workspace a um snapshot e guarda o estado atual antes, então a restauração também pode ser desfeita; se o estado atual não puder ser copiado por inteiro (um arquivo ilegível, por exemplo), nada é restaurado.

Limites:

- o snapshot cobre o workspace, não o `HOME` do sandbox nem os containers aninhados;
- o que o agente fez fora do sandbox (um push, uma chamada de API, um e-mail) não é desfeito;
- há um snapshot por sessão, não por comando: o trabalho feito dentro de uma sessão antes do estrago se perde na restauração;
- um snapshot automático pode ficar parcial quando algum arquivo não pode ser lido; o `sandbox` avisa com "parcial" ao criá-lo;
- os snapshots ficam no mesmo disco e são apagados além de `SANDBOX_SNAPSHOT_KEEP` (padrão 10); não substituem backup nem um remoto Git;
- arquivos especiais (sockets, FIFOs, dispositivos) não são copiados.

## Limites de recursos

Um build ou teste em loop não pode travar o computador. O container do agente recebe por padrão 75% da memória do host, todas as CPUs menos uma e 2048 processos (`SANDBOX_MEMORY`, `SANDBOX_CPUS`, `SANDBOX_PIDS_LIMIT`). Ao estourar a memória, o kernel encerra processos de dentro do sandbox, não do host.

Cada um desses dois limites exige o controlador correspondente (`memory`, `cpu`) do cgroup v2 delegado ao usuário (`./sandbox doctor` mostra). Sem um deles, o `sandbox` avisa ao criar o container e segue sem aquele limite, e o `validate` marca a checagem I-15 correspondente como ignorada. O limite de processos vale sempre.

Não há cota de disco: o workspace, os volumes e os snapshots crescem no disco do host. `./sandbox status` mostra o espaço livre e o tamanho de cada volume.

## Exceções deliberadas

### `/dev/fuse`

O `fuse-overlayfs` aninhado precisa desse dispositivo. Ele aumenta a superfície em comparação a um container comum, mas evita conceder `--privileged` e o socket do motor do host. Não adicione `/dev/kvm`, `/dev/snd`, dispositivos de bloco ou outros nós sem necessidade documentada.

### `--security-opt label=disable`

A documentação da Red Hat para Podman aninhado sem `--privileged` usa `--security-opt label=disable`, porque a política SELinux padrão impede mounts exigidos pelo motor interno.

Isso desativa a separação SELinux **do container externo**, não o SELinux do host. Rootless, capabilities, namespaces e permissões de arquivos continuam aplicáveis, mas uma camada de defesa é removida. Não oculte essa perda ao avaliar o ambiente. Não desabilite SELinux globalmente.

`label=nested` pode ser avaliado em hosts/políticas mais recentes, mas não é usado como default sem uma matriz de testes equivalente.

### `NET_ADMIN` no container de rede

Carregar regras nftables exige `CAP_NET_ADMIN` sobre o namespace de rede. Essa capability fica **somente** no container de rede, que não é o do agente: ele roda apenas `scripts/netfilter.sh`, não monta o workspace nem volume algum, tem a raiz somente leitura, `no-new-privileges`, nenhuma outra capability e nenhuma porta publicada fora do perfil `ports` (checagens S-12 e I-50 a I-54). A capability vale só dentro do namespace dele: não alcança a rede do host.

O container do agente continua sem `NET_ADMIN` e sem `NET_RAW`. Não mova o firewall para o container do agente nem adicione capabilities a ele.

### distrobox com `--privileged` aninhado

O distrobox cria seus containers com `--privileged` **no Podman aninhado**. Isso concede apenas o que o sandbox já tem: o user namespace, o bounding set de capabilities (sem `SYS_ADMIN` nem `NET_ADMIN`, checagem I-04 do `validate`), o seccomp e o namespace de rede com firewall continuam valendo. O "host" que o distrobox integra (`/run/host`, `HOME`, sockets) é o próprio sandbox.

O seccomp externo bloqueia `sethostname`, e a configuração aninhada desativa cgroups. Por isso `scripts/distrobox-podman.sh` remove `--hostname` e troca `--pid host` por `--pid private` somente no `create` do distrobox. Não "conserte" o distrobox liberando seccomp, `SYS_ADMIN` ou cgroups no container externo.

### Sem `no-new-privileges` no container do agente

`newuidmap`/`newgidmap` usam mecanismos de transição necessários aos mapeamentos rootless. Ativar `no-new-privileges` no container do agente pode impedir o Podman aninhado. Por isso não adicionamos essa opção como "hardening" automático.

## O que o socket do host evitaria expor

Montar `podman.sock` ou `docker.sock` permitiria pedir ao motor do host containers com bind mounts arbitrários acessíveis ao usuário, além de listar/remover cargas alheias. Mesmo rootless, isso é muito mais autoridade do que o Podman aninhado precisa. Por isso não há fallback automático para o socket.

## Riscos dos overlays de desktop

- **Wayland:** concede criação de clientes na sessão do compositor. É preferível ao X11, mas não transforma o aplicativo em confiável.
- **X11:** clientes podem ter visibilidade indevida de entrada/saída de outros clientes, dependendo do servidor/extensions. Use apenas para compatibilidade. Quando exigido, o cookie `XAUTHORITY` também é uma credencial sensível e é montado isoladamente como leitura.
- **PipeWire/PulseAudio:** pode expor microfone, fontes e controle de streams. Desative com `--no-audio` quando não for essencial.
- **GPU:** dispositivos ampliam a superfície de drivers/kernel. O perfil comum usa apenas render node; WSLg usa `/dev/dxg`.
- **D-Bus/portals:** não são configurados, evitando autoridade adicional sobre a sessão. Alguns recursos ficam indisponíveis.

## Credenciais e dados

Não coloque segredos em `.env`, `opencode.jsonc`, prompts ou `Containerfile`. `.env` é ignorado pelo Git; `.env.example` contém somente valores não secretos. Não há montagem de `~/.ssh`, `~/.config`, cookies de browser ou agentes SSH do host.

O `HOME` do sandbox é o volume `sandbox_home`, compartilhado por todos os projetos; as credenciais conectadas pela TUI ficam no volume `sandbox_opencode-data`. O que você criar ali (uma chave SSH, um token) fica ao alcance de qualquer agente em qualquer projeto. Por isso:

- para o Git, prefira uma **deploy key por repositório** ou um token restrito a um repositório, nunca uma chave com acesso à conta inteira. "O agente não consegue dar push" só é verdade enquanto não houver credencial que permita;
- não guarde no sandbox credenciais de produção.

Volumes nomeados não são criptografados por este projeto: o usuário do host e administradores com acesso ao storage podem lê-los. Proteja backup e disco e revogue chaves ao descartar o ambiente. O `reset` apaga volumes locais, mas não revoga tokens no provedor nem remove segredos que tenham sido enviados a terceiros.

## Permissões do OpenCode

A fronteira de segurança é o container, não a confirmação de cada comando: o agente não alcança o host nem a rede local, e o workspace tem snapshot. Pedir aprovação para tudo recriaria a supervisão manual que o sandbox existe para dispensar, e treina a aprovar sem ler. Por isso as regras gerenciadas ([`config/opencode/opencode.jsonc`](../config/opencode/opencode.jsonc)) são:

- shell, buscas e acesso à web: `allow`;
- o que sai do sandbox e não é desfeito por um snapshot (`git push`, `npm`/`pnpm`/`yarn`/`cargo publish`, `twine upload`, `podman push`): `ask`;
- `sudo`, `doas`, `su` (não há root; ficariam esperando uma senha) e `podman system reset`: `deny`;
- `external_directory`: `deny` por regra e policy;
- leitura de `.env`, de chaves (`*.pem`, `*.key`) e de padrões de chave privada, e edição de `.env`: `deny`, para não levar segredos ao contexto do modelo;
- revisores: deny-all seguido de allow somente para leitura e inspeção Git.

Essas regras são uma segunda linha: casam com o texto do comando, e um script ou `git -C pasta push` passa por elas. O que de fato impede um push indevido é não haver credencial para isso. `--auto` aprova também os pedidos `ask`; não use se houver no sandbox credenciais que alcancem algo fora dele.

## Recomendações para servidor

1. Use uma conta sem sudo dedicada ao sandbox.
2. Mantenha kernel, Podman e `crun` atualizados.
3. Restrinja o workspace e nunca monte `/`, `$HOME` ou diretórios de outros clientes.
4. Faça backup dos volumes com permissões adequadas e trate-os como segredos.
5. Não exponha a porta `APP_PORT` publicamente sem autenticação/TLS e firewall.
6. Ajuste `SANDBOX_MEMORY` e `SANDBOX_CPUS` ao que o servidor pode ceder.
7. Monitore o disco com `./sandbox status`; o build aninhado e os snapshots podem crescer bastante.
8. Revise atualizações de digest/checksum e execute os testes antes de substituir o ambiente ativo.
