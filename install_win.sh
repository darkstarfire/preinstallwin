#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# install_win.sh - Prepara disco USB/SATA com imagem Windows + unattend.xml
#                  + estrutura base de boot (UEFI/Legacy) + Particao Recovery
# Ambiente alvo: Slackware Current (usa wimlib-imagex, 7z, parted, mkfs.ntfs)
# Versao: 2.2.0 (base: install_win.v1.sh | diagnostico: diagnostico_install_win.v1.md | ajustes: diagnostico_install_win.v2.md)
# ==============================================================================

usage() {
    cat <<EOF
Uso:
  $0 <arquivo.iso|arquivo.wim|arquivo.esd> [caminho_ou_nome_do_wim_ou_esd]

Exemplos:
  $0 Win11_24H2.iso
  $0 Win10_Pro.iso sources/install.wim
  $0 custom.wim
EOF
    exit 1
}

[[ $# -lt 1 ]] && usage

INPUT_FILE="$1"
WIM_HINT="${2:-}"

[[ ! -f "$INPUT_FILE" ]] && { echo "Erro: arquivo '$INPUT_FILE' nao encontrado."; exit 1; }

if [[ $EUID -ne 0 ]]; then
    echo "Erro: execute como root (mount, parted e mkfs exigem privilegios)."
    exit 1
fi

# 1. Verifica dependencias
MISSING=()
for cmd in lsblk blkid blockdev parted mkfs.ntfs mkfs.vfat 7z wiminfo wimlib-imagex iconv hivexregedit; do
    command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
    echo "Ferramentas ausentes no PATH: ${MISSING[*]}"
    echo "Dica no Slackware Current: instale 'wimlib' via sbopkg e 'hivex' com bindings Perl (hivexregedit); verifique p7zip / ntfs-3g."
    exit 1
fi

WORKDIR="$(mktemp -d /tmp/win_install.XXXXXX)"
MOUNT_ISO="$WORKDIR/iso"
MOUNT_WIN="$WORKDIR/win"
MOUNT_ESP="$WORKDIR/esp"
MOUNT_REC="$WORKDIR/rec"
mkdir -p "$MOUNT_ISO" "$MOUNT_WIN" "$MOUNT_ESP" "$MOUNT_REC"

cleanup() {
    set +e
    umount "$MOUNT_REC" 2>/dev/null || true
    umount "$MOUNT_ESP" 2>/dev/null || true
    umount "$MOUNT_WIN" 2>/dev/null || true
    umount "$MOUNT_ISO" 2>/dev/null || true

    # So remove o diretorio de trabalho se nenhum ponto de montagem continuar ativo.
    # Evita que o rm -rf percorra o conteudo de uma particao ainda montada.
    local still_mounted=0 m
    for m in "$MOUNT_REC" "$MOUNT_ESP" "$MOUNT_WIN" "$MOUNT_ISO"; do
        if mountpoint -q "$m" 2>/dev/null; then
            still_mounted=1
            echo "Aviso: '$m' continua montado; diretorio de trabalho mantido para inspecao." >&2
        fi
    done
    if [[ $still_mounted -eq 0 ]]; then
        rm -rf "$WORKDIR"
    fi
}
trap cleanup EXIT
# Sinais de interrupcao encerram o script pelo caminho normal, acionando o cleanup via EXIT.
trap 'exit 130' INT TERM

# 2. Localiza ou extrai o arquivo WIM / ESD
WIM_PATH=""
EXT_LOWER="${INPUT_FILE##*.}"
EXT_LOWER="${EXT_LOWER,,}"

if [[ "$EXT_LOWER" == "wim" || "$EXT_LOWER" == "esd" ]]; then
    WIM_PATH="$INPUT_FILE"
elif [[ "$EXT_LOWER" == "iso" ]]; then
    echo "Montando ISO..."
    mount -o loop,ro "$INPUT_FILE" "$MOUNT_ISO"

    if [[ -n "$WIM_HINT" ]]; then
        if [[ -f "$WIM_HINT" ]]; then
            WIM_PATH="$WIM_HINT"
        elif [[ -f "$MOUNT_ISO/$WIM_HINT" ]]; then
            WIM_PATH="$MOUNT_ISO/$WIM_HINT"
        elif [[ -f "$MOUNT_ISO/sources/$WIM_HINT" ]]; then
            WIM_PATH="$MOUNT_ISO/sources/$WIM_HINT"
        else
            echo "Extraindo '$WIM_HINT' da ISO via 7z..."
            7z e -y "$INPUT_FILE" "$WIM_HINT" -o"$WORKDIR/extracted" >/dev/null
            WIM_PATH="$(find "$WORKDIR/extracted" -type f \( -iname "*.wim" -o -iname "*.esd" \) | head -n1 || true)"
        fi
    else
        for candidate in "$MOUNT_ISO/sources/install.wim" "$MOUNT_ISO/sources/install.esd"; do
            if [[ -f "$candidate" ]]; then
                WIM_PATH="$candidate"
                break
            fi
        done
    fi

    [[ -z "$WIM_PATH" || ! -f "$WIM_PATH" ]] && {
        echo "Erro: nao foi possivel localizar arquivo .wim ou .esd na ISO."
        exit 1
    }
else
    echo "Erro: extensao '$EXT_LOWER' nao suportada. Use .iso, .wim ou .esd."
    exit 1
fi

# 3. Lista imagens dentro do WIM/ESD em formato amigavel
echo ""
echo "=== Imagens encontradas em: $(basename "$WIM_PATH") ==="
mapfile -t IMG_LINES < <(
    wiminfo "$WIM_PATH" | awk '
        /^Index:/ { idx=$2 }
        /^Name:/  {
            sub(/^Name:[[:space:]]*/, "", $0)
            name=$0
        }
        /^Description:/ {
            sub(/^Description:[[:space:]]*/, "", $0)
            desc=$0
            if (idx != "" && name != "") {
                printf "%s|%s|%s\n", idx, name, desc
                idx=""; name=""; desc=""
            }
        }
    '
)

if [[ ${#IMG_LINES[@]} -eq 0 ]]; then
    echo "Erro: nao foi possivel ler os indices/nomes de imagens de '$WIM_PATH'."
    exit 1
fi

for i in "${!IMG_LINES[@]}"; do
    IFS='|' read -r idx name desc <<< "${IMG_LINES[$i]}"
    printf "  [%d] Indice %s -> %s (%s)\n" "$((i+1))" "$idx" "$name" "$desc"
done

read -rp "Escolha o numero da imagem [1-${#IMG_LINES[@]}]: " IMG_CHOICE
if ! [[ "$IMG_CHOICE" =~ ^[0-9]+$ ]] || [[ "$IMG_CHOICE" -lt 1 || "$IMG_CHOICE" -gt ${#IMG_LINES[@]} ]]; then
    echo "Escolha invalida."
    exit 1
fi

IFS='|' read -r SELECTED_INDEX SELECTED_NAME SELECTED_DESC <<< "${IMG_LINES[$((IMG_CHOICE-1))]}"

# 4. Protecao: descobre o(s) disco(s) onde o sistema atual esta montado
PROTECTED_DISKS=()

# Resolve o(s) disco(s) fisico(s) de um dispositivo, subindo por toda a cadeia
# (particao -> LVM/LUKS/RAID -> disco). Usa lsblk -s (lista ancestrais).
resolve_physical_disks() {
    local src="$1" line
    [[ "$src" =~ ^/dev/ ]] || return 0
    while IFS= read -r line; do
        [[ -n "$line" ]] && PROTECTED_DISKS+=("/dev/$line")
    done < <(lsblk -nrso NAME,TYPE "$src" 2>/dev/null | awk '$2=="disk"{print $1}')
}

for mp in / /boot /boot/efi /home /var /tmp /usr /opt /srv; do
    src="$(findmnt -n -o SOURCE --target "$mp" 2>/dev/null || true)"
    # Remove o sufixo de subvolume btrfs, ex.: /dev/sda2[/@] -> /dev/sda2
    src="${src%%\[*}"
    [[ -z "$src" ]] && continue
    before=${#PROTECTED_DISKS[@]}
    resolve_physical_disks "$src"
    if [[ ${#PROTECTED_DISKS[@]} -eq $before && "$src" =~ ^/dev/ ]]; then
        # Fallback: lsblk nao retornou disco pai; usa o sufixo de particao.
        PROTECTED_DISKS+=("$(echo "$src" | sed -E 's/p?[0-9]+$//')")
    fi
done

# Area de swap tambem pode estar no disco do sistema.
while IFS= read -r sw; do
    [[ "$sw" =~ ^/dev/ ]] && resolve_physical_disks "$sw"
done < <(swapon --noheadings --show=NAME 2>/dev/null || true)

# Sem identificacao do disco do sistema, nao ha como garantir a protecao.
if [[ ${#PROTECTED_DISKS[@]} -eq 0 ]]; then
    echo "Erro: nao foi possivel identificar o disco do sistema atual. Abortando por seguranca."
    exit 1
fi

is_protected_disk() {
    local dev="$1"
    for p in "${PROTECTED_DISKS[@]}"; do
        [[ "$dev" == "$p" ]] && return 0
    done
    return 1
}

# 5. Lista discos com enfase em USB, permitindo SATA nao protegido
echo ""
echo "=== Dispositivos de bloco disponiveis (discos do sistema bloqueados) ==="
CANDIDATE_DEVS=()

# Extrai um campo do formato 'lsblk -P' (CHAVE="valor"); nao depende de alinhamento de colunas.
get_field() {
    if [[ "$line" =~ $1=\"([^\"]*)\" ]]; then printf '%s' "${BASH_REMATCH[1]}"; fi
    return 0
}

while IFS= read -r line; do
    name="$(get_field NAME)"
    type="$(get_field TYPE)"
    tran="$(get_field TRAN)"
    size="$(get_field SIZE)"
    model="$(get_field MODEL)"
    dev="/dev/$name"

    # Apenas discos inteiros (TYPE=disk): exclui drives opticos (rom), particoes e loops.
    [[ "$type" == "disk" ]] || continue
    [[ "$tran" == "usb" || "$tran" == "sata" ]] || continue

    if is_protected_disk "$dev"; then
        continue
    fi

    tag="OUTRO"
    if [[ "$tran" == "usb" ]]; then
        tag="USB (Adaptador/Externo)"
    elif [[ "$tran" == "sata" ]]; then
        tag="SATA (Interno/Doca)"
    fi

    CANDIDATE_DEVS+=("$dev|$tag|$size|$model")
done < <(lsblk -dnP -o NAME,TYPE,TRAN,SIZE,MODEL 2>/dev/null)

if [[ ${#CANDIDATE_DEVS[@]} -eq 0 ]]; then
    echo "Nenhum disco USB ou SATA elegivel encontrado."
    exit 1
fi

for i in "${!CANDIDATE_DEVS[@]}"; do
    IFS='|' read -r dev tag size model <<< "${CANDIDATE_DEVS[$i]}"
    printf "  [%d] %-12s | %-23s | %-7s | %s\n" "$((i+1))" "$dev" "$tag" "$size" "$model"
done

read -rp "Escolha o disco alvo [1-${#CANDIDATE_DEVS[@]}]: " DEV_CHOICE
if ! [[ "$DEV_CHOICE" =~ ^[0-9]+$ ]] || [[ "$DEV_CHOICE" -lt 1 || "$DEV_CHOICE" -gt ${#CANDIDATE_DEVS[@]} ]]; then
    echo "Escolha invalida."
    exit 1
fi

IFS='|' read -r TARGET_DEV TARGET_TAG TARGET_SIZE TARGET_MODEL <<< "${CANDIDATE_DEVS[$((DEV_CHOICE-1))]}"

# Dupla trava de seguranca
if is_protected_disk "$TARGET_DEV"; then
    echo "BLOQUEADO: $TARGET_DEV faz parte do sistema atual."
    exit 1
fi

read -rp "Tabela de particoes para o destino [gpt/msdos] (padrao: gpt): " PART_TABLE
PART_TABLE="${PART_TABLE:-gpt}"
PART_TABLE="${PART_TABLE,,}"
[[ "$PART_TABLE" != "gpt" && "$PART_TABLE" != "msdos" ]] && { echo "Tabela invalida."; exit 1; }

# 6. Pergunta o nome de exibicao (com espacos) e nome interno da conta local
echo ""
echo "=== Configuracao da Conta Local (sem conta Microsoft) ==="
while true; do
    read -rp "Nome de exibicao do usuario (ex.: Fulano de Tal): " LOCAL_DISPLAY
    LOCAL_DISPLAY="$(echo "$LOCAL_DISPLAY" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
    if [[ -n "$LOCAL_DISPLAY" ]]; then
        break
    fi
    echo "O nome de exibicao nao pode ficar vazio."
done

# Gera sugestao limpa (sem acentos e sem espacos) para a pasta C:\Users\<conta>
SUGGESTED_LOGIN="$(
    printf '%s' "$LOCAL_DISPLAY" \
        | iconv -f UTF-8 -t ASCII//TRANSLIT 2>/dev/null || printf '%s' "$LOCAL_DISPLAY"
)"
SUGGESTED_LOGIN="$(
    printf '%s' "$SUGGESTED_LOGIN" \
        | tr '[:upper:]' '[:lower:]' \
        | tr -cs 'a-z0-9_' '_' \
        | sed -E 's/^_+|_+$//g'
)"
[[ -z "$SUGGESTED_LOGIN" ]] && SUGGESTED_LOGIN="usuario"

while true; do
    read -rp "Nome interno da conta / pasta em C:\\Users [${SUGGESTED_LOGIN}]: " LOCAL_USER
    LOCAL_USER="$(echo "${LOCAL_USER:-$SUGGESTED_LOGIN}" | tr -d '[:space:]')"
    [[ -z "$LOCAL_USER" ]] && LOCAL_USER="$SUGGESTED_LOGIN"
    # Restricoes usuais de nome de conta local do Windows (limite de 20 caracteres e
    # caracteres proibidos). Conferir com a documentacao oficial: nao verificado nesta sessao.
    # Verificacao por comparacao literal (sem regex/classes), imune a locale e a '[:' em grep.
    bad_char=0
    for ch in '"' '/' '\' '[' ']' ':' ';' '|' '=' ',' '+' '*' '?' '<' '>'; do
        if [[ "$LOCAL_USER" == *"$ch"* ]]; then bad_char=1; fi
    done
    if [[ ${#LOCAL_USER} -le 20 && $bad_char -eq 0 ]]; then
        break
    fi
    echo "Nome de conta invalido: maximo 20 caracteres e sem \" / \\ [ ] : ; | = , + * ? <>."
done

# Senha sem eco no terminal (-s). O newline nao e exibido, entao imprime-se um separador.
read -rsp "Senha para '$LOCAL_DISPLAY' [deixe em branco para entrar sem senha]: " LOCAL_PASS
echo ""

# 6b. Idioma/regiao e layout de teclado (Enter = Portugues Brasil + ABNT2)
lang_name() {
    case "$1" in
        pt-BR) echo "Portugues (Brasil)" ;;
        en-US) echo "Ingles (Estados Unidos)" ;;
        es-ES) echo "Espanhol (Espanha)" ;;
        pt-PT) echo "Portugues (Portugal)" ;;
        *)     echo "codigo digitado" ;;
    esac
}

# Idiomas de interface instalados na imagem: o UILanguage precisa estar entre eles.
IMG_LANGS="$(wiminfo "$WIM_PATH" "$SELECTED_INDEX" 2>/dev/null | awk '/^Languages:/ {for (i = 2; i <= NF; i++) print $i}' || true)"

echo ""
echo "=== Idioma e Regiao ==="
echo "  [1] pt-BR - Portugues (Brasil)            (padrao)"
echo "  [2] en-US - Ingles (Estados Unidos)"
echo "  [3] es-ES - Espanhol (Espanha)"
echo "  Ou digite o codigo (ex.: pt-PT, en-GB)."
while true; do
    read -rp "Idioma/regiao [1-3 ou codigo] (Enter = pt-BR): " LANG_ANS
    LANG_ANS="$(printf '%s' "${LANG_ANS:-1}" | tr -d '[:space:]')"
    case "$LANG_ANS" in
        1) UI_LANG="pt-BR" ;;
        2) UI_LANG="en-US" ;;
        3) UI_LANG="es-ES" ;;
        *)
            LANG_LOWER="${LANG_ANS,,}"
            if [[ "$LANG_LOWER" =~ ^([a-z]{2,3})-([a-z]{2})$ ]]; then
                UI_LANG="${BASH_REMATCH[1]}-${BASH_REMATCH[2]^^}"
            else
                echo "Valor invalido. Use 1, 2, 3 ou um codigo no formato idioma-REGIAO (ex.: pt-BR)."
                continue
            fi
            ;;
    esac
    if [[ -n "$IMG_LANGS" ]] && ! grep -qixF -- "$UI_LANG" <<<"$IMG_LANGS"; then
        echo "O idioma '$UI_LANG' nao esta instalado nesta imagem (disponiveis: $(echo $IMG_LANGS))."
        continue
    fi
    break
done
UI_LANG_NAME="$(lang_name "$UI_LANG")"

echo ""
echo "=== Layout de Teclado ==="
echo "  [1] abnt2    - Portugues Brasil ABNT2           0416:00010416  (padrao)"
echo "  [2] abnt     - Portugues Brasil ABNT            0416:00000416"
echo "  [3] us-intl  - Ingles EUA - Internacional       0409:00020409"
echo "  [4] us       - Ingles EUA - Padrao              0409:00000409"
echo "  Ou digite o codigo no formato XXXX:XXXXXXXX (ex.: 0816:00000816)."
while true; do
    read -rp "Teclado [numero, nome ou codigo] (Enter = abnt2): " KB_ANS
    KB_ANS="$(printf '%s' "${KB_ANS:-1}" | tr -d '[:space:]')"
    KB_ANS="${KB_ANS,,}"
    case "$KB_ANS" in
        1|abnt2|ptb2)     KB_CODE="0416:00010416"; KB_NAME="Portugues Brasil ABNT2" ;;
        2|abnt|ptb)       KB_CODE="0416:00000416"; KB_NAME="Portugues Brasil ABNT" ;;
        3|us-intl|intl)   KB_CODE="0409:00020409"; KB_NAME="Ingles EUA - Internacional" ;;
        4|us)             KB_CODE="0409:00000409"; KB_NAME="Ingles EUA - Padrao" ;;
        *)
            if [[ "$KB_ANS" =~ ^[0-9a-f]{4}:[0-9a-f]{8}$ ]]; then
                KB_CODE="${KB_ANS^^}"; KB_NAME="codigo manual"
            else
                echo "Valor invalido. Use 1-4, abnt2, abnt, us-intl, us ou um codigo XXXX:XXXXXXXX."
                continue
            fi
            ;;
    esac
    break
done

# 7. Resumo amigavel e confirmacao Sim/Nao
echo ""
echo "========================================================================"
echo "                    RESUMO DO PROCESSO (CONFIRMACAO)"
echo "========================================================================"
echo "  Arquivo origem   : $INPUT_FILE"
echo "  Arquivo WIM/ESD  : $WIM_PATH"
echo "  Imagem escolhida : Indice $SELECTED_INDEX - $SELECTED_NAME"
echo "                     ($SELECTED_DESC)"
echo "  Disco de destino : $TARGET_DEV ($TARGET_TAG) - $TARGET_SIZE - $TARGET_MODEL"
echo "  Particionamento  : $PART_TABLE"
echo "                     1) Boot/ESP : 512 MiB (FAT32)"
echo "                     2) Windows  : Restante do disco (NTFS)"
echo "                     3) Recovery : 1024 MiB finais (NTFS oculta / WinRE)"
echo "  Nome de exibicao : $LOCAL_DISPLAY"
echo "  Conta / Pasta    : $LOCAL_USER (C:\\Users\\$LOCAL_USER | Grupo: Administrators)"
echo "  Senha            : ${LOCAL_PASS:+definida}${LOCAL_PASS:-sem senha}"
echo "  Idioma/Regiao    : $UI_LANG - $UI_LANG_NAME"
echo "  Teclado          : $KB_NAME ($KB_CODE)"
echo "  ATENCAO          : TODOS OS DADOS EM $TARGET_DEV SERAO APAGADOS!"
echo "========================================================================"
read -rp "Deseja prosseguir? Digite Sim ou Nao: " CONFIRM

case "${CONFIRM,,}" in
    sim|s|yes|y) ;;
    *)
        echo "Operacao cancelada pelo usuario."
        exit 0
        ;;
esac

# Geracao do BCD (UEFI/GPT) a partir do BCD-Template da propria imagem aplicada.
# GUID textual -> 16 bytes no formato do GPT (tres primeiros campos em little-endian).
guid_le_hex() {
    local g="${1//-/}"
    g="${g,,}"
    [[ "$g" =~ ^[0-9a-f]{32}$ ]] || return 1
    printf '%s' "${g:6:2}${g:4:2}${g:2:2}${g:0:2}${g:10:2}${g:8:2}${g:14:2}${g:12:2}${g:16}"
}

# "aabbcc" -> "aa,bb,cc" (formato hex do .reg)
hex_commas() {
    printf '%s' "$1" | sed -E 's/../&,/g; s/,$//'
}

# Texto ASCII -> UTF-16LE em hex, com terminador nulo.
utf16_hex() {
    printf '%s\0' "$1" | iconv -f ASCII -t UTF-16LE | od -An -v -tx1 | tr -d ' \n'
}

reg_element() { # objeto elemento valor_reg
    printf '[\\Objects\\%s\\Elements\\%s]\n"Element"=%s\n\n' "$1" "$2" "$3"
}
reg_sz()    { local v="${1//\\/\\\\}"; printf '"%s"' "$v"; }
reg_bin()   { printf 'hex(3):%s' "$(hex_commas "$1")"; }
reg_multi() { # lista de textos (REG_MULTI_SZ)
    local h="" v
    for v in "$@"; do h+="$(utf16_hex "$v")"; done
    printf 'hex(7):%s' "$(hex_commas "${h}0000")"
}
reg_object() { # objeto tipo_hex
    printf '[\\Objects\\%s]\n\n[\\Objects\\%s\\Description]\n"Type"=dword:%s\n\n[\\Objects\\%s\\Elements]\n\n' "$1" "$1" "$2" "$1"
}

# build_bcd <template> <saida> <guid_disco> <partuuid_esp> <partuuid_windows> <idioma>
build_bcd() {
    local template="$1" out="$2" locale="$6"
    local disk esp win zero16 zero8 dev_esp dev_win loader resume reg
    local bootmgr='{9dea862c-5cdd-4e70-acc1-f32b344d4795}'
    disk="$(guid_le_hex "$3")" && esp="$(guid_le_hex "$4")" && win="$(guid_le_hex "$5")" || {
        echo "Erro: GUIDs GPT invalidos para o BCD (disco='$3' esp='$4' windows='$5')." >&2
        return 1
    }
    zero8="0000000000000000"
    zero16="$zero8$zero8"
    # Elemento de dispositivo "particao GPT" (88 bytes).
    dev_esp="$(reg_bin "${zero16}06000000000000004800000000000000${esp}${zero8}${disk}${zero16}")"
    dev_win="$(reg_bin "${zero16}06000000000000004800000000000000${win}${zero8}${disk}${zero16}")"
    loader="{$(cat /proc/sys/kernel/random/uuid)}"
    resume="{$(cat /proc/sys/kernel/random/uuid)}"
    reg="${out}.reg"

    {
        printf 'Windows Registry Editor Version 5.00\n\n'
        printf '[\\Description]\n"KeyName"="BCD00000000"\n"System"=dword:00000001\n"TreatAsSystem"=dword:00000001\n\n'

        # {bootmgr}: ja existe no template; recebe dispositivo, padrao e ordem de exibicao.
        reg_element "$bootmgr" 11000001 "$dev_esp"
        reg_element "$bootmgr" 12000005 "$(reg_sz "$locale")"
        reg_element "$bootmgr" 23000003 "$(reg_sz "$loader")"
        reg_element "$bootmgr" 23000006 "$(reg_sz "$resume")"
        reg_element "$bootmgr" 24000001 "$(reg_multi "$loader")"
        reg_element "$bootmgr" 25000004 "$(reg_bin 1e00000000000000)"

        reg_object "$loader" 10200003
        reg_element "$loader" 11000001 "$dev_win"
        reg_element "$loader" 12000002 "$(reg_sz '\Windows\system32\winload.efi')"
        reg_element "$loader" 12000004 "$(reg_sz 'Windows')"
        reg_element "$loader" 12000005 "$(reg_sz "$locale")"
        reg_element "$loader" 14000006 "$(reg_multi '{6efb52bf-1766-41db-a6b3-0ee5eff72bd7}')"
        reg_element "$loader" 16000060 "$(reg_bin 01)"
        reg_element "$loader" 17000077 "$(reg_bin 7500001500000000)"
        reg_element "$loader" 21000001 "$dev_win"
        reg_element "$loader" 22000002 "$(reg_sz '\Windows')"
        reg_element "$loader" 23000003 "$(reg_sz "$resume")"
        reg_element "$loader" 25000020 "$(reg_bin "$zero8")"
        reg_element "$loader" 250000c2 "$(reg_bin 0100000000000000)"

        reg_object "$resume" 10200004
        reg_element "$resume" 11000001 "$dev_win"
        reg_element "$resume" 12000002 "$(reg_sz '\Windows\system32\winresume.efi')"
        reg_element "$resume" 12000004 "$(reg_sz 'Windows Resume Application')"
        reg_element "$resume" 12000005 "$(reg_sz "$locale")"
        reg_element "$resume" 14000006 "$(reg_multi '{1afa9c49-16ab-4a5c-901b-212802da9460}')"
        reg_element "$resume" 21000001 "$dev_win"
        reg_element "$resume" 22000002 "$(reg_sz '\hiberfil.sys')"
    } > "$reg"

    cp "$template" "$out" && chmod u+w "$out" && hivexregedit --merge "$out" "$reg" || return 1
    rm -f "$reg"
}

# 8. Execucao com andamento
echo ""
echo "[1/7] Desmontando particoes existentes em $TARGET_DEV..."
for part in "${TARGET_DEV}"*; do
    [[ "$part" == "$TARGET_DEV" ]] && continue
    umount "$part" 2>/dev/null || true
done

echo "[2/7] Criando tabela de particoes ($PART_TABLE): EFI 512MiB + Windows + Recovery 1024MiB..."
parted -s "$TARGET_DEV" mklabel "$PART_TABLE"
# Inicio da Recovery em MiB absoluto (total - 1024 MiB). Coordenada relativa ao fim (-1024MiB)
# gerava inicio desalinhado em discos cujo tamanho nao e multiplo de 2048 setores.
TOTAL_MIB=$(( $(blockdev --getsize64 "$TARGET_DEV") / 1048576 ))
REC_START_MIB=$(( TOTAL_MIB - 1024 ))
if [[ "$PART_TABLE" == "gpt" ]]; then
    parted -s "$TARGET_DEV" mkpart primary fat32 1MiB 513MiB
    parted -s "$TARGET_DEV" set 1 esp on
    parted -s "$TARGET_DEV" -- mkpart primary ntfs 513MiB -1025MiB
    # Recovery com inicio absoluto (total - 1024 MiB): alinhado e com 1 MiB livre entre Windows e Recovery
    parted -s "$TARGET_DEV" -- mkpart primary ntfs "${REC_START_MIB}MiB" 100%
    parted -s "$TARGET_DEV" set 3 hidden on
    parted -s "$TARGET_DEV" set 3 diag on 2>/dev/null || true
    if command -v sgdisk >/dev/null 2>&1; then
        sgdisk -t 3:DE94BBA4-06D1-4D40-A16A-BFD50179D6AC "$TARGET_DEV" >/dev/null 2>&1 || true
    fi
else
    parted -s "$TARGET_DEV" mkpart primary fat32 1MiB 513MiB
    parted -s "$TARGET_DEV" set 1 boot on
    parted -s "$TARGET_DEV" -- mkpart primary ntfs 513MiB -1025MiB
    # Recovery com inicio absoluto (total - 1024 MiB): alinhado e com 1 MiB livre entre Windows e Recovery
    parted -s "$TARGET_DEV" -- mkpart primary ntfs "${REC_START_MIB}MiB" 100%
    if command -v sfdisk >/dev/null 2>&1; then
        sfdisk --part-type "$TARGET_DEV" 3 27 >/dev/null 2>&1 || true
    fi
fi
partprobe "$TARGET_DEV" || true
# Aguarda o udev criar os nos de particao; sleep fixo serve apenas de fallback.
if command -v udevadm >/dev/null 2>&1; then
    udevadm settle 2>/dev/null || true
else
    sleep 1
fi

if [[ "${TARGET_DEV}" =~ nvme|mmcblk|loop ]]; then
    ESP_PART="${TARGET_DEV}p1"
    WIN_PART="${TARGET_DEV}p2"
    REC_PART="${TARGET_DEV}p3"
else
    ESP_PART="${TARGET_DEV}1"
    WIN_PART="${TARGET_DEV}2"
    REC_PART="${TARGET_DEV}3"
fi

# Espera os tres nos de particao existirem (ate ~10 s) antes de formatar.
for _ in $(seq 1 10); do
    [[ -b "$ESP_PART" && -b "$WIN_PART" && -b "$REC_PART" ]] && break
    sleep 1
done
for part_node in "$ESP_PART" "$WIN_PART" "$REC_PART"; do
    if [[ ! -b "$part_node" ]]; then
        echo "Erro: no de particao '$part_node' nao apareceu apos o particionamento."
        exit 1
    fi
done

# Modo msdos: a MBR nao recebe codigo de boot por padrao. Se o ms-sys (projeto de terceiros,
# nao e ferramenta da Microsoft) estiver instalado, grava o codigo de boot NT6 (-7) no disco.
# Sem ele, o script apenas avisa no resumo final.
MBR_WRITTEN=0
if [[ "$PART_TABLE" == "msdos" ]] && command -v ms-sys >/dev/null 2>&1; then
    if ! ms-sys -7 "$TARGET_DEV"; then
        echo "Erro: ms-sys falhou ao gravar a MBR em $TARGET_DEV."
        exit 1
    fi
    MBR_WRITTEN=1
fi

mkfs.vfat -F 32 -n EFI "$ESP_PART" >/dev/null
mkfs.ntfs -f -L Windows "$WIN_PART" >/dev/null
mkfs.ntfs -f -L Recovery "$REC_PART" >/dev/null

echo "[3/7] Aplicando imagem Windows (indice $SELECTED_INDEX) em $WIN_PART..."
# Aplica direto na particao DESMONTADA (modo NTFS do wimlib): preserva permissoes (ACLs),
# atributos, nomes curtos e atributos estendidos. Aplicar numa pasta montada descarta tudo isso.
wimlib-imagex apply "$WIM_PATH" "$SELECTED_INDEX" "$WIN_PART"
mount "$WIN_PART" "$MOUNT_WIN"

echo "[4/7] Configurando particao Recovery ($REC_PART) e copiando WinRE.wim..."
mount "$REC_PART" "$MOUNT_REC"
mkdir -p "$MOUNT_REC/Recovery/WindowsRE"

WINRE_COPIED=0
WINRE_SRC="$(find "$MOUNT_WIN/Windows/System32/Recovery" -maxdepth 1 -iname "winre.wim" 2>/dev/null | head -n1 || true)"
if [[ -n "$WINRE_SRC" && -f "$WINRE_SRC" ]]; then
    cp "$WINRE_SRC" "$MOUNT_REC/Recovery/WindowsRE/winre.wim"
    WINRE_COPIED=1
fi

echo "[5/7] Copiando arquivos base de boot (UEFI/Legacy) para $ESP_PART..."
mount "$ESP_PART" "$MOUNT_ESP"
mkdir -p "$MOUNT_ESP/EFI/Microsoft/Boot" "$MOUNT_ESP/EFI/Boot" "$MOUNT_ESP/Boot"

BOOT_FILES_COPIED=0

if [[ -d "$MOUNT_WIN/Windows/Boot/EFI" ]]; then
    cp -r "$MOUNT_WIN/Windows/Boot/EFI/"* "$MOUNT_ESP/EFI/Microsoft/Boot/" 2>/dev/null || true
    if [[ -f "$MOUNT_WIN/Windows/Boot/EFI/bootmgfw.efi" ]]; then
        cp "$MOUNT_WIN/Windows/Boot/EFI/bootmgfw.efi" "$MOUNT_ESP/EFI/Boot/bootx64.efi"
        BOOT_FILES_COPIED=1
    fi
fi

if [[ -d "$MOUNT_WIN/Windows/Boot/PCAT" ]]; then
    cp -r "$MOUNT_WIN/Windows/Boot/PCAT/"* "$MOUNT_ESP/Boot/" 2>/dev/null || true
    if [[ -f "$MOUNT_WIN/Windows/Boot/PCAT/bootmgr" ]]; then
        cp "$MOUNT_WIN/Windows/Boot/PCAT/bootmgr" "$MOUNT_ESP/bootmgr"
        BOOT_FILES_COPIED=1
    fi
fi

if [[ -d "$MOUNT_ISO/efi/boot" ]]; then
    cp -rn "$MOUNT_ISO/efi/boot/"* "$MOUNT_ESP/EFI/Boot/" 2>/dev/null || true
fi

# BCD: sem ele o bootmgfw.efi para com 0xc000000f. So UEFI/GPT; em msdos continua manual.
BCD_CREATED=0
if [[ "$PART_TABLE" == "gpt" ]]; then
    [[ -f "$MOUNT_ESP/EFI/Microsoft/Boot/bootmgfw.efi" ]] || {
        echo "Erro: bootmgfw.efi nao foi copiado para a ESP."
        exit 1
    }
    # Fontes e recursos das telas de boot (o bcdboot tambem os copia).
    for d in Fonts Resources; do
        if [[ -d "$MOUNT_WIN/Windows/Boot/$d" ]]; then
            cp -r "$MOUNT_WIN/Windows/Boot/$d" "$MOUNT_ESP/EFI/Microsoft/Boot/"
        fi
    done
    BCD_TEMPLATE="$(find "$MOUNT_WIN/Windows/System32/config" -maxdepth 1 -iname "BCD-Template" | head -n1)"
    [[ -n "$BCD_TEMPLATE" ]] || { echo "Erro: BCD-Template nao encontrado na imagem aplicada."; exit 1; }
    BOOT_LOCALE="$(wiminfo "$WIM_PATH" "$SELECTED_INDEX" | awk '/^Default Language:/ {print $3; exit}')"
    build_bcd "$BCD_TEMPLATE" "$WORKDIR/BCD" \
        "$(blkid -p -s PTUUID -o value "$TARGET_DEV")" \
        "$(blkid -p -s PART_ENTRY_UUID -o value "$ESP_PART")" \
        "$(blkid -p -s PART_ENTRY_UUID -o value "$WIN_PART")" \
        "${BOOT_LOCALE:-en-US}" || { echo "Erro: falha ao gerar o BCD."; exit 1; }
    BCD_FINAL="$MOUNT_ESP/EFI/Microsoft/Boot/BCD"
    cp "$WORKDIR/BCD" "$BCD_FINAL"
    # Um hive valido comeca com "regf" e tem ao menos cabecalho + um bloco (8 KiB).
    if [[ ! -f "$BCD_FINAL" ]] || [[ $(stat -c %s "$BCD_FINAL") -lt 8192 ]] || [[ "$(head -c 4 "$BCD_FINAL")" != "regf" ]]; then
        echo "Erro: BCD ausente ou invalido em $BCD_FINAL."
        exit 1
    fi
    BCD_CREATED=1
fi

echo "[6/7] Gravando unattend.xml e script de registro automatico do WinRE..."
mkdir -p "$MOUNT_WIN/Windows/Panther" "$MOUNT_WIN/Windows/Setup/Scripts"

# SetupComplete.cmd e executado pelo proprio Windows (como SYSTEM) ao final do OOBE.
# Finais de linha CRLF (padrao do Windows); saida registrada em log para diagnostico.
sed 's/$/\r/' > "$MOUNT_WIN/Windows/Setup/Scripts/SetupComplete.cmd" <<'EOF'
@echo off
set "LOG=%SystemRoot%\Setup\Scripts\SetupComplete.log"
echo [%DATE% %TIME%] SetupComplete iniciado>>"%LOG%"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0RegisterWinRE.ps1">>"%LOG%" 2>&1
echo [%DATE% %TIME%] SetupComplete terminado, codigo %ERRORLEVEL%>>"%LOG%"
EOF

# A particao Recovery nao recebe letra sozinha: e localizada pelo tipo, no mesmo disco do C:.
sed 's/$/\r/' > "$MOUNT_WIN/Windows/Setup/Scripts/RegisterWinRE.ps1" <<'EOF'
function Log($m) { Write-Output ("[{0}] {1}" -f (Get-Date -Format s), $m) }

function Invoke-Reagent([string[]]$a) {
    $out = & reagentc.exe @a 2>&1 | Out-String
    $script:rc = $LASTEXITCODE
    Log ("reagentc {0} -> codigo {1}" -f ($a -join ' '), $script:rc)
    Write-Output $out.Trim()
}

function Invoke-DiskPart($disk, $part, $cmd) {
    $f = Join-Path $env:TEMP 'winre_diskpart.txt'
    Set-Content -Path $f -Encoding Ascii -Value "select disk $disk", "select partition $part", $cmd
    Write-Output (& diskpart.exe /s $f | Out-String).Trim()
    Remove-Item $f -ErrorAction SilentlyContinue
}

$sysDrive = $env:SystemDrive.TrimEnd(':')
$letter = $null
$assigned = $false
$result = 1
try {
    $disk = (Get-Partition -DriveLetter $sysDrive -ErrorAction Stop).DiskNumber
    $rec = Get-Partition -DiskNumber $disk -ErrorAction Stop |
        Where-Object { $_.GptType -eq '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}' -or $_.MbrType -eq 39 } |
        Select-Object -First 1
    if (-not $rec) { throw "Particao Recovery nao encontrada no disco $disk." }
    $part = $rec.PartitionNumber
    Log "Particao Recovery: disco $disk, particao $part."

    if ("$($rec.DriveLetter)" -match '[A-Z]') {
        $letter = "$($rec.DriveLetter)"
    } else {
        $used = (Get-PSDrive -PSProvider FileSystem).Name
        $letter = 'R','S','T','U','V','W','Y','Z' | Where-Object { $used -notcontains $_ } | Select-Object -First 1
        if (-not $letter) { throw 'Nenhuma letra de unidade livre.' }
        try {
            Add-PartitionAccessPath -DiskNumber $disk -PartitionNumber $part -AccessPath "${letter}:" -ErrorAction Stop
        } catch {
            Log "Add-PartitionAccessPath falhou ($_); tentando diskpart."
            Invoke-DiskPart $disk $part "assign letter=$letter"
        }
        $assigned = $true
    }

    $dir = "${letter}:\Recovery\WindowsRE"
    for ($i = 0; $i -lt 10 -and -not (Test-Path -LiteralPath "$dir\winre.wim"); $i++) { Start-Sleep -Seconds 1 }
    if (-not (Test-Path -LiteralPath "$dir\winre.wim")) { throw "winre.wim nao encontrado em $dir." }

    # /disable devolve o WinRE registrado pelo OOBE (C:\Recovery) para System32\Recovery.
    Invoke-Reagent '/disable'
    Invoke-Reagent '/setreimage', '/path', $dir
    $ok = ($script:rc -eq 0)
    if ($ok) {
        Invoke-Reagent '/enable'
        $ok = ($script:rc -eq 0)
    }
    if ($ok) {
        $result = 0
    } else {
        Log 'Falha ao registrar na particao Recovery; reativando o WinRE no disco do Windows.'
        Invoke-Reagent '/setreimage', '/path', "$env:SystemRoot\System32\Recovery"
        Invoke-Reagent '/enable'
    }
    Invoke-Reagent '/info'
} catch {
    Log "ERRO: $_"
} finally {
    if ($assigned) {
        try {
            Remove-PartitionAccessPath -DiskNumber $disk -PartitionNumber $part -AccessPath "${letter}:\" -ErrorAction Stop
        } catch {
            Log "Remove-PartitionAccessPath falhou ($_); tentando diskpart."
            Invoke-DiskPart $disk $part "remove letter=$letter"
        }
        Log "Letra ${letter}: removida."
    }
}
exit $result
EOF

xml_escape() {
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g" <<<"$1"
}

ESC_DISPLAY="$(xml_escape "$LOCAL_DISPLAY")"
ESC_USER="$(xml_escape "$LOCAL_USER")"
ESC_PASS="$(xml_escape "$LOCAL_PASS")"

# Imagem aplicada offline: o Windows procura o arquivo de respostas em Windows\Panther\unattend.xml.
cat > "$MOUNT_WIN/Windows/Panther/unattend.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend"
          xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
    <settings pass="oobeSystem">
        <component name="Microsoft-Windows-International-Core"
                   processorArchitecture="amd64"
                   publicKeyToken="31bf3856ad364e35"
                   language="neutral"
                   versionScope="nonSxS">
            <InputLocale>${KB_CODE}</InputLocale>
            <SystemLocale>${UI_LANG}</SystemLocale>
            <UILanguage>${UI_LANG}</UILanguage>
            <UILanguageFallback>en-US</UILanguageFallback>
            <UserLocale>${UI_LANG}</UserLocale>
        </component>
        <component name="Microsoft-Windows-Shell-Setup"
                   processorArchitecture="amd64"
                   publicKeyToken="31bf3856ad364e35"
                   language="neutral"
                   versionScope="nonSxS">
            <OOBE>
                <HideEULAPage>true</HideEULAPage>
                <HideLocalAccountScreen>true</HideLocalAccountScreen>
                <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
                <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                <ProtectYourPC>3</ProtectYourPC>
                <SkipMachineOOBE>true</SkipMachineOOBE>
                <SkipUserOOBE>true</SkipUserOOBE>
            </OOBE>
            <TimeZone>E. South America Standard Time</TimeZone>
            <UserAccounts>
                <LocalAccounts>
                    <LocalAccount wcm:action="add">
                        <Password>
                            <Value>${ESC_PASS}</Value>
                            <PlainText>true</PlainText>
                        </Password>
                        <Description>Conta Local</Description>
                        <DisplayName>${ESC_DISPLAY}</DisplayName>
                        <Group>Administrators</Group>
                        <Name>${ESC_USER}</Name>
                    </LocalAccount>
                </LocalAccounts>
            </UserAccounts>
            <AutoLogon>
                <Password>
                    <Value>${ESC_PASS}</Value>
                    <PlainText>true</PlainText>
                </Password>
                <Enabled>true</Enabled>
                <LogonCount>1</LogonCount>
                <Username>${ESC_USER}</Username>
            </AutoLogon>
        </component>
    </settings>
</unattend>
EOF
[[ -s "$MOUNT_WIN/Windows/Panther/unattend.xml" ]] || { echo "Erro: unattend.xml nao foi gravado."; exit 1; }

echo "[7/7] Sincronizando buffers e desmontando particoes..."
sync
umount "$MOUNT_REC"
umount "$MOUNT_ESP"
umount "$MOUNT_WIN"

# 9. Resumo final
echo ""
echo "========================================================================"
echo "                     PROCESSO CONCLUIDO COM SUCESSO"
echo "========================================================================"
echo "  Imagem aplicada  : $SELECTED_NAME (Indice $SELECTED_INDEX)"
echo "  Disco preparado  : $TARGET_DEV ($TARGET_MODEL)"
echo "  Particoes        : 1) $ESP_PART (FAT32 512 MiB - Boot/EFI)"
echo "                     2) $WIN_PART (NTFS - Windows)"
echo "                     3) $REC_PART (NTFS 1024 MiB - Recovery)"
echo "  WinRE.wim        : $( [[ $WINRE_COPIED -eq 1 ]] && echo 'Copiado para Recovery/WindowsRE/winre.wim (registro tentado ao final do OOBE)' || echo 'Nao encontrado na imagem' )"
echo "  Nome de exibicao : $LOCAL_DISPLAY"
echo "  Conta / Pasta    : $LOCAL_USER (C:\\Users\\$LOCAL_USER | Administrators)"
echo "  Arquivos boot    : $( [[ $BOOT_FILES_COPIED -eq 1 ]] && echo 'Copiados para EFI/Microsoft/Boot, EFI/Boot e Boot/' || echo 'Parcial/verificar' )"
echo "  BCD              : $( [[ $BCD_CREATED -eq 1 ]] && echo 'Gerado para UEFI' || echo 'NAO criado (msdos)' )"
if [[ "$PART_TABLE" == "msdos" ]]; then
    if [[ $MBR_WRITTEN -eq 1 ]]; then
echo "  MBR (msdos)      : codigo de boot gravado com 'ms-sys -7'. Inicializacao em BIOS"
echo "                     nao verificada nesta versao: testar em VM."
    else
echo "  AVISO (msdos)    : ms-sys nao encontrado; a MBR NAO recebeu codigo de boot."
echo "                     Inicializacao em BIOS legado exige ferramenta externa. Nao verificado."
    fi
fi
echo ""
echo "  Como finalizar na maquina de destino:"
echo "  1. Desconecte $TARGET_DEV e conecte na maquina de destino."
echo "  2. Ao ligar, o Windows fara os ajustes iniciais (OOBE), tentara registrar"
echo "     a particao de Recovery e entrara na conta '$LOCAL_DISPLAY' ($LOCAL_USER)."
echo "     Verifique o resultado com 'reagentc /info' e o log C:\\Windows\\Setup\\Scripts\\SetupComplete.log."
echo "  2b. C:\\Windows\\Panther\\unattend.xml contem a senha: confira e apague apos o primeiro logon."
if [[ $BCD_CREATED -eq 0 ]]; then
echo "  3. Sem BCD (msdos): no prompt de reparo (Shift+F10), rode:"
echo "       bcdboot W:\\Windows /s S: /f ALL"
echo "     (onde W: e a particao NTFS do Windows e S: e a particao FAT32)."
fi
echo "========================================================================"
