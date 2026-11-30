---
description: Valida scripts, containers e documentação alterada
---

Verifique as mudanças atuais sem fazer commit nem push.

1. Execute `./sandbox validate --static` (sintaxe, firewall e regras de isolamento nos arquivos).
2. Execute `./sandbox config` e confira se os argumentos do Podman são os esperados para a mudança.
3. Se houver alteração de imagem, rede, mounts, permissões ou do script `sandbox`, execute `./sandbox build` e `./sandbox validate` (saúde, isolamento e `sandbox-verify`).
4. Se houver alteração de Wayland, PipeWire, PulseAudio ou GPU, execute `./sandbox gui-verify` somente quando uma sessão gráfica estiver disponível; caso contrário, registre a limitação.
5. Revise `git diff --check` e procure credenciais acidentais.
6. Use o subagente `reviewer`; para mudanças de privilégios, mounts, rede ou supply chain, use também `security-reviewer`.

Não mude arquivos durante uma revisão somente leitura. Informe comandos executados, resultados e verificações que ficaram pendentes.
