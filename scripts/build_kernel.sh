#!/bin/bash
# =============================================================================
# build_kernel.sh — RT-патч, конфигурация, сборка ядра и модулей
# =============================================================================
set -e
set -o pipefail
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
# Клонирование ядра (если KERNEL_CLONE=true)
# =============================================================================
if [ "${KERNEL_CLONE}" = "true" ]; then
    if [ ! -d "${KERNEL_DIR}/.git" ]; then
        log "Клонирование ядра Linux (${KERNEL_BRANCH})..."
        git clone "${KERNEL_REPO}" \
            -b "${KERNEL_BRANCH}" \
            --depth 1 \
            "${KERNEL_DIR}"
    else
        log "Исходники ядра уже есть: ${KERNEL_DIR}"
    fi
else
    log "KERNEL_CLONE=false — используем существующий ${KERNEL_DIR}"
fi

[ -d "${KERNEL_DIR}" ]          || die "Директория ядра не найдена: ${KERNEL_DIR}"
[ -f "${KERNEL_DIR}/Makefile" ] || die "Не похоже на исходники ядра: ${KERNEL_DIR}"

setup_toolchain

# Подавляем добавление git-суффикса к версии ядра
touch "${KERNEL_DIR}/.scmversion"

# =============================================================================
# Выбор тулчейна для ядра
# =============================================================================
if [ "${USE_FA_TOOLCHAIN}" = "true" ]; then
    if [ -d "${FA_TOOLCHAIN_DIR}" ]; then
        export PATH="${FA_TOOLCHAIN_DIR}:${PATH}"
        log "Тулчейн ядра: FriendlyARM (${FA_TOOLCHAIN_DIR})"
        log "  $(arm-linux-gcc --version 2>/dev/null | head -1 || echo 'не найден')"
        CROSS_COMPILE=${CROSS_COMPILE_FA}
    else
        warn "FriendlyARM тулчейн не найден: ${FA_TOOLCHAIN_DIR}"
        warn "Используем Linaro. Установите тулчейн или выключите USE_FA_TOOLCHAIN"
        CROSS_COMPILE=${CROSS_COMPILE_LINARO}
    fi
else
    log "Тулчейн ядра: Linaro (USE_FA_TOOLCHAIN=false)"
    CROSS_COMPILE=${CROSS_COMPILE_LINARO}
fi

# =============================================================================
# Шаг 1: RT-патч
# =============================================================================
cd "${KERNEL_DIR}"

if [ "${RT_PATCH_ENABLE}" = "true" ]; then
    log "Применение RT-патча (источник: ${RT_PATCH_SOURCE:-url})..."
    if grep -rq "PREEMPT_RT_FULL" arch/arm/Kconfig arch/arm64/Kconfig init/Kconfig 2>/dev/null; then
        warn "RT-патч уже применён, пропускаем"
    else
        if [ "${RT_PATCH_SOURCE}" = "git" ]; then
            # Клонируем ветку с патчами из git
            if [ ! -d "${RT_PATCH_GIT_DIR}/.git" ]; then
                log "Клонирование RT патчей (${RT_PATCH_GIT_BRANCH})..."
                git clone "${RT_PATCH_GIT_REPO}" \
                    -b "${RT_PATCH_GIT_BRANCH}" \
                    --depth 1 \
                    "${RT_PATCH_GIT_DIR}"
            else
                log "RT патчи уже клонированы: ${RT_PATCH_GIT_DIR}"
            fi
            # Применяем все .patch файлы из директории patches/
            PATCHES_DIR="${RT_PATCH_GIT_DIR}/patches"
            if [ -d "${PATCHES_DIR}" ]; then
                log "Применяем патчи из ${PATCHES_DIR}..."
                for patch_file in "${PATCHES_DIR}"/*.patch; do
                    [ -f "${patch_file}" ] || continue
                    log "  $(basename "${patch_file}")..."
                    patch -p1 --force < "${patch_file}" || true
                done
            else
                # Если нет папки patches/ — применяем как один патч через git am
                log "Применяем через git am из ${RT_PATCH_GIT_DIR}..."
                git am --whitespace=nowarn \
                    "${RT_PATCH_GIT_DIR}"/*.patch 2>/dev/null || true
            fi
        else
            # Классический способ — скачать .patch.xz
            if [ ! -f "${RT_PATCH_FILE}" ]; then
                log "Скачивание RT патча..."
                wget -q --show-progress "${RT_PATCH_URL}" -O "${RT_PATCH_FILE}.xz"
                unxz "${RT_PATCH_FILE}.xz"
            fi
            patch -p1 --force < "${RT_PATCH_FILE}" || true
        fi

        REJ_COUNT=$(find . -name "*.rej" | wc -l)
        [ "${REJ_COUNT}" -gt 0 ] && warn "Не применились фрагментов: ${REJ_COUNT}"
        grep -rq "PREEMPT_RT_FULL" arch/arm/Kconfig arch/arm64/Kconfig init/Kconfig \
            || die "RT не применился в Kconfig"
        log "RT-патч применён (отклонений: ${REJ_COUNT})"
    fi
else
    log "RT-патч: отключён (RT_PATCH_ENABLE=false)"
fi

KERNEL_VER=$(make kernelversion 2>/dev/null)
log "Версия ядра: ${KERNEL_VER}"

# =============================================================================
# Шаг 2: Конфигурация
# =============================================================================
log "Конфигурация ядра..."

# Вспомогательная функция применения одной опции
apply_config() {
    local entry="${1}"
    local action="${entry%%:*}"
    local option="${entry##*:}"
    case "${action}" in
        enable)  scripts/config --enable  "${option}" ;;
        disable) scripts/config --disable "${option}" ;;
        module)  scripts/config --module  "${option}" ;;
        *) die "Неизвестное действие в конфиге: ${entry}" ;;
    esac
}

# Удаляем старый .config чтобы не тащить устаревшие опции
rm -f .config

make ARCH=${ARCH} CROSS_COMPILE=${CROSS_COMPILE} ${KERNEL_DEFCONFIG}

# --- Первый проход: RT-опции ---
if [ "${RT_PATCH_ENABLE}" = "true" ]; then
    log "Применение RT конфиг-опций (KERNEL_RT_CONFIG)..."
    for entry in "${KERNEL_RT_CONFIG[@]}"; do
        apply_config "${entry}"
        log "  ${entry}"
    done
fi

# --- Первый проход: общие опции ядра ---
log "Применение общих конфиг-опций (KERNEL_EXTRA_CONFIG)..."
for entry in "${KERNEL_EXTRA_CONFIG[@]}"; do
    apply_config "${entry}"
    log "  ${entry}"
done

# --- Платформо-специфичные опции (KERNEL_EXTRA_CONFIG_OPTIONAL) ---
if [ ${#KERNEL_EXTRA_CONFIG_OPTIONAL[@]} -gt 0 ]; then
    log "Применение платформо-специфичных опций (KERNEL_EXTRA_CONFIG_OPTIONAL)..."
    for entry in "${KERNEL_EXTRA_CONFIG_OPTIONAL[@]}"; do
        apply_config "${entry}"
        log "  ${entry}"
    done
fi

# --- olddefconfig может восстановить зависимые опции ---
make ARCH=${ARCH} CROSS_COMPILE=${CROSS_COMPILE} olddefconfig

# --- Второй проход: повторно применяем все опции после olddefconfig ---
# olddefconfig может включить обратно опции через зависимости
for entry in "${KERNEL_EXTRA_CONFIG[@]}"; do
    apply_config "${entry}"
done
if [ ${#KERNEL_EXTRA_CONFIG_OPTIONAL[@]} -gt 0 ]; then
    for entry in "${KERNEL_EXTRA_CONFIG_OPTIONAL[@]}"; do
        apply_config "${entry}"
    done
fi

# --- Второй проход RT: принудительно отключаем то что olddefconfig мог включить ---
if [ "${RT_PATCH_ENABLE}" = "true" ]; then
    for entry in "${KERNEL_RT_CONFIG[@]}"; do
        apply_config "${entry}"
    done
fi

# --- Финальный olddefconfig чтобы разрешить зависимости ---
make ARCH=${ARCH} CROSS_COMPILE=${CROSS_COMPILE} olddefconfig

# --- Третий проход: жёсткое применение OPTIONAL после финального olddefconfig ---
# Некоторые опции olddefconfig включает через select/depends — применяем ещё раз
if [ ${#KERNEL_EXTRA_CONFIG_OPTIONAL[@]} -gt 0 ]; then
    for entry in "${KERNEL_EXTRA_CONFIG_OPTIONAL[@]}"; do
        apply_config "${entry}"
    done
fi

# --- Строгая проверка конфига ---
log "Проверка конфигурации ядра..."

check_enabled()  { grep -q "^${1}=y" .config || die "${1} должен быть включён, но не включён!"; }
check_disabled() { grep -q "^${1}="  .config && die "${1} должен быть выключен, но включён!"; true; }

if [ "${RT_PATCH_ENABLE}" = "true" ]; then
    check_enabled  CONFIG_PREEMPT_RT_FULL
    check_disabled CONFIG_PREEMPT_NONE
    check_disabled CONFIG_PREEMPT_VOLUNTARY
    check_disabled CONFIG_DEBUG_PREEMPT
    # PREEMPT_LAZY на ARM включается патчем через select HAVE_PREEMPT_LAZY — это нормально
fi

check_enabled  CONFIG_HZ_250

log "Конфигурация OK"
log "  PREEMPT_RT_FULL : $(grep CONFIG_PREEMPT_RT_FULL .config)"
log "  PREEMPT_LAZY    : $(grep CONFIG_PREEMPT_LAZY    .config || echo 'не установлен') (ARM RT-патч)"
log "  HZ              : $(grep 'CONFIG_HZ=' .config | grep -v HZ_)"

# =============================================================================
# Шаг 3: Сборка
# =============================================================================
log "Сборка ядра (${NPROC} потоков)..."

# arm → zImage, arm64 → Image
if [ "${ARCH}" = "arm64" ]; then
    KERNEL_IMAGE="Image"
    KERNEL_IMAGE_PATH="arch/arm64/boot/Image"
else
    KERNEL_IMAGE="zImage"
    KERNEL_IMAGE_PATH="arch/arm/boot/zImage"
fi

make -j${NPROC} ARCH=${ARCH} CROSS_COMPILE=${CROSS_COMPILE} KCFLAGS="${KCFLAGS}" \
    2>&1 | tee /tmp/kernel_build.log

[ -f "${KERNEL_IMAGE_PATH}" ] \
    || die "${KERNEL_IMAGE} не собрался, смотрите /tmp/kernel_build.log"
[ -f "${BOARD_DTB_PATH}/${BOARD_DTB}" ] \
    || die "DTB не собрался"

# Пересобираем основной DTB с флагом -@ чтобы добавить __symbols__
# (нужно для работы fdt apply в U-Boot)
if [ "${ARCH}" = "arm64" ]; then
    log "Пересборка DTB с -@ (для поддержки overlay в U-Boot)..."
    DTC="${KERNEL_DIR}/scripts/dtc/dtc"
    DTB_SRC="${KERNEL_DIR}/${BOARD_DTB_PATH}/${BOARD_DTB%.dtb}.dts"
    DTB_OUT="${KERNEL_DIR}/${BOARD_DTB_PATH}/${BOARD_DTB}"
    # Декомпилируем и перекомпилируем с -@
    "${DTC}" -@ -I dtb -O dts -o /tmp/board.dts "${DTB_OUT}"
    "${DTC}" -@ -I dts -O dtb -o "${DTB_OUT}" /tmp/board.dts
    log "DTB пересобран с __symbols__: ${BOARD_DTB}"
fi

# =============================================================================
# Шаг 4: Модули
# =============================================================================
log "Сборка и установка модулей..."
make -j${NPROC} ARCH=${ARCH} CROSS_COMPILE=${CROSS_COMPILE} KCFLAGS="${KCFLAGS}" modules

rm -rf "${KERNEL_DIR}/rt-modules"
make ARCH=${ARCH} CROSS_COMPILE=${CROSS_COMPILE} \
    INSTALL_MOD_PATH="${KERNEL_DIR}/rt-modules" modules_install

KVER=$(ls "${KERNEL_DIR}/rt-modules/lib/modules/" | head -1)
[ -n "${KVER}" ] || die "Не удалось определить версию модулей"

log "============================================"
log "Ядро собрано: ${KVER}"
log "============================================"

# =============================================================================
# Шаг 5: Компиляция кастомных DTS overlay
# =============================================================================
if [ -d "${OVERLAY_DTS}" ] && \
   [ -n "$(find "${OVERLAY_DTS}" -maxdepth 1 -name "*.dts" ! -name ".gitkeep" 2>/dev/null)" ]; then
    log "Компиляция DTS overlay из ${OVERLAY_DTS}..."
    DTC="${KERNEL_DIR}/scripts/dtc/dtc"
    [ -f "${DTC}" ] || die "dtc не найден: ${DTC} — сначала соберите ядро"

    # Путь для dtbo зависит от архитектуры
    if [ -z "${DTBO_DIR}" ]; then
        if [ "${ARCH}" = "arm64" ]; then
            DTBO_DIR="${KERNEL_DIR}/rt-modules/boot/dtb/rockchip/overlay"
        else
            DTBO_DIR="${KERNEL_DIR}/rt-modules/boot/dtb/allwinner/overlay"
        fi
    fi
    mkdir -p "${DTBO_DIR}"

    for dts_file in "${OVERLAY_DTS}"/*.dts; do
        [ -f "${dts_file}" ] || continue
        dts_name=$(basename "${dts_file}" .dts)
        dtbo_file="${DTBO_DIR}/${dts_name}.dtbo"
        log "  ${dts_name}.dts → ${dts_name}.dtbo"
        "${DTC}" -@ -I dts -O dtb -o "${dtbo_file}" "${dts_file}" \
            || warn "  Ошибка компиляции: ${dts_name}.dts"
    done
    log "DTS overlay скомпилированы → ${DTBO_DIR}"
else
    warn "overlay/dts/ — нет .dts файлов, пропускаем"
fi
