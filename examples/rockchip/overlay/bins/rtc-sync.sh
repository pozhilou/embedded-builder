#!/bin/bash
set -u

RTC_DEV="/dev/rtc1"
MIN_VALID_YEAR=2026

# Какая логика требуется для записи в RTC при stop:
#   any  — достаточно, чтобы был синхронизирован хотя бы один из сервисов (NTP или PTP)
#   both — требуется синхронизация обоих сервисов одновременно
RTC_SYNC_REQUIRE="${RTC_SYNC_REQUIRE:-any}"

# ---- проверка статуса синхронизации NTP -----------------------------------
# Возвращает 0, если у ntpd есть системный пир (строка начинается с '*').
# Строку с 127.0.0.1 игнорируем — это локальный источник (сбор статистики /
# local refclock), а не реальная синхронизация с внешним источником времени.
check_ntp_synced() {
    command -v ntpq >/dev/null 2>&1 || return 1
    ntpq -np 2>/dev/null | grep -v '127\.0\.0\.1' | grep -q '^\*'
}

# ---- проверка статуса синхронизации PTP (ptpd) ------------------------------
# У ptpd в /etc/ptpd.conf настроен только log_file (status_file не включён),
# поэтому текущее состояние определяем по последней строке "Now in state:"
# в логе демона. Путь можно переопределить через PTPD_LOG_FILE.
# Имя процесса можно переопределить через PTPD_PROCESS_NAME.
# По умолчанию "ptpd" — это реальное имя бинарника (/usr/sbin/ptpd), хотя в
# своих же логах демон подписывается как "ptpd2" — это просто тег сообщений,
# не имя процесса, поэтому для pgrep берём именно "ptpd".
PTPD_PROCESS_NAME="${PTPD_PROCESS_NAME:-ptpd}"

# Проверяет, что процесс ptpd реально запущен — не зависит от того, как именно
# он стартован (systemd с любым именем юнита, init.d, supervisor и т.д.).
check_ptpd_alive() {
    command -v pgrep >/dev/null 2>&1 || return 1
    pgrep -x "${PTPD_PROCESS_NAME}" >/dev/null 2>&1
}

check_ptp_synced() {
    local log_file="${PTPD_LOG_FILE:-/var/log/ptpd.log}"

    [ -r "${log_file}" ] || return 1

    # процесс должен реально работать, иначе лог может быть просто старым
    check_ptpd_alive || return 1

    local last_state_line
    last_state_line=$(grep 'Now in state:' "${log_file}" 2>/dev/null | tail -n 1)

    echo "${last_state_line}" | grep -q 'PTP_SLAVE' || return 1

    # убеждаемся, что после перехода в PTP_SLAVE не было остановки сервиса
    # (при рестарте лог не перезаписывается, а дополняется, PID меняется)
    local state_ts shutdown_ts
    state_ts=$(echo "${last_state_line}" | awk '{print $1" "$2}')
    shutdown_ts=$(grep 'PTP service shutdown' "${log_file}" 2>/dev/null | tail -n 1 | awk '{print $1" "$2}')

    if [ -n "${shutdown_ts}" ] && [[ "${shutdown_ts}" > "${state_ts}" ]]; then
        return 1
    fi

    return 0
}

sync_status_ok() {
    local ntp_ok=1 ptp_ok=1

    check_ntp_synced && ntp_ok=0
    check_ptp_synced && ptp_ok=0

    if [ "${RTC_SYNC_REQUIRE}" = "both" ]; then
        [ "${ntp_ok}" -eq 0 ] && [ "${ptp_ok}" -eq 0 ]
    else
        [ "${ntp_ok}" -eq 0 ] || [ "${ptp_ok}" -eq 0 ]
    fi
}

do_start() {
    if [ ! -e "${RTC_DEV}" ]; then
        echo "rtc-sync: ${RTC_DEV} не найден, пропускаем" >&2
        exit 0
    fi

    RTC_TIME=$(hwclock -f "${RTC_DEV}" -r 2>&1)
    RTC_RC=$?

    if [ "${RTC_RC}" -ne 0 ]; then
        echo "rtc-sync: чтение ${RTC_DEV} не удалось (батарейка разряжена / данные невалидны) — пропускаем (ждём NTP): ${RTC_TIME}" >&2
        exit 0
    fi

    RTC_YEAR=$(date -d "${RTC_TIME}" +%Y 2>/dev/null || echo 0)
    NOW_YEAR=$(date +%Y)

    if [ "${RTC_YEAR}" -ge "${MIN_VALID_YEAR}" ] && [ "${RTC_YEAR}" -le "$((NOW_YEAR + 1))" ]; then
        echo "rtc-sync: время RTC валидно (${RTC_TIME}), выставляем системные часы" >&2
        hwclock -f "${RTC_DEV}" -s
    else
        echo "rtc-sync: время RTC подозрительно (${RTC_TIME}, год=${RTC_YEAR}) — пропускаем (ждём NTP)" >&2
    fi
}

# Общая логика: если время подтверждённо синхронизировано (NTP и/или PTP
# согласно RTC_SYNC_REQUIRE) — записываем текущее системное время в RTC.
# Используется и при остановке (do_stop), и при периодическом запуске (do_sync),
# чтобы RTC не уходил от системного времени, пока сервис работает днями/неделями.
# Возвращает реальный статус: 0 — записано (или ждём NTP/PTP, это не ошибка),
# 1 — попытка записи в RTC реально провалилась (важно для systemd/логов).
write_rtc_if_synced() {
    local reason="$1"

    if [ ! -e "${RTC_DEV}" ]; then
        return 0
    fi

    if ! sync_status_ok; then
        echo "rtc-sync: [${reason}] нет подтверждённой синхронизации времени (NTP/PTP, режим=${RTC_SYNC_REQUIRE}) — запись в ${RTC_DEV} пропущена" >&2
        return 0
    fi

    echo "rtc-sync: [${reason}] время синхронизировано (NTP/PTP, режим=${RTC_SYNC_REQUIRE}), записываем системное время в ${RTC_DEV}" >&2
    if hwclock -f "${RTC_DEV}" -w; then
        return 0
    else
        echo "rtc-sync: [${reason}] запись в ${RTC_DEV} НЕ УДАЛАСЬ (нет батарейки/чипа/ошибка драйвера)" >&2
        return 1
    fi
}

do_stop() {
    write_rtc_if_synced "stop"
    exit $?
}

do_sync() {
    write_rtc_if_synced "periodic"
    exit $?
}

case "${1:-}" in
    start) do_start ;;
    stop)  do_stop ;;
    sync)  do_sync ;;
    *) echo "usage: $0 {start|stop|sync}" >&2; exit 1 ;;
esac
