#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# install_win.sh - Prepara disco USB/SATA com imagem Windows + autounattend.xml
#                  + estrutura base de boot (UEFI/Legacy) + Particao Recovery
# Ambiente alvo: Slackware Current (usa wimlib-imagex, 7z, parted, mkfs.ntfs)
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

# 1. Verifica dependencias
MISSING=()
for cmd in lsblk blkid parted mkfs.ntfs mkfs.vfat 7z wiminfo wimlib-imagex iconv; do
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
    rm -rf "$WORKDIR"
}
trap cleanup EXIT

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
for mp in / /boot /boot/efi /home /var /tmp; do
    src="$(findmnt -n -o SOURCE --target "$mp" 2>/dev/null || true)"
    if [[ -n "$src" ]]; then
        base_pk="$(lsblk -no PKNAME "$src" 2>/dev/null | head -n1 || true)"
        if [[ -n "$base_pk" ]]; then
            PROTECTED_DISKS+=("/dev/$base_pk")
        elif [[ "$src" =~ ^/dev/ ]]; then
            clean_dev="$(echo "$src" | sed -E 's/p?[0-9]+$//')"
            PROTECTED_DISKS+=("$clean_dev")
        fi
    fi
done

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
while IFS= read -r line; do
    name="$(awk '{print $1}' <<<"$line")"
    tran="$(awk '{print $2}' <<<"$line")"
    size="$(awk '{print $3}' <<<"$line")"
    model="$(cut -d' ' -f4- <<<"$line")"
    dev="/dev/$name"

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
done < <(lsblk -dn -o NAME,TRAN,SIZE,MODEL | awk '$2=="usb" || $2=="sata" {print $0}')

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

read -rp "Nome interno da conta / pasta em C:\\Users [${SUGGESTED_LOGIN}]: " LOCAL_USER
LOCAL_USER="$(echo "${LOCAL_USER:-$SUGGESTED_LOGIN}" | tr -d '[:space:]')"
[[ -z "$LOCAL_USER" ]] && LOCAL_USER="$SUGGESTED_LOGIN"

read -rp "Senha para '$LOCAL_DISPLAY' [deixe em branco para entrar sem senha]: " LOCAL_PASS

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
if [[ "$PART_TABLE" == "gpt" ]]; then
    parted -s "$TARGET_DEV" mkpart primary fat32 1MiB 513MiB
    parted -s "$TARGET_DEV" set 1 esp on
    parted -s "$TARGET_DEV" mkpart primary ntfs 513MiB -1025MiB
    parted -s "$TARGET_DEV" mkpart primary ntfs -1025MiB 100%
    parted -s "$TARGET_DEV" set 3 hidden on
    parted -s "$TARGET_DEV" set 3 diag on 2>/dev/null || true
    if command -v sgdisk >/dev/null 2>&1; then
        sgdisk -t 3:DE94BBA4-06D1-4D40-A16A-BFD50179D6AC "$TARGET_DEV" >/dev/null 2>&1 || true
    fi
else
    parted -s "$TARGET_DEV" mkpart primary fat32 1MiB 513MiB
    parted -s "$TARGET_DEV" set 1 boot on
    parted -s "$TARGET_DEV" mkpart primary ntfs 513MiB -1025MiB
    parted -s "$TARGET_DEV" mkpart primary ntfs -1025MiB 100%
    if command -v sfdisk >/dev/null 2>&1; then
        sfdisk --part-type "$TARGET_DEV" 3 27 >/dev/null 2>&1 || true
    fi
fi
partprobe "$TARGET_DEV" || true
sleep 1

if [[ "${TARGET_DEV}" =~ nvme|mmcblk|loop ]]; then
    ESP_PART="${TARGET_DEV}p1"
    WIN_PART="${TARGET_DEV}p2"
    REC_PART="${TARGET_DEV}p3"
else
    ESP_PART="${TARGET_DEV}1"
    WIN_PART="${TARGET_DEV}2"
    REC_PART="${TARGET_DEV}3"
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
cat > "$MOUNT_WIN/Windows/Setup/Scripts/SetupComplete.cmd" <<'EOF'
@echo off
for %%D in (D E F G H I J K L M N O P Q R S T U V W X Y Z) do (
    if exist "%%D:\Recovery\WindowsRE\winre.wim" (
        reagentc /disable >nul 2>&1
        reagentc /setreimage /path "%%D:\Recovery\WindowsRE" /target C:\Windows >nul 2>&1
        reagentc /enable >nul 2>&1
        goto :done
    )
)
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
echo "  WinRE.wim        : $( [[ $WINRE_COPIED -eq 1 ]] && echo 'Copiado para Recovery/WindowsRE/winre.wim (registro auto no 1o boot)' || echo 'Nao encontrado na imagem' )"
echo "  Nome de exibicao : $LOCAL_DISPLAY"
echo "  Conta / Pasta    : $LOCAL_USER (C:\\Users\\$LOCAL_USER | Administrators)"
echo "  Arquivos boot    : $( [[ $BOOT_FILES_COPIED -eq 1 ]] && echo 'Copiados para EFI/Microsoft/Boot, EFI/Boot e Boot/' || echo 'Parcial/verificar' )"
echo ""
echo "  Como finalizar na maquina de destino:"
echo "  1. Desconecte $TARGET_DEV e conecte na maquina de destino."
echo "  2. Ao ligar, o Windows fara os ajustes iniciais (OOBE), ativara"
echo "     a particao de Recovery e entrara na conta '$LOCAL_DISPLAY' ($LOCAL_USER)."
echo "  3. Caso a placa-mae acuse ausencia do arquivo BCD no primeiro boot,"
echo "     abra o prompt de reparo (Shift+F10) e rode apenas:"
echo "       bcdboot W:\\Windows /s S: /f ALL"
echo "     (onde W: e a particao NTFS do Windows e S: e a particao FAT32)."
echo "========================================================================"
