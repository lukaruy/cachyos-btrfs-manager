#!/bin/bash
set -e

MNT="/mnt/btrfs_admin"
EFI_MNT="/mnt/efi_admin"

BASE_ENVS=(
    "angelos:AngelOS"
    "gaming:Gaming"
)

ISOLATED_SYS_SUBVOLS=("root")

DISK=""
UUID=""
EFI_DISK=""

find_btrfs_disk() {
    local root_src
    root_src=$(findmnt -no SOURCE / 2>/dev/null | sed 's/\[.*\]//' || true)
    if [[ "$root_src" == /dev/* ]] && [ "$(findmnt -no FSTYPE / 2>/dev/null)" = "btrfs" ]; then
        DISK="$root_src"
        return
    fi

    local part
    for part in $(lsblk -rnpo NAME,FSTYPE | awk '$2=="btrfs"{print $1}'); do
        sudo mkdir -p "$MNT"
        if sudo mount -o subvolid=5 "$part" "$MNT" 2>/dev/null; then
            if [ -d "$MNT/@" ] && [ -f "$MNT/@/etc/fstab" ]; then
                DISK="$part"
                sudo umount "$MNT"
                return
            fi
            sudo umount "$MNT"
        fi
    done

    echo "Ошибка: раздел BTRFS с базовым подтомом @ не найден!"
    exit 1
}

mount_root() {
    [ -z "$DISK" ] && find_btrfs_disk
    sudo mkdir -p "$MNT"
    if ! mountpoint -q "$MNT"; then
        sudo mount -o subvolid=5 "$DISK" "$MNT"
    fi

    if [ -f "$MNT/@/etc/fstab" ]; then
        UUID=$(awk '$2=="/"{sub(/UUID=/,"",$1); print $1}' "$MNT/@/etc/fstab")
        local efi_uuid
        efi_uuid=$(awk '$2=="/boot" || $2=="/boot/efi"{sub(/UUID=/,"",$1); print $1; exit}' "$MNT/@/etc/fstab")
        if [ -n "$efi_uuid" ]; then
            EFI_DISK="/dev/disk/by-uuid/$efi_uuid"
        fi
    fi

    if [ -z "$EFI_DISK" ]; then
        local boot_src
        boot_src=$(findmnt -no SOURCE /boot 2>/dev/null | sed 's/\[.*\]//' || true)
        [[ "$boot_src" == /dev/* ]] && EFI_DISK="$boot_src"
    fi
}

unmount_all() {
    if mountpoint -q "$EFI_MNT"; then
        sudo umount "$EFI_MNT" 2>/dev/null || true
    fi
    sudo rmdir "$EFI_MNT" 2>/dev/null || true

    if mountpoint -q "$MNT"; then
        sudo umount "$MNT" 2>/dev/null || true
    fi
    sudo rmdir "$MNT" 2>/dev/null || true
}

trap unmount_all EXIT

ensure_data_subvol() {
    if [ ! -d "$MNT/@data" ]; then
        sudo btrfs subvolume create "$MNT/@data"
    fi
    sudo chown -R 1000:1000 "$MNT/@data"
    mkdir -p "$MNT/@data"/{Downloads,Documents,Pictures,Music,Videos,Projects,Games}
}

setup_snapshots_subvol() {
    local target_root="$1"
    if [ -d "$target_root/.snapshots" ] && ! sudo btrfs subvolume show "$target_root/.snapshots" >/dev/null 2>&1; then
        sudo rm -rf "$target_root/.snapshots"
    fi
    if [ ! -d "$target_root/.snapshots" ]; then
        sudo btrfs subvolume create "$target_root/.snapshots"
        sudo chmod 750 "$target_root/.snapshots"
    fi
}

delete_subvol_recursive() {
    local target="$1"
    local rel="${target#$MNT/}"
    if [ -d "$target" ]; then
        sudo btrfs subvolume list "$MNT" 2>/dev/null | awk '{print $9}' | grep "^${rel}/" | awk '{print length, $0}' | sort -rn | cut -d" " -f2- | while read -r sub; do
            sudo btrfs subvolume delete "$MNT/$sub"
        done
        sudo btrfs subvolume delete "$target"
    fi
}

update_env_fstab() {
    local env="$1"
    local fstab="$MNT/@$env/etc/fstab"

    sudo awk -v e="$env" -v uuid="$UUID" -v iso=" ${ISOLATED_SYS_SUBVOLS[*]} " '
    $1 ~ /^UUID=/ && ($2 == "/" || $2 == "/home" || $2 == "/root" || $2 == "/srv" || $2 == "/var/tmp" || $2 == "/var/log" || $2 == "/var/cache" || $2 == "/data") {
        $1 = "UUID=" uuid
    }
    $2 == "/"        { sub(/subvol=\/@[^,]*/, "subvol=/@" e) }
    $2 == "/home"    { sub(/subvol=\/@[^,]*/, "subvol=/@home_" e) }
    $2 == "/root"    { if (index(iso, " root ")) sub(/subvol=\/@[^,]*/, "subvol=/@root_" e); else sub(/subvol=\/@[^,]*/, "subvol=/@root") }
    $2 == "/srv"     { if (index(iso, " srv "))  sub(/subvol=\/@[^,]*/, "subvol=/@srv_" e);  else sub(/subvol=\/@[^,]*/, "subvol=/@srv") }
    $2 == "/var/tmp" { if (index(iso, " tmp "))  sub(/subvol=\/@[^,]*/, "subvol=/@tmp_" e);  else sub(/subvol=\/@[^,]*/, "subvol=/@tmp") }
    $2 == "/var/log" { if (index(iso, " log "))  sub(/subvol=\/@[^,]*/, "subvol=/@log_" e);  else sub(/subvol=\/@[^,]*/, "subvol=/@log") }
    { print }
    ' "$fstab" | sudo tee "${fstab}.tmp" > /dev/null
    sudo mv "${fstab}.tmp" "$fstab"

    sudo mkdir -p "$MNT/@$env/data"
    if ! grep -q "subvol=/@data" "$fstab"; then
        echo "UUID=$UUID  /data  btrfs  subvol=/@data,defaults,noatime,compress=zstd  0 0" | sudo tee -a "$fstab" > /dev/null
    fi
}

create_env_subvols() {
    local env="$1"
    local src="${2:-base}"
    local src_root="@"
    local src_home="@home"

    if [ "$src" != "base" ]; then
        src_root="@$src"
        src_home="@home_$src"
    fi

    if [ ! -d "$MNT/$src_root" ]; then
        echo "Ошибка: исходный подтом $src_root не найден!"
        exit 1
    fi

    ensure_data_subvol

    if [ ! -d "$MNT/@$env" ]; then
        sudo btrfs subvolume snapshot "$MNT/$src_root" "$MNT/@$env"
    fi
    if [ ! -d "$MNT/@home_$env" ]; then
        sudo btrfs subvolume snapshot "$MNT/$src_home" "$MNT/@home_$env"
    fi

    for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
        local src_sys="@$sub"
        if [ "$src" != "base" ] && [ -d "$MNT/@${sub}_${src}" ]; then
            src_sys="@${sub}_${src}"
        fi
        if [ -d "$MNT/$src_sys" ] && [ ! -d "$MNT/@${sub}_${env}" ]; then
            sudo btrfs subvolume snapshot "$MNT/$src_sys" "$MNT/@${sub}_${env}"
        fi
    done

    setup_snapshots_subvol "$MNT/@$env"
    update_env_fstab "$env"

    local user_dir
    user_dir=$(ls "$MNT/@home_$env" | head -n 1)
    if [ -n "$user_dir" ]; then
        for folder in Downloads Documents Pictures Music Videos Projects; do
            sudo rm -rf "$MNT/@home_$env/$user_dir/$folder"
            sudo ln -s "/data/$folder" "$MNT/@home_$env/$user_dir/$folder"
        done
        sudo chown -h -R 1000:1000 "$MNT/@home_$env/$user_dir"
    fi
}

get_limine_conf() {
    local conf="/boot/limine.conf"
    if ! mountpoint -q /boot; then
        [ -z "$EFI_DISK" ] && mount_root
        sudo mkdir -p "$EFI_MNT"
        if ! mountpoint -q "$EFI_MNT"; then
            sudo mount "$EFI_DISK" "$EFI_MNT"
        fi
        conf="$EFI_MNT/limine.conf"
    fi
    echo "$conf"
}

add_limine_entry() {
    local env="$1"
    local title="${2:-$env}"
    local conf
    conf=$(get_limine_conf)

    if grep -q "rootflags=subvol=/@$env " "$conf"; then
        echo "Запись для @$env уже есть в $conf"
        return
    fi

    sudo cp "$conf" "${conf}.bak"

    sudo python3 -c "
with open('$conf', 'r') as f:
    text = f.read()

lines = []
in_block = False
for line in text.splitlines():
    if line.strip() == '//linux-cachyos':
        in_block = True
        continue
    if in_block:
        if line.strip() == '' or line.strip().startswith('//') or line.strip().startswith('/+'):
            break
        if any(line.strip().startswith(k) for k in ('protocol:', 'module_path:', 'path:', 'cmdline:')):
            clean_line = line.strip()
            if ('module_path:' in clean_line or 'path:' in clean_line) and '#' in clean_line:
                clean_line = clean_line.split('#')[0]
            lines.append('        ' + clean_line)

block = '\n'.join(lines).replace('rootflags=subvol=/@', 'rootflags=subvol=/@$env')
new_entry = f'    //CachyOS ($title)\n{block}\n\n'

if '/+4 Environments' in text:
    if '/+Other systems and bootloaders' in text:
        text = text.replace('/+Other systems and bootloaders', new_entry + '/+Other systems and bootloaders', 1)
    else:
        text += '\n' + new_entry
elif '/+Environments' in text:
    if '/+Other systems and bootloaders' in text:
        text = text.replace('/+Other systems and bootloaders', new_entry + '/+Other systems and bootloaders', 1)
    else:
        text += '\n' + new_entry
else:
    section = '/+4 Environments\n' + new_entry
    if '/+Other systems and bootloaders' in text:
        text = text.replace('/+Other systems and bootloaders', section + '/+Other systems and bootloaders', 1)
    else:
        text += '\n' + section

with open('$conf', 'w') as f:
    f.write(text)
"
    echo "Пункт 'CachyOS ($title)' добавлен в $conf"
}

remove_limine_entry() {
    local env="$1"
    local conf
    conf=$(get_limine_conf)

    sudo cp "$conf" "${conf}.bak"

    sudo python3 -c "
with open('$conf', 'r') as f:
    lines = f.readlines()

out = []
skip = False
for i, line in enumerate(lines):
    if line.strip().startswith('//CachyOS ('):
        block_text = ''.join(lines[i:i+7])
        if f'rootflags=subvol=/@${env} ' in block_text:
            skip = True
            continue
    if skip:
        if line.strip() == '' or line.strip().startswith('//') or line.strip().startswith('/+'):
            skip = False
            if line.strip() == '':
                continue
        else:
            continue
    out.append(line)

with open('$conf', 'w') as f:
    f.writelines(out)
"
    echo "Запись для @$env удалена из $conf"
}

get_all_envs() {
    for dir in "$MNT"/@*; do
        [ -d "$dir" ] || continue
        local name
        name=$(basename "$dir")
        case "$name" in
            @|@home|@home_*|@data|@backups|@cache|@cache_*|@log|@log_*|@root|@root_*|@srv|@srv_*|@tmp|@tmp_*)
                continue
                ;;
            *)
                echo "${name#@}"
                ;;
        esac
    done
}

backup_single_target() {
    local target="$1"
    local snap_dir="$2"

    if [ "$target" = "base" ]; then
        [ -d "$MNT/@" ] || { echo "Ошибка: подтом @ не найден!"; exit 1; }
        sudo btrfs subvolume snapshot -r "$MNT/@" "$snap_dir/@"
        [ -d "$MNT/@home" ] && sudo btrfs subvolume snapshot -r "$MNT/@home" "$snap_dir/@home"
        for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
            [ -d "$MNT/@$sub" ] && sudo btrfs subvolume snapshot -r "$MNT/@$sub" "$snap_dir/@$sub"
        done
    else
        [ -d "$MNT/@$target" ] || { echo "Ошибка: окружение '@$target' не найдено!"; exit 1; }
        sudo btrfs subvolume snapshot -r "$MNT/@$target" "$snap_dir/@$target"
        [ -d "$MNT/@home_$target" ] && sudo btrfs subvolume snapshot -r "$MNT/@home_$target" "$snap_dir/@home_$target"
        for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
            [ -d "$MNT/@${sub}_${target}" ] && sudo btrfs subvolume snapshot -r "$MNT/@${sub}_${target}" "$snap_dir/@${sub}_${target}"
        done
    fi
}

case "$1" in
    init)
        mount_root
        sudo rmdir "$MNT/boot_efi" 2>/dev/null || true
        ensure_data_subvol

        for item in "${BASE_ENVS[@]}"; do
            env="${item%%:*}"
            title="${item##*:}"
            create_env_subvols "$env" "base"
            add_limine_entry "$env" "$title"
        done

        echo "=== SUBVOLUMES ==="
        sudo btrfs subvolume list "$MNT"
        echo "=== LIMINE.CONF ==="
        tail -n 45 "$(get_limine_conf)"
        echo "Готово: окружения, @data, .snapshots и Limine настроены (UUID: $UUID)."
        ;;

    reset)
        ENV="$2"
        SOURCE="${3:-base}"
        if [ -z "$ENV" ] || [ "$ENV" = "base" ] || [ "$ENV" = "data" ] || [ "$ENV" = "backups" ]; then
            echo "Использование: bash $0 reset <имя_окружения> [источник: base|kde|...]"
            exit 1
        fi
        CURRENT_SUB=$(findmnt -no OPTIONS / 2>/dev/null | grep -oE 'subvol=/@[^,]+' | sed 's|subvol=/@||' || true)
        if [ "$CURRENT_SUB" = "$ENV" ]; then
            echo "Ошибка: нельзя сбросить окружение '@$ENV', в которое вы сейчас загружены! Загрузитесь в другое или в Live-сессию."
            exit 1
        fi
        mount_root
        delete_subvol_recursive "$MNT/@$ENV"
        delete_subvol_recursive "$MNT/@home_$ENV"
        for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
            delete_subvol_recursive "$MNT/@${sub}_${ENV}"
        done
        create_env_subvols "$ENV" "$SOURCE"
        echo "Готово: окружение '@$ENV' сброшено до чистого '$SOURCE' (запись в Limine сохранена)."
        ;;

    split-sys)
        mount_root
        for env in $(get_all_envs); do
            for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
                if [ -d "$MNT/@$sub" ] && [ ! -d "$MNT/@${sub}_${env}" ]; then
                    sudo btrfs subvolume snapshot "$MNT/@$sub" "$MNT/@${sub}_${env}"
                fi
            done
            update_env_fstab "$env"
            echo "Системные подтома (${ISOLATED_SYS_SUBVOLS[*]}) разделены для @$env"
        done
        echo "Готово: во всех окружениях настроены выбранные системные подтома."
        ;;

    fix-fstab)
        mount_root
        for env in $(get_all_envs); do
            update_env_fstab "$env"
            echo "Проверен и исправлен fstab для @$env (UUID: $UUID)"
        done
        ;;

    rebuild-limine)
        mount_root
        CONF=$(get_limine_conf)
        if [ -f "${CONF}.bak" ]; then
            sudo cp "${CONF}.bak" "$CONF"
        fi
        for item in "${BASE_ENVS[@]}"; do
            add_limine_entry "${item%%:*}" "${item##*:}"
        done
        echo "=== ПРОВЕРКА LIMINE.CONF ==="
        tail -n 45 "$CONF"
        ;;

    add)
        ENV="$2"
        TITLE="${3:-$ENV}"
        SOURCE="${4:-base}"
        if [ -z "$ENV" ]; then
            echo "Использование: bash $0 add <имя_подтома> [\"Название в меню\"] [источник: base|kde|...]"
            exit 1
        fi
        mount_root
        create_env_subvols "$ENV" "$SOURCE"
        add_limine_entry "$ENV" "$TITLE"
        echo "Готово: окружение '@$ENV' (клон '$SOURCE') создано и добавлено в Limine."
        ;;

    remove)
        ENV="$2"
        if [ -z "$ENV" ] || [ "$ENV" = "base" ] || [ "$ENV" = "data" ] || [ "$ENV" = "backups" ]; then
            echo "Использование: bash $0 remove <имя_окружения>"
            exit 1
        fi
        CURRENT_SUB=$(findmnt -no OPTIONS / 2>/dev/null | grep -oE 'subvol=/@[^,]+' | sed 's|subvol=/@||' || true)
        if [ "$CURRENT_SUB" = "$ENV" ]; then
            echo "Ошибка: нельзя удалить окружение '@$ENV', в которое вы сейчас загружены! Загрузитесь в другое."
            exit 1
        fi
        mount_root
        delete_subvol_recursive "$MNT/@$ENV"
        delete_subvol_recursive "$MNT/@home_$ENV"
        for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
            delete_subvol_recursive "$MNT/@${sub}_${ENV}"
        done
        remove_limine_entry "$ENV"
        echo "Готово: окружение '@$ENV' и все его подтома полностью удалены."
        ;;

    fix)
        mount_root
        for env in $(get_all_envs); do
            setup_snapshots_subvol "$MNT/@$env"
        done
        echo "Готово: подтома .snapshots проверены во всех окружениях: $(get_all_envs | tr '\n' ' ')"
        ;;

    backup)
        TARGET="$2"
        mount_root
        DATE=$(date +%Y-%m-%d_%H-%M)
        if [ ! -d "$MNT/@backups" ]; then
            sudo btrfs subvolume create "$MNT/@backups"
        fi

        if [ -n "$TARGET" ]; then
            SNAP_NAME="${DATE}_${TARGET}"
            [ -d "$MNT/@backups/$SNAP_NAME" ] && SNAP_NAME="${DATE}_${TARGET}_$(date +%S)"
            sudo mkdir -p "$MNT/@backups/$SNAP_NAME"
            backup_single_target "$TARGET" "$MNT/@backups/$SNAP_NAME"
            echo "Готово: окружение '$TARGET' сохранено в @backups/$SNAP_NAME"
        else
            SNAP_NAME="$DATE"
            [ -d "$MNT/@backups/$SNAP_NAME" ] && SNAP_NAME="${DATE}_$(date +%S)"
            sudo mkdir -p "$MNT/@backups/$SNAP_NAME"
            backup_single_target "base" "$MNT/@backups/$SNAP_NAME"
            for env in $(get_all_envs); do
                backup_single_target "$env" "$MNT/@backups/$SNAP_NAME"
            done
            echo "Готово: резерв и все окружения ($(get_all_envs | tr '\n' ' ')) сохранены в @backups/$SNAP_NAME"
        fi
        ;;

    list)
        mount_root
        echo "Раздел BTRFS: $DISK (UUID: $UUID)"
        echo "Раздел EFI:   $EFI_DISK"
        echo "Активные окружения: $(get_all_envs | tr '\n' ' ')"
        echo "Доступные снимки в @backups:"
        if [ -d "$MNT/@backups" ] && [ -n "$(ls -A "$MNT/@backups" 2>/dev/null)" ]; then
            for snap in "$MNT/@backups"/*; do
                [ -d "$snap" ] || continue
                sname=$(basename "$snap")
                roots=$(ls -1 "$snap" 2>/dev/null | grep -vE '^@(home|root|srv|tmp|log)' | tr '\n' ' ')
                echo "  $sname  [ $roots]"
            done
        else
            echo "  Снимков пока нет."
        fi
        ;;

    restore)
        DATE="$2"
        TARGET="$3"
        if [ -z "$DATE" ] || [ -z "$TARGET" ]; then
            echo "Использование: bash $0 restore <ДАТА_СНИМКА> <имя_окружения|base>"
            exit 1
        fi
        CURRENT_SUB=$(findmnt -no OPTIONS / 2>/dev/null | grep -oE 'subvol=/@[^,]+' | sed 's|subvol=/@||' || true)
        if [ "$CURRENT_SUB" = "$TARGET" ] || { [ "$TARGET" = "base" ] && [ "$CURRENT_SUB" = "" ]; }; then
            echo "Ошибка: нельзя откатить окружение '$TARGET', в которое вы сейчас загружены! Загрузитесь в другое."
            exit 1
        fi
        mount_root

        if [ "$TARGET" = "base" ]; then
            ROOT_SUB="@"
            HOME_SUB="@home"
        else
            ROOT_SUB="@$TARGET"
            HOME_SUB="@home_$TARGET"
        fi

        if [ ! -d "$MNT/@backups/$DATE/$ROOT_SUB" ]; then
            echo "Ошибка: снимок $DATE/$ROOT_SUB не найден!"
            exit 1
        fi

        delete_subvol_recursive "$MNT/$ROOT_SUB"
        delete_subvol_recursive "$MNT/$HOME_SUB"

        sudo btrfs subvolume snapshot "$MNT/@backups/$DATE/$ROOT_SUB" "$MNT/$ROOT_SUB"
        sudo btrfs subvolume snapshot "$MNT/@backups/$DATE/$HOME_SUB" "$MNT/$HOME_SUB"

        for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
            local_sys="@${sub}_${TARGET}"
            [ "$TARGET" = "base" ] && local_sys="@$sub"
            if [ -d "$MNT/@backups/$DATE/$local_sys" ]; then
                delete_subvol_recursive "$MNT/$local_sys"
                sudo btrfs subvolume snapshot "$MNT/@backups/$DATE/$local_sys" "$MNT/$local_sys"
            fi
        done

        if [ "$TARGET" != "base" ]; then
            setup_snapshots_subvol "$MNT/$ROOT_SUB"
        fi

        echo "Готово: система '$TARGET' и её подтома восстановлены из снимка $DATE. Перезагрузитесь."
        ;;

    *)
        echo "Команды управления мультизагрузкой CachyOS:"
        echo "  bash $0 init                            - полная разметка (окружения, @data, @root и Limine)"
        echo "  bash $0 reset <имя> [источник]          - сбросить окружение до чистого @ (или другого) без удаления из Limine"
        echo "  bash $0 add <имя> [\"Название\"] [источник] - создать/клонировать окружение и добавить в Limine"
        echo "  bash $0 remove <имя>                    - удалить окружение, все его подтома и пункт из Limine"
        echo "  bash $0 split-sys                       - разделить выбранные системные подтома для существующих окружений"
        echo "  bash $0 fix-fstab                       - исправить точки монтирования в fstab всех окружений"
        echo "  bash $0 rebuild-limine                  - пересобрать меню Limine из .bak"
        echo "  bash $0 fix                             - создать/исправить .snapshots во всех окружениях"
        echo "  bash $0 backup [имя|base]               - снимок всех окружений или одного выбранного в @backups"
        echo "  bash $0 list                            - показать диски, список окружений и содержимое снимков"
        echo "  bash $0 restore <ДАТА_СНИМКА> <имя|base>- откатить выбранное окружение со всеми его подтомами"
        ;;
esac
