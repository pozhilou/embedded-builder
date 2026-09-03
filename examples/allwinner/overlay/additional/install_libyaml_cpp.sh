#!/bin/bash
YAMLCPP_VERSION="${YAMLCPP_VERSION:-0.7.0}"

apt install -y cmake build-essential

wget https://github.com/jbeder/yaml-cpp/archive/refs/tags/yaml-cpp-${YAMLCPP_VERSION}.tar.gz
tar xf /tmp/yaml-cpp-${YAMLCPP_VERSION}.tar.gz -C /tmp
cd /tmp/yaml-cpp-yaml-cpp-${YAMLCPP_VERSION}
cmake -S . -B build \
    -DCMAKE_BUILD_TYPE=Release \
    -DYAML_BUILD_SHARED_LIBS=ON \
    -DYAML_CPP_BUILD_TESTS=OFF \
    -DCMAKE_INSTALL_PREFIX=/usr/local
cmake --build build --parallel $(nproc)
cmake --install build
ldconfig
