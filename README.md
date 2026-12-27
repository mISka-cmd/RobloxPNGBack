# dnsonlien — фикс картинок Roblox (DNS)

[![Release](https://img.shields.io/github/v/release/mISka-cmd/RobloxPNGBack?label=release)](https://github.com/mISka-cmd/RobloxPNGBack/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/mISka-cmd/RobloxPNGBack/total?label=downloads)](https://github.com/mISka-cmd/RobloxPNGBack/releases/latest)
[![License](https://img.shields.io/badge/license-use%20freely-blue)](https://github.com/mISka-cmd/RobloxPNGBack)

Локальный **DNS-over-HTTPS** прокси для Windows. Чинит **аватарки, миниатюры и маркетплейс** в Roblox, когда провайдер в РФ **подменяет DNS** для `*.rbxcdn.com`.

> **English:** Fixes broken Roblox CDN images when the ISP spoofs plain DNS for `*.rbxcdn.com`.  
> A tiny service on `127.0.0.1:53` answers **only those names** via DoH (Cloudflare / Google).  
> Default **NRPT** mode leaves your system DNS alone — no extra ping for games, Discord, Steam.  
> Works **with zapret** (DPI). Download the zip, run `install.bat` as Admin, restart Roblox.

---

## Скачать

**[dnsonlien-windows.zip](https://github.com/mISka-cmd/RobloxPNGBack/releases/latest/download/dnsonlien-windows.zip)**

1. Распаковать  
2. **`install.bat`** → «Запуск от имени администратора»  
3. Перезапустить Roblox  

Релизы: https://github.com/mISka-cmd/RobloxPNGBack/releases  

Репозиторий: https://github.com/mISka-cmd/RobloxPNGBack  

---

## Проблема и решение

| | |
|--|--|
| **Проблема** | Провайдер портит обычный DNS для `*.rbxcdn.com` (CDN картинок Roblox). `tr.rbxcdn.com` не резолвится → картинки не грузятся. |
| **Не помогает** | Один только **zapret** — он про **DPI**, а здесь **подмена DNS**. |
| **Решение** | Служба `dnsonlien-dns` на `127.0.0.1:53` + **NRPT**: в прокси идут **только** `*.rbxcdn.com`. Остальной DNS — как был (8.8.8.8 / DHCP / …). |

Файл `hosts` не трогается. Исходники в комплекте; при установке можно скомпилировать локально (`csc` из .NET Framework).

---

## Быстрый старт

| Действие | Файл | Результат |
|----------|------|-----------|
| Установить | `install.bat` (админ) | Служба + NRPT, картинки после рестарта Roblox |
| Проверить | `check.bat` (админ) | Режим, порт 53, zapret/WARP, тест PNG |
| Выключить | `uninstall.bat` (админ) | **Один раз** — полный откат |
| Аварийно вернуть DNS | `scripts\recover-dns.ps1 -Force` | Если «нет интернета» и DNS = 127.0.0.1 |

После install в `check.bat` должно быть примерно:

- Mode: **Nrpt**  
- Ethernet DNS: **не** `127.0.0.1` (например `8.8.8.8`)  
- Service: **Running**  
- `tr.rbxcdn.com` → OK  

---

## Установка (подробно)

1. Правой кнопкой **`install.bat`** → **Запуск от имени администратора** (или двойной клик — UAC сам).  
2. Дождаться `FIX APPLIED SUCCESSFULLY` (или warnings + смотреть `check.bat`).  
3. Полностью закрыть и снова открыть Roblox.  

### Что ставится

| Компонент | Куда / как |
|-----------|------------|
| Бинарник и скрипты | `C:\ProgramData\dnsonlien\` (стабильный путь, не Desktop) |
| Служба Windows | `dnsonlien-dns`, **delayed auto-start**, depend `Tcpip`/`Afd` |
| DNS системы | **Не меняется** (режим Nrpt) |
| NRPT | `.rbxcdn.com` → `127.0.0.1` |
| Бэкап DNS | `C:\ProgramData\dnsonlien\backup\dns-backup.json` |
| Failsafe | задачи `dnsonlien-dns-failsafe` (+ poll) + `recover-dns.ps1` |

### Важно

- **zapret** оставляй включённым — обычно **совместим** (см. ниже).  
- **Cloudflare WARP** лучше выключить — часто ломает DNS.  
- Другие игры / Discord **не нужно** выключать dnsonlien: при Nrpt он не «жрёт» их DNS.  
- Бери релиз **v1.1.5+** (или latest).  

### Режим Full (не рекомендуется)

Весь DNS адаптера = `127.0.0.1`. Если служба не поднялась после ребута — **нет интернета**.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-fix.ps1 -Mode Full
```

Обычным пользователям **не нужен**. С zapret тем более используй только **Nrpt**.

---

## Удаление (один раз)

1. **`uninstall.bat`** от администратора.  
2. Дождаться: **`ROLLBACK COMPLETE (one-shot OK)`**.  

Раньше иногда приходилось жать uninstall **дважды** (служба с auto-restart не успевала умереть). С **v1.1.5** uninstall:

1. Снимает failsafe-задачи  
2. Отключает restart службы (`sc failure`)  
3. Стоп + kill + **ждёт** удаления из SCM  
4. NRPT + DNS из бэкапа + сброс `127.0.0.1`  
5. Удаляет `C:\ProgramData\dnsonlien`  

**Второй раз запускать не нужно**, если в конце `one-shot OK`.

---

## Совместимость с zapret (РФ)

**Можно и нужно вместе** — разные задачи:

| | **zapret** | **dnsonlien** |
|--|------------|---------------|
| Задача | DPI / блокировки | Подмена DNS `*.rbxcdn.com` |
| Как | `winws` / WinDivert | DoH + NRPT |
| Порт 53 | Обычно нет | Loopback, только rbxcdn |

1. Zapret — как обычно, **не выключай** «ради dnsonlien».  
2. dnsonlien — **Nrpt** (default).  
3. WARP — выключить.  
4. Не используй `-Mode Full` вместе с zapret.  

Если DPI режет DoH, сработает **override** CloudFront IP — картинки всё равно могут грузиться.

---

## Проверка (`check.bat`)

Показывает:

- Mode (Nrpt / Full / not configured)  
- Служба, путь (ProgramData), delayed-auto  
- Кто слушает порт 53  
- **zapret / winws** (OK, не ошибка)  
- WARP / VPN  
- Resolve `tr.rbxcdn.com` и обычного домена + latency  
- Тест скачивания PNG  

Отчёт: `logs\check.txt` (рядом со скриптом / в package logs).

**Критично:** если DNS = `127.0.0.1`, а порт 53 мёртв — красный баннер. Сразу `uninstall.bat` или `recover-dns.ps1 -Force`.

---

## Нет интернета / частые сбои

| Симптом | Что делать |
|---------|------------|
| Нет инета после ребута (старые версии, Full) | `uninstall.bat` **один раз** или `recover-dns.ps1 -Force`, потом latest + Nrpt |
| `ERROR: Не удается найти указанный файл` при install | Баг schtasks в PS 5.1 — обновление **v1.1.4+** |
| ParserError / «нет `}`» в install-fix.ps1 | Unicode в скриптах — **v1.1.3+** (ASCII + UTF-8 BOM) |
| Uninstall приходилось 2 раза | **v1.1.5+** one-shot |
| Картинки снова пропали | `check.bat` → WARP off → `install.bat` ещё раз |
| Конфликт порта 53 | Другая программа слушает 53 — отключить её |

Аварийное восстановление DNS (админ PowerShell):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\recover-dns.ps1 -Force
```

Или из ProgramData после install:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\dnsonlien\scripts\recover-dns.ps1 -Force
```

---

## Как это работает

```
Обычные домены (игры, Discord, сайты)
    --DNS-->  ваш DNS (8.8.8.8 / DHCP / ...)     без лишней задержки

*.rbxcdn.com
    --NRPT--> 127.0.0.1:53  (служба dnsonlien-dns)
                  |
                  |  HTTPS DoH (cloudflare-dns.com / dns.google)
                  |  или встроенный override CloudFront
                  v
              IP серверов картинок Roblox
```

Прокси внутри:

- `*.rbxcdn.com` → DoH (быстрые таймауты) → при fail **override** + кэш  
- любой другой запрос на 127.0.0.1 → **UDP forward** на upstream (не DoH)  

---

## Структура репозитория

```
dnsonlien/
├── install.bat              # установка (админ)
├── uninstall.bat            # удаление за один запуск (админ)
├── check.bat                # диагностика (админ)
├── README.md
├── src/
│   └── dnsonlien-dns.cs     # DNS-прокси (C#, .NET Framework 4)
├── scripts/
│   ├── install-fix.ps1      # Nrpt default, ProgramData, failsafe
│   ├── uninstall-fix.ps1    # one-shot rollback
│   ├── recover-dns.ps1      # failsafe DNS
│   └── check.ps1
├── bin/                     # локальная сборка exe (gitignore)
├── logs/                    # локальные логи (gitignore)
├── backup/                  # локальный dns-backup (gitignore)
└── dist/                    # zip для релиза (gitignore)
```

### Runtime после install

```
C:\ProgramData\dnsonlien\
├── dnsonlien-dns.exe
├── scripts\                 # install/uninstall/check/recover
├── src\
├── backup\dns-backup.json
└── logs\                    # dnsonlien.log, dnsonlien-dns.log, ...
```

---

## Требования

- Windows 10 / 11  
- .NET Framework 4.x (обычно уже есть; нужен `csc` для компиляции из исходников)  
- Права администратора для install / uninstall / check  
- Для zip-пакета: можно использовать prebuilt `dnsonlien-dns.exe`, если исходников нет  

---

## Changelog (кратко)

| Версия | Что |
|--------|-----|
| **1.1.5** | Uninstall за **один** раз (disable failure restart, wait SCM) |
| **1.1.4** | Fix install «не удается найти файл» (schtasks + ErrorAction Stop) |
| **1.1.3** | Fix ParserError на RU Windows (UTF-8 BOM, без em-dash) |
| **1.1.2** | Документация и детект **zapret** |
| **1.1.1** | ProgramData, delayed-auto, recover-dns, reboot-safe Nrpt |
| **1.1.0** | Nrpt default, split-path DoH / UDP, release zip |

Актуальный latest: https://github.com/mISka-cmd/RobloxPNGBack/releases/latest  

---

## FAQ

**Жрёт ли пинг в других играх?**  
Нет, в режиме Nrpt (по умолчанию). Игровой трафик не проксируется; DNS остальных имён идёт на ваши серверы.

**Нужно ли выключать для другой игры?**  
Нет (Nrpt). Старые советы «выключи для другой игры» относились к Full / DNS=127.0.0.1.

**Нужно ли выключать zapret?**  
Нет.

**Сколько раз жать uninstall?**  
Один раз (v1.1.5+).

**Где логи?**  
`C:\ProgramData\dnsonlien\logs\` и при установке из папки — `logs\` рядом с проектом.


Проэкт заморожен был найден иной способ через hosts
52.85.47.5 tr.rbxcdn.com

