#!/bin/bash
# =============================================================================
# build_rootfs.sh — базовый Debian rootfs (debootstrap + пакеты из .list)
# =============================================================================
set -e
# --- bootstrap ---------------------------------------------------------------
# При запуске через ./build.sh переменные SCRIPTS_DIR и BUILD_DIR уже
# экспортированы. Для автономного запуска укажите каталог профиля через BUILD_DIR:
#   sudo BUILD_DIR="$PWD/rockchip" bash scripts/build_kernel.sh
if [ -z "${BUILDER_ROOT}" ]; then
    echo "[ERROR] Запускайте через 'embedded-builder <profile>'"
    exit 1
fi
SCRIPTS_DIR="${BUILDER_ROOT}/scripts"
[ -n "${BUILD_DIR}" ] || { echo "[ERROR] BUILD_DIR не задан. Запускайте через ./build.sh <профиль> или задайте BUILD_DIR."; exit 1; }
[ -f "${BUILD_DIR}/env" ] || { echo "[ERROR] env не найден: ${BUILD_DIR}/env"; exit 1; }
source "${BUILD_DIR}/env"
OUT_DIR="${BUILD_DIR}/out"
mkdir -p "${OUT_DIR}"
source "${SCRIPTS_DIR}/common.sh"

[ "$(id -u)" = "0" ] || die "Запустите от root"

for cmd in debootstrap chroot; do
    command -v "${cmd}" &>/dev/null || die "Утилита не найдена: ${cmd}"
done

# Выбираем правильный qemu в зависимости от архитектуры
if [ "${BOARD_ARCH}" = "arm64" ]; then
    QEMU_STATIC="qemu-aarch64-static"
else
    QEMU_STATIC="qemu-arm-static"
fi
command -v "${QEMU_STATIC}" &>/dev/null || die "Утилита не найдена: ${QEMU_STATIC}"

# KVER нужен для установки ядра
KVER=$(ls "${KERNEL_DIR}/rt-modules/lib/modules/" 2>/dev/null | head -1 || true)
[ -n "${KVER}" ] || die "Модули ядра не найдены — запустите build_kernel.sh"

# =============================================================================
# Шаг 1: debootstrap первый проход
# =============================================================================
log "Сборка базового Debian ${DEBIAN_SUITE} rootfs..."

if [ ! -f "${BASE_ROOTFS_DIR}/bin/bash" ]; then
    debootstrap \
        --arch=${BOARD_ARCH} \
        --foreign \
        "${DEBIAN_SUITE}" \
        "${BASE_ROOTFS_DIR}" \
        "${DEBIAN_MIRROR}"
else
    warn "Базовый rootfs уже существует, пропускаем debootstrap"
fi

mkdir -p "${BASE_ROOTFS_DIR}/usr/bin"
cp "/usr/bin/${QEMU_STATIC}" "${BASE_ROOTFS_DIR}/usr/bin/"

# Прокидываем resolv.conf хоста для работы DNS в chroot
rm -f "${BASE_ROOTFS_DIR}/etc/resolv.conf"
cp /etc/resolv.conf "${BASE_ROOTFS_DIR}/etc/resolv.conf"

# =============================================================================
# Шаг 2: debootstrap второй проход + пользователи
# =============================================================================
mount_virtfs "${BASE_ROOTFS_DIR}"

if [ -f "${BASE_ROOTFS_DIR}/debootstrap/debootstrap" ]; then
    chroot "${BASE_ROOTFS_DIR}" /debootstrap/debootstrap --second-stage
fi

chroot "${BASE_ROOTFS_DIR}" /bin/bash << CHROOT_EOF
set -e

# Пользователи
echo "root:${ROOT_PASSWORD}" | chpasswd

if ! id ${USER_NAME} &>/dev/null; then
    useradd -m -s /bin/bash ${USER_NAME}
else
    echo "Пользователь ${USER_NAME} уже существует, пропускаем"
fi
echo "${USER_NAME}:${USER_PASSWORD}" | chpasswd
CHROOT_EOF

umount_virtfs "${BASE_ROOTFS_DIR}"

# sudo — опционально
if [ "${INSTALL_SUDO}" = "true" ]; then
    log "Установка sudo..."
    if [ "${SUDO_NOPASSWD}" = "true" ]; then
        SUDOERS_LINE="${USER_NAME} ALL=(ALL) NOPASSWD:ALL"
    else
        SUDOERS_LINE="${USER_NAME} ALL=(ALL) ALL"
    fi
    mount_virtfs "${BASE_ROOTFS_DIR}"
    chroot "${BASE_ROOTFS_DIR}" /bin/bash << SUDO_EOF
set -e
apt-get install -y sudo
usermod -aG sudo ${USER_NAME}
echo "${SUDOERS_LINE}" > /etc/sudoers.d/${USER_NAME}
chmod 440 /etc/sudoers.d/${USER_NAME}
SUDO_EOF
    umount_virtfs "${BASE_ROOTFS_DIR}"
    log "sudo установлен, ${USER_NAME} добавлен в группу sudo (NOPASSWD=${SUDO_NOPASSWD:-true})"
else
    warn "sudo пропущен (INSTALL_SUDO=false)"
fi

# autologin по UART — опционально
if [ "${AUTOLOGIN_UART}" = "true" ]; then
    # Берём имя порта из BOARD_CONSOLE (формат "ttyXXX,baudrate" или "ttyXXX")
    UART_PORT="${BOARD_CONSOLE%%,*}"
    log "Настройка автовхода по UART (${UART_PORT}) для ${USER_NAME}..."
    OVERRIDE_DIR="${BASE_ROOTFS_DIR}/etc/systemd/system/serial-getty@${UART_PORT}.service.d"
    mkdir -p "${OVERRIDE_DIR}"
    cat > "${OVERRIDE_DIR}/autologin.conf" << AUTOLOGIN_EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin ${USER_NAME} --noclear %I \$TERM
AUTOLOGIN_EOF
    log "Автовход по UART включён для пользователя: ${USER_NAME} на ${UART_PORT}"
else
    warn "Автовход по UART пропущен (AUTOLOGIN_UART=false)"
fi

# создание директорий — опционально
if [ "${INSTALL_CREATE_DIRS}" = "true" ]; then
    log "Создание дополнительных директорий (INSTALL_CREATE_DIRS=true)..."
    for entry in "${CREATE_DIRS[@]}"; do
        dir="${entry%%:*}"
        mode="${entry##*:}"
        # Если режим не указан или совпадает с путём — используем 755
        [ "${mode}" = "${dir}" ] && mode="755"
        target="${BASE_ROOTFS_DIR}${dir}"
        mkdir -p "${target}"
        chmod "${mode}" "${target}"
        log "  mkdir ${dir} (${mode})"
    done
else
    warn "Создание директорий пропущено (INSTALL_CREATE_DIRS=false)"
fi

# chown — опционально
if [ "${INSTALL_CHOWN}" = "true" ]; then
    log "Применение chown для директорий (INSTALL_CHOWN=true)..."
    mount_virtfs "${BASE_ROOTFS_DIR}"
    for dir in "${USER_CHOWN_DIRS[@]}"; do
        if [ -d "${BASE_ROOTFS_DIR}${dir}" ]; then
            chroot "${BASE_ROOTFS_DIR}" chown -R "${USER_NAME}:${USER_NAME}" "${dir}"
            log "  chown ${USER_NAME}:${USER_NAME} ${dir}"
        else
            warn "  директория не найдена, пропускаем: ${dir}"
        fi
    done
    umount_virtfs "${BASE_ROOTFS_DIR}"
else
    warn "chown пропущен (INSTALL_CHOWN=false)"
fi

# конфигурационные файлы — опционально
if [ "${INSTALL_CONFIGS}" = "true" ]; then
    if [ -d "${OVERLAY_CONFIGS}" ] && \
       [ -n "$(find "${OVERLAY_CONFIGS}" -not -name ".gitkeep" -not -path "${OVERLAY_CONFIGS}" 2>/dev/null | head -1)" ]; then
        log "Копирование конфигов overlay/configs/ → ${CONFIGS_TARGET_DIR}..."
        mkdir -p "${BASE_ROOTFS_DIR}${CONFIGS_TARGET_DIR}"
        cp -rv "${OVERLAY_CONFIGS}/." "${BASE_ROOTFS_DIR}${CONFIGS_TARGET_DIR}/"
        # Убираем .gitkeep если попал
        find "${BASE_ROOTFS_DIR}${CONFIGS_TARGET_DIR}" -name ".gitkeep" -delete
        log "Конфиги скопированы"
    else
        warn "overlay/configs/ — пусто, пропускаем"
    fi
else
    warn "Конфигурационные файлы пропущены (INSTALL_CONFIGS=false)"
fi

# загрузка бинарей — опционально
if [ "${INSTALL_DOWNLOAD_BINS}" = "true" ]; then
    if [ ${#DOWNLOAD_BINS_URLS[@]} -gt 0 ]; then
        log "Загрузка бинарей → ${DOWNLOAD_BINS_TARGET_DIR}..."
        mkdir -p "${BASE_ROOTFS_DIR}${DOWNLOAD_BINS_TARGET_DIR}"
        for entry in "${DOWNLOAD_BINS_URLS[@]}"; do
            # Разбираем формат "URL" или "URL|имя"
            url="${entry%%|*}"
            if [[ "${entry}" == *"|"* ]]; then
                bin_name="${entry##*|}"
            else
                bin_name=$(basename "${url}")
            fi
            target="${BASE_ROOTFS_DIR}${DOWNLOAD_BINS_TARGET_DIR}/${bin_name}"
            log "  wget $(basename "${url}") → ${bin_name}..."
            wget -q --show-progress "${url}" -O "${target}" \
                || die "Не удалось скачать: ${url}"
            chmod +x "${target}"
            log "  ${bin_name} → ${DOWNLOAD_BINS_TARGET_DIR}/ (OK)"
        done
    else
        warn "DOWNLOAD_BINS_URLS пуст, пропускаем"
    fi
else
    warn "Загрузка бинарей пропущена (INSTALL_DOWNLOAD_BINS=false)"
fi

# загрузка библиотек
if [ "${INSTALL_DOWNLOAD_LIBS}" = "true" ]; then
    if [ ${#DOWNLOAD_LIBS_URLS[@]} -gt 0 ]; then
        log "Загрузка библиотек → ${DOWNLOAD_LIBS_TARGET_DIR}..."
        mkdir -p "${BASE_ROOTFS_DIR}${DOWNLOAD_LIBS_TARGET_DIR}"
        for entry in "${DOWNLOAD_LIBS_URLS[@]}"; do
            url="${entry%%|*}"
            if [[ "${entry}" == *"|"* ]]; then
                lib_name="${entry##*|}"
            else
                lib_name=$(basename "${url}")
            fi
            target="${BASE_ROOTFS_DIR}${DOWNLOAD_LIBS_TARGET_DIR}/${lib_name}"
            log "  wget $(basename "${url}") → ${lib_name}..."
            wget -q --show-progress "${url}" -O "${target}" \
                || die "Не удалось скачать: ${url}"
            log "  ${lib_name} → ${DOWNLOAD_LIBS_TARGET_DIR}/ (OK)"
        done
        # Обновляем кэш динамического линковщика
        chroot "${BASE_ROOTFS_DIR}" ldconfig 2>/dev/null || true
    else
        warn "DOWNLOAD_LIBS_URLS пуст, пропускаем"
    fi
else
    log "Загрузка библиотек отключена (INSTALL_DOWNLOAD_LIBS=false)"
fi

# переменные окружения — опционально
if [ ${#USER_ENV_VARS[@]} -gt 0 ]; then
    log "Установка переменных окружения → /etc/environment..."
    for var in "${USER_ENV_VARS[@]}"; do
        # Удаляем старое значение если есть, добавляем новое
        sed -i "/^${var%%=*}=/d" "${BASE_ROOTFS_DIR}/etc/environment" 2>/dev/null || true
        echo "${var}" >> "${BASE_ROOTFS_DIR}/etc/environment"
        log "  ${var}"
    done
else
    warn "USER_ENV_VARS пуст, пропускаем"
fi

# =============================================================================
# Шаг 2.6: Локаль (LOCALE_ENABLE / LOCALE_LIST / LOCALE_DEFAULT)
# =============================================================================
setup_locale "${BASE_ROOTFS_DIR}"

# =============================================================================
# Шаг 3: Ядро и модули
# =============================================================================
log "Установка ядра и модулей..."

mkdir -p "${BASE_ROOTFS_DIR}/boot"
if [ "${ARCH}" = "arm64" ]; then
    cp "${KERNEL_DIR}/arch/arm64/boot/Image" \
        "${BASE_ROOTFS_DIR}/boot/Image"
    cp "${KERNEL_DIR}/${BOARD_DTB_PATH}/${BOARD_DTB}" \
        "${BASE_ROOTFS_DIR}/boot/"
else
    cp "${KERNEL_DIR}/arch/arm/boot/zImage" \
        "${BASE_ROOTFS_DIR}/boot/vmlinuz-${KVER}"
    cp "${KERNEL_DIR}/${BOARD_DTB_PATH}/${BOARD_DTB}" \
        "${BASE_ROOTFS_DIR}/boot/"
fi

# Кастомные DTS overlay (.dtbo)
if [ "${ARCH}" = "arm64" ]; then
    DTBO_SRC="${KERNEL_DIR}/rt-modules/boot/dtb/rockchip/overlay"
    DTBO_DST="${BASE_ROOTFS_DIR}/boot/dtb/rockchip/overlay"
else
    DTBO_SRC="${KERNEL_DIR}/rt-modules/boot/dtb/allwinner/overlay"
    DTBO_DST="${BASE_ROOTFS_DIR}/boot/dtb/allwinner/overlay"
fi
if [ -d "${DTBO_SRC}" ] && \
   [ -n "$(find "${DTBO_SRC}" -name "*.dtbo" 2>/dev/null)" ]; then
    log "Копирование DTS overlay (.dtbo)..."
    mkdir -p "${DTBO_DST}"
    cp "${DTBO_SRC}"/*.dtbo "${DTBO_DST}/"
    log "  $(ls "${DTBO_SRC}"/*.dtbo | wc -l) файлов скопировано"
fi

rm -rf "${BASE_ROOTFS_DIR}/lib/modules"
mkdir -p "${BASE_ROOTFS_DIR}/lib/modules"
cp -r "${KERNEL_DIR}/rt-modules/lib/modules/${KVER}" \
    "${BASE_ROOTFS_DIR}/lib/modules/${KVER}"
rm -f "${BASE_ROOTFS_DIR}/lib/modules/${KVER}/build"
rm -f "${BASE_ROOTFS_DIR}/lib/modules/${KVER}/source"

log "Модули установлены: ${KVER}"

# =============================================================================
# Шаг 4: Системные настройки
# =============================================================================
printf '%sp2\t/\text4\tdefaults,noatime\t0 1\n' "${BOARD_SD}" \
    > "${BASE_ROOTFS_DIR}/etc/fstab"
printf '127.0.0.1\tlocalhost\n127.0.1.1\t%s\n' "${DEVICE_HOSTNAME}" \
    > "${BASE_ROOTFS_DIR}/etc/hosts"
echo "${DEVICE_HOSTNAME}" > "${BASE_ROOTFS_DIR}/etc/hostname"

# swap — опционально
if [ "${INSTALL_SWAP}" = "true" ]; then
    log "Создание swap-файла (${SWAP_SIZE})..."
    mount_virtfs "${BASE_ROOTFS_DIR}"
    chroot "${BASE_ROOTFS_DIR}" /bin/bash << SWAP_EOF
set -e
fallocate -l ${SWAP_SIZE} /swapfile || { SWAP_MB=$(echo "${SWAP_SIZE}" | awk '/[Gg]/{sub(/[A-Za-z].*/,""); print $1*1024; next} {sub(/[A-Za-z].*/,""); print $1}'); dd if=/dev/zero of=/swapfile bs=1M count=${SWAP_MB} status=none; }
chmod 600 /swapfile
mkswap /swapfile
SWAP_EOF
    umount_virtfs "${BASE_ROOTFS_DIR}"
    printf '/swapfile\tnone\tswap\tsw\t0 0\n' >> "${BASE_ROOTFS_DIR}/etc/fstab"
    log "swap создан: /swapfile (${SWAP_SIZE})"
else
    warn "swap пропущен (INSTALL_SWAP=false)"
fi

# =============================================================================
# Шаг 5: boot.scr
# =============================================================================
log "Создание boot.scr..."

# Формируем итоговые bootargs с изоляцией ядер если включена
BOOTARGS_SD_FINAL="${BOOTARGS_SD}"
BOOTARGS_EMMC_FINAL="${BOOTARGS_EMMC}"
if [ "${INSTALL_CPU_ISOLATION}" = "true" ] && [ -n "${CPU_ISOLATE}" ]; then
    CPU_PARAMS="isolcpus=${CPU_ISOLATE} nohz_full=${CPU_ISOLATE} rcu_nocbs=${CPU_ISOLATE}"
    BOOTARGS_SD_FINAL="${BOOTARGS_SD} ${CPU_PARAMS}"
    BOOTARGS_EMMC_FINAL="${BOOTARGS_EMMC} ${CPU_PARAMS}"
    log "Изоляция ядер CPU: ${CPU_ISOLATE} (isolcpus + nohz_full + rcu_nocbs)"
else
    warn "Изоляция ядер пропущена (INSTALL_CPU_ISOLATION не задан или false)"
fi

if [ "${BOARD_ARCH}" = "arm64" ]; then
    # arm64 (Rockchip): используем механизм OrangePi — boot.cmd + orangepiEnv.txt
    # DTB overlays задаются через orangepiEnv.txt: overlays=<name1> <name2> ...
    # Файлы overlay должны называться ${overlay_prefix}-<name>.dtbo

    # Список overlays берём из BOARD_OVERLAYS (env)
    # Если не задан — собираем из dtbo файлов в boot/dtb/rockchip/overlay/
    OVERLAY_PREFIX="${BOARD_OVERLAY_PREFIX:-rk356x}"
    if [ -n "${BOARD_OVERLAYS}" ]; then
        OVERLAY_NAMES="${BOARD_OVERLAYS}"
        log "Overlays из BOARD_OVERLAYS: ${OVERLAY_NAMES}"
    else
        OVERLAY_NAMES=""
        DTBO_OVERLAY_DIR="${BASE_ROOTFS_DIR}/boot/dtb/rockchip/overlay"
        if [ -d "${DTBO_OVERLAY_DIR}" ]; then
            for dtbo_file in "${DTBO_OVERLAY_DIR}"/*.dtbo; do
                [ -f "${dtbo_file}" ] || continue
                dtbo_name=$(basename "${dtbo_file}" .dtbo)
                short_name="${dtbo_name#${OVERLAY_PREFIX}-}"
                OVERLAY_NAMES="${OVERLAY_NAMES}${short_name} "
            done
            OVERLAY_NAMES="${OVERLAY_NAMES% }"
        fi
        log "Overlays из dtbo директории: ${OVERLAY_NAMES}"
    fi

    # Генерируем boot.cmd в стиле OrangePi
    cat > "${BASE_ROOTFS_DIR}/boot/boot.cmd" << 'BOOTCMD_EOF'
setenv load_addr "0x9000000"
setenv overlay_error "false"
setenv rootdev "/dev/mmcblk1p2"
setenv verbosity "1"
setenv console "serial"
setenv bootlogo "false"
setenv rootfstype "ext4"
setenv earlycon "off"
if test -e ${devtype} ${devnum} ${prefix}orangepiEnv.txt; then
	load ${devtype} ${devnum} ${load_addr} ${prefix}orangepiEnv.txt
	env import -t ${load_addr} ${filesize}
fi
if test "${console}" = "display" || test "${console}" = "both"; then setenv consoleargs "console=tty1"; fi
if test "${console}" = "serial" || test "${console}" = "both"; then setenv consoleargs "console=ttyFIQ0,1500000 ${consoleargs}"; fi
setenv bootargs "root=${rootdev} rootwait rootfstype=${rootfstype} ${consoleargs} panic=10 rw vmstat_shepherd.enable=0 usbcore.autosuspend=-1 ${extraargs}"
load ${devtype} ${devnum} ${kernel_addr_r} ${prefix}Image
load ${devtype} ${devnum} ${fdt_addr_r} ${prefix}BOARD_DTB_PLACEHOLDER
fdt addr ${fdt_addr_r}
fdt resize 65536
for overlay_file in ${overlays}; do
	if load ${devtype} ${devnum} ${load_addr} ${prefix}dtb/rockchip/overlay/${overlay_prefix}-${overlay_file}.dtbo; then
		echo "Applying DT overlay ${overlay_prefix}-${overlay_file}.dtbo"
		fdt apply ${load_addr} || setenv overlay_error "true"
	fi
done
if test "${overlay_error}" = "true"; then
	echo "Error applying DT overlays, restoring original DT"
	load ${devtype} ${devnum} ${fdt_addr_r} ${prefix}BOARD_DTB_PLACEHOLDER
fi
booti ${kernel_addr_r} - ${fdt_addr_r}
BOOTCMD_EOF

    # Подставляем реальное имя DTB
    sed -i "s|BOARD_DTB_PLACEHOLDER|${BOARD_DTB}|g" "${BASE_ROOTFS_DIR}/boot/boot.cmd"

    # Генерируем orangepiEnv.txt
    # rootdev для SD — install-to-emmc.sh заменит на eMMC при установке
    {
        echo "overlay_prefix=${OVERLAY_PREFIX}"
        echo "overlays=${OVERLAY_NAMES}"
        echo "extraargs=${BOOTARGS_EXTRA:-}"
        echo "rootdev=${BOARD_SD}p2"
        echo "rootfstype=ext4"
    } > "${BASE_ROOTFS_DIR}/boot/orangepiEnv.txt"
    log "orangepiEnv.txt: overlay_prefix=${OVERLAY_PREFIX}, overlays=${OVERLAY_NAMES}"

    MKIMAGE_ARCH="arm64"
else
    # armhf (Allwinner): фиксированные адреса из env
    cat > "${BASE_ROOTFS_DIR}/boot/boot.cmd" << EOF
setenv bootargs ${BOOTARGS_SD_FINAL}
fatload mmc 0:1 ${BOARD_KERNEL_ADDR} vmlinuz-${KVER}
fatload mmc 0:1 ${BOARD_DTB_ADDR} ${BOARD_DTB}
bootz ${BOARD_KERNEL_ADDR} - ${BOARD_DTB_ADDR}
EOF
    MKIMAGE_ARCH="arm"
fi

mkimage -C none -A ${MKIMAGE_ARCH} -T script \
    -d "${BASE_ROOTFS_DIR}/boot/boot.cmd" \
    "${BASE_ROOTFS_DIR}/boot/boot.scr"

mkimage -l "${BASE_ROOTFS_DIR}/boot/boot.scr" | grep -q "Script" \
    || die "boot.scr создан некорректно"

# =============================================================================
# Шаг 6: Оверлей (packages, libs, bins, network, sources, services)
# Устанавливает пакеты из BASE_PACKAGES_LIST + overlay/packages/*.list
# Копирует сервисы из overlay/services/ включая install-to-emmc и gpio-netdev
# =============================================================================

# Убеждаемся что BASE_PACKAGES_LIST присутствует среди списков пакетов
if [ -f "${BASE_PACKAGES_LIST}" ] && \
   [ "$(realpath "${BASE_PACKAGES_LIST}")" != "$(realpath "${OVERLAY_PACKAGES}/base.list" 2>/dev/null)" ]; then
    cp "${BASE_PACKAGES_LIST}" "${OVERLAY_PACKAGES}/base.list"
fi

apply_overlay "${BASE_ROOTFS_DIR}"

# =============================================================================
# Шаг 7: install-to-emmc.sh (бинарь — подставляем bootargs при копировании)
# Сервис install-to-emmc.service уже установлен через apply_overlay
# =============================================================================
log "Установка install-to-emmc.sh..."

INSTALL_SCRIPT="${SCRIPTS_DIR}/install-to-emmc.sh"
[ -f "${INSTALL_SCRIPT}" ] || die "install-to-emmc.sh не найден: ${INSTALL_SCRIPT}"

mkdir -p "${BASE_ROOTFS_DIR}/usr/local/bin"
sed \
    -e "s|__BOOTARGS_SD__|${BOOTARGS_SD_FINAL}|g" \
    -e "s|__BOOTARGS_EMMC__|${BOOTARGS_EMMC_FINAL}|g" \
    "${INSTALL_SCRIPT}" \
    > "${BASE_ROOTFS_DIR}/usr/local/bin/install-to-emmc.sh"
chmod +x "${BASE_ROOTFS_DIR}/usr/local/bin/install-to-emmc.sh"

# Вшиваем конфиг разделов в rootfs
{
    echo "# Конфиг разделов eMMC — генерируется при сборке из env"
    echo "BOARD_EMMC=\"${BOARD_EMMC}\""
    echo "BOARD_SD=\"${BOARD_SD}\""
    echo "BOARD_DTB=\"${BOARD_DTB}\""
    echo "BOARD_CONSOLE=\"${BOARD_CONSOLE:-ttyS0,115200}\""
    echo "BOARD_UBOOT_OFFSET=\"${BOARD_UBOOT_OFFSET}\""
    echo "BOARD_UBOOT_SCHEME=\"${BOARD_UBOOT_SCHEME}\""
    echo "BOARD_PARTITION_TABLE=\"${BOARD_PARTITION_TABLE}\""
    echo "BOARD_ARCH=\"${BOARD_ARCH}\""
    echo "BOARD_KERNEL_ADDR=\"${BOARD_KERNEL_ADDR}\""
    echo "BOARD_DTB_ADDR=\"${BOARD_DTB_ADDR}\""
    echo "INSTALL_PARTITIONS=\"${INSTALL_PARTITIONS}\""
    echo "INSTALL_OVERLAYFS=\"${INSTALL_OVERLAYFS:-false}\""
    echo "PARTITIONS=("
    for entry in "${PARTITIONS[@]}"; do
        echo "    \"${entry}\""
    done
    echo ")"
} > "${BASE_ROOTFS_DIR}/etc/emmc-partitions.conf"
log "emmc-partitions.conf вшит (INSTALL_PARTITIONS=${INSTALL_PARTITIONS})"

# =============================================================================
# Шаг 8: OverlayFS mount юниты (генерируются из OVERLAYFS_DIRS)
# =============================================================================
if [ "${INSTALL_OVERLAYFS}" = "true" ] && [ ${#OVERLAYFS_DIRS[@]} -gt 0 ]; then
    log "Генерация overlayfs mount юнитов..."

    SYSTEMD_DIR="${BASE_ROOTFS_DIR}/etc/systemd/system"
    mkdir -p "${SYSTEMD_DIR}/multi-user.target.wants"

    # tmpfs для upper/work слоёв
    cat > "${SYSTEMD_DIR}/overlay.mount" << 'UNIT'
[Unit]
Description=tmpfs for overlayfs upper/work layers
DefaultDependencies=no
Before=local-fs.target

[Mount]
What=tmpfs
Where=/overlay
Type=tmpfs
Options=mode=0755,size=64M

[Install]
WantedBy=local-fs.target
UNIT

    # Сервис создания директорий upper/work
    MKDIR_CMDS=""
    for dir in "${OVERLAYFS_DIRS[@]}"; do
        name="${dir#/}"  # убираем ведущий /
        MKDIR_CMDS="${MKDIR_CMDS}ExecStart=/bin/mkdir -p /overlay/upper/${name} /overlay/work/${name}\n"
    done

    printf "[Unit]\nDescription=Create overlayfs upper/work directories\nDefaultDependencies=no\nAfter=overlay.mount\nRequires=overlay.mount\nBefore=local-fs.target\n\n[Service]\nType=oneshot\nRemainAfterExit=yes\n${MKDIR_CMDS}\n[Install]\nWantedBy=local-fs.target\n" \
        > "${SYSTEMD_DIR}/overlayfs-dirs.service"

    # Генерируем .mount юнит для каждой директории
    for dir in "${OVERLAYFS_DIRS[@]}"; do
        name="${dir#/}"
        unit_name=$(echo "${dir}" | sed 's|^/||; s|/|-|g')

        cat > "${SYSTEMD_DIR}/${unit_name}.mount" << UNIT
[Unit]
Description=Overlay mount for ${dir}
DefaultDependencies=no
After=overlayfs-dirs.service
Requires=overlayfs-dirs.service
Before=sysinit.target

[Mount]
What=overlay
Where=${dir}
Type=overlay
Options=lowerdir=${dir},upperdir=/overlay/upper/${name},workdir=/overlay/work/${name}

[Install]
WantedBy=local-fs.target
UNIT

        mkdir -p "${SYSTEMD_DIR}/local-fs.target.wants"
        ln -sf "/etc/systemd/system/${unit_name}.mount" \
            "${SYSTEMD_DIR}/local-fs.target.wants/${unit_name}.mount"
        log "  overlayfs: ${dir} → ${unit_name}.mount"
    done

    # Включаем базовые юниты через chroot
    mount_virtfs "${BASE_ROOTFS_DIR}"
    chroot "${BASE_ROOTFS_DIR}" systemctl enable overlay.mount overlayfs-dirs.service 2>/dev/null || true
    umount_virtfs "${BASE_ROOTFS_DIR}"

    # Создаём симлинки для .mount юнитов напрямую
    mkdir -p "${SYSTEMD_DIR}/local-fs.target.wants"
    for dir in "${OVERLAYFS_DIRS[@]}"; do
        unit_name=$(echo "${dir}" | sed 's|^/||; s|/|-|g')
        ln -sf "/etc/systemd/system/${unit_name}.mount" \
            "${SYSTEMD_DIR}/local-fs.target.wants/${unit_name}.mount"
        log "  enabled: ${unit_name}.mount"
    done

    log "OverlayFS юниты созданы для: ${OVERLAYFS_DIRS[*]}"
else
    warn "OverlayFS пропущен (INSTALL_OVERLAYFS=false или список пуст)"
fi

# =============================================================================
# Шаг 9: Дополнительные скрипты установки (ADDITIONAL_SCRIPTS)
# =============================================================================
# Скрипты лежат в overlay/additional/ и перечислены в env как массив:
#   ADDITIONAL_SCRIPTS=("install_python313.sh" "install_zcm.sh")
#
# Скрипты выполняются через source в текущем окружении — common.sh,
# run_in_rootfs.sh, BASE_ROOTFS_DIR, SCRIPTS_DIR уже доступны.
# Скриптам не нужно ничего подключать самим.
# =============================================================================
if [ "${INSTALL_ADDITIONAL}" = "true" ] && [ ${#ADDITIONAL_SCRIPTS[@]} -gt 0 ]; then
    log "Запуск дополнительных скриптов установки (ADDITIONAL_SCRIPTS)..."
    source "${SCRIPTS_DIR}/run_in_rootfs.sh"
    for script_name in "${ADDITIONAL_SCRIPTS[@]}"; do
        script_path="${OVERLAY_ADDITIONAL}/${script_name}"
        [ -f "${script_path}" ] || die "Дополнительный скрипт не найден: ${script_path}"
        log "  --> ${script_name}"
        # Если скрипт содержит run_in_rootfs — выполняем через source (продвинутый режим)
        # Если нет — оборачиваем автоматически (plain режим: пишем как на железке)
        if grep -q "run_in_rootfs" "${script_path}"; then
            source "${script_path}" \
                || die "Дополнительный скрипт завершился с ошибкой: ${script_name}"
        else
            run_in_rootfs "${BASE_ROOTFS_DIR}" "${SCRIPTS_DIR}" < "${script_path}" \
                || die "Дополнительный скрипт завершился с ошибкой: ${script_name}"
        fi
        log "  <-- ${script_name}: OK"
    done
    log "Дополнительные скрипты завершены"
else
    warn "Дополнительные скрипты пропущены (INSTALL_ADDITIONAL=${INSTALL_ADDITIONAL:-false})"
fi

log "============================================"
log "Базовый rootfs готов: ${BASE_ROOTFS_DIR}"
log "  Ядро    : ${KVER}"
log "  boot.scr: готов"
log "============================================"
