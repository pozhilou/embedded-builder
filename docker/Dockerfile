FROM debian:stretch

RUN echo "deb http://archive.debian.org/debian stretch main contrib non-free" > /etc/apt/sources.list && \
    echo "deb http://archive.debian.org/debian-security stretch/updates main" >> /etc/apt/sources.list && \
    echo 'Acquire::Check-Valid-Until "false";' > /etc/apt/apt.conf.d/99no-check-valid

RUN apt-get update && apt-get install -y --no-install-recommends \
    # Build essentials
    build-essential \
    gcc \
    make \
    bc \
    uuid-dev \
    # System cross-compilers
    gcc-arm-linux-gnueabihf \
    gcc-aarch64-linux-gnu \
    # Kernel build dependencies
    libssl-dev \
    libelf-dev \
    bison \
    flex \
    kmod \
    udev \
    ssh \
    ncurses-dev \
    gdisk \
    # U-Boot build dependencies
    swig \
    python \
    python-dev \
    python3-dev \
    device-tree-compiler \
    # Disk image tools
    parted \
    dosfstools \
    e2fsprogs \
    util-linux \
    rsync \
    gzip \
    # QEMU for chroot into armhf/arm64 rootfs
    qemu-user-static \
    # Rootfs bootstrap
    debootstrap \
    # U-Boot script compiler
    u-boot-tools \
    # Misc
    wget \
    xz-utils \
    bzip2 \
    ca-certificates \
    git \
    && rm -rf /var/lib/apt/lists/*

# =============================================================================
# Linaro 4.9 — для сборки ядра Linux (armhf + aarch64)
# =============================================================================
ARG LINARO_BASE=https://releases.linaro.org/components/toolchain/binaries/4.9-2017.01
ARG LINARO_BASE_MIRROR=https://mirror.twds.com.tw/armbian-dl/_toolchain/

RUN wget -q --show-progress \
        ${LINARO_BASE_MIRROR}/gcc-linaro-4.9.4-2017.01-x86_64_arm-linux-gnueabihf.tar.xz \
        -O /tmp/linaro-arm.tar.xz && \
    tar xf /tmp/linaro-arm.tar.xz -C /opt && \
    rm /tmp/linaro-arm.tar.xz

RUN wget -q --show-progress \
        ${LINARO_BASE_MIRROR}/gcc-linaro-4.9.4-2017.01-x86_64_aarch64-linux-gnu.tar.xz \
        -O /tmp/linaro-aarch64.tar.xz && \
    tar xf /tmp/linaro-aarch64.tar.xz -C /opt && \
    rm /tmp/linaro-aarch64.tar.xz

# =============================================================================
# FriendlyARM 4.9.3 — для сборки U-Boot NanoPi NEO H3
# Префикс: arm-linux-
# =============================================================================
RUN git clone --depth 1 https://github.com/friendlyarm/toolchain_h3_linux-4.x.git /tmp/fa-arm-src && \
    cd /tmp/fa-arm-src && \
    cat arm-cortexa9-linux-gnueabihf-4.9.3-20160512.tar.xz* > /tmp/fa-arm.tar.xz && \
    mkdir -p /opt/FriendlyARM/toolchain && \
    tar xf /tmp/fa-arm.tar.xz -C /opt/FriendlyARM/toolchain && \
    rm -rf /tmp/fa-arm-src /tmp/fa-arm.tar.xz

# =============================================================================
# GCC ARM 11.2 (2022.02) — для сборки ядра Linux Orange Pi CM4 RK3566 (linux-orangepi 5.10)
# Рекомендован OrangePi wiki
# Префикс: aarch64-none-linux-gnu-
# =============================================================================
RUN wget -q --show-progress \
        https://mirrors.tuna.tsinghua.edu.cn/armbian-releases/_toolchain/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz \
        -O /tmp/gcc-arm-11.2-aarch64.tar.xz && \
    tar xf /tmp/gcc-arm-11.2-aarch64.tar.xz -C /opt && \
    rm /tmp/gcc-arm-11.2-aarch64.tar.xz

# =============================================================================
# Linaro GCC 7.4.1 — для сборки U-Boot Orange Pi CM4 RK3566 (v2017.09)
# Префикс: aarch64-linux-gnu-
# =============================================================================
RUN wget -q --show-progress \
        https://mirrors.tuna.tsinghua.edu.cn/armbian-releases/_toolchain/gcc-linaro-7.4.1-2019.02-x86_64_aarch64-linux-gnu.tar.xz \
        -O /tmp/linaro-7.4-aarch64.tar.xz && \
    tar xf /tmp/linaro-7.4-aarch64.tar.xz -C /opt && \
    rm /tmp/linaro-7.4-aarch64.tar.xz

# =============================================================================
# rkbin — проприетарные бинари Rockchip (DDR init + BL31/ATF)
# Нужны для сборки U-Boot под RK3566/RK3588 и других Rockchip SoC
# =============================================================================
RUN git clone https://github.com/rockchip-linux/rkbin.git \
        --depth 1 \
        /opt/rkbin

# =============================================================================
# embedded-builder — основная система сборки
# =============================================================================
COPY embedded-builder /opt/embedded-builder/embedded-builder
COPY scripts/ /opt/embedded-builder/scripts/

RUN chmod +x /opt/embedded-builder/embedded-builder \
             /opt/embedded-builder/scripts/*.sh

ENV PATH="/usr/local/bin:\
/opt/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu/bin:\
/opt/gcc-linaro-7.4.1-2019.02-x86_64_aarch64-linux-gnu/bin:\
/opt/gcc-linaro-4.9.4-2017.01-x86_64_arm-linux-gnueabihf/bin:\
/opt/gcc-linaro-4.9.4-2017.01-x86_64_aarch64-linux-gnu/bin:\
/opt/FriendlyARM/toolchain/4.9.3/bin:\
/opt/embedded-builder:\
${PATH}"

ENV NPROC=6

# =============================================================================
# dtc — свежая версия (нужна для ядра)
# =============================================================================
RUN git clone https://github.com/dgibson/dtc.git /tmp/dtc && \
    cd /tmp/dtc && \
    git checkout v1.5.0 && \
    make -j$(nproc) NO_YAML=1 && \
    make install PREFIX=/usr/local NO_YAML=1 && \
    rm -f /usr/local/include/libfdt*.h \
          /usr/local/lib/libfdt*.a \
          /usr/local/lib/libfdt*.so* && \
    rm -rf /tmp/dtc

# =============================================================================
# Проверка окружения
# =============================================================================
RUN echo "=== Build environment ===" && \
    gcc --version | head -1 && \
    arm-linux-gnueabihf-gcc --version | head -1 && \
    arm-linux-gcc --version | head -1 && \
    aarch64-linux-gnu-gcc --version | head -1 && \
    aarch64-none-linux-gnu-gcc --version | head -1 && \
    python --version && \
    dtc --version && \
    make --version | head -1 && \
    echo "rkbin DDR: $(ls /opt/rkbin/bin/rk35/rk3566_ddr_*.bin 2>/dev/null | head -1 || echo 'не найден')" && \
    echo "rkbin BL31: $(ls /opt/rkbin/bin/rk35/rk3566_bl31_*.elf 2>/dev/null | head -1 || echo 'не найден')"

WORKDIR /build
CMD ["/bin/bash"]
