# dnsonlien — фикс картинок в Roblox

[![Release](https://img.shields.io/github/v/release/mISka-cmd/RobloxPNGBack?label=release)](https://github.com/mISka-cmd/RobloxPNGBack/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/mISka-cmd/RobloxPNGBack/total?label=downloads)](https://github.com/mISka-cmd/RobloxPNGBack/releases/latest)
[![License](https://img.shields.io/badge/license-use%20freely-blue)](https://github.com/mISka-cmd/RobloxPNGBack)

### ⬇️ Скачать (Windows)

**[dnsonlien-windows.zip](https://github.com/mISka-cmd/RobloxPNGBack/releases/latest/download/dnsonlien-windows.zip)**  
→ распаковать → **`install.bat`** от имени администратора → перезапустить Roblox.

Все релизы: https://github.com/mISka-cmd/RobloxPNGBack/releases  

> **English:** This tool fixes broken Roblox images (avatars, thumbnails, marketplace) in Russia.
> The ISP spoils plain DNS answers for `*.rbxcdn.com`, so a tiny local service on `127.0.0.1:53`
> resolves **only those CDN names** over **DNS-over-HTTPS** (Cloudflare, fallback Google).
> Normal DNS for games, Discord, browsers stays on your usual servers — no extra ping.

**Проблема:** провайдер перехватывает и «портит» обычный DNS-ответ для доменов `*.rbxcdn.com`
(серверов, с которых Roblox грузит все картинки: аватарки, миниатюры игр, маркетплейс).
`tr.rbxcdn.com` не резолвится → картинки не грузятся. Один только **zapret** это не чинит:
у него другая задача (DPI), а здесь именно **подмена DNS**, не «резание» TCP/HTTPS.

**Решение:** этот инструмент ставит маленький локальный DNS-сервис на `127.0.0.1:53` и
через **NRPT** (Name Resolution Policy Table) Windows направляет на него **только** `*.rbxcdn.com`.
Остальной интернет идёт через ваши обычные DNS — **без лишнего пинга** и без поломки других игр.

Никаких правок в файл `hosts` и никаких скачиваний — всё компилируется локально.

## Совместимость с zapret (РФ)

**Можно и нужно использовать вместе.** Они не заменяют друг друга:

| | **zapret** | **dnsonlien** |
|--|------------|---------------|
| Проблема | DPI / блокировки сайтов и сервисов | Подмена DNS у `*.rbxcdn.com` (картинки Roblox) |
| Как | WinDivert (`winws`), фильтр пакетов | Локальный DoH + NRPT только для CDN |
| Порт 53 | Обычно не занимает | Слушает `127.0.0.1:53` только для rbxcdn |

**Как жить вместе:**

1. Zapret оставляй включённым как обычно (службу **не** выключай «ради dnsonlien»).
2. Ставь dnsonlien **v1.1.1+** в режиме **Nrpt** (это default у `install.bat`).
3. **Cloudflare WARP** лучше выключить — он чаще мешает, чем zapret.
4. Не ставь dnsonlien в `-Mode Full`, если zapret уже в системе: Full гоняет весь DNS через `127.0.0.1` и при падении службы убивает интернет.

Если DoH (Cloudflare/Google) режется DPI, dnsonlien всё равно может отдать картинки через **встроенный override** CloudFront IP.

## Структура проекта

```
dnsonlien/
│
├── install.bat              ← УСТАНОВКА (двойной клик, от админа)
├── uninstall.bat            ← УДАЛЕНИЕ / откат (двойной клик, от админа)
├── check.bat                ← ПРОВЕРКА статуса (двойной клик, от админа)
├── README.md                ← эта инструкция
│
├── src\                     ← исходный код
│   └── dnsonlien-dns.cs     ←   DNS-прокси (C#)
│
├── scripts\                 ← служебные скрипты
│   ├── install-fix.ps1
│   ├── uninstall-fix.ps1
│   ├── recover-dns.ps1      ←   failsafe «вернуть DNS», если инет умер
│   └── check.ps1
│
├── bin\                     ← готовый исполняемый файл
│   └── dnsonlien-dns.exe    ←   его запускает служба
│
├── logs\                    ← журналы
│   ├── dnsonlien.log        ←   журнал установки
│   ├── install-progress.txt ←   шаги установки (для отладки)
│   └── dnsonlien-dns.log    ←   журнал работы службы
│
└── backup\                  ← бэкап ваших DNS-настроек
    └── dns-backup.json
```

## Установка

1. Нажмите правой кнопкой на **`install.bat`** → **«Запуск от имени администратора»**
   (или просто двойной клик — спросит разрешение само).
2. Дождитесь сообщения `FIX APPLIED SUCCESSFULLY`.
3. Закройте и заново запустите Roblox — картинки должны появиться.

Служба ставится в **`C:\ProgramData\dnsonlien`** (не с Desktop), со **delayed auto-start** —
после перезагрузки интернет **не должен** отваливаться.

### Важно

- **zapret** — оставляй; с Nrpt-режимом обычно **не конфликтует** (см. раздел выше).
- Если включён **Cloudflare WARP** — лучше отключить: он чаще ломает DNS, чем zapret.
- Для других игр **ничего выключать не нужно**: системный DNS не перехватывается целиком (режим Nrpt).

### Нет интернета после перезагрузки?

Так бывало на **старых** версиях: весь DNS был `127.0.0.1`, а служба не поднялась.

1. Запустите **`uninstall.bat`** от администратора — DNS восстановится.  
2. Или:  
   `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\recover-dns.ps1 -Force`  
3. Поставьте **свежий** release (v1.1.1+) и снова `install.bat` (режим Nrpt).

## Что происходит при установке

- компилируется `bin\dnsonlien-dns.exe` из `src\dnsonlien-dns.cs`;
- ставится служба Windows `dnsonlien-dns` с автозапуском;
- добавляется **NRPT-правило**: только `*.rbxcdn.com` → `127.0.0.1`
  (ваши DNS на адаптере **не меняются**);
- прежние DNS-настройки сохраняются в `backup\dns-backup.json` (на случай legacy-режима);
- самопроверка: резолв `tr.rbxcdn.com` + загрузка тестовой картинки.

### Режим Full (не по умолчанию)

Если NRPT по какой-то причине не подходит, можно поставить legacy-режим
(весь DNS системы через прокси, но **не-Roblox** уходит быстрым UDP на ваш upstream):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-fix.ps1 -Mode Full
```

Обычным пользователям **Mode Full не нужен**.

## Проверка

Запустите **`check.bat`** — покажет:

- режим (NRPT / Full);
- статус службы и кто слушает порт 53;
- резолв `tr.rbxcdn.com` и задержку обычного домена;
- скачивается ли тестовая картинка;
- конфликт с WARP / VPN.

## Удаление (полный откат)

Запустите **`uninstall.bat`** — служба удалится, NRPT-правила снимутся,
DNS восстановится из бэкапа (если был Full) или останется как был (Nrpt).
Всё вернётся к исходному состоянию.

## Если снова перестало грузиться

1. Запустите `check.bat` и посмотрите, жив ли proxy и NRPT.
2. Отключите Cloudflare WARP, если он включён.
3. Запустите `install.bat` ещё раз — пересоберёт службу и обновит override-пул IP.

## Как это работает изнутри

```
Обычные домены (игры, Discord, сайты)
    ──DNS──▶  ваш DNS (8.8.8.8 / DHCP / …)     ← без задержки

*.rbxcdn.com
    ──NRPT──▶ 127.0.0.1:53 (dnsonlien-dns.exe)
                    │  HTTPS POST (application/dns-message)
                    ▼
          cloudflare-dns.com  (запасной: dns.google)
                    │
                    ▼  или встроенный override CloudFront IP
          честный ответ (IP картинок Roblox)
```

Прокси:

- для `*.rbxcdn.com` — DoH + кэш + запасной override IP;
- для всего остального (если кто-то всё же спросил у 127.0.0.1) — быстрый UDP на upstream,
  **не** через DoH.

## Совместимость

- Windows 10 / 11 (нужен .NET Framework 4.x — обычно уже стоит).
- Права администратора для install / uninstall / check.
- Может конфликтовать с программами, которые сами занимают порт 53 или перехватывают DNS
  (WARP, некоторые «ускорители», другой локальный DNS).
