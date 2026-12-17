# preinstallwin

Script em Bash que prepara um disco USB (ou SATA não essencial) com uma instalação do Windows 10 ou 11, a partir de uma ISO ou de um arquivo `.wim`/`.esd`. Ao final, o disco tem as partições de boot, Windows e recuperação (WinRE), e um arquivo de respostas (`unattend.xml`) que cria uma conta local.

Feito para o Slackware Current.

## O que o script faz

1. Recebe uma ISO do Windows (ou um `.wim`/`.esd`).
2. Lista as edições disponíveis dentro da imagem e pede para escolher uma.
3. Lista os discos USB e SATA que **não** são o disco do sistema em uso.
4. Pede o nome de exibição, o nome da pasta do usuário e a senha (opcional), e depois o idioma/região e o layout de teclado (Enter = Português Brasil + ABNT2).
5. Mostra um resumo e pede confirmação (`Sim`/`Nao`).
6. Apaga o disco escolhido e cria três partições:
   - **EFI** (FAT32, 512 MiB): arquivos de boot.
   - **Windows** (NTFS): o restante do disco.
   - **Recovery** (NTFS, 1024 MiB no fim do disco): WinRE, oculta.
7. Aplica a imagem com `wimlib-imagex`.
8. Copia os arquivos de boot e o `winre.wim` e, em GPT, gera o BCD.
9. Grava o `Windows\Panther\unattend.xml` (conta local, idioma, teclado e fuso horário de Brasília) e um script de pós-instalação (`SetupComplete.cmd`) que tenta registrar o WinRE.

## Requisitos

Comandos que precisam estar no `PATH`:

`lsblk`, `blkid`, `blockdev`, `parted`, `mkfs.ntfs`, `mkfs.vfat`, `7z`, `wiminfo`, `wimlib-imagex`, `iconv`, `hivexregedit` (pacote `hivex`, com bindings Perl)

Opcionais:
- `sgdisk`: define o tipo correto da partição Recovery em GPT. Sem ele, o tipo fica padrão.
- `sfdisk`: define o tipo correto da partição Recovery em msdos.
- `udevadm`: espera o sistema criar as partições.
- `ms-sys`: grava código de boot na MBR no modo msdos. Projeto de terceiros, não faz parte do Slackware.

No Slackware Current, o `wimlib` pode ser instalado pelo SlackBuilds (sbopkg). Verifique também `p7zip` e `ntfs-3g`.

Precisa rodar como **root**.

## Instalação

Escolha uma das duas formas.

### Opção 1: usar uma release (recomendado)

As releases são versões marcadas do script. Veja a lista e as notas de cada uma em [Releases](https://github.com/darkstarfire/preinstallwin/releases).

Baixar só o script da última release:

```bash
curl -LO https://github.com/darkstarfire/preinstallwin/releases/latest/download/install_win.sh
chmod +x install_win.sh
```

Ou baixar o repositório inteiro (script, README e documentação) de uma versão específica:

```bash
curl -L https://github.com/darkstarfire/preinstallwin/archive/refs/tags/v2.2.0.tar.gz | tar xz
cd preinstallwin-2.2.0
```

### Opção 2: clonar o repositório (branch `main`)

O `main` tem as mudanças mais recentes, que podem ainda não ter sido testadas em hardware.

```bash
git clone https://github.com/darkstarfire/preinstallwin.git
cd preinstallwin
```

Para atualizar depois, rode `git pull`. Para fixar uma versão marcada em vez do `main`:

```bash
git clone --branch v2.2.0 https://github.com/darkstarfire/preinstallwin.git
```

## Como usar

```bash
sudo ./install_win.sh /caminho/para/Win10_Pro.iso
```

Opcionalmente, indique o caminho do `.wim` dentro da ISO:

```bash
sudo ./install_win.sh Win10_Pro.iso sources/install.wim
```

Para um `.wim` ou `.esd` direto:

```bash
sudo ./install_win.sh custom.wim
```

O script pede as informações passo a passo. Leia o resumo com atenção antes de digitar `Sim`.

## Riscos

**Este script apaga todos os dados do disco escolhido.** Não há desfazer. Confira o disco de destino no resumo antes de confirmar.

- **Disco errado:** o script tenta excluir da lista o disco do sistema em uso, incluindo casos com LVM, btrfs, swap e RAID. Essa detecção foi testada só em um sistema simples, sem LVM, btrfs ou RAID. Antes de rodar, confirme com `lsblk` qual disco é o seu sistema e não confie só na lista do script.
- **Senha em texto puro:** o `C:\Windows\Panther\unattend.xml` recebe a senha sem criptografia. Confira e apague o arquivo depois do primeiro logon. Se não quiser senha, deixe em branco.
- **Login automático:** o arquivo habilita login automático com essa conta.
- **Senha digitada:** a senha não aparece na tela, mas fica no histórico do shell se for passada por linha de comando. O script não usa isso.
- **Boot:** em GPT/UEFI o script gera o BCD a partir do modelo da própria imagem. Em modo BIOS legado (msdos) o BCD não é criado (rode o `bcdboot`, conforme as instruções finais) e a MBR só recebe código de boot se o `ms-sys` estiver instalado.
- **Recovery:** ao final da OOBE, o `SetupComplete.cmd` localiza a partição Recovery pelo tipo GPT, atribui uma letra temporária, registra o WinRE com `reagentc` e remove a letra. Verifique com `reagentc /info` e o log `C:\Windows\Setup\Scripts\SetupComplete.log`.

## Limitações conhecidas

- Testado em hardware com um SSD em adaptador USB, Windows 10 Enterprise LTSC 2021 e GPT (versão 2.1.0): boot sem `bcdboot`, conta local criada sem loop no OOBE e WinRE habilitado na partição Recovery. O menu de idioma e teclado (2.2.0) e as opções `SkipMachineOOBE`/`SkipUserOOBE` ainda não foram testados em hardware.
- O idioma de interface escolhido precisa estar instalado na imagem; o script confere isso com `wiminfo`.
- O modo msdos (BIOS legado) e o `ms-sys` não foram testados em hardware real.
- O `wimlib` aplica a imagem direto na partição (modo NTFS), preservando permissões e atributos, mas avisa que ignora os atributos estendidos de cerca de 11 mil arquivos. O efeito disso no Windows instalado não foi verificado.
- Windows 11 e contas Microsoft podem se comportar de forma diferente no OOBE. Não verificado.

## Documentação

Os relatórios de diagnóstico e o registro das alterações estão em [`docs/`](docs/).

## Versões antigas

Versões anteriores do script ficam em [`old_scripts/`](old_scripts/). A versão atual é sempre `install_win.sh`, na raiz.

A cada nova versão, a anterior é copiada para lá com o número no nome (`install_win.v<versão>.sh`):

- [`install_win.v1.sh`](old_scripts/install_win.v1.sh): versão original.
- [`install_win.v2.0.2.sh`](old_scripts/install_win.v2.0.2.sh)
- [`install_win.v2.1.0.sh`](old_scripts/install_win.v2.1.0.sh): primeira versão validada em hardware.
