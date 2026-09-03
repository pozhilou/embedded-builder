# embedded-builder

Инструмент сборки образов **Debian Bullseye** для embedded-плат на ARM.
Один общий набор скриптов собирает образы для разных платформ — конкретная плата,
ядро и набор сервисов задаются **профилем** из отдельного репозитория.

Результат — готовый `.img.gz` для записи на SD карту (Balena Etcher). При первой
загрузке система автоматически устанавливается на eMMC.

---

## Репозитории

| Репозиторий | Назначение |
|---|---|
| **embedded-builder** (этот) | Скрипты сборки, Dockerfile, инструмент `embedded-builder` |
| **embedded-builder-profiles** | Профили платформ (`env` + `overlay/`) |

---

## Структура

```
embedded-builder/
├── embedded-builder      # точка входа: embedded-builder <путь/к/профилю>
├── scripts/              # скрипты сборки (общие для всех платформ)
│   ├── build_uboot.sh
│   ├── build_kernel.sh
│   ├── build_rootfs.sh
│   ├── build_image.sh
│   ├── install-to-emmc.sh
│   ├── run_in_rootfs.sh
│   ├── gpio_init.sh
│   └── common.sh
├── docker/               # сборочное окружение
│   └── Dockerfile
└── examples/             # примеры профилей
    ├── rockchip/         # Orange Pi CM4 (RK3566, arm64, ядро 5.10)
    └── allwinner/        # NanoPi NEO / NEO Core (H3, armhf, ядро 4.14)
```

Профиль — это каталог с двумя вещами:

```
<профиль>/
├── env        # все параметры: плата, ядро, U-Boot, пакеты, сервисы...
└── overlay/   # файлы, накладываемые на целевую систему
```

При сборке рядом с `env` создаются рабочие каталоги (в `.gitignore` профилей):

```
<профиль>/
├── src/       # исходники ядра и U-Boot (клонируются или кладутся вручную)
└── out/       # rootfs, временные монтирования, готовые образы
```

---

## Быстрый старт

### 1. Собрать Docker-образ

```bash
docker build -t embedded-builder:1.0.0 docker/
```

### 2. Запустить контейнер

Монтируем сам инструмент в `/opt/embedded-builder` и каталог с профилем:

```bash
docker run --rm -it --privileged \
    -v /path/to/embedded-builder:/opt/embedded-builder \
    -v /path/to/profiles:/profiles \
    -v ~/.ssh:/root/.ssh:ro \
    embedded-builder:1.0.0 bash
```

### 3. Запустить сборку

```bash
embedded-builder /profiles/allwinner
embedded-builder /profiles/rockchip
```

---

## Флаги пропуска шагов

```bash
embedded-builder /profiles/rockchip --skip-uboot
embedded-builder /profiles/rockchip --skip-kernel
embedded-builder /profiles/rockchip --skip-rootfs
embedded-builder /profiles/rockchip --skip-image

# пересобрать только образ (ядро и rootfs уже готовы):
embedded-builder /profiles/rockchip --skip-uboot --skip-kernel --skip-rootfs
```

Запуск отдельного шага напрямую (для отладки) — с явным `BUILD_DIR`:

```bash
sudo BUILD_DIR="/profiles/rockchip" bash /opt/embedded-builder/scripts/build_kernel.sh
```

---

## Профили

| Профиль | Плата | SoC | Арх. | Ядро |
|---|---|---|---|---|
| `rockchip` | Orange Pi CM4 | Rockchip RK3566 | arm64 | 5.10 |
| `allwinner` | NanoPi NEO / NEO Core | Allwinner H3 | armhf | 4.14 |

### overlay/

Файлы из `overlay/` накладываются на rootfs по типу:

| Каталог | Куда | Действие |
|---|---|---|
| `overlay/bins/` | `/usr/local/bin/` | chmod +x |
| `overlay/libs/` | `/usr/local/lib/` | ldconfig |
| `overlay/network/` | `/etc/systemd/network/` | + systemd-networkd |
| `overlay/sources/` | `/etc/apt/sources.list.d/` | |
| `overlay/packages/` | `*.list` → apt install | |
| `overlay/services/` | `/etc/systemd/system/` | + systemctl enable |
| `overlay/configs/` | `CONFIGS_TARGET_DIR` (из env) | |
| `overlay/udev/` | `/etc/udev/rules.d/` | |
| `overlay/etc/` | `/etc/` | зеркалирование |
| `overlay/dts/` | компилируются в `.dtbo` | dtc |

---

## Конфигурация профиля

Все параметры — в файле `env`. Структура:

**Профиль платформы** (вверху файла) — специфика конкретной платы:
`BOARD_ARCH`, `BOARD_DTB`, `BOARD_UBOOT_SCHEME`, `BOARD_UBOOT_OFFSET`,
`BOARD_PARTITION_TABLE`, адреса загрузки, пути к исходникам, тулчейн,
`KERNEL_EXTRA_CONFIG_OPTIONAL`, RT-патч (`RT_PATCH_ENABLE` и сопутствующие).

**Общие параметры** (ниже) — одинаковы для всех платформ:
`BOOTARGS_*`, `KERNEL_EXTRA_CONFIG`, пользователи, Debian, пакеты, опциональные
компоненты (разделы, swap, overlayfs, загрузка бинарей с Nexus и т.д.).

---

## Прошивка и установка

1. Запишите `<профиль>/out/images/<IMAGE_NAME>-<kver>.img.gz` на SD карту через
   [Balena Etcher](https://www.balena.io/etcher/).
2. Вставьте SD карту в плату и включите питание.
3. Система автоматически установится на eMMC (лог: `/var/log/install-to-emmc.log`).
4. После установки извлеките SD карту и перезагрузите устройство.

---

## Сборка Docker-образа через CI

Репозиторий содержит `.gitlab-ci.yml`: при установке тега пайплайн собирает
образ из `docker/Dockerfile` и публикует его в registry, заданный переменной
`IMAGE_NAME`. Перед использованием подставьте свой registry в
`.gitlab-ci.yml` (или в `docker build -t ...`, если публикация не нужна).

---

## Железо

| | Orange Pi CM4 | NanoPi NEO / NEO Core |
|---|---|---|
| SoC | Rockchip RK3566 (arm64) | Allwinner H3 (armhf) |
| eMMC | /dev/mmcblk0 | /dev/mmcblk2 |
| SD карта | /dev/mmcblk1 | /dev/mmcblk1 |
| Консоль | ttyFIQ0, 1500000 | ttyS0, 115200 |
| Таблица разделов | GPT | MBR (msdos) |
