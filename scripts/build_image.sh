#!/bin/bash
# =============================================================================
# build_image.sh — создание образа диска (.img.gz) для Balena Etcher
#
# Порядок записи U-Boot (критично для загрузки):
#   1. dd нули     — создаём пустой файл образа
#   2. parted      — размечаем (пишет только MBR, сектор 0)
#   3. dd U-Boot   — записываем SPL+u-boot с offset 8KiB (bs=512 seek=$(( BOARD_UBOOT_OFFSET / 512 )))
#                    ПОСЛЕ parted, чтобы parted не затёр U-Boot
#   4. mkfs        — форматируем разделы через loop (не трогают offset <1MiB)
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

ROOTFS_DIR="${BASE_ROOTFS_DIR}"

[ "$(id -u)" = "0" ]        || die "Запустите от root"
[ -d "${ROOTFS_DIR}" ]       || die "Rootfs не найден: ${ROOTFS_DIR}"
[ -f "${ROOTFS_DIR}/boot/boot.scr" ] || die "boot.scr не найден в ${ROOTFS_DIR}/boot/"

KVER=$(ls "${KERNEL_DIR}/rt-modules/lib/modules/" 2>/dev/null | head -1 || true)
[ -n "${KVER}" ] || die "Модули ядра не найдены"

log "Rootfs  : ${ROOTFS_DIR}"
log "Ядро    : ${KVER}"

for cmd in parted mkfs.vfat mkfs.ext4 losetup rsync gzip mkimage sgdisk; do
    command -v "${cmd}" &>/dev/null || die "Утилита не найдена: ${cmd}"
done

# --- loop-устройства ---
for i in $(seq 0 7); do
    [ -b /dev/loop${i} ] || mknod /dev/loop${i} b 7 ${i}
done

LOOP_BOOT=""
LOOP_ROOT=""

cleanup_image() {
    umount "${OUT_DIR}/mnt/boot"   2>/dev/null || true
    umount "${OUT_DIR}/mnt/rootfs" 2>/dev/null || true
    [ -n "${LOOP_BOOT}" ] && losetup -d "${LOOP_BOOT}" 2>/dev/null || true
    [ -n "${LOOP_ROOT}" ] && losetup -d "${LOOP_ROOT}" 2>/dev/null || true
}
trap cleanup_image EXIT

# =============================================================================
# Параметры образа
# =============================================================================
IMAGES_DIR="${OUT_DIR}/images"
mkdir -p "${IMAGES_DIR}"

# Формируем имя образа
RT_SUFFIX=""
[ "${RT_PATCH_ENABLE}" = "true" ] && RT_SUFFIX="-rt"
BASE_NAME="${IMAGE_NAME:-nanopi}${RT_SUFFIX}"
IMG_FILE="${IMAGES_DIR}/${BASE_NAME}-${KVER}.img"
IMG_GZ="${IMG_FILE}.gz"

BOOT_SIZE_MB=256
# Для Rockchip U-Boot занимает зону до ~12MiB (idbloader@32KiB + uboot@8MiB, размер ~4MiB)
# Boot раздел начинаем с 16MiB чтобы не перекрываться с U-Boot
if [ "${BOARD_UBOOT_SCHEME}" = "rk" ]; then
    BOOT_START_MB=16
else
    BOOT_START_MB=1
fi
ROOT_START_MB=$(( BOOT_START_MB + BOOT_SIZE_MB ))

# Убеждаемся что виртуальные ФС размонтированы перед созданием образа
umount_virtfs "${ROOTFS_DIR}"

ROOTFS_SIZE_MB=$(du -sm \
    --exclude="${ROOTFS_DIR}/proc" \
    --exclude="${ROOTFS_DIR}/sys" \
    --exclude="${ROOTFS_DIR}/dev" \
    --exclude="${ROOTFS_DIR}/run" \
    --exclude="${ROOTFS_DIR}/tmp" \
    "${ROOTFS_DIR}" | awk '{print $1}')
ROOTFS_SIZE_MB=$(( ROOTFS_SIZE_MB + 512 ))
TOTAL_SIZE_MB=$(( ROOT_START_MB + ROOTFS_SIZE_MB ))

log "Размер rootfs: ${ROOTFS_SIZE_MB} МБ, итого образ: ${TOTAL_SIZE_MB} МБ"

# =============================================================================
# Шаг 1: Создание пустого образа
# =============================================================================
log "Создание образа диска..."
rm -f "${IMG_FILE}"
dd if=/dev/zero of="${IMG_FILE}" bs=1M count="${TOTAL_SIZE_MB}" status=progress

# =============================================================================
# Шаг 2: Разметка (parted пишет только MBR — сектор 0)
# =============================================================================
log "Разметка образа..."
# parted использует "msdos" вместо "mbr"
PARTED_LABEL="${BOARD_PARTITION_TABLE:-msdos}"
[ "${PARTED_LABEL}" = "mbr" ] && PARTED_LABEL="msdos"
parted -s "${IMG_FILE}" mklabel "${PARTED_LABEL}"
parted -s "${IMG_FILE}" mkpart primary fat32 "${BOOT_START_MB}MiB" "${ROOT_START_MB}MiB"
parted -s "${IMG_FILE}" mkpart primary ext4  "${ROOT_START_MB}MiB" 100%

# =============================================================================
# Шаг 3: Запись U-Boot ПОСЛЕ разметки
# =============================================================================
log "Записываем U-Boot в образ..."
if [ "${BOARD_UBOOT_SCHEME:-sunxi}" = "rk" ]; then
    # Rockchip — два файла: idbloader (SPL+DDR) + uboot.img (FIT)
    # idbloader.img → seek=64   (32KiB)
    # uboot.img     → seek=16384 (8MiB)
    [ -f "${UBOOT_IDBLOADER}" ] || die "idbloader.img не найден: ${UBOOT_IDBLOADER}"
    RK_UBOOT="${UBOOT_DIR}/uboot.img"
    [ -f "${RK_UBOOT}" ] || die "uboot.img не найден: ${RK_UBOOT}"
    dd if="${UBOOT_IDBLOADER}" of="${IMG_FILE}" bs=512 seek=64    conv=notrunc 2>/dev/null
    dd if="${RK_UBOOT}"        of="${IMG_FILE}" bs=512 seek=16384 conv=notrunc 2>/dev/null
    log "U-Boot (RK) записан: idbloader@32KiB + uboot.img@8MiB"
else
    # Allwinner sunxi — один файл
    [ -f "${UBOOT_BIN}" ] || die "U-Boot не найден: ${UBOOT_BIN}"
    dd if="${UBOOT_BIN}" of="${IMG_FILE}" bs=512 seek=$(( BOARD_UBOOT_OFFSET / 512 )) conv=notrunc 2>/dev/null
    log "U-Boot (sunxi) записан: offset ${BOARD_UBOOT_OFFSET} байт"
fi
sync

# =============================================================================
# Шаг 4: Форматирование разделов через loop
# loop монтируется с offset≥1MiB — зона U-Boot (8KiB–1MiB) не затрагивается
# =============================================================================
BOOT_OFFSET=$(( BOOT_START_MB * 1024 * 1024 ))
BOOT_SIZE=$(( BOOT_SIZE_MB * 1024 * 1024 ))
ROOT_OFFSET=$(( ROOT_START_MB * 1024 * 1024 ))

# Получаем точный размер root раздела: End - Start + 1
# parted пишет ошибку в stderr — редиректим в /dev/null
ROOT_PART_START_B=$(parted -s "${IMG_FILE}" unit B print 2>/dev/null \
    | awk '/^ 2/{print $2}' | tr -d 'B')
ROOT_PART_END_B=$(parted -s "${IMG_FILE}" unit B print 2>/dev/null \
    | awk '/^ 2/{print $3}' | tr -d 'B')
ROOT_PART_SIZE=$(( ROOT_PART_END_B - ROOT_PART_START_B + 1 ))
# Выравниваем вниз до кратного 512 (размер сектора)
ROOT_PART_SIZE=$(( (ROOT_PART_SIZE / 512) * 512 ))
log "Root раздел: offset=${ROOT_OFFSET} size=${ROOT_PART_SIZE} ($(( ROOT_PART_SIZE / 1024 / 1024 )) МБ)"

LOOP_BOOT=$(losetup --find --show \
    --offset "${BOOT_OFFSET}" --sizelimit "${BOOT_SIZE}" "${IMG_FILE}")
LOOP_ROOT=$(losetup --find --show \
    --offset "${ROOT_OFFSET}" --sizelimit "${ROOT_PART_SIZE}" "${IMG_FILE}")

log "Loop boot: ${LOOP_BOOT}"
log "Loop root: ${LOOP_ROOT}"

mkfs.vfat -F 32 -n BOOT  "${LOOP_BOOT}"
mkfs.ext4 -F -L rootfs   "${LOOP_ROOT}"

# =============================================================================
# Шаг 5: Заполнение образа
# =============================================================================
mkdir -p "${OUT_DIR}/mnt/boot" "${OUT_DIR}/mnt/rootfs"
mount -t vfat -o iocharset=utf8 "${LOOP_BOOT}" "${OUT_DIR}/mnt/boot"
mount                           "${LOOP_ROOT}"  "${OUT_DIR}/mnt/rootfs"

if [ "${BOARD_ARCH}" = "arm64" ]; then
    cp "${ROOTFS_DIR}/boot/Image"         "${OUT_DIR}/mnt/boot/"
else
    cp "${ROOTFS_DIR}/boot/vmlinuz-${KVER}" "${OUT_DIR}/mnt/boot/"
fi
cp "${ROOTFS_DIR}/boot/${BOARD_DTB}" "${OUT_DIR}/mnt/boot/"
cp "${ROOTFS_DIR}/boot/boot.scr"     "${OUT_DIR}/mnt/boot/"

# Копируем orangepiEnv.txt если есть (arm64/Rockchip overlay конфигурация)
if [ -f "${ROOTFS_DIR}/boot/orangepiEnv.txt" ]; then
    cp "${ROOTFS_DIR}/boot/orangepiEnv.txt" "${OUT_DIR}/mnt/boot/"
    log "orangepiEnv.txt скопирован в boot раздел"
fi

# Копируем dtb overlay если есть
if [ -d "${ROOTFS_DIR}/boot/dtb" ]; then
    cp -r "${ROOTFS_DIR}/boot/dtb" "${OUT_DIR}/mnt/boot/"
    log "dtb overlay скопированы в boot раздел"
fi

log "Копирование rootfs в образ (несколько минут)..."
rsync -aAX \
    --exclude='/boot/*'  \
    --exclude='/proc/*'  \
    --exclude='/sys/*'   \
    --exclude='/dev/*'   \
    --exclude='/run/*'   \
    --exclude='/tmp/*'   \
    "${ROOTFS_DIR}/" "${OUT_DIR}/mnt/rootfs/"

sync

umount "${OUT_DIR}/mnt/boot"
umount "${OUT_DIR}/mnt/rootfs"
losetup -d "${LOOP_BOOT}"; LOOP_BOOT=""
losetup -d "${LOOP_ROOT}"; LOOP_ROOT=""

# =============================================================================
# Шаг 6: Сжатие
# =============================================================================
# Исправляем бэкап GPT таблицу — при записи на SD карту большего размера
# бэкап GPT должен быть в конце SD, а не в конце образа.
# sgdisk -e перемещает бэкап GPT в конец устройства/файла.
if [ "${BOARD_PARTITION_TABLE}" = "gpt" ]; then
    log "Исправление бэкап GPT таблицы..."
    sgdisk -e "${IMG_FILE}" 2>/dev/null || true
fi
log "Сжатие образа..."
rm -f "${IMG_GZ}"
gzip -1 --stdout "${IMG_FILE}" > "${IMG_GZ}"
rm -f "${IMG_FILE}"

IMG_SIZE=$(du -sh "${IMG_GZ}" | awk '{print $1}')

log "============================================"
log "Образ готов!"
log "  Файл    : ${IMG_GZ} (${IMG_SIZE})"
log "  Ядро    : ${KVER}"
log "============================================"
echo ""
echo "  1. Запишите образ через Balena Etcher на SD карту >= $(( TOTAL_SIZE_MB / 1024 + 1 )) ГБ"
if [ "${BOARD_UBOOT_SCHEME}" = "rk" ]; then
echo "  2. Вставьте SD в Orange Pi CM4 и включите питание"
else
echo "  2. Вставьте SD в NanoPi и включите питание"
fi
echo "  3. Система установится на eMMC автоматически"
echo "  4. Извлеките SD и перезагрузите"
echo ""
