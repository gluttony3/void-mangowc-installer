# Горячие клавиши

| Клавиша | Действие |
|---|---|
| `Super + T` | Терминал **foot** |
| `Super + Q` | Закрыть окно |
| `Super + F` | Полноэкранный режим |
| `Super + W` | Плавающее / тайловое окно |
| `Super + 1…4` | Переключить рабочий стол (всего **4** стола) |
| `Super + колесико мыши` | Переключение рабочих столов колесиком |
| `Super + D` | Лаунчер Noctalia |
| `Super + S` | Центр управления Noctalia |
| `Super + Tab` / `Alt + Tab` | Переключатель окон Noctalia |
| `Print` | Скриншот области (grim + slurp + satty) |
| `Super + E` | Выход из сессии (с подтверждением) |

---

## 🚀 Быстрый запуск

Скопируйте и вставьте в терминал на Live-образе Void Linux (glibc):

```bash
git clone https://github.com/gluttony3/void-mangowc-installer.git
cd void-mangowc-installer
sudo ./install.sh
```

> Если команда `git` не найдена — сначала установите его: `xbps-install -Sy git`
> Скрипт должен запускаться от **root** (на Live-образе Void вы уже вошли как root)

---

## 💾 Атомарная схема установки

Скрипт размечает диск в **GPT** (работает и на UEFI, и на Legacy BIOS):

| Раздел | Метка | ФС | Содержимое |
|---|---|---|---|
| p1 (UEFI) / p1 (BIOS) | `EFI` / `bios_grub` | FAT32 / — | ESP (1 GiB) или загрузочный сектор (2 MiB) |
| p2 | `VOID_SYSTEM` | ext4, 16 GiB | GRUB, ядро, initramfs, `rootfs-current.squashfs` |
| p3 | `VOID_DATA` | ext4 / xfs / btrfs | `home`, `nix`, `flatpak`, `containers`, `state`, `atomic-builder` |

Корень системы — **SquashFS + OverlayFS** (нижний слой `rootfs-current.squashfs` ro, верхний — tmpfs):

- изменения `/etc` живут до перезагрузки;
- постоянные данные переживают перезагрузку через bind-монтирования из `/data`:
  `/home`, `/nix`, `/var/lib/flatpak`, `/var/lib/containers`,
  Wi-Fi (`/data/state/nm-connections` → `/etc/NetworkManager/system-connections`),
  Bluetooth (`/data/state/bluetooth` → `/var/lib/bluetooth`);
- пакетного менеджера в образе нет — обновления через `doas atomic-update`
  (пересборка образа из `/data/atomic-builder`: статический xbps + `recipe.env`
  + ключи репозиториев, кэш пакетов в `/data/atomic-builder/xbps-cache`);
- откат: положите `rootfs-prev.squashfs` рядом с `rootfs-current.squashfs` —
  в GRUB появится запись отката.
