# Segurança, ameaças e limites

## Objetivo de proteção

O propósito do projeto é executar agentes de IA e fazer experimentos sem prejudicar o computador onde eles rodam. O agente pode acessar a internet pública, mas não o PC: o acesso ao filesystem, ao motor de containers do host, a dispositivos, a credenciais e aos serviços do host e da rede local é bloqueado.

**Modelo de ameaça: erro, não malícia.** O adversário considerado é um agente bem-intencionado que erra: roda um comando destrutivo, apaga o que não devia, instala algo indevido ou acessa um serviço local por engano. Só são usados agentes open source, com comunidade grande e boa reputação. Os controles fecham tudo o que um agente descuidado alcançaria por acidente; os limites listados em [Rede de saída](#rede-de-saída) e em [Riscos dos overlays de desktop](#riscos-dos-overlays-de-desktop) só seriam explorados por um agente deliberadamente hostil e são aceitos conscientemente. Ao propor endurecimentos, priorize o que reduz danos por erro; não troque usabilidade por defesa contra malícia sem pedido explícito.

O projeto **não** promete conter um exploit de kernel, um adversário com controle total do host ou todo código deliberadamente hostil. Containers compartilham o kernel. Para execução de malware ou cargas de altíssimo risco, prefira uma VM, microVM ou hardware dedicado.

## Controles adotados

| Camada | Controle |
|---|---|
| Host | Podman rootless; execução como usuário comum. |
| Filesystem | Somente `WORKSPACE_DIR` em `/workspace`; nenhum `HOME` completo. |
| Containers | Podman aninhado com storage dedicado; nenhum socket do motor do host. |
| Privilégios | Sem `--privileged`, `SYS_ADMIN` ou root como usuário de execução; `NET_RAW` removido. |
| GUI | Wayland e mídia por overlays; somente sockets necessários; GPU opt-in. |
| Rede | Nenhuma porta publicada por padrão; publicação explícita em loopback. Saída só via proxy, somente para IPv4 público; IPs do host, rede local e IPv6 negados. |
| Credenciais | Nenhuma variável de provedor herdada; volumes separados e `.env` no `.gitignore`. |
| OpenCode | Servidor privado, shell com confirmação, leituras sensíveis negadas e push/sudo bloqueados. |
| Supply chain | Digest multi-arquitetura da base e SHA-256 dos binários OpenCode. |

Cada controle acima é verificado em execução por `./sandbox validate` ([`scripts/validate.sh`](../scripts/validate.sh)), que inspeciona os containers de fora (`podman inspect`) e de dentro (`/proc`, `/dev`, rede). Uma mudança que faça alguma checagem falhar quebra um requisito; altere este documento e a checagem juntos apenas quando o requisito mudar de propósito.

## Exceções deliberadas

### `/dev/fuse`

O `fuse-overlayfs` aninhado precisa desse dispositivo. Ele aumenta a superfície em comparação a um container comum, mas evita conceder `--privileged` e o socket do motor do host. Não adicione `/dev/kvm`, `/dev/snd`, dispositivos de bloco ou outros nós sem necessidade documentada.

### `security_opt: label=disable`

A documentação da Red Hat para Podman aninhado sem `--privileged` usa `--security-opt label=disable`, porque a política SELinux padrão impede mounts exigidos pelo motor interno.

Isso desativa a separação SELinux **do container externo**, não o SELinux do host. Rootless, capabilities, namespaces e permissões de arquivos continuam aplicáveis, mas uma camada de defesa é removida. Não oculte essa perda ao avaliar o ambiente. Não desabilite SELinux globalmente.

`label=nested` pode ser avaliado em hosts/políticas mais recentes, mas não é usado como default sem uma matriz de testes equivalente.

### distrobox com `--privileged` aninhado

O distrobox cria seus containers com `--privileged` **no Podman aninhado**. Isso concede apenas o que o sandbox já tem: o user namespace, o bounding set de capabilities (sem `SYS_ADMIN`, checagem I-04 do `validate`), o seccomp e a rede interna do container externo continuam valendo. O "host" que o distrobox integra (`/run/host`, `HOME`, sockets) é o próprio sandbox.

O seccomp externo bloqueia `sethostname`, e a configuração aninhada desativa cgroups. Por isso `scripts/distrobox-podman.sh` remove `--hostname` e troca `--pid host` por `--pid private` somente no `create` do distrobox. Não "conserte" o distrobox liberando seccomp, `SYS_ADMIN` ou cgroups no container externo.

### Sem `no-new-privileges`

`newuidmap`/`newgidmap` usam mecanismos de transição necessários aos mapeamentos rootless. Ativar `no-new-privileges` no container externo pode impedir o Podman aninhado. Por isso não adicionamos essa opção como “hardening” automático.

### Rede de saída

A rede externa é necessária para provedores de IA, Git e registros OCI. O container do agente não tem rota própria para fora: está numa rede interna do Podman e só alcança o `egress-proxy`, que conecta somente em IPs públicos, com túneis `CONNECT` apenas nas portas 443 (TLS) e 22 (SSH) e HTTP simples apenas na 80. O `ssh` do container usa o proxy via `ProxyCommand`; chaves SSH do host continuam sem ser montadas. A saída é só IPv4: em IPv6 o PC e os aparelhos da LAN costumam ter endereços globais, indistinguíveis de servidores da internet. Os IPs e sub-redes IPv4 do próprio host (lidos com `ip addr` pelo `sandbox` e passados em `EGRESS_DENY`) também são negados, mesmo quando públicos. O proxy resolve o nome uma vez, recusa o pedido se qualquer endereço retornado for loopback, privado (RFC 1918), CGNAT, link-local (metadados de nuvem e o acesso do Podman ao host), IPv6 local, multicast ou reservado (inclusive IPv4 embutido em IPv6) e conecta no IP já verificado, o que impede DNS rebinding. Isso vale também para binários que ignoram as regras do OpenCode, pois a contenção é de rede, não de configuração.

Limites que permanecem:

- **toda a internet pública** pode receber dados: não há lista de domínios, então código comprometido pode exfiltrar para qualquer servidor público;
- o IP público do **roteador** (WAN) não é conhecido pelo host e é liberado como qualquer IP público: num roteador com NAT loopback, ele pode encaminhar de volta para portas redirecionadas ao PC (port forwarding) ou expor a página de administração;
- no WSL2 em modo NAT, um IPv4 público atribuído diretamente ao Windows não aparece no `ip addr` do WSL e não entra em `EGRESS_DENY`;
- se o host mudar de rede com o sandbox em execução, a lista de redes do host só é atualizada no próximo comando do `sandbox` (o `validate` acusa com I-35);
- o conteúdo HTTPS não é inspecionado;
- o proxy aceita qualquer cliente das redes privadas do Podman, então outros containers do mesmo usuário ligados à rede interna também podem usá-lo.

Para projetos não confiáveis, use credenciais de escopo mínimo, uma conta de usuário dedicada e, se precisar limitar destinos, uma VM ou firewall externo.

## O que o socket do host evitaria expor

Montar `podman.sock` ou `docker.sock` permitiria pedir ao motor do host containers com bind mounts arbitrários acessíveis ao usuário, além de listar/remover cargas alheias. Mesmo rootless, isso é muito mais autoridade do que o Podman aninhado precisa. Por isso não há fallback automático para o socket.

## Riscos dos overlays de desktop

- **Wayland:** concede criação de clientes na sessão do compositor. É preferível ao X11, mas não transforma o aplicativo em confiável.
- **X11:** clientes podem ter visibilidade indevida de entrada/saída de outros clientes, dependendo do servidor/extensions. Use apenas para compatibilidade. Quando exigido, o cookie `XAUTHORITY` também é uma credencial sensível e é montado isoladamente como leitura.
- **PipeWire/PulseAudio:** pode expor microfone, fontes e controle de streams. Desative com `--no-audio` quando não for essencial.
- **GPU:** dispositivos ampliam a superfície de drivers/kernel. O perfil comum usa apenas render node; WSLg usa `/dev/dxg`.
- **D-Bus/portals:** não são configurados, evitando autoridade adicional sobre a sessão. Alguns recursos ficam indisponíveis.

## Credenciais e dados

Não coloque segredos em `.env`, `opencode.jsonc`, prompts, `Containerfile` ou Compose. `.env` é ignorado pelo Git; `.env.example` contém somente valores não secretos. Não há montagem de `~/.ssh`, `~/.config`, cookies de browser ou agentes SSH.

As credenciais conectadas pela TUI são persistidas no volume `opencode-data`. Volumes nomeados não são criptografados por este projeto: o usuário do host e administradores com acesso ao storage podem lê-los. Proteja backup e disco, use contas com escopo mínimo e revogue chaves ao descartar o ambiente.

O `reset` apaga volumes locais, mas não revoga tokens no provedor nem remove segredos que tenham sido enviados a terceiros.

## Permissões do OpenCode

As políticas V2 são uma segunda linha de defesa:

- shell padrão: `ask`; somente `git status` é liberado, pois diffs e logs podem conter segredos;
- `grep`, pesquisas web e diffs Git: `ask` (o recurso da permissão `grep` é a expressão, não o caminho);
- `external_directory`: `deny` por regra e policy;
- arquivos `.env`, chaves e padrões de chave privada: `deny`;
- `git push`, `sudo`, `doas` e `podman system reset`: `deny` por regra e policy;
- revisores: deny-all seguido de allow somente para leitura/inspeção;
- mudanças de configuração sensível: `ask`.

Não use `--auto` por padrão. Mesmo sem ele, comandos aprovados pelo usuário executam com a autoridade real do processo. Um scanner de shell não consegue prever todo efeito de scripts, binários ou comandos compostos. `AGENTS.md` orienta comportamento, mas não é mecanismo de segurança do kernel.

## Recomendações para servidor

1. Use uma conta sem sudo dedicada ao sandbox.
2. Mantenha kernel, Podman e `crun` atualizados.
3. Restrinja o workspace e nunca monte `/`, `$HOME` ou diretórios de outros clientes.
4. Faça backup dos volumes com permissões adequadas e trate-os como segredos.
5. Não exponha a porta `APP_PORT` publicamente sem autenticação/TLS e firewall.
6. Considere limites de memória/CPU além de `pids_limit`, conforme cgroups do servidor.
7. Monitore consumo do `podman-storage`; o build aninhado pode crescer bastante.
8. Revise atualizações de digest/checksum e execute os testes antes de substituir o ambiente ativo.
