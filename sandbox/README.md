# Espaço de trabalho do usuário

Esta pasta é um lugar sugerido para **seus projetos**. Não coloque aqui arquivos da infraestrutura do Blackbox.

- **Cada subpasta é um projeto**, com o seu próprio sandbox: o agente que trabalha em um não enxerga os outros.
- **Dentro do container**, a pasta do projeto aparece como `/workspace`.
- **Ambiente e ferramentas** ficam em `blackbox/`, na raiz do repositório, e nunca são montados no container.

## Baixar um projeto

A partir da raiz do repositório:

```bash
git -C sandbox clone <URL-DO-PROJETO>
./sandbox.sh ai
```

Com um único projeto aqui, ele é usado automaticamente. Com mais de um, entre na pasta do projeto ou indique qual:

```bash
./sandbox.sh -w sandbox/meu-app ai
```

Os projetos também podem ficar fora deste repositório: o `sandbox` usa o projeto Git da pasta de onde é chamado, ou a pasta indicada com `-w`. Veja "Projetos e workspace" no [README principal](../README.md#projetos-e-workspace).

## Desfazer um estrago

Antes de cada sessão, e a cada poucos minutos durante ela, é guardada uma cópia do projeto, fora do alcance do agente:

```bash
./sandbox.sh snapshots    # lista as cópias
./sandbox.sh diff         # o que mudou desde a última
./sandbox.sh restore      # volta para a última (ou só alguns caminhos: restore -- arquivo)
```

Para o agente nem tocar na pasta e você decidir o que volta, use o modo isolado (`./sandbox.sh isolate`, depois `apply`). Veja "Modo isolado" no [README principal](../README.md#modo-isolado).

Evite guardar senhas, chaves privadas, tokens e outros segredos nos projetos. As credenciais do OpenCode ficam em volumes separados, fora desta pasta.
