# Blackbox AI Sandbox

Ambiente de desenvolvimento recriável para agentes de IA, com **OpenCode V2, Git, Podman, podman-compose, fish e distrobox**. O agente roda num container rootless, sem o socket do Podman do host, sem `--privileged` e sem outra máquina virtual. Ele acessa a internet pública, mas não o seu computador nem a rede local. O padrão é headless; Wayland, PipeWire/PulseAudio, X11 e GPU são ativados somente quando solicitados.

Nenhum caminho deste guia depende do computador onde o repositório foi criado. Os comandos são mostrados a partir da **raiz do repositório** (a pasta que contém este `README.md` e o `sandbox.sh`); depois de [instalar o comando `sandbox`](#comando-sandbox-em-qualquer-pasta), eles funcionam de qualquer pasta.

> **Linux ou WSL2.** Em Linux o ambiente usa apenas containers rootless. No Windows, WSL2 já é uma camada de virtualização do próprio sistema; este projeto não cria uma VM adicional. Em macOS/Windows sem WSL, o Podman Machine normalmente já usa uma VM.

## Propósito

Executar agentes de IA e fazer experimentos sem prejudicar o computador onde eles rodam. O agente pode acessar a internet, mas não o PC: não alcança arquivos fora da pasta do projeto, o motor de containers do host, credenciais, nem serviços do host ou da rede local.

O modelo de ameaça é o **erro, não a malícia**: um agente bem-intencionado que, por incompetência, rode um comando destrutivo, apague o que não devia ou acesse um serviço local por engano. Usamos apenas agentes open source, com comunidade grande e boa reputação. Brechas que só um agente deliberadamente hostil exploraria (escape de container pelo kernel, IP público do roteador, perfis gráficos opcionais) são limites conhecidos e aceitos, descritos em [SECURITY.md](blackbox/docs/SECURITY.md).

## Visão geral

```mermaid
flowchart LR
    user(["👤 Você<br/>sandbox shell · ai"])

    subgraph host["🖥️ Host Linux ou WSL2 · Podman rootless · sem VM extra"]
        direction LR

        blackbox["📦 blackbox/<br/>imagem e scripts<br/><i>não é montado</i>"]
        project["📁 Pasta do projeto<br/>um sandbox por projeto"]
        snaps[("🗄️ Snapshots do workspace<br/><i>fora do alcance do agente</i>")]

        subgraph netns["🔒 Rede do sandbox"]
            subgraph dev["Container do agente"]
                direction TB
                shell["🐟 fish + starship"]
                opencode["🤖 OpenCode"]
                tools["git · node · python"]
                nested["Podman aninhado"]
                dbx["distrobox<br/>Fedora, Ubuntu…"]
                nested --> dbx
            end
            fw["🛡️ Container de rede<br/>firewall nftables"]
        end

        volumes[("💾 Volumes<br/>HOME, credenciais,<br/>imagens aninhadas")]
        gui["🎨 Wayland · áudio · GPU<br/><i>opcionais</i>"]
        secrets["🚫 HOME, chaves SSH e<br/>socket Podman/Docker do host"]
    end

    allow["🌐 Internet pública IPv4<br/>qualquer porta e protocolo"]
    deny["⛔ Seu PC e a rede local<br/>IPs do host, LAN, link-local,<br/>IPv6, outros containers"]

    user --> dev
    blackbox -.->|"sandbox build"| dev
    project ==>|"/workspace"| dev
    project -.->|"antes de cada sessão"| snaps
    volumes --- dev
    gui -.->|"sockets individuais"| dev
    secrets -.-x|"nunca montados"| dev
    dev --> fw
    fw -->|"IP público"| allow
    fw -.-x|"rejeitado"| deny
```

Cada projeto tem o seu sandbox: um container rootless que só enxerga a pasta daquele projeto. Ele não tem rede própria; usa a rede de um container auxiliar onde um firewall libera a internet pública e rejeita o host e a rede local. Antes de cada sessão, o workspace é copiado para um volume que o agente não alcança. Dentro do sandbox há Podman e distrobox para criar outros ambientes sem tocar no host. O contrato de saúde e isolamento é conferido por `./sandbox.sh validate`.

## Por que esta abordagem?

- O agente vê somente a pasta do projeto como `/workspace`, não o seu `HOME` nem outros projetos.
- Um erro do agente no workspace pode ser desfeito: há um snapshot de antes de cada sessão.
- O Podman roda **dentro** do sandbox, com imagens e containers aninhados em volume separado.
- Não há `--privileged`, `SYS_ADMIN`, socket Docker/Podman do host, SSH agent ou credenciais herdadas.
- A rede é filtrada pelo kernel, não por um proxy: qualquer programa funciona sem configuração, e nenhum alcança o host, a LAN ou outros containers.
- Memória, CPU e processos têm limite, para um build descontrolado não travar o computador.
- Como o container é a barreira, o agente trabalha sem pedir confirmação a cada comando; só o que sai do sandbox (push, publicação) pede.
- Imagem base, OpenCode e starship são fixados por digest/checksum para builds reproduzíveis.

Consulte o [modelo de ameaças e limites](blackbox/docs/SECURITY.md): container rootless reduz risco, mas não substitui VM para código hostil de alta severidade.

## Estrutura do repositório

```text
<raiz-do-repositório>/
├── README.md                         este guia (comece por aqui)
├── sandbox.sh                        atalho: repassa os comandos para blackbox/sandbox
├── blackbox/                         AMBIENTE: imagem, scripts e documentação técnica
│   ├── AGENTS.md                     regras para quem altera o ambiente (pessoas e agentes)
│   ├── sandbox                       script com todos os comandos (cria os containers)
│   ├── Containerfile                 imagem rootless, OpenCode e starship verificados
│   ├── .env.example                  modelo das variáveis opcionais
│   ├── scripts/netfilter.sh          firewall de saída (nftables)
│   ├── scripts/snapshot.sh           snapshots e restauração do workspace
│   ├── scripts/validate.sh           contrato de saúde e isolamento
│   ├── scripts/verify.sh             testes funcionais de dentro do container
│   ├── scripts/distrobox-*.sh        adaptação do distrobox ao Podman aninhado
│   ├── config/opencode/              políticas do OpenCode e o resumo que o agente lê
│   ├── config/sandbox.fish           shell interativo (fish + starship)
│   ├── config/distrobox.conf         padrões do distrobox
│   ├── .opencode/                    agentes revisores e comando /verify
│   └── docs/                         arquitetura, segurança, GUI, OpenCode e fontes
└── sandbox/                          lugar sugerido para os seus projetos
    └── README.md                     orientações para seus projetos
```

Regras de separação:

- `blackbox/` **nunca** é montado num container. Ele só é lido no host. O que o agente precisa (políticas e um resumo do ambiente) é copiado para a imagem no `build`.
- Os seus projetos podem ficar em `sandbox/` ou em qualquer outra pasta. Somente `sandbox/README.md` é versionado; os projetos colocados ali são ignorados por este repositório.

## Pré-requisitos do host

- Linux x86_64 ou ARM64 (ou WSL2);
- Podman rootless 5.x/6.x, com a rede `pasta` (padrão desde o Podman 5);
- `/dev/fuse`, user namespaces e subordinate UIDs/GIDs configurados;
- Bash, coreutils e `iproute2` (comando `ip`).

O `podman-compose` não é mais necessário no host. Instalação dos pacotes, conforme a distribuição:

```bash
# Fedora
sudo dnf install podman fuse-overlayfs

# Debian/Ubuntu
sudo apt install podman fuse-overlayfs uidmap passt

# Arch Linux
sudo pacman -S podman fuse-overlayfs passt
```

Verifique sem alterar o host:

```bash
podman info --format '{{.Host.Security.Rootless}}'  # deve imprimir true
grep "^${USER}:" /etc/subuid /etc/subgid
./sandbox.sh doctor
```

Se faltar uma faixa subordinada, siga o [tutorial rootless oficial](https://github.com/containers/podman/blob/main/docs/tutorials/rootless_tutorial.md). Em WSL2, confirme que `/dev/fuse` existe; não desative proteções globais para contornar erros.

## Início rápido

```bash
git clone <URL-DESTE-REPOSITORIO> sandbox
cd sandbox                # raiz do repositório
./sandbox.sh doctor       # confere os pré-requisitos do host
./sandbox.sh build        # constrói a imagem
./sandbox.sh validate     # confere saúde e isolamento
./sandbox.sh ai           # abre o OpenCode
```

No primeiro uso do OpenCode, execute `/connect` na TUI e autentique um provedor. Nenhuma chave de API é copiada do host. O comando `ai` usa `--standalone`, criando um servidor privado para a sessão.

> **Repositório público.** Logo após clonar, ative o hook que bloqueia chaves e tokens em commits:
>
> ```bash
> git config core.hooksPath .githooks
> ```
>
> Enquanto ele não estiver ativo, o `./sandbox.sh` exibe um aviso. Veja [Proteção contra vazamento de chaves](#proteção-contra-vazamento-de-chaves).

### Comando `sandbox` em qualquer pasta

Crie um link para o `sandbox.sh` numa pasta do seu `PATH`:

```bash
mkdir -p ~/.local/bin
ln -s "$PWD/sandbox.sh" ~/.local/bin/sandbox
```

Depois disso, entre na pasta de um projeto e chame `sandbox ai`, `sandbox shell` etc. O restante deste guia usa `./sandbox.sh`, que é o mesmo comando chamado da raiz do repositório. Dentro de `blackbox/`, o equivalente é `./sandbox`.

## Projetos e workspace

**Cada projeto tem o seu próprio sandbox.** A pasta do projeto vira `/workspace`, e o container, o armazenamento do Podman aninhado e os snapshots são só dele. Um agente trabalhando num projeto não enxerga os outros, e você pode manter vários sandboxes abertos ao mesmo tempo.

Qual pasta é usada:

| Situação | Workspace |
|---|---|
| `-w PASTA` ou `WORKSPACE_DIR=PASTA` | a pasta indicada |
| Você está dentro de `sandbox/<projeto>/` | esse projeto |
| Você está fora deste repositório | o projeto Git que contém a pasta atual. Se a pasta não for um projeto Git, indique-a: `sandbox -w . <comando>` |
| Você está na raiz do repositório ou em `blackbox/` | o único projeto de `sandbox/`; com mais de um, o comando lista as opções; sem nenhum, a própria `sandbox/` |

```bash
git -C sandbox clone <URL-DO-PROJETO>
./sandbox.sh ai                               # único projeto em sandbox/
./sandbox.sh -w sandbox/meu-app ai            # escolhendo um deles
cd ~/projetos/outro-app && sandbox ai         # com o comando instalado no PATH
```

O `sandbox` recusa pastas amplas ou sensíveis: `/` e as pastas logo abaixo dela, pastas do sistema, o seu `HOME` (ou qualquer pasta que o contenha), uma unidade inteira ou a pasta de usuário do Windows (`/mnt/c`, `/mnt/c/Users/<você>`), `~/.ssh`, `~/.config`, `~/.gnupg`, `~/.aws`, o armazenamento do Podman e qualquer pasta que contenha o `blackbox`. Arquivos criados no workspace pertencem ao usuário do host graças ao mapeamento `keep-id:uid=1000,gid=1000`.

## Comandos

| Comando | Função |
|---|---|
| `./sandbox.sh build` | Constrói a imagem fixada. |
| `./sandbox.sh up` | Inicia o perfil headless sem portas. |
| `./sandbox.sh shell` | Abre fish com prompt starship. |
| `./sandbox.sh ai` | Abre OpenCode com servidor privado. |
| `./sandbox.sh run "Explique este repositório"` | Executa um prompt não interativo. |
| `./sandbox.sh exec <cmd>` | Executa um comando no sandbox do projeto. |
| `./sandbox.sh snapshot` / `snapshots` | Guarda agora uma cópia do workspace / lista as cópias. |
| `./sandbox.sh restore [NOME]` | Volta o workspace para um snapshot (padrão: o último). |
| `./sandbox.sh verify` | Testa ferramentas, escrita, contenção de rede e Podman aninhado (de dentro do container). |
| `./sandbox.sh validate` | Valida saúde e isolamento de fora e de dentro dos containers; `--static` só confere os arquivos. |
| `./sandbox.sh gui` | Abre shell com Wayland e áudio detectado. |
| `./sandbox.sh gui-verify` | Testa containers, Wayland e áudio. |
| `./sandbox.sh ports` | Perfil headless com `APP_PORT` publicada em loopback. |
| `./sandbox.sh status` | Lista os sandboxes, os contadores do firewall e o uso de disco. |
| `./sandbox.sh config` | Mostra os argumentos do Podman para o projeto. |
| `./sandbox.sh doctor` | Mostra pré-requisitos, limites e sockets do host. |
| `./sandbox.sh logs` | Acompanha os logs dos dois containers. |
| `./sandbox.sh down` | Remove os containers do projeto e preserva os volumes; `--all` remove os de todos os projetos. |
| `./sandbox.sh reset` | **Apaga o HOME, as credenciais e o armazenamento aninhado**, após confirmação. Workspaces e snapshots ficam. |

Todas as opções estão em `./sandbox.sh help`. A opção `-w PASTA` vem antes do comando.

Os containers só são recriados quando a configuração muda: outro perfil (`up`, `ports`, `gui`), imagem reconstruída ou outros limites. `shell`, `ai`, `run`, `verify`, `validate` e `exec` reutilizam um sandbox GUI ou com portas já em execução. Mudança de rede do host (Wi-Fi, VPN) não recria nada: o firewall é atualizado no lugar. Os volumes persistem; processos em execução num container recriado são encerrados, com um aviso.

## Snapshots e restauração

`shell`, `ai`, `run` e `gui` guardam uma cópia do workspace antes de começar. A cópia inclui `.git` e os arquivos ignorados pelo Git, fica num volume que o agente não monta e só ocupa espaço pelo que mudou desde a anterior. Se nada mudou, nada é criado.

```bash
./sandbox.sh snapshots            # lista as cópias do projeto
./sandbox.sh restore              # volta para a última (mostra o que muda e pede confirmação)
./sandbox.sh restore 20261130-154746   # um snapshot específico (nomes em UTC)
./sandbox.sh snapshot             # guarda uma cópia agora
```

O `restore` guarda o estado atual antes de restaurar, então ele mesmo pode ser desfeito; se não conseguir guardá-lo por inteiro, não restaura nada. São mantidas as 10 cópias mais recentes por projeto (`SANDBOX_SNAPSHOT_KEEP`; `0` desliga o snapshot automático).

Os snapshots são identificados pelo caminho da pasta: um projeto movido ou renomeado começa uma série nova, e a antiga continua no volume `sandbox_snapshots` até ele ser apagado (`podman volume rm sandbox_snapshots` apaga as cópias de todos os projetos).

Isto protege contra estragos de uma sessão, não substitui backup nem um remoto Git: as cópias ficam no mesmo disco, e o que saiu do sandbox (um push, uma chamada de API) não volta. Detalhes em [SECURITY.md](blackbox/docs/SECURITY.md#workspace-e-snapshots).

## Configuração opcional (`blackbox/.env`)

O arquivo `blackbox/.env` **não é obrigatório**. Sem ele, o script usa estes padrões:

| Variável | Padrão | Para que serve |
|---|---|---|
| `WORKSPACE_DIR` | veja [Projetos e workspace](#projetos-e-workspace) | pasta montada como `/workspace` |
| `SANDBOX_NAME` | `sandbox` | prefixo do nome dos containers (`<prefixo>-<pasta>-<hash>`) |
| `SANDBOX_MEMORY` | 75% da memória do host | limite de memória do agente (`0` desliga) |
| `SANDBOX_CPUS` | todas as CPUs menos uma | limite de CPU do agente (`0` desliga) |
| `SANDBOX_PIDS_LIMIT` | `2048` | limite de processos |
| `SANDBOX_SNAPSHOT_KEEP` | `10` | snapshots mantidos por projeto (`0` desliga) |
| `APP_PORT` | `8080` | porta publicada no perfil `ports` |
| `DRI_DEVICE` | `/dev/dri/renderD128` | GPU no perfil `gui --gpu` |

Crie o arquivo só para mudar algum desses valores de forma fixa:

```bash
cp blackbox/.env.example blackbox/.env
```

- Só essas variáveis são lidas; outras linhas são ignoradas e o arquivo nunca é executado como script.
- Uma variável definida no comando tem prioridade sobre o `.env` (por exemplo, `SANDBOX_MEMORY=4g ./sandbox.sh ai`).
- Os limites de memória e CPU exigem cgroup v2 com os controladores `memory` e `cpu` delegados ao usuário; o `doctor` mostra se estão disponíveis.
- O `.env` está no `.gitignore`. Mesmo assim, não coloque chaves de API nele: credenciais são configuradas com `/connect` no OpenCode e ficam num volume do Podman.

## Shell, ferramentas e distrobox

`./sandbox.sh shell` (e `gui` sem comando) abre **fish** com prompt **starship**, independente do shell do host: o shell de login do usuário no container é `/usr/bin/fish`. O prompt usa o preset `no-nerd-font` em `/etc/starship.toml`, que funciona em qualquer terminal sem fontes especiais; um `~/.config/starship.toml` pessoal tem prioridade. Bash continua instalado e é usado pelos scripts.

Não há root no sandbox. Ferramentas de usuário são instaladas no `HOME`, que é um volume e persiste: `npm install -g` (vai para `~/.local`), `pip install --user`, `cargo install`, `rustup`. Para pacotes de sistema, use o **distrobox**, que cria ambientes de outras distribuições sobre o Podman aninhado, com `/workspace` e o `HOME` do sandbox montados, e onde `sudo` funciona:

```bash
./sandbox.sh shell
distrobox create -n ubuntu -i docker.io/library/ubuntu:24.04
distrobox enter ubuntu
sudo apt update && sudo apt install -y build-essential
```

Os distroboxes ficam no armazenamento aninhado do projeto e sobrevivem à recriação do sandbox. Eles usam a rede do sandbox, portanto passam pelo mesmo firewall. O "host" do distrobox (`/run/host`, `distrobox-host-exec`) é o container do sandbox, não a sua máquina.

## OpenCode e permissões

A barreira de segurança é o container, não a confirmação de cada comando. Por isso o OpenCode vem configurado assim:

- shell, buscas e acesso à web: liberados sem perguntar;
- `git push`, publicação de pacotes e imagens (`npm publish`, `cargo publish`, `podman push`...): pedem confirmação, porque saem do sandbox e um snapshot não os desfaz;
- leitura de `.env` e de chaves, e acesso a pastas fora de `/workspace`: negados.

Para voltar a confirmar cada comando, troque `"effect": "allow"` por `"ask"` na regra `shell` de [`blackbox/config/opencode/opencode.jsonc`](blackbox/config/opencode/opencode.jsonc) e rode `./sandbox.sh build`. Detalhes em [OPENCODE.md](blackbox/docs/OPENCODE.md).

## Git e credenciais

Nada do host é herdado: nem `~/.ssh`, nem o agente SSH, nem tokens. Para clonar e enviar por SSH, crie uma chave **dentro** do sandbox; ela fica no `HOME` persistente:

```bash
./sandbox.sh shell
ssh-keygen -t ed25519 -C sandbox
cat ~/.ssh/id_ed25519.pub
```

Cadastre essa chave como **deploy key do repositório** (no GitHub: *Settings → Deploy keys*), com escrita só se o agente precisar dar push, em vez de adicioná-la à sua conta. O `HOME` é compartilhado por todos os projetos, então qualquer agente em qualquer sandbox alcança o que estiver nele: uma chave com acesso à conta inteira daria a todos eles acesso a todos os seus repositórios.

## Aplicativos gráficos

Em uma sessão local com Wayland:

```bash
./sandbox.sh gui
# Dentro do sandbox:
foot
```

O script também detecta XWayland e áudio. Para testar tudo:

```bash
./sandbox.sh gui-verify
./sandbox.sh exec foot      # teste visual nativo Wayland
./sandbox.sh exec xeyes     # teste visual de compatibilidade X11
```

Opções:

```bash
./sandbox.sh gui --no-audio       # somente vídeo
./sandbox.sh gui --no-x11         # somente Wayland
./sandbox.sh gui --gpu            # /dev/dri/renderD128, opt-in
./sandbox.sh gui --wslg-gpu       # vGPU do WSLg, opt-in
./sandbox.sh gui -- foot          # inicia o aplicativo diretamente
```

**PipeWire não é necessário para vídeo.** Ele é necessário apenas quando o aplicativo usa a API nativa de áudio/vídeo. Aplicações PulseAudio também são suportadas, inclusive o socket do WSLg. Microfone e outras fontes podem ficar acessíveis ao aplicativo quando o socket de mídia é compartilhado.

Mais detalhes e solução de problemas em [blackbox/docs/GUI.md](blackbox/docs/GUI.md).

## Podman e Compose dentro do sandbox

O socket `podman.sock` do host **não** é montado. Estes comandos usam o armazenamento aninhado do projeto:

```bash
./sandbox.sh shell
podman run --rm docker.io/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec echo ok
podman ps -a
podman-compose --version
```

O `verify` executa um BusyBox sem rede, somente leitura e sem capabilities. Use `VERIFY_PULL=0 ./sandbox.sh verify` para não baixar essa imagem de teste.

Os containers internos usam a rede do sandbox, conforme a configuração recomendada da imagem oficial `quay.io/podman/stable`:

- o serviço fica em `localhost` dentro do sandbox, na porta em que escuta no container; o mapeamento de `-p` é ignorado e nada é publicado no host;
- redes próprias não funcionam (não há `/dev/net/tun`): `--network bridge` e a rede padrão do `podman-compose` falham. No compose, use `network_mode: host` em cada serviço e `localhost` entre eles.

Para abrir no navegador do host um servidor que roda no sandbox:

```bash
APP_PORT=8080 ./sandbox.sh ports
# Aplicação escutando em 0.0.0.0:8080 dentro do sandbox fica em:
# http://127.0.0.1:8080
```

O servidor precisa escutar em `0.0.0.0`; em `127.0.0.1` ele só é visível dentro do sandbox. Trocar para o perfil `ports` recria o sandbox: rode-o antes de subir o servidor.

## Rede de saída

O agente acessa a internet, mas **não alcança o seu PC nem a rede local por nenhum caminho**.

- **Liberado:** a internet pública por IPv4, em qualquer porta e protocolo, sem proxy. `curl`, `git` (HTTPS e SSH), `npm`, `pip`, `cargo`, o `fetch` do Node, pulls do Podman aninhado e distroboxes funcionam sem configuração.
- **Rejeitado:** os endereços do host, a rede local, outros containers, link-local (metadados de nuvem e o acesso do Podman ao host), CGNAT e todo IPv6. O erro é imediato (`No route to host`), não um timeout. Um modelo local no host (Ollama, LM Studio) não é alcançável.

A política completa, o mecanismo e os limites (por exemplo, toda a internet pública pode receber dados) estão num lugar só: [SECURITY.md, seção "Rede de saída"](blackbox/docs/SECURITY.md#rede-de-saída).

`./sandbox.sh status` mostra quantos pacotes o firewall rejeitou em cada sandbox; não há registro por destino. Após alterar o firewall ([`blackbox/scripts/netfilter.sh`](blackbox/scripts/netfilter.sh)), rode `./sandbox.sh build` e `./sandbox.sh validate`.

## Persistência e recriação

| Volume | Conteúdo |
|---|---|
| `sandbox_home` | `HOME` do agente: ferramentas instaladas, chaves SSH criadas no sandbox, `~/.gitconfig`, histórico. Compartilhado por todos os projetos. |
| `sandbox_opencode-config`, `-data`, `-cache` | Configuração, sessões e credenciais do OpenCode. Compartilhados. |
| `sandbox_podman-storage_<projeto>` | Imagens, containers e distroboxes do Podman aninhado de cada projeto. |
| `sandbox_snapshots` | Cópias dos workspaces. Nunca montado no container do agente. |

Só o que fica fora do `HOME` e do workspace (por exemplo, algo instalado em `/usr` ou `/tmp`) volta ao estado da imagem quando o container é recriado. `reset` apaga o `HOME`, as credenciais e os armazenamentos aninhados; os workspaces e os snapshots não são tocados. `./sandbox.sh status` mostra o tamanho de cada volume e o espaço livre.

> **Vindo de uma versão anterior (Compose e proxy)?** Os volumes do OpenCode são reaproveitados, então o login continua valendo. O volume `sandbox_podman-storage` e a imagem `localhost/sandbox-ai:<versão>` não são mais usados e podem ser removidos com `podman volume rm sandbox_podman-storage` e `podman rmi localhost/sandbox-ai:<versão>`.

### Replicar em outra máquina

1. Instale os pré-requisitos do host.
2. Clone este repositório em qualquer pasta.
3. Na raiz do clone, execute `./sandbox.sh build` e `./sandbox.sh validate`.
4. Baixe seus projetos em `sandbox/` ou em outra pasta e chame o `sandbox` a partir deles.

As imagens são recriadas pelo `blackbox/Containerfile`. Os volumes **não acompanham o clone**; faça backup separado se precisar de sessões, credenciais ou imagens.

A imagem base é fixada por digest e o OpenCode e o starship por versão/SHA-256. Pacotes RPM auxiliares vêm dos repositórios Fedora no momento do build, portanto o resultado é reproduzível no nível de configuração, não uma promessa de build bit a bit idêntico ao longo de anos.

## Servidor headless e GUI remota

No servidor, use `up`, `shell`, `ai` e `validate` normalmente via SSH. Não há socket gráfico para detectar. Num servidor com IP público, as redes do próprio servidor também são negadas ao agente.

Um socket Wayland é local ao servidor: montá-lo não o transporta para o seu laptop. Para exibir remotamente um aplicativo Wayland, use uma camada como [`waypipe` sobre SSH](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/getting_started_with_the_gnome_desktop_environment/remotely-accessing-an-individual-application-wayland_getting-started-with-the-gnome-desktop-environment), instalada nos dois lados, ou outra solução de desktop remoto. Não exponha o compositor por TCP e não ative X11 forwarding sem avaliar o modelo de confiança.

## Proteção contra vazamento de chaves

Este repositório é público: tudo que entra num commit enviado ao GitHub deve ser tratado como publicado para sempre. Há três barreiras:

| Barreira | Onde | O que faz |
|---|---|---|
| `.gitignore` | raiz | Ignora `.env`, chaves (`*.pem`, `*.key`, `id_*`), `credentials.json`, `.npmrc`, `.netrc`, `*.tfvars` etc. |
| Hook `pre-commit` | `.githooks/pre-commit` | Bloqueia o commit se o stage tiver arquivo sensível ou texto com formato de chave (AWS, GitHub, GitLab, Anthropic/OpenAI, Google, Slack, Stripe, npm, JWT, chave privada, senha em URL, `password = "..."`). Usa o [gitleaks](https://github.com/gitleaks/gitleaks) quando instalado e sempre executa a verificação embutida. O segredo nunca é impresso. |
| CI `secret-scan` | `.github/workflows/secret-scan.yml` | Em todo push e pull request, roda o gitleaks (versão e SHA-256 fixos) sobre **todo o histórico** e repete as regras do hook. Pega o que escapou do hook local. |

Regras:

- Ative o hook em cada clone: `git config core.hooksPath .githooks`.
- Não use `git commit --no-verify` para contornar o bloqueio.
- Falso positivo: adicione o comentário `gitleaks:allow` na linha e explique o motivo na mensagem do commit.
- Valores padrão não secretos ficam em `blackbox/.env.example`; valores reais ficam em `blackbox/.env`, que é ignorado.
- **Se uma chave chegou a um commit**, revogue-a no provedor imediatamente. Apagar o arquivo ou reescrever o histórico não basta: o GitHub e clones podem manter cópias.

Recomendado no GitHub (*Settings → Code security*): ativar **Secret scanning** e **Push protection**, gratuitos para repositórios públicos.

Um segundo workflow, `.github/workflows/validate.yml`, roda em todo push e pull request o contrato estático (`validate --static`), carrega o ruleset do firewall num namespace de teste e passa o shellcheck nos scripts.

## Guia para agentes de IA

Se você é um agente lendo este repositório **no host**, para alterar o ambiente, siga esta ordem:

1. **Leia `blackbox/AGENTS.md` antes de qualquer alteração.** Ele contém os limites de segurança e as convenções obrigatórias.
2. Para entender o funcionamento, leia este `README.md` e depois `blackbox/docs/ARCHITECTURE.md`.
3. Antes de mexer em privilégios, mounts ou rede, leia `blackbox/docs/SECURITY.md`.
4. Rode `./sandbox.sh validate` antes e depois de mudanças no ambiente.
5. Consulte o arquivo certo para cada assunto:

| Assunto | Arquivo |
|---|---|
| Lista de comandos e variáveis | `blackbox/sandbox` (função `usage`) ou `./sandbox.sh help` |
| Imagem e pacotes instalados | `blackbox/Containerfile` |
| Containers, mounts, rede, limites e volumes | `blackbox/sandbox` (função `assemble`) ou `./sandbox.sh config` |
| GUI, áudio e GPU | `blackbox/sandbox` (função `configure_gui`) e `blackbox/docs/GUI.md` |
| Firewall de saída | `blackbox/scripts/netfilter.sh`; política em `blackbox/docs/SECURITY.md` |
| Snapshots do workspace | `blackbox/scripts/snapshot.sh` |
| Testes do ambiente | `blackbox/scripts/verify.sh` (dentro do container) |
| Contrato de saúde e isolamento | `blackbox/scripts/validate.sh` (`./sandbox.sh validate`) |
| Permissões do OpenCode | `blackbox/config/opencode/opencode.jsonc` e `blackbox/docs/OPENCODE.md` |
| O que o agente lê dentro do sandbox | `blackbox/config/opencode/SANDBOX.md` |
| Agentes revisores | `blackbox/.opencode/agents/` |
| Valores padrão opcionais | `blackbox/.env.example` (copie para `blackbox/.env`) |

Fatos importantes:

- Caminhos nos documentos são relativos à raiz do repositório ou a `blackbox/`, conforme indicado. Não presuma um caminho absoluto específico.
- Dentro do container só existe `/workspace` (a pasta do projeto). `blackbox/` não está acessível; lá o agente recebe apenas `/etc/opencode/instructions/SANDBOX.md`.
- Mudanças em `blackbox/` só valem dentro do container após `./sandbox.sh build`.
- Commits seguem [Conventional Commits](https://www.conventionalcommits.org/pt-br/v1.0.0/) (ex.: `docs(cli): explicar a escolha do workspace`). Tipos, escopos e regras estão em `blackbox/AGENTS.md`, seção "Mensagens de commit".

## Documentação

- [Instruções para agentes](blackbox/AGENTS.md)
- [Arquitetura e decisões](blackbox/docs/ARCHITECTURE.md)
- [Segurança e limites](blackbox/docs/SECURITY.md)
- [Wayland, PipeWire, WSLg e servidores](blackbox/docs/GUI.md)
- [Uso e instruções do OpenCode](blackbox/docs/OPENCODE.md)
- [Fontes pesquisadas](blackbox/docs/SOURCES.md)
- [Orientações do espaço de trabalho](sandbox/README.md)
