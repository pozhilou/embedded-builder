#!/bin/bash
PYTHON_VERSION="${PYTHON_VERSION:-3.13.3}"
PYTHON_MINOR="${PYTHON_VERSION%.*}"
PYTHON_PIP_PACKAGES="${PYTHON_PIP_PACKAGES:-setuptools Cython build pytest coverage flake8}"
NPROC="${NPROC:-$(nproc)}"
apt install -y build-essential pkg-config \
    libssl-dev zlib1g-dev libbz2-dev \
    libreadline-dev libsqlite3-dev libffi-dev \
    liblzma-dev libncurses-dev uuid-dev
wget https://www.python.org/ftp/python/${PYTHON_VERSION}/Python-${PYTHON_VERSION}.tgz
tar xf /tmp/Python-${PYTHON_VERSION}.tgz -C /tmp
cd /tmp/Python-${PYTHON_VERSION}
./configure --enable-optimizations --with-ensurepip=install
make -j${NPROC}
make altinstall
/usr/local/bin/pip${PYTHON_MINOR} install --no-cache-dir ${PYTHON_PIP_PACKAGES}
/usr/local/bin/python${PYTHON_MINOR} --version
/usr/local/bin/pip${PYTHON_MINOR} --version
curl -LsSf https://astral.sh/uv/install.sh | UV_INSTALL_DIR=/usr/local/bin sh
