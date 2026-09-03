#!/bin/bash
# =============================================================================
# gpio_init.sh — инициализация GPIO, RS422
# Запускается при старте через gpio-netdev.service
# =============================================================================

echo 118 > /sys/class/gpio/export             2>/dev/null || true
echo 119 > /sys/class/gpio/export             2>/dev/null || true
 
echo out > /sys/class/gpio/gpio118/direction  2>/dev/null || true
echo out > /sys/class/gpio/gpio119/direction  2>/dev/null || true
 
echo 0 > /sys/class/gpio/gpio118/value        2>/dev/null || true
echo 1 > /sys/class/gpio/gpio119/value        2>/dev/null || true

