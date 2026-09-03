#!/bin/bash
# =============================================================================
# run_in_rootfs.sh — запуск скрипта в контексте rootfs
# Подключается через: source "${SCRIPTS_DIR}/run_in_rootfs.sh"
# Требует: common.sh (mount_virtfs/umount_virtfs/log/warn/die)
#
# Препроцессит скрипт написанный "как на железке":
#   - sudo       — убирается
#   - wget       — выполняется на хосте, файл → ${BASE_ROOTFS_DIR}/tmp/
#   - git clone  — клонируется на хосте в rootfs/<cwd>/
#   - cd         — запоминается как CHROOT_CWD
#   - apt        — chroot + resolv.conf + DEBIAN_FRONTEND=noninteractive
#   - всё остальное — chroot с текущим CHROOT_CWD
#
# Переменные в скрипте раскрываются через eval перед обработкой.
# =============================================================================

run_in_rootfs() {
    local rootfs="${1}"
    local scripts_dir="${2}"
    local chroot_cwd="/"
    local host_tmp="${rootfs}/tmp"
    local pending_lines=()
    local in_continuation=0
    local continuation_line=""

    [ -d "${rootfs}" ]      || die "run_in_rootfs: rootfs не найден: ${rootfs}"
    [ -n "${scripts_dir}" ] || die "run_in_rootfs: SCRIPTS_DIR не задан"

    mkdir -p "${host_tmp}"

    # ------------------------------------------------------------------
    # Сбросить накопленные строки в chroot
    # ------------------------------------------------------------------
    _flush_chroot() {
        [ ${#pending_lines[@]} -eq 0 ] && return 0
        local script_body
        script_body=$(printf '%s\n' "${pending_lines[@]}")
        pending_lines=()

        if echo "${script_body}" | grep -q '\bapt\b'; then
            rm -f "${rootfs}/etc/resolv.conf"
            cp /etc/resolv.conf "${rootfs}/etc/resolv.conf"
        fi

        # Пишем скрипт во временный файл чтобы дочерние процессы
        # (bash скрипты, find, getopt) не читали stdin из heredoc
        local tmp_script="${host_tmp}/.chroot_script_$$.sh"
        {
            echo "set -e"
            echo "export DEBIAN_FRONTEND=noninteractive"
            echo "export NPROC=\"${NPROC:-$(nproc)}\""
            echo "cd \"${chroot_cwd}\""
            printf '%s\n' "${script_body}"
        } > "${tmp_script}"

        mount_virtfs "${rootfs}"
        chroot "${rootfs}" /bin/bash /tmp/.chroot_script_$$.sh
        local rc=$?
        umount_virtfs "${rootfs}"
        rm -f "${tmp_script}"

        if echo "${script_body}" | grep -q '\bapt\b'; then
            rm -f "${rootfs}/etc/resolv.conf"
        fi
        return $rc
    }

    # ------------------------------------------------------------------
    # Раскрыть переменные окружения в строке (eval-safe)
    # ------------------------------------------------------------------
    _expand() {
        local line="$1"
        eval "printf '%s' \"${line//\"/\\\"}\""
    }

    # ------------------------------------------------------------------
    # Препроцессинг строки: убрать sudo, раскрыть переменные
    # ------------------------------------------------------------------
    _preprocess() {
        local line="$1"
        line="${line#sudo }"
        line=$(_expand "${line}")
        echo "${line}"
    }

    # ------------------------------------------------------------------
    # Читаем скрипт построчно
    # ------------------------------------------------------------------
    while IFS= read -r raw_line || [ -n "${raw_line}" ]; do
        # Пропускаем пустые строки, комментарии и шебанг
        local trimmed="${raw_line#"${raw_line%%[![:space:]]*}"}"
        [[ -z "${trimmed}" || "${trimmed}" == \#* ]] && continue

        # Склейка многострочных команд (line continuation \)
        if [ "${in_continuation}" = "1" ]; then
            continuation_line="${continuation_line} ${trimmed}"
            if [[ "${trimmed}" == *\\ ]]; then
                continuation_line="${continuation_line%\\}"
                continue
            else
                in_continuation=0
                raw_line="${continuation_line}"
                continuation_line=""
            fi
        elif [[ "${trimmed}" == *\\ ]]; then
            in_continuation=1
            continuation_line="${trimmed%\\}"
            continue
        fi

        # Присвоения (VAR=value) — выполняем на хосте
        # VAR=value cmd args (напр. GIT_SSH_COMMAND=... git clone) — не присвоение
        local trimmed_raw="${raw_line#"${raw_line%%[![:space:]]*}"}"
        trimmed_raw="${trimmed_raw#sudo }"
        if [[ "${trimmed_raw}" =~ ^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]] ]]; then
            : # inline env — не присвоение, идём дальше
        elif [[ "${trimmed_raw}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
            eval "${trimmed_raw}"
            continue
        fi

        local line
        line=$(_preprocess "${raw_line}")

        local cmd_head
        cmd_head=$(echo "${line}" | awk '{print $1}')

        case "${cmd_head}" in

            cd)
                _flush_chroot
                local target
                target=$(echo "${line}" | awk '{print $2}')
                if [[ "${target}" == /* ]]; then
                    chroot_cwd="${target}"
                else
                    chroot_cwd="${chroot_cwd%/}/${target}"
                fi
                log "  [cd] → ${chroot_cwd}"
                ;;

            wget)
                _flush_chroot
                local wget_url wget_out wget_opts=""
                local wget_args=( ${line} )
                wget_url="${wget_args[-1]}"
                if echo "${line}" | grep -q '\-O '; then
                    wget_out=$(echo "${line}" | sed 's/.*-O \([^ ]*\).*/\1/')
                    wget_out="${host_tmp}/$(basename "${wget_out}")"
                    wget_opts=$(echo "${line}" | sed "s|wget ||; s|-O [^ ]*||; s|${wget_url}||")
                else
                    wget_out="${host_tmp}/$(basename "${wget_url}")"
                    wget_opts=$(echo "${line}" | sed "s|wget ||; s|${wget_url}||")
                fi
                [ "${PYTHON_NO_CHECK_CERT:-false}" = "true" ] && \
                    wget_opts="${wget_opts} --no-check-certificate"
                if [ ! -f "${wget_out}" ]; then
                    log "  [host] wget → $(basename "${wget_out}")"
                    wget -q --show-progress ${wget_opts} "${wget_url}" -O "${wget_out}" \
                        || die "wget failed: ${wget_url}"
                else
                    log "  [wget] уже есть: $(basename "${wget_out}"), пропускаем"
                fi
                ;;

            git)
                _flush_chroot
                local git_url git_dir host_git_target
                # Поддержка https://, http://, ssh://, git:// и git@host:path (SCP-style)
                git_url=$(echo "${line}" | grep -oP '(https?|ssh|git)://[^ ]+' | head -1)
                if [ -z "${git_url}" ]; then
                    git_url=$(echo "${line}" | grep -oP 'git@[^ ]+' | head -1)
                fi
                # Целевая директория: последний аргумент если не флаг, иначе basename URL
                git_dir=$(echo "${line}" | awk '{print $NF}')
                [[ "${git_dir}" == -* || "${git_dir}" == "${git_url}" ]] && \
                    git_dir=$(basename "${git_url}" .git)
                # Хостовый путь: rootfs + cwd
                host_git_target="${rootfs}/${chroot_cwd#/}"
                host_git_target="${host_git_target%/}/${git_dir}"
                if [ ! -d "${host_git_target}/.git" ]; then
                    log "  [host] git clone → ${chroot_cwd%/}/${git_dir}"
                    local cmd_without_dir="${line% ${git_dir}}"
                    eval "${cmd_without_dir} ${host_git_target}" \
                        || die "git clone failed: ${git_url}"
                else
                    log "  [git] уже склонирован: ${git_dir}, пропускаем"
                fi
                ;;

            *)
                pending_lines+=("${line}")
                ;;
        esac

    done

    _flush_chroot
}
