#!/bin/bash
# =============================================================================
# common.sh — вспомогательные функции (общие для всех профилей)
# Переменные конфигурации — в <профиль>/env
#
# Скрипты вызываются из ./build.sh, который экспортирует:
#   SCRIPTS_DIR — каталог общих скриптов (корень/scripts)
#   BUILD_DIR   — каталог профиля (env + overlay + out + src)
# и подключает их так:
#   source "${BUILD_DIR}/env"
#   source "${SCRIPTS_DIR}/common.sh"
# =============================================================================

# =============================================================================
# Цвета и логирование
# =============================================================================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log()  { echo -e "${GREEN}==> $1${NC}"; }
warn() { echo -e "${YELLOW}[!] $1${NC}"; }
die()  { echo -e "${RED}[ERROR] $1${NC}"; exit 1; }

# =============================================================================
# Монтирование виртуальных ФС для chroot
# =============================================================================
mount_virtfs() {
    local rdir="${1}"
    mount -t proc   proc    "${rdir}/proc"    2>/dev/null || true
    mount -t sysfs  sysfs   "${rdir}/sys"     2>/dev/null || true
    mount -o bind   /dev    "${rdir}/dev"     2>/dev/null || true
    mount -t devpts devpts  "${rdir}/dev/pts" 2>/dev/null || true
}

umount_virtfs() {
    local rdir="${1}"
    umount "${rdir}/dev/pts" 2>/dev/null || true
    umount "${rdir}/dev"     2>/dev/null || true
    umount "${rdir}/proc"    2>/dev/null || true
    umount "${rdir}/sys"     2>/dev/null || true
}

# =============================================================================
# Тулчейн Linaro GCC 4.9
# =============================================================================
setup_toolchain() {
    local probe_bin="${CROSS_COMPILE_LINARO}gcc"
    if command -v "${probe_bin}" &>/dev/null; then
        log "Тулчейн OK: $(${probe_bin} --version | head -1)"
    else
        warn "Тулчейн '${probe_bin}' не найден в PATH — убедитесь что Docker-образ собран правильно"
    fi
}

# =============================================================================
# apply_overlay — наложение оверлея на rootfs
#
# Структура оверлея (всё относительно BUILD_DIR):
#   libs/            → /usr/local/lib/          + ldconfig
#   bins/            → /usr/local/bin/          + chmod +x
#   network/         → /etc/systemd/network/    + включает systemd-networkd
#   sources/         → /etc/apt/sources.list.d/ (каждый файл отдельно)
#   packages/*.list  → устанавливает пакеты через apt
#   services/*.service → /etc/systemd/system/  + systemctl enable
# =============================================================================
setup_locale() {
    local target_dir="${1}"
    [ -d "${target_dir}" ] || die "setup_locale: rootfs не найден: ${target_dir}"

    if [ "${LOCALE_ENABLE:-true}" != "true" ]; then
        warn "Локаль пропущена (LOCALE_ENABLE=false)"
        return 0
    fi

    local locale_list=("${LOCALE_LIST[@]}")
    [ ${#locale_list[@]} -eq 0 ] && locale_list=("en_US.UTF-8 UTF-8")
    local locale_default="${LOCALE_DEFAULT:-en_US.UTF-8}"

    log "Настройка локали (по умолчанию: ${locale_default})..."

    rm -f "${target_dir}/etc/resolv.conf"
    cp /etc/resolv.conf "${target_dir}/etc/resolv.conf"

    mount_virtfs "${target_dir}"

    # Пакет locales может отсутствовать если не был в BASE_PACKAGES_LIST
    if ! chroot "${target_dir}" dpkg -s locales &>/dev/null; then
        log "  Пакет locales не установлен — устанавливаем..."
        chroot "${target_dir}" /bin/bash -c \
            "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y locales" \
            || die "Не удалось установить пакет locales"
    fi

    # Перезаписываем /etc/locale.gen нужным набором локалей
    : > "${target_dir}/etc/locale.gen"
    for loc_entry in "${locale_list[@]}"; do
        echo "${loc_entry}" >> "${target_dir}/etc/locale.gen"
        log "  locale.gen: ${loc_entry}"
    done

    chroot "${target_dir}" locale-gen \
        || die "locale-gen завершился с ошибкой"

    chroot "${target_dir}" update-locale \
        --reset LANG="${locale_default}" LC_ALL="${locale_default}" \
        || die "update-locale завершился с ошибкой"

    umount_virtfs "${target_dir}"
    rm -f "${target_dir}/etc/resolv.conf"

    log "Локаль настроена: LANG=${locale_default} (сгенерировано: ${#locale_list[@]})"
}

apply_overlay() {
    local target_dir="${1}"

    [ -d "${target_dir}" ] || die "Целевой rootfs не найден: ${target_dir}"

    log "Наложение оверлея на ${target_dir}..."

    # Проверка наличия реальных файлов (игнорируем .gitkeep)
    has_files() {
        local dir="${1}"
        [ -d "${dir}" ] || return 1
        find "${dir}" -maxdepth 1 -type f ! -name ".gitkeep" | grep -q .
    }

    # --- libs/ ---
    if has_files "${OVERLAY_LIBS}"; then
        log "  libs/ → /usr/local/lib/"
        mkdir -p "${target_dir}/usr/local/lib"
        find "${OVERLAY_LIBS}" -maxdepth 1 -type f ! -name ".gitkeep" \
            -exec cp -v {} "${target_dir}/usr/local/lib/" \;
        mount_virtfs "${target_dir}"
        chroot "${target_dir}" ldconfig
        umount_virtfs "${target_dir}"
    else
        warn "  libs/ — пусто, пропускаем"
    fi

    # --- bins/ ---
    if has_files "${OVERLAY_BINS}"; then
        log "  bins/ → /usr/local/bin/"
        mkdir -p "${target_dir}/usr/local/bin"
        find "${OVERLAY_BINS}" -maxdepth 1 -type f ! -name ".gitkeep" \
            -exec cp -v {} "${target_dir}/usr/local/bin/" \;
        chmod +x "${target_dir}/usr/local/bin/"*
    else
        warn "  bins/ — пусто, пропускаем"
    fi

    # --- network/ ---
    if has_files "${OVERLAY_NETWORK}"; then
        log "  network/ → /etc/systemd/network/ + systemd-networkd"
        mkdir -p "${target_dir}/etc/systemd/network"
        find "${OVERLAY_NETWORK}" -maxdepth 1 -type f ! -name ".gitkeep" \
            -exec cp -v {} "${target_dir}/etc/systemd/network/" \;
        rm -f "${target_dir}/etc/network/interfaces"
        ln -sf /run/systemd/resolve/stub-resolv.conf \
            "${target_dir}/etc/resolv.conf" 2>/dev/null || true
        mount_virtfs "${target_dir}"
        chroot "${target_dir}" /bin/bash << 'NEOF'
systemctl disable networking    2>/dev/null || true
systemctl enable  systemd-networkd
systemctl enable  systemd-resolved
NEOF
        umount_virtfs "${target_dir}"
    else
        warn "  network/ — пусто, пропускаем (сеть не настроена)"
    fi

    # --- sources/ → /etc/apt/sources.list.d/ ---
    if has_files "${OVERLAY_SOURCES}"; then
        log "  sources/ → /etc/apt/sources.list.d/"
        mkdir -p "${target_dir}/etc/apt/sources.list.d"
        find "${OVERLAY_SOURCES}" -maxdepth 1 -type f ! -name ".gitkeep" \
            -exec cp -v {} "${target_dir}/etc/apt/sources.list.d/" \;
        # Очищаем стандартный sources.list чтобы избежать дублей
        > "${target_dir}/etc/apt/sources.list"
        log "  /etc/apt/sources.list очищен (используем sources.list.d/)"
    else
        warn "  sources/ — пусто, пропускаем"
    fi

    # --- packages/*.list → apt install ---
    if [ -d "${OVERLAY_PACKAGES}" ] && \
       [ -n "$(find "${OVERLAY_PACKAGES}" -maxdepth 1 -name "*.list" ! -name ".gitkeep" 2>/dev/null)" ]; then
        log "  packages/*.list → устанавливаем пакеты..."
        PACKAGES=$(find "${OVERLAY_PACKAGES}" -maxdepth 1 -name "*.list" ! -name ".gitkeep" \
            -exec cat {} \; \
            | grep -v '^\s*#' \
            | grep -v '^\s*$' \
            | sort -u \
            | tr '\n' ' ')
        if [ -n "${PACKAGES}" ]; then
            rm -f "${target_dir}/etc/resolv.conf"
            cp /etc/resolv.conf "${target_dir}/etc/resolv.conf"
            mount_virtfs "${target_dir}"
            chroot "${target_dir}" /bin/bash << PKGEOF
set -e
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y ${PACKAGES}
PKGEOF
            umount_virtfs "${target_dir}"
            if has_files "${OVERLAY_NETWORK}"; then
                ln -sf /run/systemd/resolve/stub-resolv.conf \
                    "${target_dir}/etc/resolv.conf" 2>/dev/null || true
            else
                rm -f "${target_dir}/etc/resolv.conf"
            fi
            log "  Пакеты установлены"
        else
            warn "  packages/*.list — файлы пустые, пропускаем"
        fi
    else
        warn "  packages/ — нет .list файлов, пропускаем"
    fi

    # --- services/*.service *.timer *.mount → /etc/systemd/system/ + enable ---
    if [ -d "${OVERLAY_SERVICES}" ] && \
       [ -n "$(find "${OVERLAY_SERVICES}" -maxdepth 1 \( -name "*.service" -o -name "*.timer" -o -name "*.mount" \) 2>/dev/null)" ]; then
        log "  services/ → /etc/systemd/system/ + enable"
        mkdir -p "${target_dir}/etc/systemd/system"
        mount_virtfs "${target_dir}"
        for unit_file in "${OVERLAY_SERVICES}/"*.service "${OVERLAY_SERVICES}/"*.timer "${OVERLAY_SERVICES}/"*.mount; do
            [ -f "${unit_file}" ] || continue
            unit_name=$(basename "${unit_file}")
            cp -f "${unit_file}" "${target_dir}/etc/systemd/system/${unit_name}"
            # Проверяем не в списке ли исключений
            skip=0
            for disabled in "${SERVICES_DISABLE[@]}"; do
                [ "${unit_name}" = "${disabled}" ] && skip=1 && break
            done
            if [ "${skip}" = "1" ]; then
                warn "    skipped (SERVICES_DISABLE): ${unit_name}"
            else
                chroot "${target_dir}" systemctl enable "${unit_name}" 2>/dev/null || \
                chroot "${target_dir}" systemctl enable --force "${unit_name}" 2>/dev/null || \
                warn "    не удалось включить: ${unit_name}"
                log "    enabled: ${unit_name}"
            fi
        done
        umount_virtfs "${target_dir}"
    else
        warn "  services/ — пусто, пропускаем"
    fi

    # --- SERVICES_DISABLE — принудительное отключение сервисов ---
    # Отключает ЛЮБЫЕ юниты из списка, а не только те, что лежат в overlay/services/
    # (например, юниты, поставленные пакетами через apt: ntp.service и т.п.)
    if [ ${#SERVICES_DISABLE[@]} -gt 0 ]; then
        log "  SERVICES_DISABLE → принудительно выключаем сервисы..."
        mount_virtfs "${target_dir}"
        for disabled in "${SERVICES_DISABLE[@]}"; do
            if chroot "${target_dir}" systemctl list-unit-files "${disabled}" 2>/dev/null | grep -q "${disabled}"; then
                chroot "${target_dir}" systemctl disable "${disabled}" 2>/dev/null || true
                chroot "${target_dir}" systemctl mask    "${disabled}" 2>/dev/null || true
                log "    disabled+masked: ${disabled}"
            else
                warn "    юнит не найден в rootfs, пропускаем: ${disabled}"
            fi
        done
        umount_virtfs "${target_dir}"
    fi

    # --- udev/ → /etc/udev/rules.d/ ---
    if has_files "${OVERLAY_UDEV}"; then
        log "  udev/ → /etc/udev/rules.d/"
        mkdir -p "${target_dir}/etc/udev/rules.d"
        find "${OVERLAY_UDEV}" -maxdepth 1 -type f ! -name ".gitkeep" \
            -name "*.rules" \
            -exec cp -v {} "${target_dir}/etc/udev/rules.d/" \;
    else
        warn "  udev/ — пусто, пропускаем"
    fi

    # --- etc/ → /etc/ (зеркалирование структуры) ---
    if has_files "${OVERLAY_ETC}"; then
        log "  etc/ → /etc/"
        cp -rv "${OVERLAY_ETC}/." "${target_dir}/etc/"
        find "${target_dir}/etc" -name ".gitkeep" -delete
    else
        warn "  etc/ — пусто, пропускаем"
    fi

    log "Оверлей наложен"
}
