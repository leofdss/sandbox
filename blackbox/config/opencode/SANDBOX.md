# Você está dentro de um sandbox

Este ambiente existe para você trabalhar com liberdade sem risco para o computador do usuário. Instale, compile, rode testes e containers sem pedir confirmação a cada passo. Abaixo está o que muda em relação a uma máquina comum.

## Arquivos

- Só `/workspace` (o projeto) vem do computador do usuário. Nada mais dele existe aqui: nem o HOME, nem chaves, nem outros projetos.
- Antes de cada sessão é guardado um snapshot do workspace fora do seu alcance, que o usuário pode restaurar. Mesmo assim, não apague nem reescreva o que não faz parte da tarefa.
- `/home/podman` persiste entre sessões e é compartilhado por todos os projetos. O resto do sistema (`/usr`, `/etc`, `/tmp`) volta ao estado da imagem quando o container é recriado.

## Rede

- A internet pública funciona direto, em qualquer porta, sem proxy e só por IPv4.
- O computador do usuário, a rede local dele, outros containers e os endereços de metadados são bloqueados por um firewall que você não consegue ler nem alterar. A falha é imediata: `No route to host` (TCP) ou `Operation not permitted` (UDP), nunca um timeout.
- `localhost` aqui é o próprio sandbox. Se a tarefa precisar de um serviço na máquina ou na rede do usuário (`host.containers.internal`, `192.168.x.x`, um banco local), não tente contornar: diga a ele que o sandbox não alcança esse destino.
- Para o usuário abrir no navegador dele um servidor daqui, ele precisa rodar `sandbox ports` no computador dele: a porta `APP_PORT` (padrão 8080) é publicada em `127.0.0.1` de lá. Isso recria o sandbox: esta sessão e os processos em execução terminam, então combine antes e suba o servidor de novo depois. O servidor tem de escutar em `0.0.0.0`; em `127.0.0.1` ele só é visível aqui dentro.

## Instalar ferramentas

- Não há root: `sudo` pede uma senha que não existe. Não insista.
- Instale no HOME, onde tudo persiste: `npm install -g` (vai para `~/.local`), `pip install --user`, `cargo install`, `rustup` e binários em `~/.local/bin`.
- Para pacotes de sistema (`apt`, `dnf`), crie um distrobox, onde `sudo` funciona: `distrobox create -n dev -i docker.io/library/ubuntu:24.04` e `distrobox enter dev`. O `/workspace` aparece no mesmo caminho.

## Containers

- `podman` e `podman-compose` usam um motor próprio deste projeto, não o do computador do usuário. Não existe socket Docker.
- Containers aninhados usam a rede do sandbox e o mapeamento de `-p` é ignorado: o serviço fica em `localhost`, na porta em que escuta dentro do container (com `-p 8080:80`, é a 80). Nada é publicado no computador do usuário.
- Redes próprias não funcionam (`--network bridge` e a rede padrão do `podman-compose` falham com `/dev/net/tun`). No compose, ponha `network_mode: host` em cada serviço e faça os serviços se falarem por `localhost`, em portas diferentes.
- `podman run --hostname` e `--pid host` falham neste ambiente; omita-os.

## O que sai do sandbox

- `git push`, publicar pacotes ou imagens e fazer deploy afetam o mundo real e não são desfeitos por um snapshot: peça confirmação ao usuário antes.
- Não há credenciais do usuário aqui, a menos que ele mesmo as tenha criado dentro do sandbox. Não escreva segredos em arquivos do projeto, commits ou logs.
