# Diagnóstico técnico — `install_win.sh` (versão original)

- **Versão do diagnóstico:** v1
- **Data:** 2026-12-16
- **Alvo analisado:** `install_win.v1.sh` (cópia idêntica de `install_win.sh`, SHA-256 `815e281d197d40189a10f9294d646b05f7ee96ce2212d92d57866394395f1bb0`)
- **Ambiente-alvo declarado no script:** Slackware Current (`wimlib-imagex`, `7z`, `parted`, `mkfs.ntfs`, `mkfs.vfat`, `lsblk`, `blkid`, `iconv`)
- **Método:** análise estática de leitura. O script não foi executado. Nenhuma especificação externa foi consultada nesta sessão.

> **Limite declarado:** itens marcados como **não verificado** dependem de teste prático em VM/hardware ou de documentação oficial (Microsoft, wimlib, util-linux) que não foi consultada aqui. Não devem ser tratados como fatos.

---

## Pontos positivos (preservar)

| Trecho | Observação |
|---|---|
| L2 `set -euo pipefail` | Cabeçalho de segurança adequado. |
| L30-40 | Verificação de dependências antes de qualquer ação. |
| L57 `trap cleanup EXIT` | Limpeza registrada logo após a criação do `WORKDIR`. |
| L103-124 | Parsing de `wiminfo` com `mapfile` e checagem de lista vazia. |
| L132, L198, L214 | Validação de entradas numéricas e de tabela de partição. |
| L266-274 | Confirmação explícita antes de apagar o disco. |
| L263 | Resumo mostra só "definida" / "sem senha", sem expor a senha. |
| L367 `<<'EOF'` | Heredoc sem expansão para o `SetupComplete.cmd`. |
| L380-386 | `xml_escape` aplicado a todos os valores inseridos no XML; `&` tratado primeiro. |
| L388 | Heredoc com expansão intencional, somente de variáveis já escapadas. |
| L294 | GUID de tipo WinRE `DE94BBA4-06D1-4D40-A16A-BFD50179D6AC` correto. |
| L302 | `sfdisk --part-type <dev> 3 27` (tipo MBR 0x27, WinRE) com sintaxe correta. |
| L308-316 | Sufixo `p` para `nvme`, `mmcblk` e `loop`. |
| L185 | Candidatos limitados a `usb` e `sata`; NVMe, virtio e md ficam fora da lista. |
| L346 | `bootmgfw.efi` copiado como `EFI/Boot/bootx64.efi`, o fallback UEFI padrão. |
| L331, L372 | Caminho `System32\Recovery\winre.wim` e sintaxe de `reagentc /setreimage /path ... /target ...` coerentes. |
| L392-426 | Estrutura do `oobeSystem` com `LocalAccounts` e `AutoLogon` bem posicionada; `publicKeyToken` e `processorArchitecture` corretos. |
| L465-468 | Ressalva sobre `bcdboot` com aviso de que as letras W: e S: podem diferir. |

---

## Problemas e riscos

### Crítico

**C1 — Proteção contra sobrescrita tem pontos cegos (L139-152, reutilizada em L206).**
- `lsblk -no PKNAME` retorna apenas o pai imediato. Em LVM, o pai de um LV é a partição do PV (ex.: `sda2`), e não o disco (`sda`). Resultado: `/dev/sda2` é protegido, `/dev/sda` não.
- `head -n1` (L144) pega só o primeiro pai. Em RAID1 ou multipath, o disco do sistema pode não ser o primeiro.
- Com btrfs, `findmnt -o SOURCE` costuma incluir o subvolume entre colchetes (ex.: `/dev/sda2[/@]`). O `sed` de L148 (`p?[0-9]+$`) não casa com o colchete final e nenhum disco é protegido. **Não verificado** nesta sessão; confirmar com `findmnt -n -o SOURCE /` no sistema-alvo.
- A lista de mountpoints (L141) não cobre `/usr`, `/opt`, `/srv` nem área de swap.
- A "dupla trava" (L206) executa a mesma função `is_protected_disk`. Não é uma verificação independente.
- Se nenhum disco for identificado, o script continua sem aviso.
- *Atenuante:* o filtro de L185 impede oferecer NVMe e virtio. O risco fica restrito a discos SATA ou USB que hospedem o sistema via LVM, btrfs, LUKS ou RAID.

**C2 — Senha em texto puro em disco, com autologon (L245, L409-411, L421-423, L438).**
- `<PlainText>true</PlainText>` grava a senha sem criptografia em `C:\Windows\Panther\autounattend.xml` e em `C:\autounattend.xml` (L438).
- `AutoLogon` está habilitado (L424), então a senha também alimenta o login automático.
- O bloco `AutoLogon` não define `LogonCount`. O comportamento de repetição do autologon sem esse campo **não verificado** contra a documentação.

### Médio

**M1 — Senha visível ao digitar (L245).** `read -rp` sem `-s` exibe a senha no terminal.

**M2 — Caminho Legacy/BIOS (`msdos`, L297-303) não grava código de boot na MBR.** Nenhuma linha do script grava código de boot na MBR. `parted mklabel` cria a tabela, mas não instala bootloader. Os arquivos PCAT são copiados (L351-357), mas o BCD não é criado pelo script. A mensagem final (L459) diz "Copiados", o que pode dar a impressão de que o disco inicializa em BIOS. A ressalva do `bcdboot` (L465) cobre só o BCD.

**M3 — Falhas silenciosas no pós-instalação (L367-378, L456, L463-464).**
- O loop procura `winre.wim` somente em D:-Z:. Nada atribui letra à partição Recovery, que pode ficar sem letra. Nesse caso o `goto :done` nunca é atingido.
- Todos os comandos `reagentc` têm `>nul 2>&1`. Erros não aparecem em lugar nenhum.
- As mensagens L456 ("registro auto no 1o boot") e L463-464 ("ativara a particao de Recovery") afirmam um resultado que o código não garante.

**M4 — Local do `autounattend.xml` (L388, L438). Não verificado.** O nome `autounattend.xml` em `Windows\Panther` e na raiz de `C:` pode não corresponder aos caminhos de busca de respostas do Windows Setup/OOBE no primeiro boot. Precisa de teste em VM e da documentação oficial de respostas. **Não alterado** nesta versão, por falta de evidência suficiente.

**M5 — Limpeza pode apagar conteúdo montado (L49-56).** `rm -rf "$WORKDIR"` executa mesmo quando `umount` falha (`|| true`). Se `$MOUNT_WIN` (partição NTFS do alvo) continuar montado, o `rm -rf` percorre o conteúdo do disco de destino.

**M6 — Fronteira entre partições 2 e 3 (L289-290).**
- `513MiB -1025MiB` e `-1025MiB 100%` compartilham o mesmo ponto. O resultado depende do arredondamento do parted. Com `set -e` ativo, uma falha aborta, mas o disco já foi repartido.
- O tamanho real da Recovery é ~1025 MiB, enquanto o resumo informa 1024 MiB (L260, L455).

**M7 — Escrita NTFS sem driver definido (L322-324). Não verificado.** `mount` (L323) não força `ntfs3` nem `ntfs-3g`. Se o kernel expuser o driver NTFS apenas leitura, `wimlib-imagex apply` falha. Qual driver está ativo no sistema-alvo não foi verificado.

**M8 — Espera pelos nós de partição frágil (L305-306).** `partprobe ... || true` seguido de `sleep 1` não garante que `/dev/sdX1` (ou `nvme0n1p1`) exista. A falha aparece depois, como erro de `mkfs`.

**M9 — `SetupComplete.cmd` gravado com finais de linha LF (L367-378). Não verificado.** O `cmd.exe` é conhecido por se comportar de forma inconsistente com `goto` e labels em arquivos LF. Testar antes de concluir que há falha.

**M10 — Parsing de `wiminfo` depende do formato de saída (L104-118). Não verificado.** A imagem só entra na lista se houver linha `Description:`. Se o campo for omitido, a imagem desaparece sem aviso.

### Baixo

**B1 — Nome de conta sem validação (L241-243).** Caracteres como `\`, `/`, `"`, `:` podem gerar conta inválida. Restrições oficiais de nomes de conta a confirmar na documentação.

**B2 — `SetupComplete.cmd` executado duas vezes.** Uma pelo próprio Windows e outra via `FirstLogonCommands` (L431). Redundante, mas sem dano aparente.

**B3 — Erros de cópia de boot ocultados (L344, L352, L360).** `2>/dev/null || true` esconde falhas parciais. A mensagem final depende só de `bootmgfw.efi` e `bootmgr` existirem.

**B4 — Sinais não tratados.** O `trap` cobre apenas `EXIT` (L57). Comportamento de Ctrl+C durante `wimlib apply` **não verificado**.

**B5 — Sem checagem de root no início.** `mount` (L68) e `parted` falham depois, sem mensagem clara.

**B6 — Código NVMe inalcançável na seleção.** L185 nunca oferece NVMe, então o tratamento de `nvme` em L308 só é atingido por caminhos não previstos.

**B7 — `sed` de L148 gera nomes inúteis para `/dev/mapper/...`.** Não causa dano, pois o resultado simplesmente não casa com nenhum disco.

---

## Veredito geral (v1)

O fluxo está coerente e as boas práticas de quoting, heredoc e tratamento de erro estão presentes. Sintaxes de GUID, tipo MBR, `reagentc` e `bcdboot` estão corretas.

Antes de uso real, os riscos prioritários são:

1. **C1:** a proteção do disco do sistema não cobre LVM, btrfs, LUKS e RAID. É o risco mais grave, porque o resultado pode ser apagar o sistema hospedeiro.
2. **C2:** senha em texto puro em dois arquivos no disco, com autologon.
3. **M2:** o caminho Legacy não é inicializável apenas com o que o script faz.
4. **M3:** o registro do WinRE falha sem registro e o resumo afirma sucesso.

Validações recomendadas antes de qualquer alteração de comportamento:
- `findmnt -n -o SOURCE` e `lsblk -s` em sistemas com LVM e com btrfs, para confirmar C1.
- Teste completo em VM com disco virtual USB/SATA, nos modos UEFI e BIOS, observando o primeiro boot, o `autounattend.xml` e o `reagentc /info`.
- Consulta à documentação oficial de `reagentc`, `bcdboot`, `bootsect`, locais de busca de respostas do Windows Setup, `AutoLogon/LogonCount` e restrições de nomes de conta.
