# OpenCode V2 e agentes

## Uso diário

```bash
./sandbox ai
```

Isso guarda um snapshot do workspace e executa `opencode --standalone /workspace`, evitando o serviço compartilhado em segundo plano. Na primeira sessão:

1. execute `/connect`;
2. escolha o provedor;
3. conclua a autenticação.

Para automação não interativa:

```bash
./sandbox run "Explique a arquitetura e aponte riscos sem editar arquivos"
```

Para deixar o agente trabalhando e fechar o terminal:

```bash
./sandbox ai --detach     # roda dentro de um tmux no sandbox
./sandbox attach          # volta a ele; Ctrl-b d sai sem encerrar
```

Enquanto houver um agente em segundo plano, o `sandbox` não recria o container sem perguntar (ou sem `--recreate`). Os snapshots periódicos só são feitos enquanto um `ai` ou `attach` estiver aberto no terminal.

### Outro agente

O comando `ai` abre o que estiver em `SANDBOX_AI_CMD` (padrão `opencode --standalone /workspace`). Para usar outro agente de linha de comando, instale-o no `HOME` do sandbox (`npm install -g`, por exemplo) e defina a variável no ambiente ou em `blackbox/.env`. As permissões descritas abaixo são do OpenCode; outro agente segue as próprias regras, e a barreira continua sendo o container. O comando `run` é sempre do OpenCode.

### Commits e push

O nome e o e-mail de autor do Git do host são copiados para o sandbox no primeiro uso (`SANDBOX_GIT_IDENTITY=0` desliga), então o agente consegue fazer commits. O fluxo recomendado é: **o agente faz os commits, você revisa e dá o push pelo host**. A pasta é a mesma, os commits já estão no seu repositório, e nenhuma credencial precisa existir no sandbox. No [modo isolado](../../README.md#modo-isolado) nem os commits chegam: só os arquivos, depois de `./sandbox apply`.

## O que pede confirmação

A barreira de segurança é o container: o agente não alcança o host nem a rede local, só enxerga o projeto e o workspace tem snapshot. Confirmar cada comando recriaria a supervisão manual que o sandbox existe para dispensar. Por isso:

| Ação | Regra |
|---|---|
| Shell (inclusive `sudo`, que é root só dentro do container), buscas, `webfetch`, `websearch` | `allow` |
| Editar arquivos do projeto (agente `build`) | `allow` |
| `git push`, `npm`/`pnpm`/`yarn`/`cargo publish`, `twine upload`, `podman push`, com ou sem `sudo` na frente | `ask`: saem do sandbox e um snapshot não os desfaz |
| Editar `opencode.jsonc`, `AGENTS.md` e `.opencode/**` do projeto; `skill`; subagentes que não sejam `reviewer`, `security-reviewer` e `explore` | `ask` |
| `doas`, `su`, `podman system reset` | `deny` |
| Ler `.env`, `*.pem`, `*.key`, `id_rsa*`, `id_ed25519*`; editar `.env`; pastas fora de `/workspace` | `deny`, por regra e por policy |

Essas regras valem para todos os agentes. No agente `plan`, a edição de arquivos continua negada pela regra embutida do OpenCode, mas o shell é liberado como nos outros: "somente planejar" não é uma garantia contra um comando que altere arquivos, e sim o snapshot do workspace. Os revisores começam com deny-all e não herdam o shell liberado.

As regras casam com o texto do comando. Um script que faça push, ou `git -C pasta push`, não é reconhecido: o que impede um push indevido é o agente não ter credencial para isso. Veja "Credenciais" abaixo e [SECURITY.md](SECURITY.md#permissões-do-opencode).

`--auto` aprova também os pedidos `ask`. Não o use como padrão, e nunca num sandbox que guarde credenciais com alcance fora dele.

Para voltar a confirmar cada comando de shell, troque `allow` por `ask` na regra `{ "action": "shell", "resource": "*" }` de `config/opencode/opencode.jsonc` e reconstrua a imagem.

## Arquivos de instrução

| Arquivo no repositório | Na imagem | Para quê |
|---|---|---|
| `config/opencode/opencode.jsonc` | `/etc/opencode/opencode.jsonc` | configuração V2 gerenciada: permissões e policies |
| `config/opencode/SANDBOX.md` | `/etc/opencode/instructions/SANDBOX.md` | o que o agente precisa saber sobre o ambiente; carregado em toda sessão |
| `.opencode/agents/*.md` | `/etc/opencode/agents/` | agentes revisores, disponíveis em qualquer projeto |
| `AGENTS.md`, `docs/`, `.opencode/commands/` | não são copiados | manutenção deste repositório, no host |

O `SANDBOX.md` é curto de propósito. Ele entra no contexto de toda sessão, em qualquer projeto: descreve só o que muda dentro do sandbox (arquivos, rede, instalação de ferramentas, containers aninhados e o que pede confirmação). A arquitetura e as regras de manutenção do ambiente não ajudam um agente que está trabalhando no projeto do usuário.

Se um projeto tiver seu próprio `AGENTS.md` ou `opencode.jsonc`, ele será combinado com as regras gerenciadas, que têm precedência maior. Alterações nos arquivos acima entram em novos builds da imagem; não são montadas dinamicamente a partir do host.

## Agentes incluídos

### `reviewer`

Use após uma mudança:

```text
Use o subagente reviewer para revisar o diff atual. Procure regressões e testes ausentes; não edite nada.
```

Ele começa com deny-all e libera somente leitura, busca e inspeção Git (`git status`, `diff`, `log`, `show`), sem pedir confirmação.

### `security-reviewer`

Use para Containerfile, mounts, rede ou permissões:

```text
Use o subagente security-reviewer para revisar os mounts e privilégios atuais, incluindo riscos residuais.
```

Ele não edita, não instala e não deve acessar segredos. As conclusões precisam incluir arquivo/linha e caminho de abuso, evitando alarmismo sobre exceções já documentadas.

### `/verify`

Comando de manutenção para sessões do OpenCode abertas no host, na pasta `blackbox/`: orienta a validação de scripts, containers e GUI após uma mudança no ambiente. Não é copiado para a imagem.

## Formato V2

Este repositório usa deliberadamente os campos atuais:

```yaml
---
description: Revisor sem alterações
mode: subagent
permissions:
  - action: edit
    resource: "*"
    effect: deny
---
```

Não misture os campos V1 `permission`, `bash` e `task`. Em V2, use `permissions`, `shell` e `subagent`. As regras são avaliadas em ordem e a última correspondência vence; por isso regras amplas aparecem antes das exceções.

As configurações do sistema, globais e do projeto se combinam. Policies gerenciadas têm precedência maior que regras do projeto. Ainda assim, não trate texto de prompt como barreira contra um processo comprometido.

## Credenciais

A autenticação do OpenCode fica no volume `sandbox_opencode-data`, não no repositório. Não use:

```bash
# Evite exportar segredos do host para o container:
# ANTHROPIC_API_KEY=... ./sandbox ai
# OPENAI_API_KEY=... ./sandbox ai
```

Se um provedor corporativo exigir variável de ambiente, crie um mecanismo de injeção de curta duração fora do Git e revise seus riscos. Não monte arquivos de credenciais pessoais por conveniência.

Para o Git, crie a chave SSH dentro do sandbox e cadastre-a como deploy key de um repositório, não na sua conta: o `HOME` do sandbox é compartilhado por todos os projetos, e o que estiver nele fica ao alcance de qualquer agente.

## Personalização segura

- Adicione regras específicas depois da regra ampla e teste a precedência.
- Mantenha em `ask` tudo o que tem efeito fora do sandbox (push, publicação, deploy, envio de mensagens). Ao dar ao agente uma ferramenta nova desse tipo, acrescente a regra.
- Não permita edição silenciosa das próprias políticas sem revisão.
- Mantenha agentes de revisão sem escrita.
- Não configure MCP/plugins de origem desconhecida: eles executam código e ampliam a superfície.
- Atualizações do binário são feitas no Containerfile, não com auto-update dentro do volume.
- Para migrar definições antigas, consulte o guia oficial V1→V2 antes de alterar os arquivos.

Fontes: [instruções](https://opencode.ai/docs/rules), [agentes](https://opencode.ai/docs/agents), [permissões](https://opencode.ai/docs/permissions), [configuração](https://opencode.ai/docs/config) e [CLI](https://opencode.ai/docs/cli).
