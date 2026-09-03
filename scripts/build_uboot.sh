#!/bin/bash
# =============================================================================
# build_uboot.sh — сборка или копирование U-Boot
#
# Управляется через env:
#   UBOOT_BUILD=true   — клонировать и собрать из исходников
#   UBOOT_BUILD=false  — скопировать готовый из UBOOT_PREBUILT
#
# Результат всегда: ${UBOOT_BIN} — финальный путь откуда берёт build_image.sh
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

# =============================================================================
# Режим: копирование готового бинаря
# =============================================================================
if [ "${UBOOT_BUILD}" != "true" ]; then
    log "U-Boot: сборка отключена (UBOOT_BUILD=false)"

    if [ "${BOARD_UBOOT_SCHEME}" = "rk" ]; then
        # Rockchip — нужны два файла: idbloader + uboot.img
        [ -f "${UBOOT_IDBLOADER}" ] \
            || die "idbloader не найден: ${UBOOT_IDBLOADER}"
        [ -f "${UBOOT_PREBUILT}" ] \
            || die "uboot.img не найден: ${UBOOT_PREBUILT}"
        log "idbloader : ${UBOOT_IDBLOADER} ($(ls -lh ${UBOOT_IDBLOADER} | awk '{print $5}'))"
        log "uboot.img : ${UBOOT_PREBUILT} ($(ls -lh ${UBOOT_PREBUILT} | awk '{print $5}'))"
    else
        [ -f "${UBOOT_PREBUILT}" ] \
            || die "Готовый U-Boot не найден: ${UBOOT_PREBUILT}"
        mkdir -p "$(dirname "${UBOOT_BIN}")"
        if [ "$(realpath "${UBOOT_PREBUILT}")" != "$(realpath "${UBOOT_BIN}" 2>/dev/null)" ]; then
            cp "${UBOOT_PREBUILT}" "${UBOOT_BIN}"
            log "U-Boot скопирован: ${UBOOT_BIN} ($(ls -lh ${UBOOT_BIN} | awk '{print $5}'))"
        else
            log "U-Boot: ${UBOOT_BIN} ($(ls -lh ${UBOOT_BIN} | awk '{print $5}'))"
        fi
    fi
    exit 0
fi

# =============================================================================
# Режим: сборка из исходников
# =============================================================================
log "U-Boot: сборка из исходников (UBOOT_BUILD=true)"

# --- Тулчейн ---
setup_toolchain

# =============================================================================
# Выбор тулчейна для U-Boot
# =============================================================================
if [ -n "${CROSS_COMPILE_UBOOT}" ]; then
    # Явно задан тулчейн для U-Boot в env — используем его
    UBOOT_CROSS="${CROSS_COMPILE_UBOOT}"
    log "Тулчейн U-Boot: ${UBOOT_CROSS} (из CROSS_COMPILE_UBOOT)"
elif [ "${UBOOT_USE_FA_TOOLCHAIN}" = "true" ]; then
    if [ -d "${FA_TOOLCHAIN_DIR}" ]; then
        export PATH="${FA_TOOLCHAIN_DIR}:${PATH}"
        log "Тулчейн U-Boot: FriendlyARM (${FA_TOOLCHAIN_DIR})"
        log "  $(arm-linux-gcc --version 2>/dev/null | head -1 || echo 'не найден')"
        UBOOT_CROSS=${CROSS_COMPILE_FA}
    else
        warn "FriendlyARM тулчейн не найден: ${FA_TOOLCHAIN_DIR}"
        UBOOT_CROSS=${CROSS_COMPILE_LINARO}
    fi
else
    log "Тулчейн U-Boot: Linaro (UBOOT_USE_FA_TOOLCHAIN=false)"
    UBOOT_CROSS=${CROSS_COMPILE_LINARO}
fi

# --- Клонирование ---
if [ ! -d "${UBOOT_DIR}/.git" ]; then
    log "Клонирование U-Boot (${UBOOT_BRANCH})..."
    git clone "${UBOOT_REPO}" \
        -b "${UBOOT_BRANCH}" \
        --depth 1 \
        "${UBOOT_DIR}"
else
    log "Исходники U-Boot уже есть: ${UBOOT_DIR}"
fi

cd "${UBOOT_DIR}"

# Подавляем добавление git-суффикса к версии U-Boot
touch .scmversion

# --- Определяем ARCH для U-Boot ---
if [ "${BOARD_UBOOT_SCHEME}" = "rk" ]; then
    UBOOT_ARCH="arm64"
    # Очистка нужна для Rockchip v2017.09 перед конфигурацией
    make distclean ARCH=${UBOOT_ARCH} CROSS_COMPILE=${UBOOT_CROSS} 2>/dev/null || true
else
    UBOOT_ARCH="arm"
fi

# --- Конфигурация и сборка ---
log "Сборка U-Boot (${NPROC} потоков)..."

if [ "${BOARD_UBOOT_SCHEME}" = "rk" ]; then
    # Rockchip — сборка через make.sh (вендорский скрипт orangepi)
    # make.sh для CM4 (CONFIG_ROCKCHIP_FIT_IMAGE_PACK=y) генерирует:
    #   rk356x_spl_loader_*.bin → idbloader (DDR + SPL miniloader) → dd seek=64  (32KiB)
    #   uboot.img               → U-Boot FIT image                  → dd seek=16384 (8MiB)

    [ -d "${RKBIN_DIR}" ] || die "RKBIN_DIR не найден: ${RKBIN_DIR}"
    log "rkbin: ${RKBIN_DIR}"

    # make.sh ищет rkbin как ../rkbin относительно UBOOT_DIR
    RKBIN_LINK="$(dirname "${UBOOT_DIR}")/rkbin"
    [ -e "${RKBIN_LINK}" ] || ln -sf "${RKBIN_DIR}" "${RKBIN_LINK}"

    # make.sh использует фиксированный путь к тулчейну ../prebuilts/gcc/...
    PREBUILTS_DIR="${UBOOT_DIR}/../prebuilts/gcc/linux-x86/aarch64/gcc-linaro-6.3.1-2017.05-x86_64_aarch64-linux-gnu"
    mkdir -p "$(dirname "${PREBUILTS_DIR}")"
    GCC_BIN=$(command -v "${UBOOT_CROSS}gcc" 2>/dev/null || true)
    [ -z "${GCC_BIN}" ] && die "Тулчейн ${UBOOT_CROSS}gcc не найден в PATH"
    TOOLCHAIN_ROOT=$(cd "$(dirname "${GCC_BIN}")/.." && pwd)
    ln -snf "${TOOLCHAIN_ROOT}" "${PREBUILTS_DIR}"
    log "prebuilts → ${TOOLCHAIN_ROOT}"

    chmod +x "${UBOOT_DIR}/make.sh"
    # make.sh сам вызывает make и pack_images — передаём только имя платы
    # CROSS_COMPILE в окружении чтобы make.sh мог его подхватить
    export CROSS_COMPILE="${UBOOT_CROSS}"
    "${UBOOT_DIR}/make.sh" "${UBOOT_DEFCONFIG%%_defconfig}"

    # Результаты: rk356x_spl_loader_*.bin и uboot.img
    SPL_LOADER=$(ls "${UBOOT_DIR}"/rk*_spl_loader_*.bin 2>/dev/null | head -1)
    [ -n "${SPL_LOADER}" ] || die "spl_loader не найден после make.sh"
    [ -f "${UBOOT_DIR}/uboot.img" ] || die "uboot.img не найден после make.sh"

    # Пересобираем idbloader.img в правильном RKSD формате (сигнатура RKNS)
    # make.sh создаёт spl_loader в старом LDR формате через boot_merger
    # Правильный формат для CM4: mkimage -n rk3568 -T rksd -d DDR:spl/u-boot-spl.bin
    DDR_BLOB=$(find "${RKBIN_DIR}/bin/rk35" -name "rk3566_ddr_*.bin" 2>/dev/null | sort -V | tail -1)
    [ -n "${DDR_BLOB}" ] || die "DDR blob не найден в ${RKBIN_DIR}/bin/rk35"
    [ -f "${UBOOT_DIR}/spl/u-boot-spl.bin" ] || die "spl/u-boot-spl.bin не найден"

    log "Создание idbloader.img (RKSD формат: DDR + SPL)..."
    "${UBOOT_DIR}/tools/mkimage" -n rk3568 -T rksd \
        -d "${DDR_BLOB}:${UBOOT_DIR}/spl/u-boot-spl.bin" \
        "${UBOOT_DIR}/idbloader.img" \
        || die "mkimage idbloader.img failed"

    log "============================================"
    log "U-Boot (RK) собран:"
    log "  idbloader.img : $(ls -lh ${UBOOT_DIR}/idbloader.img | awk '{print $5}') → dd seek=64 (RKSD)"
    log "  uboot.img     : $(ls -lh ${UBOOT_DIR}/uboot.img     | awk '{print $5}') → dd seek=16384"
    log "============================================"
else
    # Allwinner sunxi — один файл
    log "Конфигурация: ${UBOOT_DEFCONFIG} (ARCH=${UBOOT_ARCH})..."
    make ${UBOOT_DEFCONFIG} \
        ARCH=${UBOOT_ARCH} \
        CROSS_COMPILE=${UBOOT_CROSS}

    make -j${NPROC} \
        ARCH=${UBOOT_ARCH} \
        CROSS_COMPILE=${UBOOT_CROSS}

    [ -f "${UBOOT_DIR}/u-boot-sunxi-with-spl.bin" ] \
        || die "u-boot-sunxi-with-spl.bin не собрался"

    # --- Копируем в финальное место ---
    mkdir -p "$(dirname "${UBOOT_BIN}")"
    if [ "$(realpath "${UBOOT_DIR}/u-boot-sunxi-with-spl.bin")" != "$(realpath "${UBOOT_BIN}" 2>/dev/null)" ]; then
        cp "${UBOOT_DIR}/u-boot-sunxi-with-spl.bin" "${UBOOT_BIN}"
    else
        log "UBOOT_DIR совпадает с UBOOT_BIN — копирование не нужно"
    fi

    log "============================================"
    log "U-Boot собран: ${UBOOT_BIN} ($(ls -lh ${UBOOT_BIN} | awk '{print $5}'))"
    log "============================================"
fi
