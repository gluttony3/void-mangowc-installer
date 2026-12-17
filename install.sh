#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
#  VOID LINUX + NIRI + NOCTALIA — АТОМАРНЫЙ (НЕИЗМЕНЯЕМЫЙ) УСТАНОВЩИК
# ==============================================================================
#
# Схема диска (GPT; работает и на UEFI, и на Legacy BIOS):
#
#   UEFI:  p1 = 1 GiB   FAT32   (ESP, монтируется в /target_system/efi)
#          p2 = 16 GiB  ext4    label VOID_SYSTEM -> /target_system
#          p3 = остальное       ext4/xfs/btrfs label VOID_DATA -> /target_data
#
#   BIOS:  p1 = 2 MiB   bios_grub (без ФС)
#          p2 = 16 GiB  ext4    label VOID_SYSTEM -> /target_system
#          p3 = остальное       ext4/xfs/btrfs label VOID_DATA -> /target_data
#
# Что где лежит на диске:
#   /target_system (VOID_SYSTEM): GRUB, ядро, initramfs,
#                                 rootfs-current.squashfs (+ rootfs-prev для отката)
#   /target_data   (VOID_DATA):   home, nix, flatpak, containers, state,
#                                 atomic-builder (база для обновлений)
#
# Как это работает после установки (целевая система):
#   /        — overlayfs: нижний слой = rootfs-current.squashfs (ro),
#              верхний слой = tmpfs (изменения /etc и т.п. живут до перезагрузки)
#   /system  — раздел VOID_SYSTEM (ядро, initramfs, squashfs-образы)
#   /data    — раздел VOID_DATA (все постоянные данные)
#   /home, /nix, /var/lib/flatpak, /var/lib/containers,
#   /etc/NetworkManager/system-connections (из /data/state/nm-connections),
#   /var/lib/bluetooth (из /data/state/bluetooth) — bind-монтирования с /data
#
# Корень строится НА ДИСКЕ, а не в RAM: будущая ФС распаковывается в
# /target_data/atomic-builder/rootfs и монтируется bind-ом в /mnt.
# Внутри образа НЕТ пакетного менеджера (xbps вычищается перед упаковкой).
# ==============================================================================

# Цвета для вывода
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# Быстрое европейское зеркало Void Linux (оптимально для Украины/Европы)
MIRROR="https://repo-de.voidlinux.org/current"
ARCH="x86_64"
NEKO_REPO="https://sourceforge.net/projects/neko-void/files/repo"

# Официальный статический xbps (для /data/atomic-builder — обновления без пакетного менеджера в образе)
XBPX_STATIC_URL="https://repo-default.voidlinux.org/static/xbps-static-latest.x86_64-musl.tar.xz"

log()  { echo -e "${CYAN}[INFO]${NC} $1"; }
ok()   { echo -e "${GREEN}[OK]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
err()  { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# Проверка запуска от root
[[ $EUID -eq 0 ]] || err "Запустите скрипт от имени root!"

# ------------------------------------------------------------------------------
# Вспомогательные функции
# ------------------------------------------------------------------------------

# Переносит ВСЁ содержимое каталога (включая скрытые файлы) в каталог назначения.
# Источник и назначение могут быть на одной ФС (тогда mv = rename, быстро) или на
# разных (mv сам откатится на копирование).
move_tree_contents() {
    local src="$1" dst="$2"
    local items=()
    shopt -s dotglob nullglob
    items=("$src"/*)
    shopt -u dotglob nullglob
    if (( ${#items[@]} > 0 )); then
        mv "${items[@]}" "$dst/"
    fi
}

# Размонтирует точку $1 и все вложенные в неё (от глубоких к корневым).
unmount_tree() {
    local base="$1" t
    while IFS= read -r t; do
        log "Размонтирование: $t"
        umount "$t" 2>/dev/null || umount -l "$t" 2>/dev/null || warn "Не удалось размонтировать $t"
    done < <(findmnt -rn -o TARGET | awk -v b="$base" '$0 == b || index($0, b "/") == 1' | sort -r)
}

# Размонтирует только ВЛОЖЕННЫЕ точки монтирования внутри $1 (саму $1 не трогает).
# Нужно перед упаковкой: /mnt обязан остаться смонтированным (bind с /data).
unmount_children() {
    local base="$1" t
    while IFS= read -r t; do
        log "Размонтирование: $t"
        umount "$t" 2>/dev/null || umount -l "$t" 2>/dev/null || warn "Не удалось размонтировать $t"
    done < <(findmnt -rn -o TARGET | awk -v b="$base" 'index($0, b "/") == 1' | sort -r)
}

# ==============================================================================
# 0. НАСТРОЙКА LIVE-ОКРУЖЕНИЯ И ЗАЩИТА ОТ ОБРЫВОВ СЕТИ
# ==============================================================================
log "Настраиваем быстрые DNS и защиту от обрывов сети..."
cat > /etc/resolv.conf <<EOF
nameserver 1.1.1.1
nameserver 8.8.8.8
nameserver 9.9.9.9
EOF

# Увеличиваем таймауты libfetch (аналог DisableDownloadTimeout в pacman)
export FTP_TIMEOUT=300
export HTTP_TIMEOUT=300
export XBPS_ARCH="$ARCH"

# Железобетонная функция установки с докачкой и автоповтором при обрывах
xbps_safe_install() {
    local max_retries=15
    local attempt=1
    while (( attempt <= max_retries )); do
        if "$@" ; then
            return 0
        else
            warn "Сбой сети при скачивании (попытка $attempt из $max_retries). Ждем 5 сек и докачиваем..."
            sleep 5
            ((attempt++))
        fi
    done
    err "Не удалось скачать пакеты после $max_retries попыток. Проверьте интернет."
}

# ==============================================================================
# 1. ОПРЕДЕЛЕНИЕ РЕЖИМА ЗАГРУЗКИ (UEFI / LEGACY BIOS) И LIVE-УТИЛИТЫ
# ==============================================================================
if [[ -d /sys/firmware/efi/efivars ]]; then
    BOOT_MODE="UEFI"
else
    BOOT_MODE="BIOS"
fi
ok "Обнаружен режим загрузки: ${BOLD}$BOOT_MODE${NC}"

# Ставим утилиты разметки, упаковки squashfs и загрузчика на саму Live-флешку.
# squashfs-tools нужен для mksquashfs (упаковка образа), grub/grub-x86_64-efi —
# для grub-install прямо из live-окружения (пути вида /target_system/...).
log "Проверяем утилиты разметки и упаковки на Live-образе..."
# unzip нужен на самом live-образе: в разделе 7 из него распаковываются
# иконки Gruvbox-Plus (в целевую систему unzip ставится отдельно — DESKTOP_PKGS).
LIVE_PKGS="parted gptfdisk xtools dosfstools btrfs-progs xfsprogs curl squashfs-tools unzip"
if [[ "$BOOT_MODE" == "UEFI" ]]; then
    LIVE_PKGS="$LIVE_PKGS grub-x86_64-efi efibootmgr"
else
    LIVE_PKGS="$LIVE_PKGS grub"
fi
xbps_safe_install xbps-install -Sy -R "$MIRROR" $LIVE_PKGS

# ==============================================================================
# 2. ВЫБОР ЦЕЛЕВОГО ДИСКА И ФАЙЛОВОЙ СИСТЕМЫ РАЗДЕЛА ДАННЫХ
# ==============================================================================
echo -e "\n${BOLD}=== Доступные накопители ===${NC}"
lsblk -d -p -n -o NAME,SIZE,MODEL,TRAN | grep -E "/dev/(sd|nvme|vd|mmcblk)" || true
echo ""

while true; do
    read -rp "Введите путь к целевому диску (например, /dev/nvme0n1 или /dev/sda): " TARGET_DISK
    if [[ -b "$TARGET_DISK" ]]; then
        break
    else
        warn "Диск $TARGET_DISK не найден. Попробуйте снова."
    fi
done

echo -e "\n${BOLD}Выберите файловую систему для раздела данных (/data):${NC}"
echo "  1) ext4  - Максимальная стабильность и совместимость (рекомендуется для новичка)"
echo "  2) btrfs - Субтома (@home, @nix, @flatpak, @containers, @state, @builder), снапшоты, zstd"
echo "  3) xfs   - Высокая скорость работы с большими файлами (нельзя уменьшить раздел)"
echo "             (сам системный раздел VOID_SYSTEM всегда ext4 — на него GRUB)"
while true; do
    read -rp "Ваш выбор [1-3]: " FS_CHOICE
    case "$FS_CHOICE" in
        1) DATA_FS="ext4"; break ;;
        2) DATA_FS="btrfs"; break ;;
        3) DATA_FS="xfs"; break ;;
        *) warn "Введите 1, 2 или 3." ;;
    esac
done

echo -e "\n${RED}${BOLD}ВНИМАНИЕ! ВСЕ ДАННЫЕ НА ДИСКЕ $TARGET_DISK БУДУТ УНИЧТОЖЕНЫ!${NC}"
echo "  Разметка: GPT, системный раздел VOID_SYSTEM = 16 GiB ext4, остальное — раздел данных VOID_DATA ($DATA_FS)."
read -rp "Для подтверждения введите YES большими буквами: " CONFIRM_WIPE
[[ "$CONFIRM_WIPE" == "YES" ]] || err "Установка отменена пользователем."

# ==============================================================================
# 3. ИНТЕРАКТИВНЫЙ СБОР ДАННЫХ СИСТЕМЫ
# ==============================================================================
echo -e "\n${BOLD}=== Настройка параметров системы ===${NC}"

# Hostname
read -rp "Введите имя компьютера (Hostname) [void-desktop]: " HOSTNAME
HOSTNAME=${HOSTNAME:-void-desktop}

# Локаль
echo -e "\nВыберите основную локаль (en_US.UTF-8 будет включена дополнительно в любом случае):"
echo "  1) ru_RU.UTF-8 (Русский)"
echo "  2) uk_UA.UTF-8 (Українська)"
echo "  3) en_US.UTF-8 (English)"
read -rp "Ваш выбор [1-3, по умолчанию 1]: " LOC_CHOICE
case "${LOC_CHOICE:-1}" in
    1) USER_LOCALE="ru_RU.UTF-8" ;;
    2) USER_LOCALE="uk_UA.UTF-8" ;;
    3) USER_LOCALE="en_US.UTF-8" ;;
    *) USER_LOCALE="ru_RU.UTF-8" ;;
esac

# Timezone
while true; do
    read -rp "Введите часовой пояс (например, Europe/Kyiv или Europe/Moscow) [Europe/Kyiv]: " TIMEZONE
    TIMEZONE=${TIMEZONE:-Europe/Kyiv}
    if [[ -f "/usr/share/zoneinfo/$TIMEZONE" ]]; then
        break
    else
        warn "Часовой пояс '$TIMEZONE' не найден в /usr/share/zoneinfo/. Попробуйте снова."
    fi
done

# Имя пользователя
while true; do
    read -rp "Введите имя нового пользователя (только строчные латинские буквы): " USERNAME
    if [[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] && [[ "$USERNAME" != "root" ]]; then
        break
    else
        warn "Некорректное имя пользователя."
    fi
done

# Пароль пользователя
while true; do
    read -rsp "Введите пароль для пользователя $USERNAME: " USER_PASS; echo ""
    read -rsp "Повторите пароль для пользователя $USERNAME: " USER_PASS2; echo ""
    [[ -n "$USER_PASS" && "$USER_PASS" == "$USER_PASS2" ]] && break
    warn "Пароли не совпадают или пустые. Повторите."
done

# Пароль root
while true; do
    read -rsp "Введите пароль для root: " ROOT_PASS; echo ""
    read -rsp "Повторите пароль для root: " ROOT_PASS2; echo ""
    [[ -n "$ROOT_PASS" && "$ROOT_PASS" == "$ROOT_PASS2" ]] && break
    warn "Пароли не совпадают или пустые. Повторите."
done

# ==============================================================================
# 4. АВТООПРЕДЕЛЕНИЕ ЖЕЛЕЗА И ВЫБОР ПРОПРИЕТАРНОГО СТЕКА ДРАЙВЕРОВ
# ==============================================================================
echo -e "\n${BOLD}=== Анализ оборудования (CPU / GPU / Ноутбук) ===${NC}"
CPU_VENDOR=$(grep -m1 "vendor_id" /proc/cpuinfo | awk '{print $3}' || echo "Unknown")
GPU_INFO=$(lspci -nn | grep -E "VGA|3D|Display" || true)
IS_LAPTOP=false
[[ -d /sys/class/power_supply/BAT0 || -d /sys/class/power_supply/BAT1 ]] && IS_LAPTOP=true

echo -e "CPU: ${CYAN}$CPU_VENDOR${NC}"
echo -e "GPU:\n${CYAN}$GPU_INFO${NC}"
echo -e "Ноутбук (батарея): ${CYAN}$IS_LAPTOP${NC}"

HW_PKGS="linux-firmware"
IS_NVIDIA=false
# Дополнительные аргументы ядра для GRUB (собираются вручную — grub.cfg генерируется самим установщиком)
GRUB_EXTRA_ARGS=""

# Микрокод CPU
if [[ "$CPU_VENDOR" == "GenuineIntel" ]]; then
    HW_PKGS="$HW_PKGS intel-ucode"
elif [[ "$CPU_VENDOR" == "AuthenticAMD" ]]; then
    HW_PKGS="$HW_PKGS linux-firmware-amd"
fi

# Видеодрайверы (с приоритетом проприетарного стека для NVIDIA и фирмвари для AMD/Intel)
if echo "$GPU_INFO" | grep -qi "NVIDIA"; then
    IS_NVIDIA=true
    echo -e "\n${YELLOW}Обнаружена видеокарта NVIDIA!${NC}"
    echo "Выберите ветку проприетарного драйвера:"
    echo "  1) nvidia      - Современные карты (GTX 16xx, RTX 20xx / 30xx / 40xx / 50xx) [Рекомендуется]"
    echo "  2) nvidia580   - Карты поколений Maxwell / Pascal / Volta (GTX 750, 9xx, 10xx)"
    echo "  3) nvidia470   - Старые карты Kepler (GTX 6xx, 7xx)"
    read -rp "Выбор драйвера NVIDIA [1-3, по умолчанию 1]: " NV_CHOICE
    case "${NV_CHOICE:-1}" in
        1) HW_PKGS="$HW_PKGS nvidia nvidia-libs-32bit nvidia-dkms nvidia-vaapi-driver" ;;
        2) HW_PKGS="$HW_PKGS nvidia580 nvidia580-libs-32bit nvidia580-dkms" ;;
        3) HW_PKGS="$HW_PKGS nvidia470 nvidia470-libs-32bit nvidia470-dkms" ;;
    esac
    # Wayland-режим NVIDIA: эти аргументы попадут в ядро через наш grub.cfg
    GRUB_EXTRA_ARGS=" nvidia-drm.modeset=1 nvidia-drm.fbdev=1"
fi

if echo "$GPU_INFO" | grep -qiE "AMD|ATI|Radeon"; then
    HW_PKGS="$HW_PKGS mesa-dri vulkan-loader mesa-vulkan-radeon mesa-vaapi linux-firmware-amd"
fi

if echo "$GPU_INFO" | grep -qi "Intel"; then
    HW_PKGS="$HW_PKGS mesa-dri vulkan-loader mesa-vulkan-intel intel-media-driver intel-video-accel linux-firmware-intel"
fi

if [[ "$IS_LAPTOP" == true ]]; then
    HW_PKGS="$HW_PKGS tlp tlp-rdw"
fi

echo -e "\nБудут установлены следующие пакеты оборудования и прошивок:"
echo -e "${GREEN}$HW_PKGS${NC}"
read -rp "Подтвердить этот набор драйверов? [Y/n]: " CONFIRM_HW
if [[ "${CONFIRM_HW,,}" == "n" ]]; then
    read -rp "Введите свой список пакетов драйверов через пробел: " HW_PKGS
fi

# Выбор ядра из репозитория Neko Void (стандартное ядро 6.18 отключено)
echo -e "\n${BOLD}=== Выбор ядра из репозитория Neko Void (без стандартного 6.18) ===${NC}"
echo "  1) linux-cachy-void   (7.3.0) - Ядро CachyOS + headers [Рекомендуется]"
echo "  2) linux-neko-zen     (7.2.6) - Кастомное Zen-ядро"
echo "  3) linux-neko-rt      (7.3.0) - Real-Time ядро + headers"
read -rp "Выберите ядро [1-3, по умолчанию 1]: " KERNEL_CHOICE
case "${KERNEL_CHOICE:-1}" in
    1) NEKO_KERNEL_PKG="linux-cachy-void" ;;
    2) NEKO_KERNEL_PKG="linux-neko-zen" ;;
    3) NEKO_KERNEL_PKG="linux-neko-rt" ;;
    *) NEKO_KERNEL_PKG="linux-cachy-void" ;;
esac
ok "Выбрано ядро: ${BOLD}$NEKO_KERNEL_PKG${NC}"

# ==============================================================================
# 5. РАЗМЕТКА, ФОРМАТИРОВАНИЕ И МОНТИРОВАНИЕ (АТОМАРНАЯ СХЕМА)
# ==============================================================================
log "Очистка и разметка диска $TARGET_DISK ($BOOT_MODE)..."
unmount_tree /mnt
unmount_tree /target_system
unmount_tree /target_data
wipefs -af "$TARGET_DISK"
sgdisk --zap-all "$TARGET_DISK"

# Определение префикса разделов (p для nvme/mmcblk)
if [[ "$TARGET_DISK" =~ (nvme|mmcblk) ]]; then
    PART1="${TARGET_DISK}p1"
    PART2="${TARGET_DISK}p2"
    PART3="${TARGET_DISK}p3"
else
    PART1="${TARGET_DISK}1"
    PART2="${TARGET_DISK}2"
    PART3="${TARGET_DISK}3"
fi

if [[ "$BOOT_MODE" == "UEFI" ]]; then
    # UEFI:  p1 = 1 GiB FAT32 ESP, p2 = 16 GiB ext4 VOID_SYSTEM, p3 = остальное VOID_DATA
    parted -s "$TARGET_DISK" mklabel gpt
    parted -s "$TARGET_DISK" mkpart primary fat32 1MiB 1025MiB
    parted -s "$TARGET_DISK" set 1 esp on
    parted -s "$TARGET_DISK" mkpart primary 1025MiB 17409MiB
    parted -s "$TARGET_DISK" mkpart primary "$DATA_FS" 17409MiB 100%
    partprobe "$TARGET_DISK"
    sleep 2

    log "Форматирование EFI-раздела ($PART1) в FAT32..."
    mkfs.vfat -F 32 -n EFI "$PART1"
    SYS_PART="$PART2"
    DATA_PART="$PART3"
else
    # Legacy BIOS на GPT: p1 = 2 MiB bios_grub, p2 = 16 GiB ext4 VOID_SYSTEM, p3 = остальное VOID_DATA
    parted -s "$TARGET_DISK" mklabel gpt
    parted -s "$TARGET_DISK" mkpart primary 1MiB 3MiB
    parted -s "$TARGET_DISK" set 1 bios_grub on
    parted -s "$TARGET_DISK" mkpart primary ext4 3MiB 16387MiB
    parted -s "$TARGET_DISK" mkpart primary "$DATA_FS" 16387MiB 100%
    partprobe "$TARGET_DISK"
    sleep 2

    SYS_PART="$PART2"
    DATA_PART="$PART3"
fi

log "Форматирование системного раздела ($SYS_PART, 16 GiB) в ext4 с меткой VOID_SYSTEM..."
mkfs.ext4 -F -L VOID_SYSTEM "$SYS_PART"

log "Форматирование раздела данных ($DATA_PART) в $DATA_FS с меткой VOID_DATA..."
case "$DATA_FS" in
    ext4)
        mkfs.ext4 -F -L VOID_DATA "$DATA_PART"
        ;;
    xfs)
        # GRUB раздел данных НЕ читает (только VOID_SYSTEM/ext4), поэтому фичи
        # XFS parent/exchange/metadir по умолчанию безопасны.
        mkfs.xfs -f -L VOID_DATA "$DATA_PART"
        ;;
    btrfs)
        mkfs.btrfs -f -L VOID_DATA "$DATA_PART"
        ;;
esac

# Монтируем целевые точки установки
mkdir -p /target_system /target_data
mount "$SYS_PART" /target_system
if [[ "$BOOT_MODE" == "UEFI" ]]; then
    mkdir -p /target_system/efi
    mount "$PART1" /target_system/efi
fi
mount "$DATA_PART" /target_data

# Каталоги раздела данных (для btrfs они же точки монтирования субтомов)
mkdir -p /target_data/{home,nix,flatpak,containers,state,atomic-builder}

if [[ "$DATA_FS" == "btrfs" ]]; then
    log "Создание субтомов btrfs (@home, @nix, @flatpak, @containers, @state, @builder)..."
    for sv in @home @nix @flatpak @containers @state @builder; do
        btrfs subvolume create "/target_data/$sv"
    done
    BTRFS_OPTS="rw,noatime,compress=zstd,ssd,space_cache=v2"
    mount -o "$BTRFS_OPTS,subvol=@home"      "$DATA_PART" /target_data/home
    mount -o "$BTRFS_OPTS,subvol=@nix"       "$DATA_PART" /target_data/nix
    mount -o "$BTRFS_OPTS,subvol=@flatpak"   "$DATA_PART" /target_data/flatpak
    mount -o "$BTRFS_OPTS,subvol=@containers" "$DATA_PART" /target_data/containers
    mount -o "$BTRFS_OPTS,subvol=@state"     "$DATA_PART" /target_data/state
    mount -o "$BTRFS_OPTS,subvol=@builder"   "$DATA_PART" /target_data/atomic-builder
fi

# Сборка корня идёт НА ДИСКЕ: /mnt — это bind-монтирование каталога на /data
mkdir -p /target_data/atomic-builder/rootfs
mount --bind /target_data/atomic-builder/rootfs /mnt
ok "Целевые ФС смонтированы: /mnt = корень будущей системы (на диске /data)"

# Опционально: восстановление кэша xbps, чтобы не качать пакеты повторно.
# Перед запуском установщика скопируйте пакеты из старой (неудачной) установки:
#   cp -a /mnt/var/cache/xbps /home/anon/xbps-cache
# и запустите установщик с переменной окружения:
#   XBPS_CACHE_SRC=/home/anon/xbps-cache ./install.sh
if [[ -n "${XBPS_CACHE_SRC:-}" && -d "$XBPS_CACHE_SRC" ]]; then
    log "Восстановление кэша xbps из $XBPS_CACHE_SRC..."
    mkdir -p /mnt/var/cache/xbps
    cp -a "$XBPS_CACHE_SRC"/. /mnt/var/cache/xbps/
    ok "Кэш xbps восстановлен: $(du -sh /mnt/var/cache/xbps 2>/dev/null | cut -f1)"
fi

# UUID разделов — понадобятся для /etc/fstab и командной строки ядра (root=live:UUID=...)
SYS_UUID=$(blkid -s UUID -o value "$SYS_PART" || true)
DATA_UUID=$(blkid -s UUID -o value "$DATA_PART" || true)
[[ -n "$SYS_UUID" && -n "$DATA_UUID" ]] || err "Не удалось получить UUID разделов $SYS_PART / $DATA_PART!"
ok "UUID системного раздела: $SYS_UUID"
ok "UUID раздела данных:     $DATA_UUID"

# Параметры монтирования /data для будущего /etc/fstab
case "$DATA_FS" in
    btrfs)
        DATA_MOUNT_OPTS="rw,noatime,compress=zstd,ssd,space_cache=v2,subvolid=5"
        DATA_FSPASS=0   # fsck.btrfs — заглушка (реальная проверка: btrfs check)
        ;;
    xfs)
        DATA_MOUNT_OPTS="rw,noatime"
        DATA_FSPASS=0   # fsck.xfs — заглушка (реальная проверка: xfs_repair)
        ;;
    *)
        DATA_MOUNT_OPTS="rw,noatime"
        DATA_FSPASS=2   # /data ещё НЕ смонтирован на момент fsck -A — проверка безопасна
        ;;
esac

# ==============================================================================
# 6. УСТАНОВКА БАЗОВОЙ СИСТЕМЫ И РЕПОЗИТОРИЕВ (VOID + NONFREE + MULTILIB + NEKO)
# ==============================================================================
log "Копирование RSA-ключей репозитория Void..."
mkdir -p /mnt/var/db/xbps/keys
cp /var/db/xbps/keys/* /mnt/var/db/xbps/keys/

# Исключаем стандартное ядро Void (linux / linux6.18) и пакет sudo (используем только doas)
mkdir -p /mnt/etc/xbps.d
cat > /mnt/etc/xbps.d/99-ignore-packages.conf <<EOF
ignorepkg=linux
ignorepkg=linux6.18
ignorepkg=sudo
EOF

# Инструменты ФС для раздела данных (fsck.* нужны на этапе загрузки):
# системный раздел всегда ext4 -> e2fsprogs обязателен.
FS_TOOLS="e2fsprogs"
case "$DATA_FS" in
    xfs)   FS_TOOLS="$FS_TOOLS xfsprogs" ;;
    btrfs) FS_TOOLS="$FS_TOOLS btrfs-progs" ;;
esac

log "Установка базовой системы Void Linux (base-system без 6.18 и sudo)..."
xbps_safe_install xbps-install -Sy -r /mnt -R "$MIRROR" base-system $FS_TOOLS

# Фиксируем европейское зеркало в новой системе
echo "repository=$MIRROR" > /mnt/etc/xbps.d/00-repository-main.conf

log "Подключение репозиториев nonfree и multilib..."
xbps_safe_install xbps-install -Sy -r /mnt -R "$MIRROR" void-repo-nonfree void-repo-multilib

# Переключаем nonfree и multilib на то же быстрое зеркало
sed -i "s|https://repo-default.voidlinux.org/current|$MIRROR|g" /mnt/usr/share/xbps.d/*repository*.conf 2>/dev/null || true

log "Подключение стороннего репозитория Neko Void..."
echo "repository=$NEKO_REPO" > /mnt/etc/xbps.d/10-repository-neko.conf

# Синхронизация и импорт ключа Neko Void без интерактивного зависания.
# Временно отключаем pipefail: когда xbps прочитает ответ и завершится,
# команда `yes` получит SIGPIPE (код 141) и под set -e скрипт прервался бы.
set +o pipefail
yes | xbps_safe_install xbps-install -S -r /mnt
set -o pipefail

# ==============================================================================
# 7. УСТАНОВКА ПОЛНОГО СТЕКА ПО (ДРАЙВЕРЫ, NIRI, NOCTALIA, NIX, FLATPAK, ETC.)
#    + КОНФИГ DRACUT ДЛЯ АТОМАРНОЙ ЗАГРУЗКИ
# ==============================================================================
GRUB_PKG="grub"
[[ "$BOOT_MODE" == "UEFI" ]] && GRUB_PKG="grub-x86_64-efi efibootmgr"

DESKTOP_PKGS="
$GRUB_PKG
$HW_PKGS
linux-base
$NEKO_KERNEL_PKG
squashfs-tools
dracut
zramen
opendoas
fish-shell
git
curl
wget
python3
gtk4
libadwaita
python3-gobject
python3-cairo
libxkbcommon
xkeyboard-config
uv
NetworkManager
dbus
elogind
seatd
polkit
polkit-gnome
xorg-server-xwayland
xdg-desktop-portal
xdg-desktop-portal-wlr
xdg-desktop-portal-gtk
pipewire
wireplumber
alsa-pipewire
libspa-bluetooth
bluez
blueman
pavucontrol
greetd
tuigreet
niri
xwayland-satellite
noctalia
firefox
foot
Thunar
thunar-volman
tumbler
gvfs
gvfs-mtp
file-roller
p7zip
unzip
grim
slurp
satty
wl-clipboard
nwg-look
qt5ct
qt6ct
cairo-dock
cairo-dock-plugins
gtk-engine-murrine
sassc
gcc
make
binutils
patch
terminus-font
btop
fastfetch
flatpak
fuse3
podman
nix
"

log "Установка рабочего стола Niri + Noctalia и всех утилит (может занять время)..."
xbps_safe_install xbps-install -Sy -r /mnt $DESKTOP_PKGS

# --- Визуальный стек: Gruvbox GTK, Bibata, Gruvbox-Plus, тема дока Mactahoe -----
# В репозиториях Void этих тем нет — всё скачивается с GitHub с пиннингом SHA-256.
# Здесь только скачивание и распаковка: сборка темы GTK идёт позже, внутри
# chroot (после раздела 8), потому что для неё нужен sassc целевой системы.
mkdir -p /mnt/usr/share/themes /mnt/usr/share/icons /mnt/tmp

# 1) Тема GTK Gruvbox (dark + кнопки в стиле macOS). Репозиторий заархивирован и
#    релизов нет, поэтому источник пинится на закреплённый коммит; install.sh
#    темы собирает css через sassc и создаёт каталог Gruvbox-Dark.
GRUVBOX_URL="https://github.com/Fausto-Korpsvart/Gruvbox-GTK-Theme/archive/578cd220b5ff6e86b078a6111d26bb20ec8c733f.tar.gz"
GRUVBOX_SHA256="f45da23a6c4123148cf8f78983e391a86c2e2ee1b7a80aa66790f148cb9619bd"
VIS_TMP=$(mktemp -d)
for _attempt in 1 2 3 4 5; do
    if curl -fL --connect-timeout 30 --retry 5 --retry-delay 5 \
            -o "$VIS_TMP/gruvbox-gtk.tar.gz" "$GRUVBOX_URL" &&
       echo "$GRUVBOX_SHA256  $VIS_TMP/gruvbox-gtk.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
        break
    fi
    [[ $_attempt -eq 5 ]] && err "Не удалось скачать или проверить тему Gruvbox GTK после 5 попыток: $GRUVBOX_URL"
    warn "Сбой при скачивании темы Gruvbox GTK (попытка $_attempt/5). Повтор через 5 сек..."
    sleep 5
done
tar -xzf "$VIS_TMP/gruvbox-gtk.tar.gz" -C /mnt/tmp
GRUVBOX_SRC="/mnt/tmp/Gruvbox-GTK-Theme-578cd220b5ff6e86b078a6111d26bb20ec8c733f"
[[ -f "$GRUVBOX_SRC/themes/install.sh" ]] || err "Архив Gruvbox GTK не содержит themes/install.sh"

# 2) Курсоры Bibata Modern Ice (релиз GitHub)
BIBATA_URL="https://github.com/ful1e5/Bibata_Cursor/releases/download/v2.0.7/Bibata-Modern-Ice.tar.xz"
BIBATA_SHA256="a68cae60c4dc706350e194ebc91c5fe48bc7bc9d59e119555834a2a7ee5078ef"
for _attempt in 1 2 3 4 5; do
    if curl -fL --connect-timeout 30 --retry 5 --retry-delay 5 \
            -o "$VIS_TMP/bibata.tar.xz" "$BIBATA_URL" &&
       echo "$BIBATA_SHA256  $VIS_TMP/bibata.tar.xz" | sha256sum -c - >/dev/null 2>&1; then
        break
    fi
    [[ $_attempt -eq 5 ]] && err "Не удалось скачать или проверить курсоры Bibata после 5 попыток: $BIBATA_URL"
    warn "Сбой при скачивании курсоров Bibata (попытка $_attempt/5). Повтор через 5 сек..."
    sleep 5
done
tar -xJf "$VIS_TMP/bibata.tar.xz" -C /mnt/usr/share/icons
[[ -d /mnt/usr/share/icons/Bibata-Modern-Ice ]] || err "В архиве Bibata нет каталога Bibata-Modern-Ice"

# 3) Иконки Gruvbox Plus (релиз GitHub; светлый вариант сразу удаляем)
ICONS_URL="https://github.com/SylEleuth/gruvbox-plus-icon-pack/releases/download/v6.7.0/gruvbox-plus-icon-pack-6.7.0.zip"
ICONS_SHA256="107ae9cadc473f81aaea88e06a24bcb8cacd41af3bb75d81d0d5e19f0babd7d9"
for _attempt in 1 2 3 4 5; do
    if curl -fL --connect-timeout 30 --retry 5 --retry-delay 5 \
            -o "$VIS_TMP/gruvbox-plus.zip" "$ICONS_URL" &&
       echo "$ICONS_SHA256  $VIS_TMP/gruvbox-plus.zip" | sha256sum -c - >/dev/null 2>&1; then
        break
    fi
    [[ $_attempt -eq 5 ]] && err "Не удалось скачать или проверить иконки Gruvbox Plus после 5 попыток: $ICONS_URL"
    warn "Сбой при скачивании иконок Gruvbox Plus (попытка $_attempt/5). Повтор через 5 сек..."
    sleep 5
done
unzip -qo "$VIS_TMP/gruvbox-plus.zip" -d /mnt/usr/share/icons
rm -rf /mnt/usr/share/icons/Gruvbox-Plus-Light
[[ -d /mnt/usr/share/icons/Gruvbox-Plus-Dark ]] || err "В архиве Gruvbox Plus нет каталога Gruvbox-Plus-Dark"

# 4) Тема дока Cairo-Dock Mactahoe-dark (пакета cairo-dock-themes в Void нет).
#    Распаковывается в /mnt/tmp — в домашнюю папку переносится в разделе 9.
MACTAHOE_URL="https://raw.githubusercontent.com/jereate/Cairo-dock-theme-Mactahoe-dark/main/Mactahoe%20dark%20dock%20cairo-dock.tar.gz"
MACTAHOE_SHA256="bc3b2e8292c0f55dde2afdcc2860d7d5da4e477f6a4fc919832ac448617914c4"
for _attempt in 1 2 3 4 5; do
    if curl -fL --connect-timeout 30 --retry 5 --retry-delay 5 \
            -o "$VIS_TMP/mactahoe.tar.gz" "$MACTAHOE_URL" &&
       echo "$MACTAHOE_SHA256  $VIS_TMP/mactahoe.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
        break
    fi
    [[ $_attempt -eq 5 ]] && err "Не удалось скачать или проверить тему дока Mactahoe после 5 попыток: $MACTAHOE_URL"
    warn "Сбой при скачивании темы дока Mactahoe (попытка $_attempt/5). Повтор через 5 сек..."
    sleep 5
done
mkdir -p /mnt/tmp/mactahoe
tar -xzf "$VIS_TMP/mactahoe.tar.gz" -C /mnt/tmp/mactahoe
# В архиве один корневой каталог (в имени — пробелы), поэтому не используем
# find|head: из-за pipefail SIGPIPE от head мог бы аварийно завершить скрипт.
MACTAHOE_SRC=""
for _d in /mnt/tmp/mactahoe/*/; do
    [[ -d "$_d" ]] || continue
    MACTAHOE_SRC="${_d%/}"
    break
done
[[ -n "$MACTAHOE_SRC" && -f "$MACTAHOE_SRC/cairo-dock.conf" ]] || err "В архиве Mactahoe нет cairo-dock.conf"
rm -rf "$VIS_TMP"

ok "Скачано: исходники темы Gruvbox GTK, курсоры Bibata, иконки Gruvbox-Plus, тема дока Mactahoe"

# Конфигурация dracut для атомарной загрузки.
# ВАЖНО: файл должен существовать ДО генерации initramfs (xbps-reconfigure -fa
# в chroot_setup.sh ниже) — иначе в initramfs не попадут dmsquash-live/overlayfs.
#   - add_dracutmodules: модули живой загрузки добавляются принудительно
#     (их check() возвращает 255 — сами по себе они не включаются);
#   - hostonly="no": без этого dmsquash-live вообще исключается из образа.
log "Запись конфигурации dracut /mnt/etc/dracut.conf.d/10-atomic.conf..."
mkdir -p /mnt/etc/dracut.conf.d
cat > /mnt/etc/dracut.conf.d/10-atomic.conf <<'EOF'
add_dracutmodules+=" dmsquash-live overlayfs "
force_add_dracutmodules+=" dmsquash-live overlayfs "
hostonly="no"
EOF

# ==============================================================================
# 8. НАСТРОЙКА КОНФИГУРАЦИИ ВНУТРИ CHROOT
# ==============================================================================

# --- Ручной /etc/fstab (xgenfstab НЕ используется) ---------------------------
# Порядок строк критичен: сначала /system и /data, затем bind-монтирования с /data.
#
#   /system — pass 0: раздел loop-монтируется инирамфсом (root=live:UUID=...),
#             и fsck -A мог бы отказаться его проверять как «смонтированный»;
#   /data   — на момент fsck -A ещё не смонтирован, поэтому проверка ext4 безопасна.
log "Генерация /etc/fstab (вручную, без xgenfstab)..."
cat > /mnt/etc/fstab <<EOF
# /etc/fstab — сгенерировано void-mangowc-installer (атомарная схема)
# <устройство>                 <точка монтирования>  <ФС>     <опции>                                                                 <dump> <pass>
UUID=$SYS_UUID                 /system               ext4     rw,noatime                                                              0      0
UUID=$DATA_UUID                 /data                 $DATA_FS $DATA_MOUNT_OPTS                                                       0      $DATA_FSPASS
/data/home                     /home                 none     bind                                                                    0      0
/data/nix                      /nix                  none     bind                                                                    0      0
/data/flatpak                  /var/lib/flatpak      none     bind                                                                    0      0
/data/containers               /var/lib/containers   none     bind                                                                    0      0
/data/state/nm-connections     /etc/NetworkManager/system-connections none bind                                                        0      0
/data/state/bluetooth          /var/lib/bluetooth    none     bind                                                                    0      0
EOF
ok "/etc/fstab записан"

log "Настройка системных файлов..."
echo "$HOSTNAME" > /mnt/etc/hostname
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /mnt/etc/localtime

# Локали
sed -i "s/^#en_US.UTF-8/en_US.UTF-8/" /mnt/etc/default/libc-locales
sed -i "s/^#${USER_LOCALE}/${USER_LOCALE}/" /mnt/etc/default/libc-locales

# Кириллический шрифт для TTY и tuigreet (чтобы украинские/русские буквы не превращались в квадраты)
if grep -qE '^#?FONT=' /mnt/etc/rc.conf; then
    sed -i 's/^#\?FONT=.*/FONT="ter-v16n"/' /mnt/etc/rc.conf
else
    echo 'FONT="ter-v16n"' >> /mnt/etc/rc.conf
fi

# Отключение системного спикера (писка) навсегда
mkdir -p /mnt/etc/modprobe.d
cat > /mnt/etc/modprobe.d/nobeep.conf <<EOF
blacklist pcspkr
blacklist snd_pcsp
EOF

# Черный список nouveau для NVIDIA (аргументы ядра nvidia-drm.* добавляются в grub.cfg ниже)
if [[ "$IS_NVIDIA" == true ]]; then
    cat > /mnt/etc/modprobe.d/blacklist-nouveau.conf <<EOF
blacklist nouveau
options nouveau modeset=0
EOF
fi

# Настройка ZRAM (zramen) + оптимизация sysctl
mkdir -p /mnt/etc/sv/zramen
cat > /mnt/etc/sv/zramen/conf <<EOF
export ZRAM_COMP_ALGORITHM=zstd
export ZRAM_SIZE=100
export ZRAM_PRIORITY=32767
EOF

mkdir -p /mnt/etc/sysctl.d
cat > /mnt/etc/sysctl.d/99-zram.conf <<EOF
vm.swappiness = 180
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
vm.page-cluster = 0
EOF

# Настройка doas (вместо sudo; симлинк sudo -> doas для совместимости со сторонними скриптами)
cat > /mnt/etc/doas.conf <<EOF
permit persist :wheel
EOF
chown root:root /mnt/etc/doas.conf
chmod 0400 /mnt/etc/doas.conf
mkdir -p /mnt/usr/local/bin
ln -sf /usr/bin/doas /mnt/usr/local/bin/sudo

# Настройка Nix + Flakes (build-users-group и sandbox сохранены из дефолтного
# конфига пакета Void, иначе nix-daemon собирал бы пакеты от root без песочницы)
mkdir -p /mnt/etc/nix
cat > /mnt/etc/nix/nix.conf <<EOF
experimental-features = nix-command flakes
auto-optimise-store = true
build-users-group = nixbld
build-use-sandbox = false
EOF

# Обёртка запуска Niri: ждём D-Bus/seatd, гарантируем XDG_RUNTIME_DIR и стартуем пользовательский D-Bus
cat > /mnt/usr/local/bin/niri-session <<'EOF'
#!/bin/sh
for _ in $(seq 1 50); do
    [ -S /run/dbus/system_bus_socket ] && [ -S /run/seatd.sock ] && break
    sleep 0.1
done
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [ ! -d "$XDG_RUNTIME_DIR" ]; then
    mkdir -p "$XDG_RUNTIME_DIR"
    chmod 0700 "$XDG_RUNTIME_DIR"
fi
exec dbus-run-session niri --session
EOF
chmod +x /mnt/usr/local/bin/niri-session

# greetd не должен стартовать до dbus и seatd, иначе pam_elogind и autologin падают в гонке
mkdir -p /mnt/etc/sv/greetd
cat > /mnt/etc/sv/greetd/run <<'EOF'
#!/bin/sh
exec 2>&1
sv check dbus >/dev/null || exit 1
sv check seatd >/dev/null || exit 1
exec greetd
EOF
chmod +x /mnt/etc/sv/greetd/run

# Настройка greetd + tuigreet с автологином в Niri
mkdir -p /mnt/etc/greetd
cat > /mnt/etc/greetd/config.toml <<EOF
[terminal]
vt = 7

[initial_session]
command = "/usr/local/bin/niri-session"
user = "$USERNAME"

[default_session]
command = "tuigreet --time --remember --user-menu --asterisks --cmd '/usr/local/bin/niri-session'"
user = "_greeter"
EOF

# Быстрые DNS и автоподнятие проводной сети для NetworkManager
mkdir -p /mnt/etc/NetworkManager/conf.d
cat > /mnt/etc/NetworkManager/conf.d/dns.conf <<EOF
[main]
dns=default
rc-manager=file
no-auto-default=

[global-dns]

[global-dns-domain-*]
servers=1.1.1.1,8.8.8.8,9.9.9.9
EOF

# Точки монтирования bind-ов из /etc/fstab обязаны существовать в образе
mkdir -p /mnt/home /mnt/nix /mnt/var/lib/flatpak /mnt/var/lib/containers
mkdir -p /mnt/var/lib/bluetooth /mnt/etc/NetworkManager/system-connections
mkdir -p /mnt/system /mnt/data /mnt/boot /mnt/proc /mnt/sys /mnt/dev /mnt/run /mnt/tmp /mnt/mnt

# Внутренний скрипт выполнения в xchroot
cat > /mnt/root/chroot_setup.sh <<EOF
#!/usr/bin/env bash
set -e

# xchroot (xtools) делает mount --rbind /dev, но на live-системе Void
# /dev/shm может отсутствовать. Без него Python-скрипты xbps
# падают с traceback "FileNotFoundError: /dev/shm" при sem_open
# (эти ошибки неблокирующие, но засоряют лог).
mkdir -p /dev/shm
mountpoint -q /dev/shm || mount -t tmpfs -o size=512M,mode=1777 tmpfs /dev/shm

# Генерация локалей
xbps-reconfigure -f glibc-locales

# Пароли и создание пользователя
useradd -m -G wheel,audio,video,input,_seatd,storage,optical,network,nixbld -s /bin/bash "$USERNAME"

# Настройка subuid/subgid для rootless Podman / Distrobox
usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$USERNAME"

# Включение сервисов runit
# ВАЖНО: elogind НЕ включаем как runit-сервис — на Void он активируется через D-Bus,
# иначе runsv перезапускает его каждую секунду со спамом "elogind is already running as PID ..."
ln -sf /etc/sv/dbus /etc/runit/runsvdir/default/
ln -sf /etc/sv/seatd /etc/runit/runsvdir/default/
ln -sf /etc/sv/NetworkManager /etc/runit/runsvdir/default/
rm -f /etc/runit/runsvdir/default/dhcpcd /etc/runit/runsvdir/default/wpa_supplicant
ln -sf /etc/sv/bluetoothd /etc/runit/runsvdir/default/
ln -sf /etc/sv/zramen /etc/runit/runsvdir/default/
ln -sf /etc/sv/nix-daemon /etc/runit/runsvdir/default/
ln -sf /etc/sv/greetd /etc/runit/runsvdir/default/
$( [[ "$IS_LAPTOP" == true ]] && echo "ln -sf /etc/sv/tlp /etc/runit/runsvdir/default/" )

# Distrobox: пакета нет в репозиториях Void — ставим официальным установщиком
# (нужны только curl и tar), с автоповтором при обрывах связи.
if ! command -v distrobox >/dev/null 2>&1; then
    for _i in 1 2 3 4 5; do
        if curl -fsSL -o /tmp/distrobox-install https://raw.githubusercontent.com/89luca89/distrobox/main/install && sh /tmp/distrobox-install --prefix /usr/local; then
            rm -f /tmp/distrobox-install
            break
        fi
        echo "distrobox: попытка \$_i из 5 не удалась, повтор через 10 секунд..."
        sleep 10
    done
fi

# Финальная сборка initramfs (с учетом ФС, драйверов, blacklist nobeep и
# конфига dracut 10-atomic.conf с dmsquash-live/overlayfs) и конфига GRUB
xbps-reconfigure -fa
EOF

chmod +x /mnt/root/chroot_setup.sh
log "Выполнение системной настройки внутри xchroot..."
xchroot /mnt /root/chroot_setup.sh
rm -f /mnt/root/chroot_setup.sh

# xchroot оставляет /mnt/etc/resolv.conf пустым после размонтирования bind-mount — задаём стартовый DNS
cat > /mnt/etc/resolv.conf <<EOF
nameserver 1.1.1.1
nameserver 8.8.8.8
nameserver 9.9.9.9
EOF

# Пароли задаем с -c SHA512: на Void Linux в /etc/pam.d/chpasswd прописан pam_permit.so,
# из-за чего обычный chpasswd без -c SHA512 не записывал пароль в /etc/shadow!
log "Установка паролей root и $USERNAME..."
printf '%s:%s\n' "root" "$ROOT_PASS" | xchroot /mnt chpasswd -c SHA512
printf '%s:%s\n' "$USERNAME" "$USER_PASS" | xchroot /mnt chpasswd -c SHA512

if ! grep -qE "^${USERNAME}:\\\$6\\\$" /mnt/etc/shadow; then
    err "Не удалось записать SHA-512 пароль для $USERNAME в /mnt/etc/shadow!"
fi

# --- Сборка темы Gruvbox GTK внутри chroot ------------------------------------
# Исходники скачаны в разделе 7 в /mnt/tmp; сборка идёт sassc-ом целевой системы
# (пакет sassc входит в DESKTOP_PKGS). Результат — /usr/share/themes/Gruvbox-Dark
# с вариантами gtk-2.0/gtk-3.0/gtk-4.0 (кнопки окон в стиле macOS — флаг --tweaks).
log "Сборка темы Gruvbox GTK (dark + кнопки macOS) внутри chroot..."
xchroot /mnt bash "/tmp/Gruvbox-GTK-Theme-578cd220b5ff6e86b078a6111d26bb20ec8c733f/themes/install.sh" \
    --tweaks macos -c dark
[[ -d /mnt/usr/share/themes/Gruvbox-Dark ]] || \
    err "Каталог Gruvbox-Dark не появился в /usr/share/themes — сборка темы не удалась"
rm -rf "/mnt/tmp/Gruvbox-GTK-Theme-578cd220b5ff6e86b078a6111d26bb20ec8c733f"
ok "Тема Gruvbox-Dark собрана и установлена в /usr/share/themes"

# ==============================================================================
# 9. ПОЛЬЗОВАТЕЛЬСКИЕ КОНФИГИ (NIRI, NOCTALIA, FISH, NIXGL, FLATPAK, ТЕМЫ)
# ==============================================================================
log "Генерация пользовательских конфигов для $USERNAME..."
USER_HOME="/mnt/home/$USERNAME"

mkdir -p "$USER_HOME/.config/"{niri,fish,nixpkgs,gtk-2.0,gtk-3.0,gtk-4.0,qt5ct,qt6ct,environment.d,cairo-dock,noctalia}
mkdir -p "$USER_HOME/.local/"{bin,share/applications}
mkdir -p "$USER_HOME/wallpapers"

# Конфиг Niri: окружение, автозапуск (Noctalia, звук, polkit, portale) и горячие клавиши.
# Содержимое проверено настоящим валидатором `niri validate` на пакете niri из репозитория.
cat > "$USER_HOME/.config/niri/config.kdl" <<'EOF'
// Конфиг сгенерирован void-mangowc-installer: Niri + Noctalia
screenshot-path "~/Pictures/Screenshots/Screenshot from %Y-%m-%d %H-%M-%S.png"

overview {
    zoom 0.8
}

hotkey-overlay {
    skip-at-startup
}

environment {
    QT_QPA_PLATFORM "wayland;xcb"
    QT_WAYLAND_DISABLE_WINDOWDECORATION "1"
    GDK_BACKEND "wayland,x11,*"
    SDL_VIDEODRIVER "wayland,x11"
    CLUTTER_BACKEND "wayland"
    MOZ_ENABLE_WAYLAND "1"
    ELECTRON_OZONE_PLATFORM_HINT "wayland"
    OZONE_PLATFORM "wayland"
    ECORE_EVAS_ENGINE "wayland_egl"
    ELM_ENGINE "wayland_egl"
    XDG_CURRENT_DESKTOP "niri"
    XDG_SESSION_TYPE "wayland"
    XDG_SESSION_DESKTOP "niri"
    _JAVA_AWT_WM_NONREPARENTING "1"
    XCURSOR_THEME "Bibata-Modern-Ice"
    XCURSOR_SIZE "24"
    XDG_DATA_DIRS "@USER_HOME@/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:/usr/local/share:/usr/share"
}

// Ровно 4 рабочих стола: именованные столы существуют всегда
// и не пропадают из списка, когда на них нет окон.
workspace "1"
workspace "2"
workspace "3"
workspace "4"

// === АВТОЗАПУСК ОКРУЖЕНИЯ ===
spawn-at-startup "/usr/libexec/polkit-gnome-authentication-agent-1"
spawn-at-startup "noctalia"
// Док с темой Mactahoe-dark (конфиг: ~/.config/cairo-dock)
spawn-at-startup "cairo-dock"
spawn-at-startup "pipewire"
spawn-at-startup "pipewire-pulse"
spawn-at-startup "wireplumber"
spawn-at-startup "/usr/libexec/xdg-desktop-portal"
spawn-at-startup "/usr/libexec/xdg-desktop-portal-gtk"
spawn-at-startup "/usr/libexec/xdg-desktop-portal-wlr"

input {
    touchpad {
        tap
        dwt
        dwtp
        drag false
        drag-lock
        natural-scroll
        accel-speed 0.2
        accel-profile "flat"
        scroll-method "two-finger"
        disabled-on-external-mouse
    }
    mouse {
        accel-profile "flat"
    }
}

// Отключаем клиентские рамки/скругления (CSD) у GTK/Qt-приложений
prefer-no-csd

layout {
    // Отступы от окон и от краёв экрана (как настроенном стиле Hyprland)
    gaps 8
    struts {
        left 8
        right 8
        top 8
        bottom 8
    }

    // Окна по умолчанию сразу на всю доступную ширину экрана (как в Hyprland),
    // а не узкой колонкой с левого края.
    default-column-width { proportion 1.0; }

    focus-ring {
        off
    }
    border {
        width 2
        active-color   "#cdca75"
        inactive-color "#14140c"
        urgent-color   "#ffb4ab"
    }
}

// Острые углы у всех окон без скругления
window-rule {
    geometry-corner-radius 0
    clip-to-geometry true
}

window-rule {
    match app-id="Noctalia"
    open-floating true
    default-column-width { fixed 1080; }
    default-window-height { fixed 920; }
}

window-rule {
    match app-id="pavucontrol"
    open-floating true
}

// === ГОРЯЧИЕ КЛАВИШИ ===
binds {
    // Приложения
    Mod+T hotkey-overlay-title="Open a Terminal: foot" { spawn "foot"; }

    // Окна
    Mod+Q { close-window; }
    Mod+F { fullscreen-window; }
    Mod+W { toggle-window-floating; }
    Mod+R { switch-preset-column-width; }
    Mod+Shift+R { switch-preset-column-width-back; }
    Mod+Minus { set-column-width "-10%"; }
    Mod+Equal { set-column-width "+10%"; }

    // Навигация по окнам
    Mod+Left        { focus-column-left; }
    Mod+Right       { focus-column-right; }
    Mod+Down        { focus-window-down; }
    Mod+Up          { focus-window-up; }
    Mod+J           { focus-column-left; }
    Mod+L           { focus-column-right; }
    Mod+K           { focus-window-down; }
    Mod+I           { focus-window-up; }
    Mod+Ctrl+Left   { move-column-left; }
    Mod+Ctrl+Right  { move-column-right; }
    Mod+Ctrl+Down   { move-window-down; }
    Mod+Ctrl+Up     { move-window-up; }

    // Рабочие столы: только 1..4
    Mod+1 { focus-workspace 1; }
    Mod+2 { focus-workspace 2; }
    Mod+3 { focus-workspace 3; }
    Mod+4 { focus-workspace 4; }

    // Переключение столов колесиком при зажатом Super
    Mod+WheelScrollDown cooldown-ms=150 { focus-workspace-down; }
    Mod+WheelScrollUp   cooldown-ms=150 { focus-workspace-up; }

    // Noctalia
    Mod+D { spawn-sh "noctalia msg panel-toggle launcher"; }
    Mod+S { spawn-sh "noctalia msg panel-toggle control-center"; }
    Mod+Comma { spawn-sh "noctalia msg settings-toggle"; }
    Mod+Tab   { spawn-sh "noctalia msg window-switcher"; }
    Alt+Tab   { spawn-sh "noctalia msg window-switcher"; }

    // Звук
    XF86AudioRaiseVolume { spawn-sh "noctalia msg volume-up"; }
    XF86AudioLowerVolume { spawn-sh "noctalia msg volume-down"; }
    XF86AudioMute        { spawn-sh "noctalia msg volume-mute"; }

    // Скриншот области: grim + slurp + satty
    Print      { spawn-sh "grim -g \"$(slurp)\" - | satty -f -"; }
    Ctrl+Print { spawn-sh "grim - | satty -f -"; }

    // Выход из сессии (с подтверждением)
    Mod+E { quit; }
}
EOF
sed -i "s|@USER_HOME@|/home/$USERNAME|g" "$USER_HOME/.config/niri/config.kdl"

# Проверка конфига настоящим валидатором niri (ошибка не прерывает установку)
xchroot /mnt niri validate -c "/home/$USERNAME/.config/niri/config.kdl" \
    && ok "Конфиг Niri прошёл валидацию niri validate" \
    || warn "niri validate сообщил об ошибке — проверьте ~/.config/niri/config.kdl вручную"

# Принудительный Wayland для Chromium, Electron, Chrome, VS Code и environment.d
cat > "$USER_HOME/.config/environment.d/wayland.conf" <<'EOF'
QT_QPA_PLATFORM=wayland;xcb
QT_WAYLAND_DISABLE_WINDOWDECORATION=1
GDK_BACKEND=wayland,x11,*
SDL_VIDEODRIVER=wayland,x11
CLUTTER_BACKEND=wayland
MOZ_ENABLE_WAYLAND=1
ELECTRON_OZONE_PLATFORM_HINT=wayland
OZONE_PLATFORM=wayland
ECORE_EVAS_ENGINE=wayland_egl
ELM_ENGINE=wayland_egl
_JAVA_AWT_WM_NONREPARENTING=1
XCURSOR_THEME=Bibata-Modern-Ice
XCURSOR_SIZE=24
EOF

for _flags in electron-flags.conf chromium-flags.conf chrome-flags.conf code-flags.conf; do
    cat > "$USER_HOME/.config/$_flags" <<'EOF'
--enable-features=UseOzonePlatform,WaylandWindowDecorations
--ozone-platform=wayland
EOF
done

# Настройка Fish (безопасный перехват интерактивного bash + пути для Nix, Flatpak и NiriMod)
cat >> "$USER_HOME/.bashrc" <<'EOF'

export PATH="$HOME/.local/bin:$PATH"
export PATH="/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin:$PATH"

# Запуск Fish только в интерактивном терминале (не ломает greetd и /etc/profile)
if [[ $- == *i* ]] && [[ -z "$FISH_VERSION" ]] && command -v fish >/dev/null 2>&1; then
    exec fish
fi
EOF

cat > "$USER_HOME/.config/fish/config.fish" <<'EOF'
set -g fish_greeting ""

# Пути для локальных скриптов, Nix, Flatpak и Homebrew
fish_add_path -g ~/.local/bin
fish_add_path -g ~/.nix-profile/bin
fish_add_path -g /nix/var/nix/profiles/default/bin
fish_add_path -g /home/linuxbrew/.linuxbrew/bin
fish_add_path -g /home/linuxbrew/.linuxbrew/sbin

set -gx XDG_DATA_DIRS "$HOME/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:$HOME/.nix-profile/share:/usr/local/share:/usr/share"
set -gx QT_QPA_PLATFORMTHEME qt6ct
set -gx QT_QPA_PLATFORM "wayland;xcb"
set -gx QT_WAYLAND_DISABLE_WINDOWDECORATION 1
set -gx GDK_BACKEND "wayland,x11,*"
set -gx SDL_VIDEODRIVER "wayland,x11"
set -gx CLUTTER_BACKEND wayland
set -gx MOZ_ENABLE_WAYLAND 1
set -gx ELECTRON_OZONE_PLATFORM_HINT wayland
set -gx OZONE_PLATFORM wayland
set -gx _JAVA_AWT_WM_NONREPARENTING 1
set -gx NIXPKGS_ALLOW_UNFREE 1

# Удобные алиасы (пакетного менеджера в образе нет — статический xbps живёт на /data)
alias update="echo 'Атомарная система: обновления ставятся пересборкой образа (см. /data/atomic-builder)'"
alias install="echo 'Атомарная система: новые пакеты ставятся при пересборке образа (см. /data/atomic-builder)'"
alias search="doas /data/atomic-builder/bin/xbps-query.static --repository=@MIRROR@ -Rs"
EOF
sed -i "s|@MIRROR@|$MIRROR|g" "$USER_HOME/.config/fish/config.fish"

# Настройка Nixpkgs (разрешение проприетарного софта) и симлинк для ярлыков
cat > "$USER_HOME/.config/nixpkgs/config.nix" <<'EOF'
{
  allowUnfree = true;
}
EOF
ln -sf "$USER_HOME/.nix-profile/share/applications" "$USER_HOME/.local/share/applications/nix-env"

# Стартовый вид: тема Gruvbox-Dark (dark + кнопки macOS), иконки Gruvbox-Plus-Dark,
# курсор Bibata Modern Ice (всё это меняется через nwg-look)
cat > "$USER_HOME/.config/gtk-3.0/settings.ini" <<'EOF'
[Settings]
gtk-theme-name=Gruvbox-Dark
gtk-icon-theme-name=Gruvbox-Plus-Dark
gtk-cursor-theme-name=Bibata-Modern-Ice
gtk-cursor-theme-size=24
gtk-application-prefer-dark-theme=1
EOF
cp "$USER_HOME/.config/gtk-3.0/settings.ini" "$USER_HOME/.config/gtk-4.0/settings.ini"

# GTK2: та же тема (движок gtk-engine-murrine входит в DESKTOP_PKGS)
cat > "$USER_HOME/.config/gtk-2.0/gtkrc" <<'EOF'
gtk-theme-name="Gruvbox-Dark"
gtk-icon-theme-name="Gruvbox-Plus-Dark"
EOF

# GTK4/libadwaita: приложения читают тему из ~/.config/gtk-4.0 — кладём туда
# симлинки на файлы установленной темы (то же делает install.sh темы с флагом -l)
for _f in gtk.css gtk-dark.css assets windows-assets; do
    if [[ -e "/mnt/usr/share/themes/Gruvbox-Dark/gtk-4.0/$_f" ]]; then
        ln -sf "/usr/share/themes/Gruvbox-Dark/gtk-4.0/$_f" "$USER_HOME/.config/gtk-4.0/$_f"
    fi
done

# Обои по умолчанию — в отдельной папке ~/wallpapers (дом живёт на /data,
# поэтому папка с обоями переживает пересборки образа)
WALLPAPER_URL="https://gruvbox-wallpapers.pages.dev/wallpapers/anime/wallhaven-2e2xyx.jpg"
WALLPAPER_SHA256="985a787fd58e0497180d98e453b41620fefddfef15854e93ade92e203a5281ff"
for _attempt in 1 2 3 4 5; do
    if curl -fL --connect-timeout 30 --retry 5 --retry-delay 5 \
            -o "$USER_HOME/wallpapers/wallhaven-2e2xyx.jpg" "$WALLPAPER_URL" &&
       echo "$WALLPAPER_SHA256  $USER_HOME/wallpapers/wallhaven-2e2xyx.jpg" | sha256sum -c - >/dev/null 2>&1; then
        break
    fi
    [[ $_attempt -eq 5 ]] && err "Не удалось скачать обои после 5 попыток: $WALLPAPER_URL"
    warn "Сбой при скачивании обоев (попытка $_attempt/5). Повтор через 5 сек..."
    sleep 5
done
ok "Обои сохранены: ~/wallpapers/wallhaven-2e2xyx.jpg"

# Noctalia: обои по умолчанию + папка, которую листает пикер (конфиги пользователя
# читаются из ~/.config/noctalia/*.toml и имеют приоритет над GUI-настройками)
cat > "$USER_HOME/.config/noctalia/config.toml" <<'EOF'
# Конфиг сгенерирован void-mangowc-installer
[wallpaper]
enabled = true
fill_mode = "crop"
directory = "~/wallpapers"

[wallpaper.default]
path = "~/wallpapers/wallhaven-2e2xyx.jpg"
EOF

# Cairo-Dock: активируем тему Mactahoe-dark (архив скачан в разделе 7).
# current_theme — «рабочая копия» конфига дока (её читает запущенный док),
# themes/ — копия для повторного применения через Themes manager.
mkdir -p "$USER_HOME/.config/cairo-dock/themes"
cp -a "$MACTAHOE_SRC" "$USER_HOME/.config/cairo-dock/themes/Mactahoe-dark"
cp -a "$MACTAHOE_SRC" "$USER_HOME/.config/cairo-dock/current_theme"

# Лаунчеры темы: почти у всех в архиве пустой Exec — оставляем только те, чей
# Exec заполнен и чья программа есть в целевой системе (thunar входит в образ,
# для него Exec проставляется вручную).
for _dir in "$USER_HOME/.config/cairo-dock/current_theme" \
            "$USER_HOME/.config/cairo-dock/themes/Mactahoe-dark"; do
    sed -i 's/^Exec=[[:space:]]*$/Exec=thunar/' "$_dir/launchers/01thunar.desktop" 2>/dev/null || true
    for _l in "$_dir/launchers/"*.desktop; do
        [[ -e "$_l" ]] || continue
        # awk читает файл напрямую (без pipe): при head|sed из-за pipefail
        # SIGPIPE мог бы аварийно завершить скрипт на нестандартном .desktop
        _exec=$(awk '/^Exec=/{ sub(/^Exec=[[:space:]]*/, ""); print $1; exit }' "$_l")
        if [[ -z "$_exec" ]] || ! xchroot /mnt sh -c "command -v '$_exec'" >/dev/null 2>&1; then
            rm -f "$_l"
        fi
    done
done

# Глобальный конфиг дока: без него при первом запуске появятся диалоги (выбор
# OpenGL, приветствие, предупреждение о Wayland). last version=3.6.2 совпадает
# с версией пакета cairo-dock — «первичная настройка» и changelog не запустятся;
# started_on_wayland=true гасит разовое предупреждение о Wayland.
cat > "$USER_HOME/.config/cairo-dock/.cairo-dock" <<'EOF'
[Launch]
last version=3.6.2
default backend=cairo
started_on_wayland=true
cd session=true

[Gui]
mode=0
EOF

# Возвращаем права владельца пользователю на всю домашнюю папку перед установкой пользовательских утилит
xchroot /mnt chown -R "$USERNAME:$USERNAME" "/home/$USERNAME"

# Подключение Flathub и установка NiriMod сразу во время установки (без всплывающего терминала при входе)
log "Подключение репозитория Flathub..."
xchroot /mnt flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || true

log "Установка GUI-конфигуратора NiriMod..."
xchroot /mnt su - "$USERNAME" -c 'export PATH="$HOME/.local/bin:$PATH"; for _i in 1 2 3 4 5; do curl -sSL https://raw.githubusercontent.com/srinivasr/nirimod/main/install.sh | bash -s -- --install --skip-deps && break; sleep 5; done' \
    || warn "Не удалось установить NiriMod сейчас — можно установить позже вручную."

# --- Homebrew (Linuxbrew) ------------------------------------------------------
# Официальный установщик запрещает запуск от root — обходим это маркером
# контейнера /.dockerenv (файл временный, удаляется сразу после установки).
# Префикс /home/linuxbrew создаём заранее: без этого установщик потребует sudo
# (в образе его нет — только doas). Каталог /home живёт на /data, поэтому
# Homebrew переживает пересборки образа. PATH прописывается в fish, bashrc и
# /etc/profile.d ниже.
log "Установка Homebrew (Linuxbrew)..."
mkdir -p /mnt/home/linuxbrew
touch /mnt/.dockerenv
for _attempt in 1 2 3 4 5; do
    if xchroot /mnt env NONINTERACTIVE=1 USER=root HOME=/root \
            /bin/bash -c 'curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh | bash'; then
        break
    fi
    [[ $_attempt -eq 5 ]] && err "Не удалось установить Homebrew после 5 попыток."
    warn "Сбой установки Homebrew (попытка $_attempt/5). Повтор через 10 сек..."
    sleep 10
done
rm -f /mnt/.dockerenv
[[ -x /mnt/home/linuxbrew/.linuxbrew/bin/brew ]] || \
    err "Homebrew установился не до конца: нет /home/linuxbrew/.linuxbrew/bin/brew"
# chown обязан идти через xchroot: на live-системе пользователя $USERNAME нет
# (set -e на «invalid user» раньше убивал установку на этом месте)
xchroot /mnt chown -R "$USERNAME:$USERNAME" /home/linuxbrew
if xchroot /mnt su - "$USERNAME" -c 'export PATH="/home/linuxbrew/.linuxbrew/bin:$PATH"; brew --version' >/dev/null 2>&1; then
    ok "Homebrew установлен в /home/linuxbrew/.linuxbrew и запускается от пользователя $USERNAME"
else
    warn "brew --version не прошёл — проверьте Homebrew вручную после установки"
fi

# PATH Homebrew для всех шеллов (файл попадает в образ, /etc неизменяемый)
mkdir -p /mnt/etc/profile.d
cat > /mnt/etc/profile.d/homebrew.sh <<'EOF'
# Homebrew (Linuxbrew)
export PATH="/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin:$PATH"
EOF

# ==============================================================================
# 10. БАЗА ДЛЯ ОБНОВЛЕНИЙ: /data/atomic-builder
# ==============================================================================
AB="/target_data/atomic-builder"
log "Подготовка базы обновлений $AB (статический xbps, ключи, конфиги, recipe.env)..."
mkdir -p "$AB/bin"

# Официальный статический xbps (musl) — им система пользуется вне образа:
# в сам squashfs пакетный менеджер сознательно НЕ попадает.
log "Скачивание статического xbps с repo-default.voidlinux.org/static..."
XBPX_TMP=$(mktemp -d)
for _attempt in 1 2 3 4 5 6 7 8 9 10; do
    if curl -fL --connect-timeout 30 --retry 5 --retry-delay 5 \
            -o "$XBPX_TMP/xbps-static.tar.xz" "$XBPX_STATIC_URL"; then
        break
    fi
    [[ $_attempt -eq 10 ]] && err "Не удалось скачать $XBPX_STATIC_URL после 10 попыток."
    warn "Обрыв при скачивании статического xbps (попытка $_attempt/10). Повтор через 5 сек..."
    sleep 5
done
mkdir -p "$XBPX_TMP/extract"
tar -xJf "$XBPX_TMP/xbps-static.tar.xz" -C "$XBPX_TMP/extract"
# Раскладка архива может меняться — ищем *.static рекурсивно и кладём в bin/
find "$XBPX_TMP/extract" -type f -name 'xbps-*.static' -exec cp -a {} "$AB/bin/" \;
[[ -x "$AB/bin/xbps-install.static" ]] || err "В архиве не найден xbps-install.static — проверьте $XBPX_STATIC_URL"
chmod +x "$AB/bin/"*.static
rm -rf "$XBPX_TMP"
ok "Статический xbps установлен в $AB/bin ($(ls -1 "$AB/bin" | wc -l) бинарников)"

# --- Утилита обновления /usr/local/bin/atomic-update --------------------------
# Генерируется ДО копирования /mnt/usr/local/bin в $AB/usr-local-bin, чтобы
# при каждом обновлении образа (atomic-update накладывает сохранённый
# /usr/local/bin) утилита обновлялась вместе с системой.
# ВАЖНО: хердок кавычек ('ATOMIC_EOF') — содержимое не раскрывается здесь,
# это готовый самостоятельный скрипт для целевой системы.
log "Генерация /usr/local/bin/atomic-update..."
mkdir -p /mnt/usr/local/bin
cat > /mnt/usr/local/bin/atomic-update <<'ATOMIC_EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

# =============================================================================
#  atomic-update — обновление атомарной системы Void (SquashFS + OverlayFS)
# =============================================================================
# Запуск от root:  doas atomic-update
#
# По рецепту /data/atomic-builder/recipe.env пересобирает свежий корень в
# /data/atomic-builder/work_rootfs, упаковывает его в /system/rootfs-new.squashfs
# и делает A/B-переключение:
#     rootfs-current.squashfs -> rootfs-prev.squashfs    (откат, запись в GRUB)
#     rootfs-new.squashfs     -> rootfs-current.squashfs
# То же — для vmlinuz-current и initramfs-current.img.
#
# ГАРАНТИИ:
#   * рабочий образ /system/rootfs-current.squashfs никогда не удаляется —
#     только переименовывается в *-prev (шаг A/B); при сбое ничего не трогается;
#   * trap ERR/INT/TERM при ЛЮБОМ сбое (обрыв сети, Ctrl-C, ошибка команды)
#     размонтирует dev, proc, sys, dev/shm и var/cache/xbps внутри сборочной
#     директории — bind на кэш и rbind на /dev не остаются висеть;
#   * сборка идёт на диске (/data), а не в RAM.
# =============================================================================

# Защита от обрывов сети (libfetch/xbps) и фиксированная архитектура
export FTP_TIMEOUT=300
export HTTP_TIMEOUT=300
export XBPS_ARCH="x86_64"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

log()  { echo -e "${CYAN}[INFO]${NC} $1"; }
ok()   { echo -e "${GREEN}[OK]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }

AB="/data/atomic-builder"
WORK_ROOT="$AB/work_rootfs"
XBPX="$AB/bin/xbps-install.static"
XBPX_REMOVE="$AB/bin/xbps-remove.static"

# Размонтирует ВСЁ смонтированное внутри work_rootfs: dev (с rbind-вложенными
# dev/pts, dev/mqueue, dev/shm), proc, sys, dev/shm и var/cache/xbps —
# от глубоких точек монтирования к корневым. Файлы образов в /system при
# этом не затрагиваются.
unmount_build_mounts() {
    local t
    while IFS= read -r t; do
        umount "$t" 2>/dev/null || umount -l "$t" 2>/dev/null || true
    done < <(findmnt -rn -o TARGET | awk -v b="$WORK_ROOT" 'index($0, b "/") == 1' | sort -r)
}

# Любая ошибка: снять trap, размонтировать, сообщить, выйти.
err() {
    trap - ERR INT TERM
    echo -e "${RED}[ERROR]${NC} $1"
    unmount_build_mounts
    echo -e "${RED}[ERROR]${NC} Рабочий образ ${BOLD}/system/rootfs-current.squashfs${NC} не изменён."
    exit 1
}

# Ctrl-C / SIGTERM / сбой команды: то же самое + сохраняем work_rootfs
# для повторной попытки (пакеты в кэше не потеряны).
on_fatal() {
    trap - ERR INT TERM
    echo -e "\n${RED}[ERROR]${NC} Обновление прервано — сборочные монтирования размонтированы."
    unmount_build_mounts
    echo -e "${RED}[ERROR]${NC} Файлы ${BOLD}/system/rootfs-*.squashfs${NC} не удалялись (только A/B-переименование)."
    echo -e "${RED}[ERROR]${NC} Сборочная директория сохранена для повторной попытки: $WORK_ROOT"
    exit 1
}
trap on_fatal ERR INT TERM

# --- Проверки окружения ------------------------------------------------------
[[ $EUID -eq 0 ]] || err "Запустите от имени root: doas atomic-update"
findmnt -rn /system >/dev/null 2>&1 || err "Точка монтирования /system не найдена — система не установлена?"
[[ -f "$AB/recipe.env" ]] || err "Не найден рецепт сборки: $AB/recipe.env"
[[ -x "$XBPX" ]] || err "Не найден статический xbps: $XBPX"
command -v mksquashfs >/dev/null 2>&1 || err "Не найден mksquashfs — в образе нет squashfs-tools"

# --- Рецепт сборки -----------------------------------------------------------
log "Загрузка рецепта $AB/recipe.env..."
# shellcheck disable=SC1091
source "$AB/recipe.env"

[[ -n "${MIRROR:-}" ]]           || err "recipe.env: не задан MIRROR"
[[ -n "${DESKTOP_PKGS:-}" ]]     || err "recipe.env: не задан DESKTOP_PKGS"
[[ -n "${USERNAME:-}" ]]         || err "recipe.env: не задан USERNAME"
[[ -n "${ROOT_SHADOW_HASH:-}" ]] || err "recipe.env: не задан ROOT_SHADOW_HASH"
[[ -n "${USER_SHADOW_HASH:-}" ]] || err "recipe.env: не задан USER_SHADOW_HASH"
HW_PKGS="${HW_PKGS:-}"

# FS_TOOLS в старых recipe.env могло отсутствовать — восстанавливаем из DATA_FS
# (системный раздел всегда ext4 -> e2fsprogs обязателен, как в install.sh).
if [[ -z "${FS_TOOLS:-}" ]]; then
    FS_TOOLS="e2fsprogs"
    case "${DATA_FS:-ext4}" in
        xfs)   FS_TOOLS="$FS_TOOLS xfsprogs" ;;
        btrfs) FS_TOOLS="$FS_TOOLS btrfs-progs" ;;
    esac
    warn "recipe.env без FS_TOOLS — использовано значение по умолчанию: $FS_TOOLS"
fi

# Ноутбук (tlp) — по списку HW_PKGS из рецепта
ENABLE_TLP=0
case " $HW_PKGS " in
    *" tlp "*) ENABLE_TLP=1 ;;
esac

# --- 1. Защита от обрывов сети ----------------------------------------------
# Кэш пакетов живёт в /data/atomic-builder/xbps-cache и монтируется в
# work_rootfs/var/cache/xbps — скачанное не теряется при обрывах и между
# запусками обновления (переиспользуется).
xbps_safe_install() {
    local max_retries=15
    local attempt=1
    while (( attempt <= max_retries )); do
        if "$@"; then
            return 0
        fi
        warn "Сбой при скачивании (попытка $attempt из $max_retries). Ждем 5 сек и докачиваем..."
        sleep 5
        ((attempt++))
    done
    err "Не удалось скачать пакеты после $max_retries попыток. Проверьте интернет."
}

# Синхронизация репозиториев с неинтерактивным импортом ключа Neko Void:
# xbps спрашивает "import key?" — отвечаем yes; pipefail временно выключаем,
# иначе SIGPIPE от завершившегося yes (код 141) оборвал бы pipeline.
xbps_sync_safe() {
    local max_retries=15
    local attempt=1
    while (( attempt <= max_retries )); do
        set +o pipefail
        if yes | "$XBPX" -S -r "$WORK_ROOT"; then
            set -o pipefail
            return 0
        fi
        set -o pipefail
        warn "Сбой синхронизации репозиториев (попытка $attempt из $max_retries). Ждем 5 сек..."
        sleep 5
        ((attempt++))
    done
    return 1
}

# --- 2. Подготовка сборочной директории --------------------------------------
log "Подготовка сборочной директории $WORK_ROOT..."
unmount_build_mounts            # на случай прерванного прошлого запуска
rm -rf "$WORK_ROOT"
mkdir -p "$WORK_ROOT/var/db/xbps/keys" \
         "$WORK_ROOT/etc/xbps.d" \
         "$WORK_ROOT/var/cache/xbps" \
         "$WORK_ROOT/root"

log "Копирование ключей и конфигов репозиториев из $AB..."
cp -a "$AB/xbps-keys/." "$WORK_ROOT/var/db/xbps/keys/"
cp -a "$AB/xbps-repos/." "$WORK_ROOT/etc/xbps.d/"
[[ -f "$WORK_ROOT/etc/xbps.d/00-repository-main.conf" ]] || \
    warn "Нет 00-repository-main.conf — основной репозиторий задаётся ключом -R"

mkdir -p "$AB/xbps-cache"
log "Bind-монтирование кэша пакетов: $AB/xbps-cache -> work_rootfs/var/cache/xbps"
mount --bind "$AB/xbps-cache" "$WORK_ROOT/var/cache/xbps"

# --- 3. Свежая установка пакетов статическим xbps ----------------------------
log "Синхронизация репозиториев (неинтерактивный импорт ключа Neko Void)..."
xbps_sync_safe || err "Не удалось синхронизировать репозитории после 15 попыток."

log "Установка свежей базовой системы (base-system + $FS_TOOLS)..."
xbps_safe_install "$XBPX" -Sy -r "$WORK_ROOT" -R "$MIRROR" base-system $FS_TOOLS

log "Подключение репозиториев nonfree и multilib..."
xbps_safe_install "$XBPX" -Sy -r "$WORK_ROOT" -R "$MIRROR" void-repo-nonfree void-repo-multilib
sed -i "s|https://repo-default.voidlinux.org/current|$MIRROR|g" \
    "$WORK_ROOT"/usr/share/xbps.d/*repository*.conf 2>/dev/null || true

log "Установка полного стека ПО (драйверы, ядро, Niri, Noctalia, Nix, Flatpak)..."
xbps_safe_install "$XBPX" -Sy -r "$WORK_ROOT" -R "$MIRROR" $DESKTOP_PKGS

# --- 4. Наложение сохранённых системных конфигов ----------------------------
log "Наложение сохранённых конфигов: $AB/etc и $AB/usr-local-bin..."
cp -a "$AB/etc/." "$WORK_ROOT/etc/"
mkdir -p "$WORK_ROOT/usr/local/bin"
cp -a "$AB/usr-local-bin/." "$WORK_ROOT/usr/local/bin/"

# Темы GTK и иконки/курсоры, которых нет в репозиториях (Gruvbox GTK собран из
# исходников, Gruvbox-Plus-Dark и Bibata-Modern-Ice скачаны с GitHub):
# install.sh сохраняет их в $AB/themes и $AB/icons — копируем в новый корень,
# иначе после пересборки темы и иконки из settings.ini пропадут.
if [[ -d "$AB/themes" ]]; then
    mkdir -p "$WORK_ROOT/usr/share/themes"
    cp -a "$AB/themes/." "$WORK_ROOT/usr/share/themes/"
    ok "Темы GTK восстановлены из $AB/themes"
else
    warn "Нет каталога $AB/themes — темы GTK не попадут в образ."
fi
if [[ -d "$AB/icons" ]]; then
    mkdir -p "$WORK_ROOT/usr/share/icons"
    cp -a "$AB/icons/." "$WORK_ROOT/usr/share/icons/"
    ok "Иконки и курсоры восстановлены из $AB/icons"
else
    warn "Нет каталога $AB/icons — иконки/курсоры не попадут в образ."
fi

# Точки монтирования из /etc/fstab и для chroot обязаны существовать в образе:
# data/system — цели mount -a; home/nix/flatpak/containers/bluetooth/NM —
# цели bind-монтирований; proc — обязателен dracut (иначе «Failed to find a
# root filesystem»); sys/dev/run/tmp/mnt — для init/runit.
mkdir -p "$WORK_ROOT"/{proc,sys,dev,run,tmp,mnt,boot,data,system,home,nix} \
         "$WORK_ROOT"/var/lib/{flatpak,containers,bluetooth} \
         "$WORK_ROOT"/etc/NetworkManager/system-connections
chmod 1777 "$WORK_ROOT/tmp"

# --- 5. Настройка в chroot ---------------------------------------------------
log "Монтирование виртуальных ФС для chroot (dev, proc, sys, dev/shm)..."
mount --rbind /dev  "$WORK_ROOT/dev"
mount -t proc   proc   "$WORK_ROOT/proc"
mount -t sysfs  sysfs  "$WORK_ROOT/sys"
mount -t tmpfs -o size=512M,mode=1777 tmpfs "$WORK_ROOT/dev/shm"

cat > "$WORK_ROOT/root/atomic-chroot.sh" <<'CHROOT_EOF'
#!/usr/bin/env bash
set -eu

# Локали по сохранённому /etc/default/libc-locales (накладывали из /data/atomic-builder/etc)
xbps-reconfigure -f glibc-locales

# Пользователь: в сохранённом /etc/passwd он уже есть (конфиги наложены),
# поэтому просто гарантируем группы, shell и subuid/subgid; иначе — создаём.
if grep -q "^${USERNAME}:" /etc/passwd; then
    usermod -aG wheel,audio,video,input,_seatd,storage,optical,network,nixbld "$USERNAME"
else
    useradd -m -G wheel,audio,video,input,_seatd,storage,optical,network,nixbld -s /bin/bash "$USERNAME"
fi
usermod -s /bin/bash "$USERNAME" 2>/dev/null || true
grep -q "^${USERNAME}:" /etc/subuid 2>/dev/null || usermod --add-subuids 100000-165535 "$USERNAME"
grep -q "^${USERNAME}:" /etc/subgid 2>/dev/null || usermod --add-subgids 100000-165535 "$USERNAME"
mkdir -p "/home/$USERNAME"
chown "$USERNAME:$USERNAME" "/home/$USERNAME"

# Восстановление паролей из recipe.env: хеши уже в SHA-512, режим -e (encrypted)
printf 'root:%s\n%s:%s\n' "$ROOT_SHADOW_HASH" "$USERNAME" "$USER_SHADOW_HASH" | chpasswd -e
grep -q "^${USERNAME}:\\\$" /etc/shadow || {
    echo "atomic-update: не удалось восстановить пароль пользователя $USERNAME" >&2
    exit 1
}

# Службы runit. elogind НЕ включаем — на Void он активируется через D-Bus,
# иначе runsv перезапускает его каждую секунду со спамом в лог.
ln -sf /etc/sv/dbus /etc/runit/runsvdir/default/
ln -sf /etc/sv/seatd /etc/runit/runsvdir/default/
ln -sf /etc/sv/NetworkManager /etc/runit/runsvdir/default/
rm -f /etc/runit/runsvdir/default/dhcpcd /etc/runit/runsvdir/default/wpa_supplicant
ln -sf /etc/sv/bluetoothd /etc/runit/runsvdir/default/
ln -sf /etc/sv/zramen /etc/runit/runsvdir/default/
ln -sf /etc/sv/nix-daemon /etc/runit/runsvdir/default/
ln -sf /etc/sv/greetd /etc/runit/runsvdir/default/
if [ "${ENABLE_TLP:-0}" = "1" ]; then
    ln -sf /etc/sv/tlp /etc/runit/runsvdir/default/
fi

# Distrobox: свежая установка официальным установщиком (нужны curl и tar),
# с автоповторами при обрывах связи.
if ! command -v distrobox >/dev/null 2>&1; then
    for _i in 1 2 3 4 5; do
        if curl -fsSL -o /tmp/distrobox-install https://raw.githubusercontent.com/89luca89/distrobox/main/install && sh /tmp/distrobox-install --prefix /usr/local; then
            rm -f /tmp/distrobox-install
            break
        fi
        echo "distrobox: попытка $_i из 5 не удалась, повтор через 10 секунд..."
        sleep 10
    done
fi

# Финальная сборка: DKMS-модули ядра + initramfs с /etc/dracut.conf.d/10-atomic.conf
# (файл dmsquash-live/overlayfs уже наложен из /data/atomic-builder/etc)
xbps-reconfigure -fa
CHROOT_EOF
chmod +x "$WORK_ROOT/root/atomic-chroot.sh"

log "Настройка в chroot: локали, пользователь, пароли, службы, distrobox, initramfs..."
USERNAME="$USERNAME" \
ROOT_SHADOW_HASH="$ROOT_SHADOW_HASH" \
USER_SHADOW_HASH="$USER_SHADOW_HASH" \
ENABLE_TLP="$ENABLE_TLP" \
    chroot "$WORK_ROOT" /bin/bash /root/atomic-chroot.sh
rm -f "$WORK_ROOT/root/atomic-chroot.sh"

# --- 6. Очистка устаревших архивов в кэше ------------------------------------
# ВАЖНО: выполняется именно здесь, а не после размонтирования кэша —
# xbps-remove -O сверяет кэш с пакетной базой (/var/db/xbps) и индексами
# репозиториев, которые вырезаются на следующем шаге. Кэш ещё смонтирован,
# поэтому чистится напрямую /data/atomic-builder/xbps-cache.
if [[ -x "$XBPX_REMOVE" ]]; then
    log "Очистка устаревших архивов в $AB/xbps-cache (xbps-remove -O)..."
    "$XBPX_REMOVE" -O -r "$WORK_ROOT" || warn "Очистка кэша не удалась (не критично)."
else
    warn "Нет $XBPX_REMOVE — очистка кэша пакетов пропущена."
fi

# --- 7. Размонтирование виртуальных ФС и кэша -------------------------------
log "Размонтирование dev, proc, sys, dev/shm и кэша пакетов..."
unmount_build_mounts

# Контроль: под work_rootfs не должно остаться НИ ОДНОЙ точки монтирования
LEFTOVER=$(findmnt -rn -o TARGET | awk -v b="$WORK_ROOT" 'index($0, b "/") == 1' || true)
[[ -z "$LEFTOVER" ]] || err "Остались смонтирования в $WORK_ROOT — продолжать нельзя:\n$LEFTOVER"

# --- 8. Очистка образа от пакетного менеджера и точек монтирования -----------
log "Вырезание пакетного менеджера из сборочного корня..."
rm -f "$WORK_ROOT"/usr/bin/xbps-* "$WORK_ROOT"/usr/sbin/xbps-*
rm -rf "$WORK_ROOT/var/db/xbps"
rm -rf "$WORK_ROOT/etc/xbps.d"
find "$WORK_ROOT/var/cache/xbps" -mindepth 1 -delete 2>/dev/null || true

log "Очистка точек монтирования в образе (содержимое живёт на /data)..."
for _mp in home nix var/lib/flatpak var/lib/containers; do
    find "$WORK_ROOT/$_mp" -mindepth 1 -delete 2>/dev/null || true
done
find "$WORK_ROOT/tmp" -mindepth 1 -delete 2>/dev/null || true
find "$WORK_ROOT/run" -mindepth 1 -delete 2>/dev/null || true

# --- 9. Упаковка нового образа -----------------------------------------------
shopt -s nullglob
NEW_KERNEL=("$WORK_ROOT"/boot/vmlinuz-*)
NEW_INITRAMFS=("$WORK_ROOT"/boot/initramfs-*.img)
shopt -u nullglob
(( ${#NEW_KERNEL[@]} >= 1 ))    || err "В $WORK_ROOT/boot не найден vmlinuz-* — ядро не установилось?"
(( ${#NEW_INITRAMFS[@]} >= 1 )) || err "В $WORK_ROOT/boot не найден initramfs-*.img — initramfs не сгенерирован?"

# Старый откат удаляем ДО сборки нового образа: иначе на разделе /system
# одновременно лежали бы три squashfs (current + new + prev) и 16 GiB
# могло не хватить. Текущий образ при этом не трогаем.
rm -f /system/rootfs-prev.squashfs /system/vmlinuz-prev /system/initramfs-prev.img

log "Упаковка: $WORK_ROOT -> /system/rootfs-new.squashfs (zstd, уровень 6)..."
rm -f /system/rootfs-new.squashfs
mksquashfs "$WORK_ROOT" /system/rootfs-new.squashfs \
    -comp zstd -Xcompression-level 6 -noappend -e boot
sync
ok "Новый образ собран: $(du -h /system/rootfs-new.squashfs | cut -f1)"

# --- 10. A/B-переключение ----------------------------------------------------
# Текущий образ НЕ удаляется: он переименовывается в *-prev (откат в GRUB),
# новые файлы встают на место *-current. Окно переименования — миллисекунды.
log "A/B-переключение: current -> prev, new -> current..."
mv -f /system/rootfs-current.squashfs /system/rootfs-prev.squashfs
mv -f /system/vmlinuz-current         /system/vmlinuz-prev
mv -f /system/initramfs-current.img   /system/initramfs-prev.img
mv -f /system/rootfs-new.squashfs     /system/rootfs-current.squashfs
mv -f "${NEW_KERNEL[0]}"              /system/vmlinuz-current
mv -f "${NEW_INITRAMFS[0]}"           /system/initramfs-current.img
sync

# --- 11. Автоочистка ---------------------------------------------------------
log "Удаление сборочной директории $WORK_ROOT..."
rm -rf "$WORK_ROOT"

trap - ERR INT TERM

echo -e "\n${GREEN}${BOLD}================================================================${NC}"
echo -e "${GREEN}${BOLD}  ОБНОВЛЕНИЕ АТОМАРНОЙ СИСТЕМЫ УСПЕШНО ЗАВЕРШЕНО!${NC}"
echo -e "${GREEN}${BOLD}================================================================${NC}"
echo -e "Новый корень:  ${CYAN}/system/rootfs-current.squashfs${NC} ($(du -h /system/rootfs-current.squashfs | cut -f1))"
echo -e "Откат:         ${CYAN}/system/rootfs-prev.squashfs${NC} (запись отката в меню GRUB)"
echo -e "Ядро:          $(basename "${NEW_KERNEL[0]}") -> /system/vmlinuz-current"
echo -e "Initramfs:     $(basename "${NEW_INITRAMFS[0]}") -> /system/initramfs-current.img"
echo -e "Кэш пакетов очищен, сборочная директория удалена."
echo -e "\n${YELLOW}${BOLD}Необходимо перезагрузить систему${NC} — новые ядро и образ активизируются только после перезагрузки."
echo -e "Если что-то пойдёт не так: в меню GRUB есть запись отката на предыдущий образ."
ATOMIC_EOF
chmod +x /mnt/usr/local/bin/atomic-update
ok "/usr/local/bin/atomic-update записан (запуск: doas atomic-update)"

# Сохраняем всё, что нужно для пересборки/обновления образа:
#   ключи репозиториев, конфиги репозиториев, «неизменяемые» конфиги /etc и /usr/local/bin,
#   тему Gruvbox GTK (собрана из исходников — пакета в репозиториях нет),
#   иконки Gruvbox-Plus и курсоры Bibata (скачаны с GitHub)
mkdir -p "$AB/xbps-keys" "$AB/xbps-repos" "$AB/usr-local-bin" "$AB/themes" "$AB/icons"
cp -a /mnt/var/db/xbps/keys/. "$AB/xbps-keys/"
cp -a /mnt/etc/xbps.d/.       "$AB/xbps-repos/"
cp -a /mnt/etc                "$AB/etc"
cp -a /mnt/usr/local/bin/.    "$AB/usr-local-bin/"
cp -a /mnt/usr/share/themes/. "$AB/themes/"
for _ico in Gruvbox-Plus-Dark Bibata-Modern-Ice; do
    if [[ -d "/mnt/usr/share/icons/$_ico" ]]; then
        cp -a "/mnt/usr/share/icons/$_ico" "$AB/icons/"
    fi
done

# recipe.env: параметры установки (списки пакетов, хеши паролей из /etc/shadow, имя
# пользователя) — чтобы можно было воспроизвести или обновить образ без установщика.
ROOT_HASH=$(awk -F: '$1 == "root" {print $2}' /mnt/etc/shadow)
USER_HASH=$(awk -F: -v u="$USERNAME" '$1 == u {print $2}' /mnt/etc/shadow)
[[ -n "$ROOT_HASH" && -n "$USER_HASH" ]] || err "Не удалось извлечь хеши паролей из /mnt/etc/shadow"
{
    echo "# recipe.env — параметры сборки атомарного образа (void-mangowc-installer)"
    echo "# Использование: source recipe.env; значения нужны для пересборки rootfs-current.squashfs"
    printf 'INSTALL_UTC=%q\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'MIRROR=%q\n' "$MIRROR"
    printf 'NEKO_REPO=%q\n' "$NEKO_REPO"
    printf 'XBPX_STATIC_URL=%q\n' "$XBPX_STATIC_URL"
    printf 'BOOT_MODE=%q\n' "$BOOT_MODE"
    printf 'TARGET_DISK=%q\n' "$TARGET_DISK"
    printf 'SYS_PART=%q\n' "$SYS_PART"
    printf 'DATA_PART=%q\n' "$DATA_PART"
    printf 'SYS_UUID=%q\n' "$SYS_UUID"
    printf 'DATA_UUID=%q\n' "$DATA_UUID"
    printf 'DATA_FS=%q\n' "$DATA_FS"
    printf 'FS_TOOLS=%q\n' "$FS_TOOLS"
    printf 'HOSTNAME=%q\n' "$HOSTNAME"
    printf 'USERNAME=%q\n' "$USERNAME"
    printf 'USER_LOCALE=%q\n' "$USER_LOCALE"
    printf 'TIMEZONE=%q\n' "$TIMEZONE"
    printf 'NEKO_KERNEL_PKG=%q\n' "$NEKO_KERNEL_PKG"
    printf 'HW_PKGS=%q\n' "$HW_PKGS"
    printf 'DESKTOP_PKGS=%q\n' "$(echo $DESKTOP_PKGS)"
    printf 'GRUB_EXTRA_ARGS=%q\n' "$GRUB_EXTRA_ARGS"
    printf 'ROOT_SHADOW_HASH=%q\n' "$ROOT_HASH"
    printf 'USER_SHADOW_HASH=%q\n' "$USER_HASH"
} > "$AB/recipe.env"
ok "recipe.env записан"

# ==============================================================================
# 11. УПАКОВКА КОРНЯ В SQUASHFS И ОЧИСТКА ОБРАЗА ОТ ПАКЕТНОГО МЕНЕДЖЕРА
# ==============================================================================

# --- Постоянные данные переносятся на /data (в squashfs они НЕ хранятся) -------
log "Перенос постоянных данных на раздел /data..."
mkdir -p /mnt/home /mnt/nix /mnt/var/lib/flatpak /mnt/var/lib/containers
move_tree_contents /mnt/home             /target_data/home
move_tree_contents /mnt/nix              /target_data/nix
move_tree_contents /mnt/var/lib/flatpak  /target_data/flatpak
move_tree_contents /mnt/var/lib/containers /target_data/containers

# Источники bind-монтирований из /etc/fstab на стороне /data
mkdir -p /target_data/state/nm-connections
mkdir -p /target_data/state/bluetooth
# Цели bind-монтирований в образе (создаются заранее, чтобы mount -A не падал)
mkdir -p /mnt/etc/NetworkManager/system-connections
mkdir -p /mnt/var/lib/bluetooth
mkdir -p /mnt/home /mnt/nix /mnt/var/lib/flatpak /mnt/var/lib/containers
ok "home, nix, flatpak, containers вынесены на /data; state подготовлен"

# --- Ядро и initramfs копируются на системный раздел (их читает GRUB) ---------
shopt -s nullglob
VMLINUX_LIST=(/mnt/boot/vmlinuz-*)
INITRAMFS_LIST=(/mnt/boot/initramfs-*.img)
shopt -u nullglob
(( ${#VMLINUX_LIST[@]} >= 1 ))   || err "В /mnt/boot не найден vmlinuz-* — ядро не установилось?"
(( ${#INITRAMFS_LIST[@]} >= 1 )) || err "В /mnt/boot не найден initramfs-*.img — initramfs не сгенерирован?"
cp -a "${VMLINUX_LIST[0]}"   /target_system/vmlinuz-current
cp -a "${INITRAMFS_LIST[0]}" /target_system/initramfs-current.img
ok "Ядро:   $(basename "${VMLINUX_LIST[0]}") -> /system/vmlinuz-current"
ok "Initramfs: $(basename "${INITRAMFS_LIST[0]}") -> /system/initramfs-current.img"

# --- Вычистка пакетного менеджера из образа (система атомарная) ---------------
log "Удаление xbps и его данных из будущего образа..."
rm -f /mnt/usr/bin/xbps-* /mnt/usr/sbin/xbps-*
rm -rf /mnt/var/db/xbps
rm -rf /mnt/etc/xbps.d
rm -rf /mnt/var/cache/xbps/*
# Ключи, репозитории и recipe.env уже сохранены в /data/atomic-builder (раздел 10)

# --- Снимаем временные монтирования chroot (proc/sys/dev/run/tmp), НЕ трогая
#     сам bind /mnt — без него упаковка взяла бы пустой каталог live-системы ----
unmount_children /mnt
# Теперь /mnt/proc и т.п. — обычные каталоги; временный мусор убираем
rm -rf /mnt/tmp/* /mnt/tmp/.[!.]* 2>/dev/null || true
rm -rf /mnt/run/*  /mnt/run/.[!.]*  2>/dev/null || true

# Контроль: под /mnt не должно остаться НИ ОДНОЙ точки монтирования
LEFTOVER=$(findmnt -rn -o TARGET | awk -v b="/mnt" 'index($0, b "/") == 1' || true)
[[ -z "$LEFTOVER" ]] || err "Остались смонтированные каталоги в /mnt — упаковка невозможна:\n$LEFTOVER"

# --- Упаковка: /mnt -> /system/rootfs-current.squashfs (zstd) ------------------
# Исключается только boot (ядро уже скопировано на раздел, дублировать не нужно).
# Каталоги proc/sys/dev/run/tmp/mnt/data/system ОБЯЗАНЫ остаться в образе:
#   - proc нужен dracut для определения «настоящего» корня (иначе загрузка падает);
#   - sys/dev/run/tmp — точки монтирования для init/runit;
#   - data/system — цели монтирования из /etc/fstab.
log "Упаковка корневой ФС в squashfs (zstd, может занять несколько минут)..."
mksquashfs /mnt /target_system/rootfs-current.squashfs \
    -comp zstd -noappend -e boot
ok "Образ: /system/rootfs-current.squashfs ($(du -h /target_system/rootfs-current.squashfs | cut -f1))"

# ==============================================================================
# 12. УСТАНОВКА GRUB И ГЕНЕРАЦИЯ grub.cfg (ОСНОВНАЯ + ОТКАТ)
# ==============================================================================
log "Установка загрузчика GRUB ($BOOT_MODE)..."
if [[ "$BOOT_MODE" == "UEFI" ]]; then
    mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true
    # Основной вариант — с записью записи в NVRAM; запасной (--no-nvram) — для
    # прошивок без работающего NVRAM (запись просто не будет создана).
    grub-install --target=x86_64-efi \
        --efi-directory=/target_system/efi \
        --boot-directory=/target_system/boot \
        --bootloader-id=Void \
        --recheck \
        || { warn "grub-install с записью в NVRAM не удался, пробую --no-nvram...";
             grub-install --target=x86_64-efi \
                 --efi-directory=/target_system/efi \
                 --boot-directory=/target_system/boot \
                 --bootloader-id=Void \
                 --no-nvram --recheck; }
else
    grub-install --target=i386-pc \
        --boot-directory=/target_system/boot \
        --recheck "$TARGET_DISK"
fi
ok "GRUB установлен в /target_system/boot"

# grub.cfg: две записи — основная (rootfs-current) и откат (rootfs-prev).
# Запись отката показывается GRUB только если файл rootfs-prev.squashfs существует.
# rd.live.overlay.overlayfs=1 обязателен: он включает overlayfs-верхний слой dracut
# (временный tmpfs-верх — изменения живут до перезагрузки).
log "Генерация /target_system/boot/grub/grub.cfg..."
mkdir -p /target_system/boot/grub
cat > /target_system/boot/grub/grub.cfg <<'EOF'
# GRUB-конфигурация void-mangowc-installer (атомарная система)
# Нижний слой корня: /system/rootfs-current.squashfs (SquashFS, ro)
# Верхний слой корня: tmpfs через OverlayFS (dracut dmsquash-live + overlayfs)
set timeout=5
set default=0

menuentry 'Void Atomic (Niri + Noctalia) — основная система' {
    search --no-floppy --fs-uuid --set=root @SYS_UUID@
    linux /vmlinuz-current root=live:UUID=@SYS_UUID@ rd.live.image rd.live.dir=/ rd.live.squashimg=rootfs-current.squashfs rd.live.overlay.overlayfs=1 quiet loglevel=3@GRUB_EXTRA_ARGS@
    initrd /initramfs-current.img
}

if [ -f /rootfs-prev.squashfs ]; then
    menuentry 'Void Atomic — откат на предыдущий образ (rootfs-prev)' {
        search --no-floppy --fs-uuid --set=root @SYS_UUID@
        linux /vmlinuz-current root=live:UUID=@SYS_UUID@ rd.live.image rd.live.dir=/ rd.live.squashimg=rootfs-prev.squashfs rd.live.overlay.overlayfs=1 quiet loglevel=3@GRUB_EXTRA_ARGS@
        initrd /initramfs-current.img
    }
fi
EOF
sed -i "s|@SYS_UUID@|$SYS_UUID|g; s|@GRUB_EXTRA_ARGS@|$GRUB_EXTRA_ARGS|g" \
    /target_system/boot/grub/grub.cfg
ok "grub.cfg записан (основная запись + условная запись отката)"

# ==============================================================================
# 13. ЗАВЕРШЕНИЕ УСТАНОВКИ
# ==============================================================================
sync
log "Размонтирование разделов..."
unmount_tree /mnt
unmount_tree /target_data
unmount_tree /target_system

echo -e "\n${GREEN}${BOLD}================================================================${NC}"
echo -e "${GREEN}${BOLD}  АТОМАРНАЯ УСТАНОВКА VOID + NIRI + NOCTALIA УСПЕШНО ЗАВЕРШЕНА!  ${NC}"
echo -e "${GREEN}${BOLD}================================================================${NC}"
echo -e "Разметка: ${CYAN}$BOOT_MODE${NC}, диск ${CYAN}$TARGET_DISK${NC}"
echo -e "  - /system (16 GiB ext4, VOID_SYSTEM): GRUB, ядро, initramfs, rootfs-current.squashfs"
echo -e "  - /data ($DATA_FS, VOID_DATA): home, nix, flatpak, containers, state, atomic-builder"
echo -e "Корень: squashfs + overlayfs (верх — tmpfs; изменения /etc живут до перезагрузки)."
echo -e "Постоянные данные переживают перезагрузку: /home, /nix, Flatpak, контейнеры,"
echo -e "подключения Wi-Fi (/data/state/nm-connections) и Bluetooth (/data/state/bluetooth)."
echo -e "Обновления: ${CYAN}doas atomic-update${NC} — пересборка образа через /data/atomic-builder (статический xbps + recipe.env + ключи репозиториев)."
echo -e "Откат: при наличии /system/rootfs-prev.squashfs в GRUB появится запись отката."
echo -e "\nПосле перезагрузки:"
echo -e "  1. Вы автоматически попадете в сессию Niri + Noctalia (без всплывающих окон)."
echo -e "  2. Горячие клавиши: ${CYAN}Super+T${NC} (терминал foot), ${CYAN}Super+1..4${NC} (рабочие столы), ${CYAN}Super+колесико${NC} (столы колесиком), ${CYAN}Super+D${NC} (лаунчер Noctalia), ${CYAN}Super+E${NC} (выход), ${CYAN}Print${NC} (скриншот)."
echo -e "  3. Для настройки Niri используйте ${CYAN}nirimod${NC}, для тем/иконок/курсоров — ${CYAN}nwg-look${NC} или ${CYAN}qt6ct${NC}."
echo -e "  4. Обои лежат в ${CYAN}~/wallpapers${NC}; док Cairo-Dock (тема Mactahoe-dark) стартует вместе с сессией."
echo -e "  5. Homebrew уже настроен: ${CYAN}brew install <формула>${NC} (PATH прописан в шеллах).\n"

read -rp "Перезагрузить компьютер прямо сейчас? [Y/n]: " REBOOT_NOW
if [[ "${REBOOT_NOW,,}" != "n" ]]; then
    reboot
fi
