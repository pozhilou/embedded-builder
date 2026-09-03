#!/bin/bash

cd /tmp/
git clone https://github.com/orangepi-xunlong/wiringOP.git
cd /tmp/wiringOP
./build clean
./build
