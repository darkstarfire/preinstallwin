#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# install_win.sh - Prepara disco USB/SATA com imagem Windows + autounattend.xml
#                  + estrutura base de boot (UEFI/Legacy) + Particao Recovery
# Ambiente alvo: Slackware Current (usa wimlib-imagex, 7z, parted, mkfs.ntfs)
# Versao: 2.0.2 (base: install_win.v1.sh | diagnostico: diagnostico_install_win.v1.md | ajustes: diagnostico_install_win.v2.md)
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
for cmd in lsblk blkid blockdev parted mkfs.ntfs mkfs.vfat 7z wiminfo wimlib-imagex iconv; do
    command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
    echo "Ferramentas ausentes no PATH: ${MISSING[*]}"
    echo "Dica no Slackware Current: instale 'wimlib' via sbopkg (e verifique p7zip / ntfs-3g)."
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
mount "$WIN_PART" "$MOUNT_WIN"
wimlib-imagex apply "$WIM_PATH" "$SELECTED_INDEX" "$MOUNT_WIN"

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

echo "[6/7] Gravando autounattend.xml e script de registro automatico do WinRE..."
mkdir -p "$MOUNT_WIN/Windows/Panther" "$MOUNT_WIN/Windows/Setup/Scripts"

# Script executado automaticamente pelo Windows no final da instalacao para registrar a particao Recovery
# Finais de linha CRLF (padrao do Windows para .cmd); saida registrada em log para diagnostico.
sed 's/$/\r/' > "$MOUNT_WIN/Windows/Setup/Scripts/SetupComplete.cmd" <<'EOF'
@echo off
set "LOG=C:\Windows\Setup\Scripts\SetupComplete.log"
echo [%DATE% %TIME%] SetupComplete iniciado>>"%LOG%"
set "WINRE_DIR="
for %%D in (D E F G H I J K L M N O P Q R S T U V W X Y Z) do (
    if exist "%%D:\Recovery\WindowsRE\winre.wim" (
        if not defined WINRE_DIR set "WINRE_DIR=%%D:\Recovery\WindowsRE"
    )
)
if not defined WINRE_DIR (
    echo winre.wim nao encontrado em D: ate Z:. Registro do WinRE nao realizado.>>"%LOG%"
    goto :done
)
echo winre.wim encontrado em %WINRE_DIR%>>"%LOG%"
reagentc /disable>>"%LOG%" 2>&1
reagentc /setreimage /path "%WINRE_DIR%" /target C:\Windows>>"%LOG%" 2>&1
reagentc /enable>>"%LOG%" 2>&1
reagentc /info>>"%LOG%" 2>&1
:done
EOF

xml_escape() {
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g" <<<"$1"
}

ESC_DISPLAY="$(xml_escape "$LOCAL_DISPLAY")"
ESC_USER="$(xml_escape "$LOCAL_USER")"
ESC_PASS="$(xml_escape "$LOCAL_PASS")"

cat > "$MOUNT_WIN/Windows/Panther/autounattend.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend"
          xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
    <settings pass="oobeSystem">
        <component name="Microsoft-Windows-Shell-Setup"
                   processorArchitecture="amd64"
                   publicKeyToken="31bf3856ad364e35"
                   language="neutral"
                   versionScope="nonSxS">
            <OOBE>
                <HideEULAPage>true</HideEULAPage>
                <HideLocalAccountScreen>false</HideLocalAccountScreen>
                <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
                <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                <ProtectYourPC>3</ProtectYourPC>
            </OOBE>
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
                <Username>${ESC_USER}</Username>
            </AutoLogon>
            <FirstLogonCommands>
                <SynchronousCommand wcm:action="add">
                    <Order>1</Order>
                    <Description>Registrar particao Recovery WinRE</Description>
                    <CommandLine>cmd /c C:\Windows\Setup\Scripts\SetupComplete.cmd</CommandLine>
                </SynchronousCommand>
            </FirstLogonCommands>
        </component>
    </settings>
</unattend>
EOF
cp "$MOUNT_WIN/Windows/Panther/autounattend.xml" "$MOUNT_WIN/autounattend.xml"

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
echo "  WinRE.wim        : $( [[ $WINRE_COPIED -eq 1 ]] && echo 'Copiado para Recovery/WindowsRE/winre.wim (registro tentado no 1o logon)' || echo 'Nao encontrado na imagem' )"
echo "  Nome de exibicao : $LOCAL_DISPLAY"
echo "  Conta / Pasta    : $LOCAL_USER (C:\\Users\\$LOCAL_USER | Administrators)"
echo "  Arquivos boot    : $( [[ $BOOT_FILES_COPIED -eq 1 ]] && echo 'Copiados para EFI/Microsoft/Boot, EFI/Boot e Boot/ (BCD nao criado pelo script)' || echo 'Parcial/verificar' )"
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
echo "  2b. O arquivo autounattend.xml contem a senha em texto puro: apague-o"
echo "     (C:\\autounattend.xml e C:\\Windows\\Panther\\autounattend.xml) apos o primeiro logon."
echo "  3. Caso a placa-mae acuse ausencia do arquivo BCD no primeiro boot,"
echo "     abra o prompt de reparo (Shift+F10) e rode apenas:"
echo "       bcdboot W:\\Windows /s S: /f ALL"
echo "     (onde W: e a particao NTFS do Windows e S: e a particao FAT32)."
echo "========================================================================"
