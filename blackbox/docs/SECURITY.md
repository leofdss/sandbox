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
| Workspace | Snapshot automático antes de cada sessão e a cada poucos minutos, num volume que o agente não monta. Modo isolado opcional: o agente trabalha numa cópia e só o `apply` escreve no projeto. |
| Containers | Podman aninhado com storage dedicado por projeto; nenhum socket do motor do host. |
| Privilégios | Sem `--privileged` nem `SYS_ADMIN`; o agente roda como usuário comum e o `sudo` sem senha dá root só dentro do user namespace do container; `NET_RAW` removido. |
| Recursos | Limites de memória (sem swap adicional), CPU e processos no container do agente. |
| GUI | Wayland e mídia opcionais; somente os sockets necessários; GPU opt-in. |
| Rede | Firewall no namespace de rede: internet pública IPv4 liberada; host, rede local e IPv6 rejeitados. Nenhuma porta publicada por padrão; o `forward` publica só em `127.0.0.1`, por um container à parte. |
| Credenciais | Nenhuma variável de provedor herdada; volumes separados e `.env` no `.gitignore`. Do host só vem a identidade de autor do Git. |
| OpenCode | Servidor privado; leituras sensíveis negadas; confirmação para o que sai do sandbox. |
| Supply chain | Digest da imagem base (Arch Linux), repositórios oficiais congelados num dia do Arch Linux Archive, com pacotes assinados (checagem S-24), e SHA-256 dos binários OpenCode, starship e yay. O AUR fica fora disso (veja [Pacotes do AUR](#pacotes-do-aur)). |

Cada controle acima é verificado em execução por `./sandbox validate` ([`scripts/validate.sh`](../scripts/validate.sh)), que inspeciona os containers de fora (`podman inspect`) e de dentro (`/proc`, `/dev`, rede). Uma mudança que faça alguma checagem falhar quebra um requisito; altere este documento e a checagem juntos apenas quando o requisito mudar de propósito.

## Rede de saída

Este é o único lugar onde a política de rede é descrita; os outros documentos apontam para cá.

O requisito: o agente acessa a internet, mas **não alcança o PC nem a rede local por nenhum caminho**.

O container do agente não tem rede própria. Um container auxiliar (`<nome>-net`) é o dono do namespace de rede, em modo `pasta` e só com IPv4. Ele carrega as regras nftables de [`scripts/netfilter.sh`](../scripts/netfilter.sh) no gancho de saída (`output`) desse namespace, e só depois o container do agente é criado dentro dele (`--network container:`). Todo pacote que sai do sandbox passa por essas regras: do agente, de containers aninhados e de distroboxes, em qualquer porta ou protocolo, com ou sem variável de proxy.

| Destino | Decisão |
|---|---|
| Loopback do próprio sandbox | liberado |
| Porta 53 dos resolvedores DNS do `/etc/resolv.conf` | liberado |
| Redes IPv4 do host, lidas com `ip addr` a cada comando que inicia o sandbox ou abre uma sessão nele (`up`, `shell`, `ai`, `attach`, `run`, `exec`, `gui`, `verify`, `validate`, `forward PORTA`) | rejeitado, mesmo quando são públicas (um servidor, por exemplo) |
| IPv4 não público: `0.0.0.0/8`, `10.0.0.0/8`, `100.64.0.0/10` (CGNAT), `127.0.0.0/8`, `169.254.0.0/16` (link-local: metadados de nuvem e o acesso do Podman ao host), `172.16.0.0/12`, `192.0.0.0/24`, `192.0.2.0/24`, `192.168.0.0/16`, `198.18.0.0/15`, `198.51.100.0/24`, `203.0.113.0/24`, `224.0.0.0/3` | rejeitado |
| Todo IPv6 | rejeitado: o PC e os aparelhos da LAN costumam ter IPv6 público, indistinguível de um servidor na internet |
| Resto do IPv4 (internet pública), em qualquer porta e protocolo | liberado |

A rejeição responde na hora: `No route to host` em TCP e `Operation not permitted` em UDP, nunca um timeout.

Por que a contenção se sustenta:

- a decisão é do kernel, pelo IP de destino de cada pacote. Um nome que aponta para a rede local, um IP literal privado ou um DNS que muda de resposta (rebinding) caem na mesma regra;
- o agente não tem `CAP_NET_ADMIN`, e o namespace de rede pertence ao user namespace do container de rede. Nem o root do próprio container (`sudo`) nem o de um user namespace aninhado (Podman interno, distrobox com `--privileged`) consegue ler ou alterar as regras (checagens I-04, I-58 e I-63);
- a falha é fechada. O container do agente só é criado depois que as regras estão carregadas; se o container de rede morrer, o agente fica sem rede;
- o `localhost` do sandbox é dele mesmo: o `pasta` não encaminha o loopback nem o gateway para o host (padrão do Podman, conferido pela checagem I-59);
- quando o host muda de rede (Wi-Fi, VPN, Docker), o próximo comando do `sandbox` recarrega as regras no lugar, sem recriar containers nem encerrar sessões;
- as regras de aceite são só três: loopback, DNS e IPv4 público (checagem I-57). Não há regra para "conexões já estabelecidas": nenhuma porta é publicada neste namespace, então nada chega de fora, e uma regra assim só serviria para deixar passar respostas a endereços locais.

Cada tentativa rejeitada para o host ou para a rede local fica registrada por destino (endereço, protocolo e porta, com contagem), e `./sandbox status` mostra as mais frequentes. Serve para explicar um "não conecta": se o destino está na lista, ele é local, e o serviço deve subir dentro do sandbox. O registro cobre TCP e UDP sobre IPv4 (o IPv6 e os outros protocolos só aparecem nos contadores), guarda até 512 destinos por 12 horas e some quando o sandbox é recriado ou o firewall é recarregado (checagem H-09).

Limites que permanecem:

- **toda a internet pública, em qualquer porta**, pode receber dados: não há lista de domínios nem de portas, então código comprometido pode exfiltrar para qualquer servidor público, e um agente com credenciais de um serviço público (um banco gerenciado, por exemplo) consegue usá-las;
- o **resolvedor DNS** do host ou da LAN é o único serviço local alcançável, e só na porta 53. Nomes da rede local continuam resolvendo, mas a conexão é rejeitada;
- o IP público do **roteador** (WAN) não é conhecido pelo host e é liberado como qualquer IP público: num roteador com NAT loopback, ele pode encaminhar de volta para portas redirecionadas ao PC ou expor a página de administração;
- no WSL2 em modo NAT, um IPv4 público atribuído diretamente ao Windows não aparece no `ip addr` do WSL e não entra na lista de redes do host;
- se o host mudar de rede com o sandbox em execução, a lista só é atualizada no próximo comando do `sandbox` sobre ele. Isso só importa para redes do host com IP público; as privadas já estão sempre negadas;
- sites que só têm IPv6 não funcionam;
- só o que foi rejeitado é registrado; não há registro dos destinos públicos acessados.

Para projetos não confiáveis, use credenciais de escopo mínimo, uma conta de usuário dedicada e, se precisar limitar destinos, uma VM ou firewall externo.

### Portas publicadas (`forward`)

`./sandbox forward PORTA` abre no host um caminho até um servidor do sandbox, sem recriar containers. O namespace de rede do agente continua sem portas publicadas (checagem I-23). Quem publica é um terceiro container, `<nome>-fwd`:

```text
navegador do host -> 127.0.0.1:PORTA (container -fwd)
                  -> socket Unix no volume sandbox_forward_<projeto>
                  -> repasse dentro do sandbox -> 127.0.0.1:PORTA do sandbox
```

- o caminho é de mão única. O `-fwd` só aceita conexões e as entrega ao socket; o repasse do sandbox só conecta no loopback do próprio sandbox ([`scripts/forward.py`](../scripts/forward.py)). Nada aí dá ao agente um caminho para o host;
- as portas são publicadas só em `127.0.0.1`: ficam acessíveis no próprio computador, nunca na rede local;
- o `-fwd` precisa de rede própria para publicar portas e, por isso, não tem mais nada: nenhuma capability, raiz somente leitura, `no-new-privileges`, usuário comum e um único mount, o volume do socket. Ele não monta o projeto, o `HOME` nem os snapshots, e o agente não executa nada nele. A rede dele é sempre a `pasta`, declarada no comando para não depender do `containers.conf` do host, e ele é recriado com a imagem nova quando ela muda (checagens S-18, H-04 e I-62);
- o volume do socket é compartilhado com o agente e contém só o socket. Um agente que o apague interrompe o encaminhamento; o próximo `forward` o recria.

Limite: a rede do `-fwd` não passa pelo firewall do sandbox. Isso é aceito porque o único programa que roda nele não abre conexões de saída.

## Workspace e snapshots

O workspace é a única parte do computador que o agente pode estragar, e é o acidente mais provável: um `rm -rf` no lugar errado, um `git reset --hard`, arquivos sobrescritos. Três medidas reduzem o dano:

- **um projeto por sandbox.** O `sandbox` monta só a pasta do projeto escolhido. Ele recusa `/` e as pastas logo abaixo dela, pastas do sistema, o `HOME`, uma unidade inteira ou a pasta de usuário do Windows (WSL), pastas de credenciais, o armazenamento do Podman e qualquer pasta que os contenha ou que contenha o `blackbox`. Sem `-w`, só um projeto Git (ou um projeto de `sandbox/`) é escolhido automaticamente: uma pasta comum, que pode conter vários projetos, precisa ser indicada. Um agente que erra no projeto A não toca o projeto B;
- **snapshots antes e durante cada sessão.** `shell`, `ai`, `run` e `gui` copiam o workspace para o volume `sandbox_snapshots` antes de começar e, nas sessões interativas, de novo a cada `SANDBOX_SNAPSHOT_INTERVAL` minutos (padrão 10), por um container auxiliar sem rede que monta o workspace somente leitura ([`scripts/snapshot.sh`](../scripts/snapshot.sh)). A cópia inclui `.git` e arquivos ignorados pelo Git; arquivos iguais aos do snapshot anterior viram hard links. Esse volume nunca é montado no container do agente (checagens S-14 e I-11). `./sandbox diff` mostra o que mudou desde um snapshot; `./sandbox restore` volta o workspace inteiro, ou só os caminhos indicados, e guarda o estado atual antes, então a restauração também pode ser desfeita; se o estado atual não puder ser copiado por inteiro (um arquivo ilegível, por exemplo), nada é restaurado. A ida e volta completa é exercitada por um autoteste (checagens S-15 e H-08);
- **modo isolado, opcional.** Com `./sandbox isolate`, a pasta do projeto deixa de ser montada no agente: `/workspace` passa a ser uma cópia num volume próprio (checagens S-19 e I-61). O projeto só é escrito pelo `./sandbox apply`, num container auxiliar sem rede ([`scripts/workcopy.py`](../scripts/workcopy.py)), depois de mostrar o que mudou e de guardar um snapshot. Um arquivo alterado no projeto e na cópia é um conflito e não é sobrescrito sem um segundo `apply` explícito; nada é gravado através de um link do projeto. A pasta `.git` da cópia nunca volta para o projeto: um `git reset --hard`, um rebase ou a troca de um hook feitos pelo agente não alcançam o repositório real. Durante o `apply` e o `discard` o container do agente fica pausado, e o plano aplicado é o que foi calculado e mostrado com ele parado: o que o agente estiver gravando não se perde nem entra pela metade. A cópia tem a própria série de snapshots (`--copy`), feita antes e durante cada sessão e antes de cada `apply` e `discard`, então um `rm -rf` do agente nela também tem volta.

Retenção: ficam os `SANDBOX_SNAPSHOT_KEEP` snapshots periódicos mais recentes (padrão 10), os `SANDBOX_SNAPSHOT_KEEP` mais recentes dos outros motivos (antes de uma sessão, manuais, antes de restaurar ou aplicar) e, além deles, o primeiro de cada dia dos últimos `SANDBOX_SNAPSHOT_DAYS` dias (padrão 14). Uma sessão longa, com muitos snapshots periódicos, não apaga o snapshot do início dela nem o estado dos dias anteriores.

O `HOME` do sandbox é compartilhado por todos os projetos, então o mesmo tipo de acidente pode atingir a chave SSH ou o login criados ali. Uma série à parte (`--home` em `snapshots`, `diff` e `restore`) guarda `~/.ssh`, a configuração do Git e do `gh`, e a configuração e o login do OpenCode. São cópias de credenciais: ficam no volume `sandbox_snapshots`, fora do alcance do agente, e o `./sandbox reset` as apaga junto com as originais.

Limites:

- a série do `HOME` cobre só os itens acima: histórico de sessões, ferramentas instaladas, logins de outros programas e os containers aninhados não são guardados;
- o que o agente fez fora do sandbox (um push, uma chamada de API, um e-mail) não é desfeito;
- os snapshots são por tempo, não por comando: o trabalho feito depois do último snapshot e antes do estrago se perde na restauração. Com o agente em segundo plano (`ai --detach`), os snapshots periódicos só são feitos enquanto houver um `attach` aberto;
- dois arquivos do mesmo tamanho gravados no mesmo segundo podem passar por iguais na comparação com o snapshot anterior;
- um snapshot automático pode ficar parcial quando algum arquivo não pode ser lido; o `sandbox` avisa com "parcial" ao criá-lo;
- os snapshots ficam no mesmo disco e são apagados conforme a retenção acima; não substituem backup nem um remoto Git;
- arquivos especiais (sockets, FIFOs, dispositivos) não são copiados;
- no modo isolado, a cópia é uma por projeto e ocupa o mesmo espaço que a pasta; o projeto precisa ser legível por inteiro para o modo ser ligado; e os arquivos aplicados passam a valer no host como qualquer outro arquivo do projeto: leia o que mudou antes de executá-los fora do sandbox;
- `apply`, `apply -p` e `diff -p` imprimem no terminal do host nomes e conteúdo de arquivos que o agente escreveu, sem filtrar caracteres de controle. Um agente descuidado não produz isso por acidente; fica registrado como limite;
- o modo isolado é anotado no host. Sem a anotação (outro `XDG_CONFIG_HOME`, `~/.config/sandbox-ai` apagado), o `sandbox` se recusa a iniciar o projeto em modo direto enquanto a cópia existir, mas não tem como saber da escolha se a cópia também tiver sido apagada.

## Limites de recursos

Um build ou teste em loop não pode travar o computador. O container do agente recebe por padrão 75% da memória do host, todas as CPUs menos uma e 2048 processos (`SANDBOX_MEMORY`, `SANDBOX_CPUS`, `SANDBOX_PIDS_LIMIT`). Ao estourar a memória, o kernel encerra processos de dentro do sandbox, não do host.

O limite de memória inclui o swap (`--memory-swap` igual a `--memory`, checagens S-20 e I-60) nos três containers que ficam rodando: agente, rede e encaminhador de portas. Os containers auxiliares de cópia são efêmeros e não têm limite de memória. Sem isso, o container poderia usar em swap outro tanto igual ao limite, e um processo descontrolado deixaria o host travado em disco muito antes de ser encerrado.

Cada um desses dois limites exige o controlador correspondente (`memory`, `cpu`) do cgroup v2 delegado ao usuário (`./sandbox doctor` mostra). Sem um deles, o `sandbox` avisa ao criar o container e segue sem aquele limite, e o `validate` marca as checagens I-15 e I-60 correspondentes como ignoradas. O limite de processos vale sempre.

Limites que permanecem:

- o limite é por sandbox. Dois sandboxes abertos podem somar 150% da memória do host; o `sandbox` avisa quando a soma passa do total, mas não impede. Não há um teto global para todos os sandboxes;
- não há cota de disco: o workspace, os volumes e os snapshots crescem no disco do host. `./sandbox status` mostra o espaço livre e o tamanho de cada volume, e o `sandbox` avisa ao iniciar quando restam menos de 5 GiB; nada pausa um sandbox que esteja enchendo o disco. `./sandbox rm` e `./sandbox prune` liberam o que os projetos encerrados deixaram.

## Exceções deliberadas

### `/dev/fuse`

O storage do Podman aninhado usa o overlay nativo do kernel onde ele funciona sem privilégio, e aí o dispositivo fica sem uso. Ele existe para o `fuse-overlayfs`, a que o Podman recorre onde o overlay nativo não está disponível (kernel antigo, ou um sistema de arquivos do host que não o aceita). Ele aumenta a superfície em comparação a um container comum, mas evita conceder `--privileged` e o socket do motor do host. Não adicione `/dev/kvm`, `/dev/snd`, dispositivos de bloco ou outros nós sem necessidade documentada.

### `--security-opt label=disable`

A documentação da Red Hat para Podman aninhado sem `--privileged` usa `--security-opt label=disable`, porque a política SELinux padrão impede mounts exigidos pelo motor interno.

Isso desativa a separação SELinux **do container externo**, não o SELinux do host. Rootless, capabilities, namespaces e permissões de arquivos continuam aplicáveis, mas uma camada de defesa é removida. Não oculte essa perda ao avaliar o ambiente. Não desabilite SELinux globalmente.

`label=nested` pode ser avaliado em hosts/políticas mais recentes, mas não é usado como default sem uma matriz de testes equivalente.

### `NET_ADMIN` no container de rede

Carregar regras nftables exige `CAP_NET_ADMIN` sobre o namespace de rede. Essa capability fica **somente** no container de rede, que não é o do agente: ele roda apenas `scripts/netfilter.sh`, não monta o workspace nem volume algum, tem a raiz somente leitura, `no-new-privileges`, nenhuma outra capability e nenhuma porta publicada (checagens S-12, I-23 e I-50 a I-54). A capability vale só dentro do namespace dele: não alcança a rede do host.

O container do agente continua sem `NET_ADMIN` e sem `NET_RAW`. Não mova o firewall para o container do agente nem adicione capabilities a ele.

### distrobox com `--privileged` aninhado

O distrobox cria seus containers com `--privileged` **no Podman aninhado**. Isso concede apenas o que o sandbox já tem: o user namespace, o bounding set de capabilities (sem `SYS_ADMIN` nem `NET_ADMIN`, checagem I-04 do `validate`), o seccomp e o namespace de rede com firewall continuam valendo. O "host" que o distrobox integra (`/run/host`, `HOME`, sockets) é o próprio sandbox.

O seccomp externo bloqueia `sethostname`, e a configuração aninhada desativa cgroups. Por isso `scripts/distrobox-podman.sh` remove `--hostname` e troca `--pid host` por `--pid private` somente no `create` do distrobox. Não "conserte" o distrobox liberando seccomp, `SYS_ADMIN` ou cgroups no container externo.

### Sem `no-new-privileges` no container do agente

`newuidmap`/`newgidmap` usam mecanismos de transição necessários aos mapeamentos rootless. Ativar `no-new-privileges` no container do agente pode impedir o Podman aninhado. Por isso não adicionamos essa opção como "hardening" automático. O `sudo` do agente depende da mesma transição.

### `sudo` sem senha no container do agente

O usuário do container (`podman`, UID 1000) usa `sudo` sem senha, como nas imagens do distrobox e de devcontainers ([`config/sudoers`](../config/sudoers)). Serve para instalar pacotes de sistema e ajustar o próprio container sem passar por um distrobox.

O root obtido é o UID 0 do user namespace do container, que no host é um UID subordinado sem privilégio: não é o root do host nem o seu usuário. As capabilities dele são as do bounding set do container (checagem I-04), sem `SYS_ADMIN`, `NET_ADMIN`, `NET_RAW` nem `MKNOD`. Por isso, no namespace do container, ele não monta nada, não cria dispositivos e não lê nem altera o firewall (checagem I-63, que confere também o mapeamento do UID 0). Como qualquer processo do sandbox, ele pode criar user namespaces aninhados (é o que o Podman interno faz), que não dão acesso às regras nem outra saída de rede. Mounts, rede, seccomp e limites de memória, CPU e processos são os mesmos do usuário comum. O `sudo` só eleva no container do agente: os de rede e de portas têm `no-new-privileges`.

O que muda, e é aceito:

- o agente pode alterar tudo dentro do próprio container, inclusive as regras gerenciadas do OpenCode em `/etc/opencode` e os scripts em `/usr/local`. Essas regras deixam de ser imutáveis para ele; já eram uma segunda linha (veja [Permissões do OpenCode](#permissões-do-opencode)), e a contenção não depende delas. O firewall, os snapshots e a cópia isolada rodam em outros containers, a partir da imagem, e não são afetados. `./sandbox validate` acusa alterações nos scripts e nas políticas que compara com o repositório (checagem H-07; não cobre todo o sistema do container), e recriar o container (`./sandbox down` e `./sandbox up`) devolve tudo ao estado da imagem;
- arquivos criados com `sudo` em `/workspace` ou no `HOME` pertencem ao root do container, que no host é um UID subordinado: fora do sandbox você pode não conseguir editá-los nem apagá-los. Dentro do sandbox, `sudo chown -R podman: CAMINHO` devolve a propriedade; no host, `podman unshare chown -R 0:0 CAMINHO` faz o mesmo. Isso já acontecia com o `sudo` de um distrobox. No modo isolado o dono fica na cópia: o que o `apply` grava no projeto é sempre do seu usuário (autoteste de `scripts/workcopy.py`, checagem H-08);
- pacotes instalados com `sudo pacman -S` (ou com `yay -S`, que chama o `sudo`) ficam na camada descartável do container e somem quando ele é recriado. Para os permanentes continua valendo `./sandbox packages`.

Não troque esse `sudo` por `--user 0` e não adicione capabilities ao container do agente: é o bounding set que mantém esse root contido.

### Pacotes do AUR

O AUR (Arch User Repository) não é um repositório oficial. Cada pacote é uma receita (`PKGBUILD`) publicada por um usuário, sem revisão nem assinatura do Arch, que o `yay` baixa e **executa** para construir o pacote. Instalar do AUR é rodar código de terceiros; a imagem traz o `yay` a pedido do usuário, para ampliar o que dá para instalar.

Há dois caminhos, com contenção diferente:

- **dentro do sandbox** (`yay -S NOME`): a receita roda como o usuário do agente, atrás do firewall, e o pacote fica na camada descartável do container. O alcance é o que o agente já tem: o workspace, o `HOME` compartilhado e a internet pública;
- **`./sandbox packages add aur/NOME`**: a receita roda durante o `podman build` da imagem do projeto, no host. O build é rootless e não monta nada do host, mas usa a rede comum do Podman, **sem o firewall do sandbox**: uma receita consegue alcançar a rede local enquanto constrói. O que ela instalar fica na imagem do projeto.

No `packages`, o prefixo `aur/` é obrigatório. Um nome sem ele só é procurado nos repositórios oficiais, cujos pacotes são assinados, de modo que um erro de digitação nunca instala um pacote do AUR de nome parecido (checagem S-25). A lista fica no host, fora do alcance do agente (veja [Credenciais e dados](#credenciais-e-dados)): é sempre você quem decide o que entra na imagem. Antes de acrescentar um pacote, leia a receita em `https://aur.archlinux.org/packages/NOME` e prefira os populares e mantidos.

Uma receita deliberadamente hostil está fora do modelo de ameaça (erro, não malícia), como qualquer outro código que o agente baixe e execute.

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

A única informação pessoal que sai do host para o sandbox é a identidade de autor do Git: o nome e o endereço da configuração global, copiados no primeiro uso para o `~/.gitconfig` do sandbox, onde ainda não houver uma. Não é uma credencial (aparece em todo commit), mas fica legível para qualquer agente em qualquer projeto; `SANDBOX_GIT_IDENTITY=0` desliga a cópia.

O que o `sandbox` anota sobre cada projeto (caminho da pasta, lista de pacotes extras, modo isolado) fica no host, em `~/.config/sandbox-ai/`, que nenhum container monta e onde nenhum workspace pode ficar. O agente não consegue, portanto, acrescentar pacotes à imagem do projeto nem desligar o modo isolado. Os pacotes de `./sandbox packages` são instalados durante o build de uma imagem derivada (`localhost/sandbox-ai:pkg-<hash>`), nunca no container em execução: os dos repositórios oficiais do Arch, como root; os marcados com `aur/`, pelo `yay` (veja [Pacotes do AUR](#pacotes-do-aur)). O que o agente instala com `sudo pacman -S` ou `yay -S` fica só na camada descartável do container dele, não na imagem.

O `HOME` do sandbox é o volume `sandbox_home`, compartilhado por todos os projetos; as credenciais conectadas pela TUI ficam no volume `sandbox_opencode-data`. O que você criar ali (uma chave SSH, um token) fica ao alcance de qualquer agente em qualquer projeto. Por isso:

- para o Git, prefira uma **deploy key por repositório** ou um token restrito a um repositório, nunca uma chave com acesso à conta inteira. "O agente não consegue dar push" só é verdade enquanto não houver credencial que permita;
- não guarde no sandbox credenciais de produção.

Volumes nomeados não são criptografados por este projeto: o usuário do host e administradores com acesso ao storage podem lê-los. Proteja backup e disco e revogue chaves ao descartar o ambiente. O `reset` apaga volumes locais, mas não revoga tokens no provedor nem remove segredos que tenham sido enviados a terceiros.

## Permissões do OpenCode

A fronteira de segurança é o container, não a confirmação de cada comando: o agente não alcança o host nem a rede local, e o workspace tem snapshot. Pedir aprovação para tudo recriaria a supervisão manual que o sandbox existe para dispensar, e treina a aprovar sem ler. Por isso as regras gerenciadas ([`config/opencode/opencode.jsonc`](../config/opencode/opencode.jsonc)) são:

- shell, buscas e acesso à web: `allow`;
- o que sai do sandbox e não é desfeito por um snapshot (`git push`, `npm`/`pnpm`/`yarn`/`cargo publish`, `twine upload`, `podman push`, com ou sem `sudo` na frente): `ask`;
- `doas` e `su` (ficariam esperando uma senha que não existe) e `podman system reset`: `deny`. O `sudo` não pede senha e segue a regra geral do shell: o root que ele dá não sai do container (veja [`sudo` sem senha no container do agente](#sudo-sem-senha-no-container-do-agente));
- `external_directory`: `deny` por regra e policy;
- leitura de `.env`, de chaves (`*.pem`, `*.key`) e de padrões de chave privada, e edição de `.env`: `deny`, para não levar segredos ao contexto do modelo;
- revisores: deny-all seguido de allow somente para leitura e inspeção Git.

Essas regras são uma segunda linha: casam com o texto do comando, e um script ou `git -C pasta push` passa por elas. O que de fato impede um push indevido é não haver credencial para isso. `--auto` aprova também os pedidos `ask`; não use se houver no sandbox credenciais que alcancem algo fora dele.

## Recomendações para servidor

1. Use uma conta sem sudo dedicada ao sandbox.
2. Mantenha kernel, Podman e `crun` atualizados.
3. Restrinja o workspace e nunca monte `/`, `$HOME` ou diretórios de outros clientes.
4. Faça backup dos volumes com permissões adequadas e trate-os como segredos.
5. As portas do `forward` ficam em `127.0.0.1`. Para expô-las, use um proxy reverso com autenticação e TLS; não as publique direto.
6. Ajuste `SANDBOX_MEMORY` e `SANDBOX_CPUS` ao que o servidor pode ceder.
7. Monitore o disco com `./sandbox status`; o build aninhado e os snapshots podem crescer bastante.
8. Revise atualizações de digest/checksum e execute os testes antes de substituir o ambiente ativo.
