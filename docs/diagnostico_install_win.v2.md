# Registro de alterações — `install_win.sh` (v2)

- **Versão do registro:** v2 (complementa `diagnostico_install_win.v1.md`, que permanece inalterado)
- **Data:** 2026-12-16
- **Script base:** `install_win.v1.sh` (SHA-256 `815e281d197d40189a10f9294d646b05f7ee96ce2212d92d57866394395f1bb0`)
- **Script resultante:** `install_win.v2.sh` (versão 2.0.0)
- **Status de verificação:** apenas `bash -n` (sintaxe). Sem `shellcheck` e **sem execução**. Todo comportamento novo depende de teste em VM.

---

## Alterações aplicadas na v2

| Ref. no diagnóstico | Trecho da v2 | Alteração |
|---|---|---|
| C1 | Detecção do disco do sistema | `lsblk -s` sobe a cadeia até o disco físico. Remove sufixo `[/subvol]` do btrfs. Inclui `/usr`, `/opt`, `/srv` e swap. Aborta se nenhum disco for identificado. Fallback por sufixo de partição mantido. |
| M5 | `cleanup` | `rm -rf` só roda se nenhum ponto de montagem continuar ativo. Aviso quando algo permanece montado. |
| B4 | `trap` | INT e TERM encerram via `exit 130`, acionando a limpeza pelo EXIT. |
| B5 | Início | Checagem de root (`EUID`). |
| M1 | Senha | `read -rsp`, sem eco no terminal. |
| B1 | Nome da conta | Validação: até 20 caracteres e sem `" / \ [ ] : ; \| = , + * ? < >`. Limite a confirmar na documentação oficial. |
| M6 | Fronteira Windows/Recovery | Recovery começa em `-1024MiB`: 1024 MiB exatos, 1 MiB livre entre as partições. |
| M8 | Nós de partição | `udevadm settle` (com `sleep 1` como fallback). Espera até ~10 s pelos nós e aborta se não aparecerem. |
| M2 | MBR no modo msdos | Ver seção abaixo. |
| M3 | `SetupComplete.cmd` | Log em `C:\Windows\Setup\Scripts\SetupComplete.log`. Aviso explícito quando `winre.wim` não é encontrado. `reagentc /info` registrado no log. |
| M9 | Finais de linha | `SetupComplete.cmd` gravado com CRLF. Motivo: padrão do Windows para `.cmd`; efeito real não verificado. |
| M3 | Mensagens finais | Removidas promessas de registro automático do WinRE. Orientação para verificar com `reagentc /info` e o log. |
| — | Mensagens finais | Aviso para apagar `autounattend.xml` após o primeiro logon, por conter a senha em texto puro (C2). |

### Decisão sobre M2 (MBR no modo msdos)

- O script só grava código de boot na MBR se o `ms-sys` estiver instalado, e apenas no modo `msdos`: `ms-sys -7 "$TARGET_DEV"`, executado após o particionamento.
- Se o `ms-sys` falhar, o script aborta.
- Sem `ms-sys`, o resumo final avisa que a MBR não recebeu código de boot.

**Limites verificados e não verificados:**
- **Confirmado:** a opção `-7` (`--mbr7`) existe no ms-sys para MBR de Windows 7. Fontes: [ms-sys (SourceForge)](https://ms-sys.sourceforge.net/), [man page ms-sys (die.net)](https://linux.die.net/man/1/ms-sys), [repositório pbatard/ms-sys](https://github.com/pbatard/ms-sys).
- **Não confirmado:** opções `-8` e `-10` (não usadas); se o ms-sys preserva a tabela de partições; se o `bootmgr` funciona com o FAT32 ativo deste layout.
- O ms-sys é projeto de terceiros, não ferramenta da Microsoft. Não é padrão do Slackware.

---

## Itens pendentes (não alterados na v2)

- **C2** (senha em texto puro em `autounattend.xml`): mantido por exigência do formato usado pelo autologon. Mitigado apenas por aviso.
- **M4** (local do `autounattend.xml`): não verificado. Exige documentação oficial de respostas do Windows Setup e teste em VM.
- **M7** (driver NTFS para escrita): não verificado. Qual driver está ativo no sistema-alvo.
- **M10** (parsing do `wiminfo`): depende do formato de saída, não verificado.
- **B2, B3, B6, B7**: baixa prioridade, sem alteração.
- **BCD**: o script continua sem criar o BCD. Depende de `bcdboot`, que segue como instrução manual no final.

---

## Anexo — Ajustes v2.0.1 (erros reproduzidos na execução real)

Ambiente: Slackware Current, Bash 5.3. Os erros abaixo foram observados no terminal e corrigidos na v2.0.1.

| # | Erro observado | Causa | Correção aplicada na v2.0.1 |
|---|---|---|---|
| 1 | `parted: opção inválida` (`-1`, `0`, `2`, `5`, `M`, `i`, `B`) no passo `[2/7]` | Coordenadas negativas (`-1025MiB`, `-1024MiB`) interpretadas como opções pelo `parted` | `--` antes de `mkpart` nas quatro chamadas com coordenadas negativas (GPT e msdos) |
| 2 | `grep: [, [^, [:, [. ou [= sem correspondente` ao validar `LOCAL_USER` | `[:` dentro da classe de caracteres é lido como início de classe POSIX | Validação por comparação literal (`*"$ch"*`) em lista de caracteres proibidos; mesma regra (até 20 caracteres, sem caracteres proibidos) |
| 3a | `/dev/sr0` (drive óptico) listado como SATA elegível | Filtro sem `TYPE`; `awk` por posição | Filtro `TYPE=="disk"` e `TRAN` em `usb`/`sata` |
| 3b | `MODEL` contendo `TRAN` e `SIZE` duplicados | `cut -d' ' -f4-` sobre colunas alinhadas com espaços múltiplos | `lsblk -dnP` (pares `CHAVE="valor"`) com extração por chave, sem depender de alinhamento |
| 4 | Registro de versão | — | Cabeçalho atualizado para `2.0.1`; este anexo criado; v1 e `install_win.sh` não alterados |

### Trechos alterados em `install_win.v2.sh`

- **L8**: cabeçalho de versão (`2.0.1`).
- **L207-239**: bloco de candidatos a disco. Inclui a nova função auxiliar `get_field` (L210-213), os filtros `TYPE`/`TRAN` (L224-225) e a chamada `lsblk -dnP` (L239).
- **L299-310**: validação de `LOCAL_USER` (bloco `bad_char`, substituindo o `grep -q`).
- **L358, L360** (ramo GPT) e **L369, L371** (ramo msdos): `parted -s "$TARGET_DEV" -- mkpart ...` nas chamadas com coordenadas negativas.

Nenhuma outra linha foi alterada. Estrutura, travas de segurança, mensagens e fluxo foram preservados.

### Limites da verificação

- `bash -n install_win.v2.sh`: sintaxe OK.
- `lsblk -dnP` e a lógica de filtro e validação foram testados em isolamento, com saída real de `lsblk` (somente leitura) e casos de nome de conta.
- **Teste do `parted` (GNU parted 3.8, `/usr/sbin/parted`, em arquivo de imagem sparse de 4 GiB):**
  - Sem `--`: reproduz o mesmo erro `opção inválida` do terminal real.
  - Com `-s DEV -- mkpart ...`: todas as chamadas retornam `rc=0`, nos modos GPT e msdos.
  - GPT: Windows 1 MiB–3071 MiB, Recovery 3072 MiB–fim. **Recovery ficou com 1023 MiB, não 1024 MiB**, porque o GPT reserva o cabeçalho de backup no fim do disco. A mensagem de resumo que diz "1024 MiB" fica 1 MiB acima do real em GPT. Não alterado: não afeta o WinRE, mas o texto do resumo está impreciso.
  - msdos: Recovery com 1024 MiB exatos.
  - Teste limitado a arquivo de imagem; `mkfs`, `mount`, `ms-sys` e o disco real não foram testados.
- O `grep` original foi reproduzido só como erro de classe de caracteres. A ausência de `[:` no novo código não foi comparada com o `grep` do Slackware.

## Anexo — Execução real e ajuste v2.0.2

**Execução (Slackware Current, Bash 5.3, ISO Windows 10 Enterprise LTSC 2021, destino `/dev/sdc` USB, GPT, sem senha):** o script concluiu com "PROCESSO CONCLUÍDO COM SUCESSO". Os passos `[1/7]` a `[7/7]` rodaram. O correto ajuste de `parted` (`--`) foi confirmado no terminal real.

**Verificações feitas depois da execução (somente leitura):**
- Raiz do sistema em `/dev/sdb2`. `sdb` foi excluído da lista de candidatos. `sda` aparece como candidato porque não hospeda o sistema. Comportamento de C1 consistente com o esperado neste host.
- Drivers NTFS disponíveis no kernel: `ntfs` e `ntfs3`. Não é possível saber qual deles o `mount` usou sem o disco montado.

**Aviso observado no log:** `Atenção: A partição resultante não está propriamente alinhada: 466764976s % 2048s != 0s`.
- Causa: a partição Recovery começava em `total − 1024 MiB`, e o total de setores do disco não é múltiplo de 2048. O valor 466764976 confere com esse cálculo.
- Reproduzido em imagem de teste: início relativo `6292233s` (desalinhado) e início absoluto `6291456s` (alinhado, sem aviso).

**Ajuste na v2.0.2:**
- Acrescentado `blockdev` à lista de dependências (L38).
- Calculados `TOTAL_MIB` e `REC_START_MIB` logo após `mklabel` (L355-358).
- Partição Recovery com início `"${REC_START_MIB}MiB"` nos dois ramos (L364 GPT, L375 msdos).
- Cabeçalho atualizado para `2.0.2`.

**Avisos do wimlib observados (não tratados, impacto não verificado):**
- `Ignoring FILE_ATTRIBUTE_*`, `Ignoring Windows NT security descriptors of 88855 files`, `Ignoring extended attributes of 11061 files`, `Ignoring DOS names of 59716 files`.
- O wimlib indica `--unix-data` para extração de dados Unix. Não há evidência nesta sessão sobre o efeito desses atributos e ACLs no boot ou no OOBE do Windows. Precisa de teste em VM.

**Resumo final do script:** a Recovery é anunciada como "1024 MiB". Em GPT, o tamanho real é ~1023 MiB, pelo cabeçalho de backup do GPT. Não alterado.

**Pendências dos testes:**
- Boot no hardware-alvo ainda não testado.
- `bcdboot` ainda é necessário, conforme a mensagem final.
- Modo msdos e `ms-sys` não foram testados nesta execução.

## Próximos passos recomendados

1. Rodar `bash -n` e `shellcheck` na v2 (este último ainda não instalado).
2. Testar a v2 em VM com disco virtual, nos modos UEFI e BIOS, em LVM e em btrfs.
3. Confirmar em VM: a tabela de partições após o `ms-sys -7`, o boot BIOS com o FAT32 ativo, `reagentc /info` e o log do `SetupComplete`.
4. Consultar a documentação oficial de `reagentc`, `bcdboot`, locais de busca de respostas do Windows Setup e `AutoLogon/LogonCount`.
