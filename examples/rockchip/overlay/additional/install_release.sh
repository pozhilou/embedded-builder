#!/bin/bash

touch /etc/orangepi-release

echo "BOARD=orangepicm4" | tee /etc/orangepi-release
