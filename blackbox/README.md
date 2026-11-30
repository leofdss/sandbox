# blackbox/

Esta pasta contém o **ambiente** do Blackbox AI Sandbox: imagem, scripts e documentação técnica. Ela nunca é montada num container.

O guia completo (visão geral, instalação, comandos, projetos, snapshots, rede de saída, shell, distrobox, GUI e persistência) está no [README principal](../README.md). Nesta pasta, use `./sandbox <comando>`, equivalente a `./sandbox.sh <comando>` na raiz.

| Para | Leia |
|---|---|
| Usar o ambiente | [README principal](../README.md) |
| Alterar o ambiente (agentes e pessoas) | [AGENTS.md](AGENTS.md) |
| Entender as decisões | [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) |
| Modelo de ameaças, política de rede e limites | [docs/SECURITY.md](docs/SECURITY.md) |
| Wayland, PipeWire, WSLg e servidores | [docs/GUI.md](docs/GUI.md) |
| OpenCode, permissões e agentes | [docs/OPENCODE.md](docs/OPENCODE.md) |
| Fontes pesquisadas | [docs/SOURCES.md](docs/SOURCES.md) |
| Contrato de saúde e isolamento | [scripts/validate.sh](scripts/validate.sh) |
| Firewall de saída | [scripts/netfilter.sh](scripts/netfilter.sh) |
| O que o agente lê dentro do sandbox | [config/opencode/SANDBOX.md](config/opencode/SANDBOX.md) |
