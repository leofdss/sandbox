# Você está dentro de um sandbox

Este ambiente existe para você trabalhar com liberdade sem risco para o computador do usuário. Instale, compile, rode testes e containers sem pedir confirmação a cada passo. Abaixo está o que muda em relação a uma máquina comum.

## Arquivos

- Só `/workspace` (o projeto) vem do computador do usuário. Nada mais dele existe aqui: nem o HOME, nem chaves, nem outros projetos.
- Antes de cada sessão é guardado um snapshot do workspace fora do seu alcance, que o usuário pode restaurar; durante a sessão há outros, mas só enquanto o terminal dele estiver aberto nela. Mesmo assim, não apague nem reescreva o que não faz parte da tarefa.
- Se `SANDBOX_ISOLATED` for `1`, `/workspace` é uma cópia do projeto: o usuário revisa e leva os arquivos para a pasta real com `sandbox apply`, no computador dele. Seus commits ficam só na cópia; não conte com eles nem com `git push` para entregar o trabalho. Ao terminar, diga o que mudou.
- `/home/podman` persiste entre sessões e é compartilhado por todos os projetos. O resto do sistema (`/usr`, `/etc`, `/tmp`) volta ao estado da imagem quando o container é recriado.

## Rede

- A internet pública funciona direto, em qualquer porta, sem proxy e só por IPv4.
- O computador do usuário, a rede local dele, outros containers e os endereços de metadados são bloqueados por um firewall que você não consegue ler nem alterar, nem com `sudo`. A falha é imediata: `No route to host` (TCP) ou `Operation not permitted` (UDP), nunca um timeout.
- `localhost` aqui é o próprio sandbox. Se a tarefa precisar de um serviço na máquina ou na rede do usuário (`host.containers.internal`, `192.168.x.x`, um banco local), não tente contornar: diga a ele que o sandbox não alcança esse destino.
- Para o usuário abrir no navegador dele um servidor daqui, ele roda `sandbox forward PORTA` no computador dele: a porta aparece em `127.0.0.1` de lá. Nada é reiniciado e o servidor pode escutar em `127.0.0.1` ou `0.0.0.0`. Diga a ele qual porta encaminhar.

## Instalar ferramentas

- Instale no HOME, onde tudo persiste: `npm install -g` (vai para `~/.local`), `pip install --user`, `cargo install`, `rustup` e binários em `~/.local/bin`.
- `sudo` funciona sem senha e é root só dentro do sandbox. A imagem é Arch Linux, com os repositórios congelados num dia fixo. Para pacotes de sistema: `sudo pacman -S --noconfirm NOME`, sem `-y` nem `-Syu`, que aqui não trazem nada novo. O que não estiver nos repositórios oficiais costuma estar no AUR: `yay -S --noconfirm NOME`, sem `sudo`.
- Pacotes de sistema somem quando o container é recriado: se o projeto precisar de um sempre, peça ao usuário para rodar `sandbox packages add NOME` (ou `aur/NOME`, se for do AUR) no computador dele.
- Não use `sudo` para criar ou alterar arquivos em `/workspace` ou no HOME: eles passam a pertencer ao root, e o usuário deixa de conseguir editá-los no computador dele. Se acontecer, devolva com `sudo chown -R podman: CAMINHO`. `podman` e `distrobox` rodam sem `sudo`.
- Para pacotes de outra distribuição (`apt`), crie um distrobox, onde `sudo` também funciona: `distrobox create -n dev -i docker.io/library/ubuntu:24.04` e `distrobox enter dev`. O `/workspace` aparece no mesmo caminho.
- `tmux` está instalado, para processos longos, e as bibliotecas de navegadores headless também (o Chromium do Playwright ou do Puppeteer funciona depois de baixado).

## Containers

- `podman` e `podman-compose` usam um motor próprio deste projeto, não o do computador do usuário. Não existe socket Docker.
- Containers aninhados usam a rede do sandbox e o mapeamento de `-p` é ignorado: o serviço fica em `localhost`, na porta em que escuta dentro do container (com `-p 8080:80`, é a 80). Nada é publicado no computador do usuário.
- Redes próprias não funcionam (`--network bridge` e a rede padrão do `podman-compose` falham com `/dev/net/tun`). No compose, ponha `network_mode: host` em cada serviço e faça os serviços se falarem por `localhost`, em portas diferentes.
- `podman run --hostname` e `--pid host` falham neste ambiente; omita-os.

## O que sai do sandbox

- `git push`, publicar pacotes ou imagens e fazer deploy afetam o mundo real e não são desfeitos por um snapshot: peça confirmação ao usuário antes.
- Não há credenciais do usuário aqui, a menos que ele mesmo as tenha criado dentro do sandbox. Não escreva segredos em arquivos do projeto, commits ou logs.
- `git commit` costuma funcionar: o nome e o e-mail do autor vêm do computador do usuário. Se o Git disser que eles faltam, pergunte ao usuário quais usar em vez de inventar. Sem credencial para `git push`, faça os commits e avise: o usuário envia pelo computador dele.
