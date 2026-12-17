#!/usr/bin/env bash
# =============================================================================
#  resume-install.sh — дозавершение установки, прерванной на Homebrew
# =============================================================================
#
#  Зачем существует: install.sh однажды упал на
#      chown: invalid user: 'user:user'
#  (chown шёл на live-системе, а не в chroot — баг исправлен в install.sh).
#  К этому моменту в /mnt уже собрана полностью готовая система: пакеты,
#  темы, обои, пользователь, Homebrew. Не выполнилось только всё, что идёт
#  ПОСЛЕ этой строки: PATH в profile.d, база /data/atomic-builder (статический
#  xbps, recipe.env, atomic-update), перенос данных на /data, упаковка
#  squashfs, установка GRUB и завершение.
#
#  Запуск (с live-образа, от root, в каталоге репозитория):
#      git pull && bash resume-install.sh
#
#  Скрипт НЕ переустанавливает ничего и НЕ трогает диск: он заново
#  выполняет хвост install.sh, а интерактивные значения (диск, UUID,
#  пользователь, локаль, ядро, драйверы) восстанавливает из уже собранной
#  системы в /mnt и из смонтированных разделов.
# ==============================================================================
set -euo pipefail
cd "$(dirname "$0")"

INSTALL_SH=./install.sh

die()  { echo -e "\033[1;31m[ERROR]\033[0m $1" >&2; exit 1; }
info() { echo -e "\033[0;36m[INFO]\033[0m $1"; }
good() { echo -e "\033[0;32m[OK]\033[0m $1"; }

[[ -f "$INSTALL_SH" ]] || die "Не найден $INSTALL_SH — запускайте из каталога репозитория."
[[ $EUID -eq 0 ]]      || die "Запустите от root (на Live-образе Void вы уже root)."

# --- Контроль стадии: resume имеет смысл только когда установка упала именно
#     на Homebrew, а squashfs ещё не упакован -----------------------------------
[[ -f /mnt/etc/hostname ]] || die "/mnt/etc/hostname нет — система не собрана, запускайте install.sh с нуля."
findmnt -rn /mnt           >/dev/null || die "/mnt не смонтирован — запускайте install.sh с нуля."
findmnt -rn /target_system >/dev/null || die "/target_system не смонтирован — запускайте install.sh с нуля."
findmnt -rn /target_data   >/dev/null || die "/target_data не смонтирован — запускайте install.sh с нуля."
[[ -x /mnt/home/linuxbrew/.linuxbrew/bin/brew ]] || \
    die "Homebrew не установлен в /mnt/home/linuxbrew — падение было раньше, запускайте install.sh с нуля."
[[ ! -e /target_system/rootfs-current.squashfs ]] || \
    die "rootfs-current.squashfs уже упакован — resume не нужен."
[[ -d /mnt/var/db/xbps ]] || \
    die "/mnt/var/db/xbps отсутствует — раздел 11 (вырезание xbps) уже выполнялся."

info "Стадия подтверждена: система собрана, Homebrew установлен, squashfs не упакован."

# --- Значения, которые install.sh получает интерактивно -----------------------
# Восстанавливаются из уже собранной системы: ничего не спрашиваем там,
# где ответ однозначно лежит в /mnt или в смонтированных разделах.
[[ -d /sys/firmware/efi/efivars ]] && BOOT_MODE="UEFI" || BOOT_MODE="BIOS"

SYS_PART=$(findmnt -n -o SOURCE /target_system)
DATA_PART=$(findmnt -n -o SOURCE /target_data)
TARGET_DISK="/dev/$(lsblk -no pkname "$SYS_PART" | head -n1)"
SYS_UUID=$(blkid -s UUID -o value "$SYS_PART" || true)
DATA_UUID=$(blkid -s UUID -o value "$DATA_PART" || true)
DATA_FS=$(blkid -s TYPE -o value "$DATA_PART")
[[ -n "$SYS_UUID" && -n "$DATA_UUID" && -n "$DATA_FS" && -b "$TARGET_DISK" ]] || \
    die "Не удалось восстановить параметры разделов ($SYS_PART / $DATA_PART)."

FS_TOOLS="e2fsprogs"
case "$DATA_FS" in
    xfs)   FS_TOOLS="$FS_TOOLS xfsprogs" ;;
    btrfs) FS_TOOLS="$FS_TOOLS btrfs-progs" ;;
esac

HOSTNAME=$(tr -d '[:space:]' < /mnt/etc/hostname)
TIMEZONE=$(readlink /mnt/etc/localtime | sed 's|.*/zoneinfo/||')
USERNAME=$(awk -F: '$3 >= 1000 && $3 < 60000 { print $1; exit }' /mnt/etc/passwd)
[[ -n "$USERNAME" && "$USERNAME" != "root" ]] || die "Не удалось определить пользователя в /mnt/etc/passwd."

# Основная локаль: install.sh раскомментирует выбранную строку в libc-locales
if grep -q '^ru_RU.UTF-8' /mnt/etc/default/libc-locales 2>/dev/null; then
    USER_LOCALE="ru_RU.UTF-8"
elif grep -q '^uk_UA.UTF-8' /mnt/etc/default/libc-locales 2>/dev/null; then
    USER_LOCALE="uk_UA.UTF-8"
else
    USER_LOCALE="en_US.UTF-8"
fi

# Установленные пакеты — для определения ядра и ветки драйвера NVIDIA
INSTALLED_PKGS=$(xbps-query -r /mnt -l 2>/dev/null | awk '{print $2}' || true)
pkg_installed() { [[ -n "$INSTALLED_PKGS" ]] && grep -q "^$1-" <<<"$INSTALLED_PKGS"; }

# Ядро из Neko Void
if pkg_installed linux-cachy-void; then
    NEKO_KERNEL_PKG="linux-cachy-void"
elif pkg_installed linux-neko-zen; then
    NEKO_KERNEL_PKG="linux-neko-zen"
elif pkg_installed linux-neko-rt; then
    NEKO_KERNEL_PKG="linux-neko-rt"
else
    warn_msg="Не удалось определить ядро из pkgdb"
    echo "[WARN] $warn_msg — выберите вручную:"
    echo "  1) linux-cachy-void  2) linux-neko-zen  3) linux-neko-rt"
    read -rp "Выбор [1-3, по умолчанию 1]: " KERNEL_CHOICE
    case "${KERNEL_CHOICE:-1}" in
        2) NEKO_KERNEL_PKG="linux-neko-zen" ;;
        3) NEKO_KERNEL_PKG="linux-neko-rt" ;;
        *) NEKO_KERNEL_PKG="linux-cachy-void" ;;
    esac
fi

# Пакеты оборудования: автодетект железа (как в install.sh, раздел 4) +
# ветка NVIDIA — по фактически установленному пакету
CPU_VENDOR=$(grep -m1 "vendor_id" /proc/cpuinfo | awk '{print $3}' || echo "Unknown")
GPU_INFO=$(lspci -nn 2>/dev/null | grep -E "VGA|3D|Display" || true)
IS_LAPTOP=false
[[ -d /sys/class/power_supply/BAT0 || -d /sys/class/power_supply/BAT1 ]] && IS_LAPTOP=true

HW_PKGS="linux-firmware"
GRUB_EXTRA_ARGS=""
if [[ "$CPU_VENDOR" == "GenuineIntel" ]]; then
    HW_PKGS="$HW_PKGS intel-ucode"
elif [[ "$CPU_VENDOR" == "AuthenticAMD" ]]; then
    HW_PKGS="$HW_PKGS linux-firmware-amd"
fi

if echo "$GPU_INFO" | grep -qi "NVIDIA"; then
    if pkg_installed nvidia580-dkms; then
        HW_PKGS="$HW_PKGS nvidia580 nvidia580-libs-32bit nvidia580-dkms"
        GRUB_EXTRA_ARGS=" nvidia-drm.modeset=1 nvidia-drm.fbdev=1"
    elif pkg_installed nvidia470-dkms; then
        HW_PKGS="$HW_PKGS nvidia470 nvidia470-libs-32bit nvidia470-dkms"
        GRUB_EXTRA_ARGS=" nvidia-drm.modeset=1 nvidia-drm.fbdev=1"
    elif pkg_installed nvidia-dkms; then
        HW_PKGS="$HW_PKGS nvidia nvidia-libs-32bit nvidia-dkms nvidia-vaapi-driver"
        GRUB_EXTRA_ARGS=" nvidia-drm.modeset=1 nvidia-drm.fbdev=1"
    else
        echo "[WARN] Видеокарта NVIDIA есть, а установленная ветка драйвера не определилась."
        echo "  1) nvidia      2) nvidia580 (Maxwell/Pascal/Volta)   3) nvidia470 (Kepler)"
        read -rp "Выбор ветки [1-3, по умолчанию 1]: " NV_CHOICE
        case "${NV_CHOICE:-1}" in
            2) HW_PKGS="$HW_PKGS nvidia580 nvidia580-libs-32bit nvidia580-dkms" ;;
            3) HW_PKGS="$HW_PKGS nvidia470 nvidia470-libs-32bit nvidia470-dkms" ;;
            *) HW_PKGS="$HW_PKGS nvidia nvidia-libs-32bit nvidia-dkms nvidia-vaapi-driver" ;;
        esac
        GRUB_EXTRA_ARGS=" nvidia-drm.modeset=1 nvidia-drm.fbdev=1"
    fi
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

info "Восстановлено: $BOOT_MODE, диск $TARGET_DISK ($SYS_PART / $DATA_PART, $DATA_FS)"
info "Пользователь: $USERNAME@$HOSTNAME, локаль $USER_LOCALE, пояс $TIMEZONE"
info "Ядро: $NEKO_KERNEL_PKG"
info "Пакеты оборудования: $HW_PKGS"
read -rp "Если при установке вы вводили свой список драйверов — введите его сейчас [Enter = оставить:]: " HW_EDIT
[[ -n "${HW_EDIT:-}" ]] && HW_PKGS="$HW_EDIT"

# --- Сборка возобновляющегося скрипта -----------------------------------------
# Куски берутся из самого install.sh, чтобы хвост выполнялся байт-в-байт
# как при обычной установке:
#   1) преамбла — конфиг (MIRROR, NEKO_REPO, XBPX_STATIC_URL), цвета,
#      err/ok/warn/log, move_tree_contents/unmount_* (всё неинтерактивное);
#   2) DESKTOP_PKGS — многострочный список пакетов рабочего стола;
#   3) хвост install.sh — начиная с исправленной строки chown Homebrew
#      (права, profile.d, разделы 10-13: atomic-builder, squashfs, GRUB).
RESUME_TMP=$(mktemp /tmp/resume-install.XXXXXX)
trap 'rm -f "$RESUME_TMP"' EXIT

{
    # Паттерны ниже — только ASCII: кириллица в awk-паттернах может не
    # совпасть из-за различий в кодировке/нормализации.
    # Преамбла = всё до заголовка раздела 1 (конфиг, цвета, helpers, DNS).
    awk '/^# 1\. /{exit} {print}' "$INSTALL_SH"
    awk '/^DESKTOP_PKGS="/{f=1} f{print} f && /^"$/{exit}' "$INSTALL_SH"
    cat <<VARS

# --- Восстановленные интерактивные значения (см. resume-install.sh) ----------
BOOT_MODE="$BOOT_MODE"
TARGET_DISK="$TARGET_DISK"
SYS_PART="$SYS_PART"
DATA_PART="$DATA_PART"
SYS_UUID="$SYS_UUID"
DATA_UUID="$DATA_UUID"
DATA_FS="$DATA_FS"
FS_TOOLS="$FS_TOOLS"
HOSTNAME="$HOSTNAME"
USERNAME="$USERNAME"
USER_LOCALE="$USER_LOCALE"
TIMEZONE="$TIMEZONE"
NEKO_KERNEL_PKG="$NEKO_KERNEL_PKG"
HW_PKGS="$HW_PKGS"
GRUB_EXTRA_ARGS="$GRUB_EXTRA_ARGS"
VARS
    awk '!f && index($0, "chown -R \"$USERNAME:$USERNAME\" /home/linuxbrew") {f=1} f{print}' "$INSTALL_SH"
} > "$RESUME_TMP"

# Синтаксическая проверка до запуска: лучше упасть здесь, чем в середине
bash -n "$RESUME_TMP" || die "Собранный скрипт возобновления не проходит bash -n."

good "Скрипт возобновления собран, запускаю хвост install.sh..."
echo
bash "$RESUME_TMP"
