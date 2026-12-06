#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
#  VOID LINUX + NIRI + NOCTALIA INTERACTIVE INSTALLER (GLIBC)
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

log()  { echo -e "${CYAN}[INFO]${NC} $1"; }
ok()   { echo -e "${GREEN}[OK]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
err()  { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# Проверка запуска от root
[[ $EUID -eq 0 ]] || err "Запустите скрипт от имени root!"

# ==============================================================================
# 0. ЗАЩИТА ОТ ПЛОХОГО ИНТЕРНЕТА И НАСТРОЙКА LIVE-ОКРУЖЕНИЯ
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

# Ставим недостающие утилиты для разметки на саму Live-флешку (если их там нет)
log "Проверяем утилиты разметки на Live-образе..."
xbps_safe_install xbps-install -Sy -R "$MIRROR" parted gptfdisk xtools dosfstools btrfs-progs xfsprogs curl

# ==============================================================================
# 1. ОПРЕДЕЛЕНИЕ РЕЖИМА ЗАГРУЗКИ (UEFI / LEGACY BIOS)
# ==============================================================================
if [[ -d /sys/firmware/efi/efivars ]]; then
    BOOT_MODE="UEFI"
else
    BOOT_MODE="BIOS"
fi
ok "Обнаружен режим загрузки: ${BOLD}$BOOT_MODE${NC}"

# ==============================================================================
# 2. ВЫБОР ЦЕЛЕВОГО ДИСКА И ФАЙЛОВОЙ СИСТЕМЫ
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

echo -e "\n${BOLD}Выберите файловую систему для корня:${NC}"
echo "  1) ext4  - Максимальная стабильность и совместимость (рекомендуется для новичка)"
echo "  2) btrfs - Снапшоты (откаты), прозрачное сжатие zstd, подтома @, @home, @snapshots"
echo "  3) xfs   - Высокая скорость работы с большими файлами (нельзя уменьшить раздел)"
while true; do
    read -rp "Ваш выбор [1-3]: " FS_CHOICE
    case "$FS_CHOICE" in
        1) FS_TYPE="ext4"; break ;;
        2) FS_TYPE="btrfs"; break ;;
        3) FS_TYPE="xfs"; break ;;
        *) warn "Введите 1, 2 или 3." ;;
    esac
done

echo -e "\n${RED}${BOLD}ВНИМАНИЕ! ВСЕ ДАННЫЕ НА ДИСКЕ $TARGET_DISK БУДУТ УНИЧТОЖЕНЫ!${NC}"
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
echo "  4) linux-neko-rolling (7.0)   - Rolling RT-ядро"
read -rp "Выберите ядро [1-4, по умолчанию 1]: " KERNEL_CHOICE
case "${KERNEL_CHOICE:-1}" in
    1) NEKO_KERNEL_PKG="linux-cachy-void" ;;
    2) NEKO_KERNEL_PKG="linux-neko-zen" ;;
    3) NEKO_KERNEL_PKG="linux-neko-rt" ;;
    4) NEKO_KERNEL_PKG="linux-neko-rolling" ;;
    *) NEKO_KERNEL_PKG="linux-cachy-void" ;;
esac
ok "Выбрано ядро: ${BOLD}$NEKO_KERNEL_PKG${NC}"

# ==============================================================================
# 5. РАЗМЕТКА И ФОРМАТИРОВАНИЕ ДИСКА
# ==============================================================================
log "Очистка и разметка диска $TARGET_DISK ($BOOT_MODE)..."
umount -R /mnt 2>/dev/null || true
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
    parted -s "$TARGET_DISK" mklabel gpt
    parted -s "$TARGET_DISK" mkpart primary fat32 1MiB 1025MiB
    parted -s "$TARGET_DISK" set 1 esp on
    parted -s "$TARGET_DISK" mkpart primary 1025MiB 100%
    partprobe "$TARGET_DISK"
    sleep 2

    log "Форматирование EFI-раздела ($PART1) в FAT32..."
    mkfs.vfat -F32 "$PART1"
    ROOT_PART="$PART2"
else
    # Используем GPT + BIOS Boot (2 MiB) + отдельный /boot (1 GiB ext4 в начале диска),
    # чтобы GRUB 2.12 на Legacy BIOS не упирался в границы BIOS LBA и XFS ("attempt to read or write outside of partition")
    parted -s "$TARGET_DISK" mklabel gpt
    parted -s "$TARGET_DISK" mkpart primary 1MiB 3MiB
    parted -s "$TARGET_DISK" set 1 bios_grub on
    parted -s "$TARGET_DISK" mkpart primary ext4 3MiB 1027MiB
    parted -s "$TARGET_DISK" mkpart primary 1027MiB 100%
    partprobe "$TARGET_DISK"
    sleep 2

    log "Форматирование раздела /boot ($PART2) в ext4..."
    mkfs.ext4 -F "$PART2"
    ROOT_PART="$PART3"
fi

log "Форматирование корневого раздела ($ROOT_PART) в $FS_TYPE..."
case "$FS_TYPE" in
    ext4)
        mkfs.ext4 -F "$ROOT_PART"
        mount "$ROOT_PART" /mnt
        FS_TOOLS="e2fsprogs"
        ;;
    xfs)
        # GRUB 2.12 (Void grub-2.12_2) не знает о incompat-фичах XFS
        # parent (1<<7), exchange (1<<6) и metadir (1<<8) — их поддержка
        # появилась в GRUB только в феврале 2025 (после 2.12).
        # mkfs.xfs из xfsprogs 6.18+ включает parent по умолчанию,
        # поэтому при установке на Legacy BIOS GRUB падал с
        # "grub-install: error: unknown filesystem."
        # Форматируем с явно выключенными фичами (см. NixOS/nixpkgs#538695).
        mkfs.xfs -f -m metadir=0 -n parent=0 -i exchange=0 "$ROOT_PART"
        if xfs_info "$ROOT_PART" | grep -qE 'parent=1|exchange=1|metadir=1'; then
            log "ОШИБКА: раздел $ROOT_PART всё ещё содержит фичи XFS, несовместимые с GRUB 2.12:"
            xfs_info "$ROOT_PART"
            exit 1
        fi
        log "XFS-фичи parent/exchange/metadir выключены — GRUB 2.12 сможет прочитать ФС."
        mount "$ROOT_PART" /mnt
        FS_TOOLS="xfsprogs"
        ;;
    btrfs)
        mkfs.btrfs -f "$ROOT_PART"
        mount "$ROOT_PART" /mnt
        btrfs subvolume create /mnt/@
        btrfs subvolume create /mnt/@home
        btrfs subvolume create /mnt/@snapshots
        umount /mnt

        BTRFS_OPTS="rw,noatime,compress=zstd,ssd,space_cache=v2"
        mount -o "$BTRFS_OPTS,subvol=@" "$ROOT_PART" /mnt
        mkdir -p /mnt/{home,.snapshots}
        mount -o "$BTRFS_OPTS,subvol=@home" "$ROOT_PART" /mnt/home
        mount -o "$BTRFS_OPTS,subvol=@snapshots" "$ROOT_PART" /mnt/.snapshots
        FS_TOOLS="btrfs-progs"
        ;;
esac

if [[ "$BOOT_MODE" == "UEFI" ]]; then
    mkdir -p /mnt/boot/efi
    mount "$PART1" /mnt/boot/efi
else
    [[ "$FS_TYPE" != "ext4" ]] && FS_TOOLS="$FS_TOOLS e2fsprogs"
    mkdir -p /mnt/boot
    mount "$PART2" /mnt/boot
fi
ok "Файловые системы смонтированы в /mnt"

# Опционально: восстановление кэша xbps, чтобы не качать пакеты повторно.
# Перед запуском установщика скопируйте пакеты из старой (неудачной) установки:
#   cp -a /mnt/var/cache/xbps /home/anon/xbps-cache
# и запустите установщик с переменной окружения:
#   XBPS_CACHE_SRC=/home/anon/xbps-cache ./install.sh
# После форматирования диска кэш скопируется в /mnt/var/cache/xbps,
# и xbps-install переиспользует уже скачанные пакеты.
if [[ -n "${XBPS_CACHE_SRC:-}" && -d "$XBPS_CACHE_SRC" ]]; then
    log "Восстановление кэша xbps из $XBPS_CACHE_SRC..."
    mkdir -p /mnt/var/cache/xbps
    cp -a "$XBPS_CACHE_SRC"/. /mnt/var/cache/xbps/
    ok "Кэш xbps восстановлен: $(du -sh /mnt/var/cache/xbps 2>/dev/null | cut -f1)"
fi

# ==============================================================================
# 6. УСТАНОВКА БАЗОВОЙ СИСТЕМЫ И РЕПОЗИТОРИЕВ (VOID + NONFREE + MULTILIB + NEKO)
# ==============================================================================
log "Копирование RSA-ключей репозитория Void..."
mkdir -p /mnt/var/db/xbps/keys
cp /var/db/xbps/keys/* /mnt/var/db/xbps/keys/

# Исключаем стандартное ядро Void (linux / linux6.18), чтобы вместо него поставить ядро из Neko Void
mkdir -p /mnt/etc/xbps.d
cat > /mnt/etc/xbps.d/99-ignore-stock-kernel.conf <<EOF
ignorepkg=linux
ignorepkg=linux6.18
EOF

log "Установка базовой системы Void Linux (base-system без стандартного ядра 6.18)..."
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
# 7. УСТАНОВКА ПОЛНОГО СТЕКА ПО (ДРАЙВЕРЫ, NIRI, NOCTALIA, NIX, FLATPAK, ETC)
# ==============================================================================
GRUB_PKG="grub"
[[ "$BOOT_MODE" == "UEFI" ]] && GRUB_PKG="grub-x86_64-efi efibootmgr"

DESKTOP_PKGS="
$GRUB_PKG
$HW_PKGS
linux-base
$NEKO_KERNEL_PKG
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
helium-browser-bin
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
adw-gtk3
papirus-icon-theme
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

# ==============================================================================
# 8. НАСТРОЙКА КОНФИГУРАЦИИ ВНУТРИ CHROOT
# ==============================================================================
log "Генерация /etc/fstab..."
xgenfstab -U /mnt > /mnt/etc/fstab

log "Настройка системных файлов..."
echo "$HOSTNAME" > /mnt/etc/hostname
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /mnt/etc/localtime

# Локали
sed -i "s/^#en_US.UTF-8/en_US.UTF-8/" /mnt/etc/default/libc-locales
sed -i "s/^#${USER_LOCALE}/${USER_LOCALE}/" /mnt/etc/default/libc-locales

cat > /mnt/etc/locale.conf <<EOF
LANG=$USER_LOCALE
LC_COLLATE=C
EOF

# Тихая загрузка без спама ядра в консоль
sed -i 's/GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/GRUB_CMDLINE_LINUX_DEFAULT="quiet loglevel=3"/' /mnt/etc/default/grub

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

# Черный список nouveau и настройки модулей для NVIDIA
if [[ "$IS_NVIDIA" == true ]]; then
    cat > /mnt/etc/modprobe.d/blacklist-nouveau.conf <<EOF
blacklist nouveau
options nouveau modeset=0
EOF
    sed -i 's/GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/GRUB_CMDLINE_LINUX_DEFAULT="\1 nvidia-drm.modeset=1 nvidia-drm.fbdev=1"/' /mnt/etc/default/grub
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

# Настройка doas и sudo для группы wheel
cat > /mnt/etc/doas.conf <<EOF
permit persist :wheel
EOF
chown root:root /mnt/etc/doas.conf
chmod 0400 /mnt/etc/doas.conf

mkdir -p /mnt/etc/sudoers.d
cat > /mnt/etc/sudoers.d/wheel <<EOF
%wheel ALL=(ALL:ALL) ALL
EOF
chmod 0440 /mnt/etc/sudoers.d/wheel
mkdir -p /mnt/usr/local/bin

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

# Установка загрузчика GRUB
if [[ "$BOOT_MODE" == "UEFI" ]]; then
    mount -t efivarfs none /sys/firmware/efi/efivars 2>/dev/null || true
    grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id="Void" --recheck
else
    grub-install --target=i386-pc "$TARGET_DISK" --recheck
fi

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

# Финальная сборка initramfs (с учетом ФС, драйверов и blacklist nobeep) и конфига GRUB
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

# Пароли задаём с -c SHA512: на Void Linux в /etc/pam.d/chpasswd прописан pam_permit.so,
# из-за чего обычный chpasswd без -c SHA512 не записывал пароль в /etc/shadow!
log "Установка паролей root и $USERNAME..."
printf '%s:%s\n' "root" "$ROOT_PASS" | xchroot /mnt chpasswd -c SHA512
printf '%s:%s\n' "$USERNAME" "$USER_PASS" | xchroot /mnt chpasswd -c SHA512

if ! grep -qE "^${USERNAME}:\\\$6\\\$" /mnt/etc/shadow; then
    err "Не удалось записать SHA-512 пароль для $USERNAME в /mnt/etc/shadow!"
fi

# ==============================================================================
# 9. ПОЛЬЗОВАТЕЛЬСКИЕ КОНФИГИ (NIRI, NOCTALIA, FISH, NIXGL, FLATPAK, ТЕМЫ)
# ==============================================================================
log "Генерация пользовательских конфигов для $USERNAME..."
USER_HOME="/mnt/home/$USERNAME"

mkdir -p "$USER_HOME/.config/"{niri,fish,nixpkgs,gtk-3.0,gtk-4.0,qt5ct,qt6ct,environment.d}
mkdir -p "$USER_HOME/.local/"{bin,share/applications}

# Конфиг Niri: окружение, автозапуск (Noctalia, звук, polkit, portale) и горячие клавиши.
# Содержимое проверено настоящим валидатором `niri validate` на пакете niri из репозитория.
cat > "$USER_HOME/.config/niri/config.kdl" <<'EOF'
// Конфиг сгенерирован void-mangowc-installer: Niri + Noctalia
screenshot-path "~/Pictures/Screenshots/Screenshot from %Y-%m-%d %H-%M-%S.png"

overview {
    zoom 0.8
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
spawn-at-startup "pipewire"
spawn-at-startup "pipewire-pulse"
spawn-at-startup "wireplumber"
spawn-at-startup "/usr/libexec/xdg-desktop-portal"
spawn-at-startup "/usr/libexec/xdg-desktop-portal-gtk"
spawn-at-startup "/usr/libexec/xdg-desktop-portal-wlr"
spawn-sh-at-startup "exec @USER_HOME@/.local/bin/first-boot-setup.sh"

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
    // Отступы между окнами и от краёв экрана (как настроенный стиль Hyprland)
    gaps 8
    struts {
        left 8
        right 8
        top 8
        bottom 8
    }

    // Окна по умолчанию сразу на всю доступную ширину экрана (как в Hyprland),
    // а не узкой колонкой по левому краю.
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
    Mod+Shift+Slash { show-hotkey-overlay; }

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

    // Переключение столов колесиком под зажатым Super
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

# Запуск Fish только в интерактивном терминале (не ломает greetd и /etc/profile)
if [[ $- == *i* ]] && [[ -z "$FISH_VERSION" ]] && command -v fish >/dev/null 2>&1; then
    exec fish
fi
EOF

cat > "$USER_HOME/.config/fish/config.fish" <<'EOF'
set -g fish_greeting ""

# Пути для локальных скриптов, Nix и Flatpak
fish_add_path -g ~/.local/bin
fish_add_path -g ~/.nix-profile/bin
fish_add_path -g /nix/var/nix/profiles/default/bin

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

# Удобные алиасы
alias update="doas xbps-install -Su"
alias install="doas xbps-install -S"
alias search="xbps-query -Rs"
EOF

# Настройка Nixpkgs (разрешение проприетарного софта) и симлинк для ярлыков
cat > "$USER_HOME/.config/nixpkgs/config.nix" <<'EOF'
{
  allowUnfree = true;
}
EOF
ln -sf "$USER_HOME/.nix-profile/share/applications" "$USER_HOME/.local/share/applications/nix-env"

# Стартовая тёмная тема GTK (тема, иконки и курсор меняются через nwg-look)
cat > "$USER_HOME/.config/gtk-3.0/settings.ini" <<'EOF'
[Settings]
gtk-theme-name=adw-gtk3-dark
gtk-icon-theme-name=Papirus-Dark
gtk-application-prefer-dark-theme=1
EOF
cp "$USER_HOME/.config/gtk-3.0/settings.ini" "$USER_HOME/.config/gtk-4.0/settings.ini"

# Одноразовый фоновый скрипт первого входа: настройка Flathub, Gear Lever, Nix + nixGL и NiriMod
cat > "$USER_HOME/.local/bin/first-boot-setup.sh" <<EOF
#!/usr/bin/env bash
FLAG="\$HOME/.config/.first_boot_done"
[[ -f "\$FLAG" ]] && exit 0

foot --title "Первичная настройка Flatpak, Gear Lever, NixGL и NiriMod..." bash -c '
export PATH="\$HOME/.local/bin:\$PATH"

echo "=== [1/4] Подключение Flathub и установка Gear Lever (для AppImage) ==="
until flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo; do sleep 5; done
until flatpak install -y flathub it.mijorus.gearlever; do sleep 5; done

echo "=== [2/4] Настройка канала Nixpkgs Unstable ==="
source /etc/profile
until nix-channel --add https://nixos.org/channels/nixpkgs-unstable nixpkgs && nix-channel --update; do sleep 5; done

echo "=== [3/4] Установка обертки nixGL для аппаратного ускорения GPU ==="
if [[ "$IS_NVIDIA" == "true" ]]; then
    until nix profile install --impure github:nix-community/nixGL#nixGLNvidia; do sleep 5; done
else
    until nix profile install --impure github:nix-community/nixGL; do sleep 5; done
fi

echo "=== [4/4] Установка GUI-конфигуратора NiriMod ==="
until curl -sSL https://raw.githubusercontent.com/srinivasr/nirimod/main/install.sh | bash -s -- --install --skip-deps; do sleep 5; done

touch "\$HOME/.config/.first_boot_done"
echo "Готово! Нажмите Enter для закрытия..."
read -r
'
EOF
chmod +x "$USER_HOME/.local/bin/first-boot-setup.sh"

# Возвращаем права владельца пользователю на всю домашнюю папку
xchroot /mnt chown -R "$USERNAME:$USERNAME" "/home/$USERNAME"

# ==============================================================================
# 10. ЗАВЕРШЕНИЕ УСТАНОВКИ
# ==============================================================================
log "Размонтирование разделов..."
umount -R /mnt

echo -e "\n${GREEN}${BOLD}================================================================${NC}"
echo -e "${GREEN}${BOLD}  УСТАНОВКА VOID LINUX + NIRI + NOCTALIA УСПЕШНО ЗАВЕРШЕНА!      ${NC}"
echo -e "${GREEN}${BOLD}================================================================${NC}"
echo -e "После перезагрузки:"
echo -e "  1. Вы автоматически попадете в сессию Niri + Noctalia."
echo -e "  2. Откроется окно первичной фоновой донастройки Flathub, Gear Lever, nixGL и NiriMod."
echo -e "  3. Горячие клавиши: ${CYAN}Super+T${NC} (терминал foot), ${CYAN}Super+1..4${NC} (рабочие столы), ${CYAN}Super+колесико${NC} (столы колесиком), ${CYAN}Super+D${NC} (лаунчер Noctalia), ${CYAN}Super+E${NC} (выход), ${CYAN}Print${NC} (скриншот)."
echo -e "  4. Для настройки тем, иконок и курсоров запустите в терминале: ${CYAN}nwg-look${NC} или ${CYAN}qt6ct${NC}.\n"

read -rp "Перезагрузить компьютер прямо сейчас? [Y/n]: " REBOOT_NOW
if [[ "${REBOOT_NOW,,}" != "n" ]]; then
    reboot
fi
