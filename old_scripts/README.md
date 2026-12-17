# old_scripts

Esta pasta guarda versões antigas do `install_win.sh`, apenas como um **histórico rápido** dos scripts.

- Elas **não são mantidas** e não recebem correções.
- Para usar o script, pegue a versão atual: [`install_win.sh`](../install_win.sh), na raiz, ou uma [release](https://github.com/darkstarfire/preinstallwin/releases).
- Cada arquivo se chama `install_win.v<versão>.sh`, com o número da versão no nome.

| Arquivo | Versão | O que fazia |
|---|---|---|
| [`install_win.v1.sh`](install_win.v1.sh) | Original | Particionava, aplicava a imagem e gravava `autounattend.xml` e `SetupComplete.cmd`. |
| [`install_win.v2.0.2.sh`](install_win.v2.0.2.sh) | 2.0.2 | Correções do diagnóstico: detecção do disco do sistema, senha sem eco, partições alinhadas e log do `SetupComplete.cmd`. |
| [`install_win.v2.1.0.sh`](install_win.v2.1.0.sh) | 2.1.0 | Primeira validada em hardware: gera o BCD, grava `unattend.xml` em `Panther`, registra o WinRE por PowerShell e aplica a imagem em modo NTFS. |
