#!/bin/bash
# =============================================================================
# install-to-emmc.sh
#
# Схема разделов MBR (H3 не поддерживает GPT — SPL перекрывает GPT header):
#   p1 — boot   FAT32  256MiB
#   p2 — rootfs ext4   автоматически (диск - boot - сумма PARTITIONS)
#   p3 — extended      остаток
#   p5+ — logical ext4 из PARTITIONS (нумерация с 5 в MBR extended)
#
# Порядок важен:
#   1. parted размечает eMMC (пишет только MBR — сектор 0)
#   2. U-Boot копируется с SD ПОСЛЕ разметки (offset 8KiB = skip=16 seek=16)
# =============================================================================
set -e

LOG=/var/log/install-to-emmc.log
exec > >(tee -a "${LOG}") 2>&1

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}==> $1${NC}"; }
warn() { echo -e "${YELLOW}[!] $1${NC}"; }
die()  { echo -e "${RED}[ERROR] $1${NC}"; exit 1; }

[ "$(id -u)" = "0" ] || die "Требуется root"

# Читаем конфиг разделов вшитый при сборке — должен быть до использования BOARD_*
INSTALL_PARTITIONS="false"
INSTALL_OVERLAYFS="false"
PARTITIONS=()
[ -f /etc/emmc-partitions.conf ] && source /etc/emmc-partitions.conf

EMMC="${BOARD_EMMC}"
SD="${BOARD_SD}"
SD_BOOT="${SD}p1"

# Гасим LED_PWR сразу — отключаем netdev триггер от gpio_init.sh
# чтобы не мигал от сетевой активности rsync во время установки
LED_PWR="/sys/class/leds/LED_PWR"
LED_STATUS="/sys/class/leds/status_led"
for LED_PATH in "${LED_PWR}" "${LED_STATUS}"; do
    [ -d "${LED_PATH}" ] || continue
    echo none > "${LED_PATH}/trigger" 2>/dev/null || true
    echo 1     > "${LED_PATH}/brightness" 2>/dev/null || true
done

echo ""
echo "======================================================"
echo "  Установка системы на eMMC (${DEVICE_HOSTNAME:-$(hostname)})"
echo "  Дата: $(date)"
echo "======================================================"
echo ""

[ -b "${EMMC}" ]    || die "eMMC не найдена: ${EMMC}"
[ -b "${SD}" ]      || die "SD карта не найдена: ${SD}"
[ -b "${SD_BOOT}" ] || die "Boot-раздел SD не найден: ${SD_BOOT}"

# Конфиг уже загружен выше

KVER=$(ls /lib/modules/ | head -1)
[ -n "${KVER}" ] || die "Не удалось определить версию ядра"

log "eMMC : ${EMMC} ($(lsblk -dno SIZE ${EMMC}))"
log "SD   : ${SD}   ($(lsblk -dno SIZE ${SD}))"
log "Ядро : ${KVER}"
echo ""

cleanup() {
    for mp in $(mount | grep "/mnt/emmc-extra-" | awk '{print $3}' | sort -r); do
        umount "${mp}" 2>/dev/null || true
    done
    umount /mnt/emmc-boot 2>/dev/null || true
    umount /mnt/emmc-root 2>/dev/null || true
    umount /mnt/sd-boot   2>/dev/null || true
}
trap cleanup EXIT

# =============================================================================
# Шаг 1: Разметка eMMC (MBR + extended для доп. разделов)
# =============================================================================
log "Очистка eMMC..."
wipefs -a "${EMMC}" 2>/dev/null || true
dd if=/dev/zero of="${EMMC}" bs=1M count=10 conv=notrunc 2>/dev/null || true
sync

log "Разметка eMMC (MBR)..."

umount "${EMMC}p1" 2>/dev/null || true
umount "${EMMC}p2" 2>/dev/null || true

# Для RK boot раздел начинается с 16MiB (после зоны U-Boot idbloader+uboot)
# Для sunxi — с 1MiB
if [ "${BOARD_UBOOT_SCHEME:-sunxi}" = "rk" ]; then
    BOOT_START_MIB=16
    BOOT_END_MIB=272
else
    BOOT_START_MIB=1
    BOOT_END_MIB=257
fi

PARTED_LABEL="${BOARD_PARTITION_TABLE:-msdos}"
[ "${PARTED_LABEL}" = "mbr" ] && PARTED_LABEL="msdos"
parted -s "${EMMC}" mklabel "${PARTED_LABEL}"
parted -s "${EMMC}" mkpart primary fat32 "${BOOT_START_MIB}MiB" "${BOOT_END_MIB}MiB"

if [ "${INSTALL_PARTITIONS}" = "true" ] && [ ${#PARTITIONS[@]} -gt 0 ]; then
    disk_mb=$(( $(lsblk -dno SIZE --bytes "${EMMC}") / 1024 / 1024 ))
    used_mib=0

    for entry in "${PARTITIONS[@]}"; do
        size=$(echo "${entry}" | cut -d: -f2)
        [ "${size}" = "100%" ] && break
        if echo "${size}" | grep -q '%'; then
            pct=$(echo "${size}" | tr -d '%')
            used_mib=$(( used_mib + disk_mb * pct / 100 ))
        elif echo "${size}" | grep -qi "GiB\|G$"; then
            used_mib=$(( used_mib + $(echo "${size}" | tr -d 'GiBg') * 1024 ))
        else
            used_mib=$(( used_mib + $(echo "${size}" | tr -d 'MiBm') ))
        fi
    done

    rootfs_mib=$(( disk_mb - BOOT_END_MIB - used_mib ))
    ROOTFS_END="$(( BOOT_END_MIB + rootfs_mib ))MiB"

    parted -s "${EMMC}" mkpart primary ext4 "${BOOT_END_MIB}MiB" "${ROOTFS_END}"
    log "  rootfs : ~${rootfs_mib}MiB"

    CURRENT_MIB=$(( BOOT_END_MIB + rootfs_mib + 1 ))
    PART_NUM=3
    total=${#PARTITIONS[@]}
    idx=0

    if [ "${PARTED_LABEL}" = "msdos" ]; then
        # MBR: создаём extended контейнер, потом logical разделы
        parted -s "${EMMC}" mkpart extended "${ROOTFS_END}" "100%"
        CURRENT_MIB=$(( CURRENT_MIB + 1 ))
        PART_NUM=5  # logical начинаются с p5 в MBR
    fi

    for entry in "${PARTITIONS[@]}"; do
        idx=$(( idx + 1 ))
        mount_point=$(echo "${entry}" | cut -d: -f1)
        size=$(echo "${entry}" | cut -d: -f2)
        last=$([ "${idx}" = "${total}" ] && echo "true" || echo "false")

        if [ "${size}" = "100%" ] || [ "${last}" = "true" ]; then
            parted -s --align minimal "${EMMC}" mkpart \
                $([ "${PARTED_LABEL}" = "msdos" ] && echo "logical" || echo "primary") \
                ext4 "${CURRENT_MIB}MiB" "100%"
            log "  ${mount_point} : остаток диска (p${PART_NUM})"
            break
        elif echo "${size}" | grep -q '%'; then
            pct=$(echo "${size}" | tr -d '%')
            size_mib=$(( disk_mb * pct / 100 ))
            new_end_mib=$(( CURRENT_MIB + size_mib ))
            parted -s --align minimal "${EMMC}" mkpart \
                $([ "${PARTED_LABEL}" = "msdos" ] && echo "logical" || echo "primary") \
                ext4 "${CURRENT_MIB}MiB" "${new_end_mib}MiB"
            log "  ${mount_point} : ${size} (~${size_mib}MiB) (p${PART_NUM})"
            CURRENT_MIB=$(( new_end_mib + 1 ))
        else
            if echo "${size}" | grep -qi "GiB\|G$"; then
                size_mib=$(( $(echo "${size}" | tr -d 'GiBg') * 1024 ))
            else
                size_mib=$(echo "${size}" | tr -d 'MiBm')
            fi
            new_end_mib=$(( CURRENT_MIB + size_mib ))
            parted -s --align minimal "${EMMC}" mkpart \
                $([ "${PARTED_LABEL}" = "msdos" ] && echo "logical" || echo "primary") \
                ext4 "${CURRENT_MIB}MiB" "${new_end_mib}MiB"
            log "  ${mount_point} : ${size} (p${PART_NUM})"
            CURRENT_MIB=$(( new_end_mib + 1 ))
        fi
        PART_NUM=$(( PART_NUM + 1 ))
    done
    log "Разметка ${PARTED_LABEL}: boot(256M) + rootfs(~${rootfs_mib}MiB) + ${#PARTITIONS[@]} доп.разделов"
else
    parted -s "${EMMC}" mkpart primary ext4 "${BOOT_END_MIB}MiB" "100%"
    log "Разметка ${PARTED_LABEL}: boot(256M) + rootfs(остаток)"
fi

# Принудительно размонтируем все разделы eMMC и обновляем таблицу разделов
log "Обновление таблицы разделов..."
for part in $(ls ${EMMC}p* 2>/dev/null); do
    umount "${part}" 2>/dev/null || true
done
sync
partprobe "${EMMC}" 2>/dev/null || true
blockdev --rereadpt "${EMMC}" 2>/dev/null || true
udevadm settle 2>/dev/null || true
sleep 5

# Ждём появления p1 и p2
log "Ожидаем появления разделов eMMC..."
for part in p1 p2; do
    for i in $(seq 1 30); do
        [ -b "${EMMC}${part}" ] && break
        sleep 0.5
    done
    [ -b "${EMMC}${part}" ] || die "Раздел ${EMMC}${part} не появился"
done

# =============================================================================
# Шаг 2: U-Boot с SD → eMMC, ПОСЛЕ разметки
# =============================================================================
if [ "${BOARD_UBOOT_SCHEME:-sunxi}" = "rk" ]; then
    # Rockchip: idbloader (SPL+DDR) + uboot.img (FIT с BL31)
    # idbloader → seek=64   (32KiB)
    # uboot.img → seek=16384 (8MiB)
    log "Записываем U-Boot (RK) с SD на eMMC..."
    dd if="${SD}" of="${EMMC}" bs=512 skip=64    seek=64    count=$(( 16384 - 64 )) conv=notrunc 2>/dev/null
    dd if="${SD}" of="${EMMC}" bs=512 skip=16384 seek=16384 count=8192              conv=notrunc 2>/dev/null
    log "U-Boot (RK) записан: idbloader@32KiB + uboot.img@8MiB"
else
    # Allwinner sunxi — один файл, копируем с SD
    log "Записываем U-Boot с SD на eMMC..."
    dd if="${SD}" of="${EMMC}" bs=512 \
        skip=$(( BOARD_UBOOT_OFFSET / 512 )) \
        seek=$(( BOARD_UBOOT_OFFSET / 512 )) \
        count=2048 conv=notrunc 2>/dev/null
    log "U-Boot (sunxi) записан: offset ${BOARD_UBOOT_OFFSET} байт"
fi
sync

partprobe "${EMMC}" 2>/dev/null || true
udevadm settle 2>/dev/null || true
sleep 3

[ -b "${EMMC}p1" ] || die "Раздел ${EMMC}p1 не появился после dd"
[ -b "${EMMC}p2" ] || die "Раздел ${EMMC}p2 не появился после dd"

# =============================================================================
# Шаг 3: Форматирование
# =============================================================================
log "Форматирование разделов eMMC..."
mkfs.vfat -F 32 -n BOOT   "${EMMC}p1"
mkfs.ext4 -F -L rootfs    "${EMMC}p2"

if [ "${INSTALL_PARTITIONS}" = "true" ] && [ ${#PARTITIONS[@]} -gt 0 ]; then
    # GPT: разделы p3, p4, p5...
    # MBR: extended = p3, logical = p5, p6...
    PART_NUM=$([ "${PARTED_LABEL}" = "msdos" ] && echo 5 || echo 3)
    for entry in "${PARTITIONS[@]}"; do
        mount_point=$(echo "${entry}" | cut -d: -f1)
        label=$(basename "${mount_point}")
        [ -b "${EMMC}p${PART_NUM}" ] || { warn "Раздел ${EMMC}p${PART_NUM} не найден, пропускаем"; PART_NUM=$(( PART_NUM + 1 )); continue; }
        mkfs.ext4 -F -L "${label}" "${EMMC}p${PART_NUM}"
        log "  форматирован: ${EMMC}p${PART_NUM} → ${mount_point}"
        PART_NUM=$(( PART_NUM + 1 ))
    done
fi

# =============================================================================
# Шаг 4: Монтирование
# =============================================================================
mkdir -p /mnt/emmc-boot /mnt/emmc-root /mnt/sd-boot

mount -t vfat -o iocharset=utf8 "${EMMC}p1"  /mnt/emmc-boot
mount                           "${EMMC}p2"  /mnt/emmc-root
mount -t vfat -o iocharset=utf8 "${SD_BOOT}" /mnt/sd-boot 2>/dev/null \
    || mount -t vfat            "${SD_BOOT}" /mnt/sd-boot

if [ "${INSTALL_PARTITIONS}" = "true" ] && [ ${#PARTITIONS[@]} -gt 0 ]; then
    PART_NUM=$([ "${PARTED_LABEL}" = "msdos" ] && echo 5 || echo 3)
    for entry in "${PARTITIONS[@]}"; do
        mount_point=$(echo "${entry}" | cut -d: -f1)
        extra_mnt="/mnt/emmc-extra-${PART_NUM}"
        mkdir -p "${extra_mnt}"
        [ -b "${EMMC}p${PART_NUM}" ] && mount "${EMMC}p${PART_NUM}" "${extra_mnt}"
        mkdir -p "/mnt/emmc-root${mount_point}"
        PART_NUM=$(( PART_NUM + 1 ))
    done
fi

# =============================================================================
# Шаг 5: Загрузочные файлы
# =============================================================================
log "Копирование загрузочных файлов..."

# Определяем имя файла ядра в зависимости от архитектуры
if [ "${BOARD_UBOOT_SCHEME}" = "rk" ]; then
    KERNEL_FILE="Image"
    BOOT_CMD="booti"
    MKIMAGE_ARCH="arm64"
else
    KERNEL_FILE="vmlinuz-${KVER}"
    BOOT_CMD="bootz"
    MKIMAGE_ARCH="arm"
fi

[ -f "/mnt/sd-boot/${KERNEL_FILE}" ] \
    || die "${KERNEL_FILE} не найден в ${SD_BOOT}"
[ -f "/mnt/sd-boot/${BOARD_DTB}" ] \
    || die "DTB не найден в ${SD_BOOT}"

cp "/mnt/sd-boot/${KERNEL_FILE}" /mnt/emmc-boot/
cp "/mnt/sd-boot/${BOARD_DTB}"   /mnt/emmc-boot/

# Копируем dtb overlay если есть
if [ -d "/mnt/sd-boot/dtb" ]; then
    cp -r /mnt/sd-boot/dtb /mnt/emmc-boot/
    log "dtb overlay скопированы"
fi

# =============================================================================
# Шаг 6: boot.scr для eMMC
# =============================================================================
log "Создание boot.scr для eMMC..."

if [ "${BOARD_UBOOT_SCHEME}" = "rk" ]; then
    # arm64 Rockchip — механизм OrangePi: boot.cmd + orangepiEnv.txt
    # Копируем orangepiEnv.txt с SD на eMMC (содержит список overlays)
    if [ -f "/mnt/sd-boot/orangepiEnv.txt" ]; then
        cp /mnt/sd-boot/orangepiEnv.txt /mnt/emmc-boot/orangepiEnv.txt
        # Обновляем rootdev на eMMC
        sed -i "s|rootdev=.*|rootdev=${EMMC}p2|" /mnt/emmc-boot/orangepiEnv.txt
        log "orangepiEnv.txt скопирован, rootdev → ${EMMC}p2"
    fi

    # Генерируем boot.cmd для eMMC (mmc 1:1)
    cat > /dev/shm/boot-emmc.cmd << 'BOOTCMD_EOF'
setenv load_addr "0x9000000"
setenv overlay_error "false"
setenv rootdev "EMMC_ROOTDEV_PLACEHOLDER"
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
    sed -i "s|EMMC_ROOTDEV_PLACEHOLDER|${EMMC}p2|g" /dev/shm/boot-emmc.cmd
    sed -i "s|BOARD_DTB_PLACEHOLDER|${BOARD_DTB}|g" /dev/shm/boot-emmc.cmd
else
    # armhf Allwinner — фиксированные адреса, проверка SD
    cat > /dev/shm/boot-emmc.cmd << BCMD
if fatload mmc 1:1 0x44000000 boot.scr; then
    echo "SD card detected - booting from SD..."
    fatload mmc 1:1 ${BOARD_KERNEL_ADDR} ${KERNEL_FILE}
    fatload mmc 1:1 ${BOARD_DTB_ADDR} ${BOARD_DTB}
    setenv bootargs __BOOTARGS_SD__
    ${BOOT_CMD} ${BOARD_KERNEL_ADDR} - ${BOARD_DTB_ADDR}
fi
echo "No SD card - booting from eMMC..."
fatload mmc 0:1 ${BOARD_KERNEL_ADDR} ${KERNEL_FILE}
fatload mmc 0:1 ${BOARD_DTB_ADDR} ${BOARD_DTB}
setenv bootargs __BOOTARGS_EMMC__
${BOOT_CMD} ${BOARD_KERNEL_ADDR} - ${BOARD_DTB_ADDR}
BCMD
fi

mkimage -C none -A ${MKIMAGE_ARCH} -T script \
    -d /dev/shm/boot-emmc.cmd /mnt/emmc-boot/boot.scr

umount /mnt/sd-boot

# =============================================================================
# Шаг 7: Копирование rootfs
# =============================================================================
log "Копирование rootfs на eMMC (несколько минут)..."

RSYNC_EXCLUDES=(
    '--exclude=/proc/*'
    '--exclude=/sys/*'
    '--exclude=/dev/*'
    '--exclude=/run/*'
    '--exclude=/tmp/*'
    '--exclude=/mnt/*'
    '--exclude=/var/log/install-to-emmc.log'
)

if [ "${INSTALL_PARTITIONS}" = "true" ] && [ ${#PARTITIONS[@]} -gt 0 ]; then
    for entry in "${PARTITIONS[@]}"; do
        mount_point=$(echo "${entry}" | cut -d: -f1)
        RSYNC_EXCLUDES+=("--exclude=${mount_point}/*")
    done
fi

rsync -aAX --delete --info=progress2 "${RSYNC_EXCLUDES[@]}" / /mnt/emmc-root/

if [ "${INSTALL_PARTITIONS}" = "true" ] && [ ${#PARTITIONS[@]} -gt 0 ]; then
    PART_NUM=$([ "${PARTED_LABEL}" = "msdos" ] && echo 5 || echo 3)
    for entry in "${PARTITIONS[@]}"; do
        mount_point=$(echo "${entry}" | cut -d: -f1)
        extra_mnt="/mnt/emmc-extra-${PART_NUM}"
        if [ -d "${mount_point}" ] && [ -d "${extra_mnt}" ]; then
            log "Копирование ${mount_point} → ${extra_mnt}..."
            rsync -aAX "${mount_point}/" "${extra_mnt}/"
        fi
        PART_NUM=$(( PART_NUM + 1 ))
    done
fi

# =============================================================================
# Шаг 8: Настройка eMMC rootfs (fstab)
# =============================================================================
log "Настройка eMMC rootfs..."

if [ "${INSTALL_OVERLAYFS}" = "true" ]; then
    printf '%sp2\t/\text4\tro,noatime\t0 1\n' \
        "${EMMC}" > /mnt/emmc-root/etc/fstab
else
    printf '%sp2\t/\text4\tdefaults,noatime\t0 1\n' \
        "${EMMC}" > /mnt/emmc-root/etc/fstab
fi

if [ "${INSTALL_PARTITIONS}" = "true" ] && [ ${#PARTITIONS[@]} -gt 0 ]; then
    PART_NUM=$([ "${PARTED_LABEL}" = "msdos" ] && echo 5 || echo 3)
    for entry in "${PARTITIONS[@]}"; do
        mount_point=$(echo "${entry}" | cut -d: -f1)
        mount_opts="defaults,noatime"
        if echo "${entry}" | grep -q ':ro$'; then
            mount_opts="ro,noatime"
        fi
        printf '%sp%d\t%s\text4\t%s\t0 2\n' \
            "${EMMC}" "${PART_NUM}" "${mount_point}" "${mount_opts}" >> /mnt/emmc-root/etc/fstab
        log "  fstab: ${EMMC}p${PART_NUM} → ${mount_point} (${mount_opts})"
        PART_NUM=$(( PART_NUM + 1 ))
    done
fi

rm -f /mnt/emmc-root/etc/systemd/system/multi-user.target.wants/install-to-emmc.service

sync

if [ "${INSTALL_PARTITIONS}" = "true" ] && [ ${#PARTITIONS[@]} -gt 0 ]; then
    START_NUM=$([ "${PARTED_LABEL}" = "msdos" ] && echo 5 || echo 3)
    PART_NUM=$(( START_NUM + ${#PARTITIONS[@]} - 1 ))
    while [ ${PART_NUM} -ge ${START_NUM} ]; do
        umount "/mnt/emmc-extra-${PART_NUM}" 2>/dev/null || true
        PART_NUM=$(( PART_NUM - 1 ))
    done
fi

umount /mnt/emmc-boot
umount /mnt/emmc-root

echo ""
echo "======================================================"
log "Установка завершена: $(date)"
echo "======================================================"
echo ""
echo "  Лог : ${LOG}"
echo "  Извлеките SD карту и перезагрузите устройство"
echo ""

sync

# Бесконечное мигание — 3 раза быстро, пауза 1 секунду
# Поддержка: LED_PWR (NanoPi NEO), status_led (Orange Pi CM4)
set +e  # отключаем exit-on-error для LED операций
LED_PWR="/sys/class/leds/LED_PWR"
LED_STATUS="/sys/class/leds/status_led"

blink_led() {
    local led="${1}"
    [ -w "${led}/trigger" ] && echo none > "${led}/trigger" 2>/dev/null
    while true; do
        echo 1 > "${led}/brightness" 2>/dev/null
        sleep 0.15
        echo 0 > "${led}/brightness" 2>/dev/null
        sleep 0.15
        echo 1 > "${led}/brightness" 2>/dev/null
        sleep 0.15
        echo 0 > "${led}/brightness" 2>/dev/null
        sleep 0.15
        echo 1 > "${led}/brightness" 2>/dev/null
        sleep 0.15
        echo 0 > "${led}/brightness" 2>/dev/null
        sleep 1
    done
}

if [ -d "${LED_PWR}" ]; then
    blink_led "${LED_PWR}" &
fi
if [ -d "${LED_STATUS}" ]; then
    blink_led "${LED_STATUS}" &
fi
