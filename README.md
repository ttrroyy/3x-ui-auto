# 3x-ui-auto

Устанавливает [3x-ui](https://github.com/MHSanaei/3x-ui) с nginx, Let’s Encrypt и сайтом-заглушкой. VLESS REALITY и XHTTP используют один домен и TCP 443. Hysteria 2, AdGuard Home, блокировка подсетей и фильтр BitTorrent включаются отдельно.

## Установка панели

Нужны Debian 12/13 или Ubuntu 24.04/26.04, доступ root и домен с A-записью на IPv4 сервера панели. Для выпуска сертификата нужен доступ извне к TCP 80.

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -install y
```

Введите домен и выберите компоненты. Перед установкой проверьте список: **1** продолжает установку, **2** возвращает к выбору. В конце скрипт покажет адрес панели и данные для входа. Повторная установка после подтверждения удаляет прежнюю панель и клиентов. Сертификат того же домена используется повторно.

**Установить конкретную версию** — замените `v3.11.0` на нужную:

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -install y -version v3.11.0
```

**Порты.** UFW разрешает SSH, TCP 80/443 и UDP-порт Hysteria 2, если она включена. Enter выбирает для Hysteria 2 свободный UDP-порт. При миграции UFW заменяет старую таблицу `xa_host`. После удаления панели UFW сохраняет доступ по SSH.

## Прокиды и приёмы

**На входном VPS — настроить прокид TCP/UDP, HTTPS-подписку или обратный SSH-туннель:**

```bash
curl -fsSLo relay.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/relay.sh &&
  bash relay.sh edge
```

**На принимающем VPS — настроить локальный приём или пересылку дальше:**

```bash
curl -fsSLo relay.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/relay.sh &&
  bash relay.sh receive
```

- **TCP.** Для `relay.sh receive` выберите передачу IP клиента через PROXY protocol. Приём разрешён с IPv4 предыдущего VPS. На последнем узле выберите `1) Общий вход на этом VPS` для REALITY и XHTTP.
- **Общий TCP 443.** nginx обслуживает панель и направляет прокиды в HAProxy по SNI. У каждого маршрута свой SNI, отличный от домена панели. TLS проходит до конечного VPS. Установщик панели переносит уже настроенные маршруты `relay.sh` на 443 за nginx.
- **UDP (Hysteria 2).** Выберите отдельный порт приёма и укажите порт инбаунда Hysteria 2. Клиент указывает адрес и порт входного VPS. На панели виден IP прокидчика. При смене порта инбаунда добавьте приём заново.
- **Обратный SSH.** На принимающем VPS получите открытый ключ командой `bash relay.sh ssh-key`, затем добавьте SSH-прокид на входном VPS и завершите настройку на принимающем. Принимающий VPS сам подключается к входному, по умолчанию на `22`. Туннель переподключается автоматически.
- **Цепочки.** На промежуточном VPS выберите `2) Переслать на следующий VPS или во внутренний SSH-туннель`. Для SSH → TCP укажите TCP-приёмник. Для TCP → SSH создайте SSH-туннель с публичным портом `0` и направьте TCP-приём на его адрес `127.0.0.1` и внутренний порт. Панель нужна на конечном узле.

В **Host** конечного инбаунда укажите адрес и порт входного VPS. Сохраните исходные SNI и параметры TLS и транспорта. Просмотр прокидов, приёмов и туннелей — `bash relay.sh status`.

Адреса предыдущих VPS сохраняются в `/etc/3x-ui-auto/relay-peers.cidr` для исключений Fail2ban и блокировки подсетей. Чтобы применить исключения к ранее установленной блокировке, запустите `-sguard y`.

### TCP между VPS по IPv6

Клиент может подключаться к A по IPv4. Для участка A → B обоим VPS нужен публичный IPv6. Если нужен только выход в интернет по IPv6 с B, участок A → B можно оставить на IPv4.

1. На A запустите `bash relay.sh edge` → **3**. Укажите IPv6 или домен B с записью AAAA и порт, например `18443`. Запишите исходящий IPv6 A. До создания приёма порт может быть недоступен.
2. На B запустите `bash relay.sh receive` → **1 → 4**. Введите `18443`, исходящий IPv6 A без маски и **1** для локальной панели или **2** для следующего узла. Скопируйте адрес приёма. Если есть облачный firewall, разрешите TCP `18443` только с IPv6 A с маской `/128`.
3. На A выберите **1 → 4** в `bash relay.sh edge`. Введите `443`, SNI конечного сервера, **1** для передачи IP клиента, IPv6 B без скобок или домен B и `18443`. Скрипт проверит TCP и сохранит доступный IPv6. При смене AAAA пересоздайте маршрут.
4. Для повторной проверки выберите **3** на A. Проверка показывает доступность порта. Для проверки TLS подключитесь клиентом к A с SNI конечного сервера.

При добавлении IPv6-маршрута HAProxy слушает публичный порт по IPv4 и IPv6 для всех SNI этого порта. На общем 443 оба адреса обслуживает nginx. UDP и сам обратный SSH-туннель используют IPv4.

В цепочке выбирайте протокол каждого участка отдельно. Например, для EDGE → RU → SE по IPv4 → IPv6 на SE создайте приём **1 → 4** от IPv6 RU. На RU создайте приём **1 → 1** от IPv4 EDGE, выберите назначение **2** и укажите IPv6 SE и порт приёма. На EDGE добавьте TCP-прокид на RU с SNI SE. Для участка после SSH тоже можно указать IPv6 следующего VPS. Для направления IPv6 → SSH укажите `127.0.0.1` и порт уже созданного туннеля.

### Смешанная цепочка

Настраивайте от выхода к клиенту. Пример для A → B по IPv6, B → C через обратный SSH и C → D по IPv4.

1. На D в `relay.sh receive` выберите **1 → 1**, порт `2443`, IPv4 узла C и назначение **1**.
2. На C получите ключ командой `bash relay.sh ssh-key`. На B в `relay.sh edge` выберите **1 → 3**, публичный порт `0`, внутренний порт `20443`, IPv4 и открытый ключ C. Скопируйте ключ SSH-сервера B.
3. На C в `relay.sh receive` выберите **1 → 3**, адрес B, порт туннеля `20443`, SSH-порт `22`, назначение **2**, IPv4 узла D, порт `2443` и ключ SSH-сервера B.
4. На B в `relay.sh receive` выберите **1 → 4**, порт `18443`, IPv6 узла A, назначение **2**, адрес `127.0.0.1` и порт `20443`.
5. На A в `relay.sh edge` выберите **1 → 4**, порт `443`, SNI узла D, режим **1**, IPv6 узла B и порт `18443`.

Один VPS может принимать SSH-подключение от следующего узла на 22 и одновременно подключаться к предыдущему на его 22. Для SSH → SSH направьте приём от предыдущего узла на `127.0.0.1` и внутренний порт туннеля к следующему. На одном VPS назначайте разные порты для TCP-приёма и внутреннего SSH-туннеля, например `18443` и `20443`. UDP и HTTPS-подписка настраиваются отдельно.

### HTTPS-подписка

На входном VPS со свободными TCP 80 и 443 направьте DNS-запись `edge.example.net` на этот VPS. В `bash relay.sh edge` выберите **1 → 1**, введите `443`, `edge.example.net`, **3**, `sub.example.net` и `443`. Скрипт получает сертификат через HTTP-01. Запрос к `https://edge.example.net/sub12345` уйдёт на `https://sub.example.net/sub12345` с тем же путём и параметрами. Проксируются все пути GET и HEAD. На общем 443 с nginx панели этот режим недоступен.

## Управление панелью

Выполняйте команды от root.

**Включить AdGuard Home с DoH по `/dns-query`:**

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -adguard y
```

**Удалить AdGuard Home:**

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -adguard-uninstall y
```

**Создать резервную копию** в `/var/backups/x-ui`:

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -backup y
```

**Показать резервные копии:**

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -backup list
```

**Восстановить резервную копию** — укажите путь к архиву:

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -backup restore /путь/к/архиву.tar.gz
```

**Удалить панель, её компоненты и выданный установщиком сертификат:**

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -uninstall y
```

Прокиды, приёмы и SSH-туннели сохраняются. После удаления панели HAProxy принимает прокиды на 443, а nginx продолжает обслуживать промежуточные TCP-приёмы. При переключении возможен короткий перерыв. Маршруты к локальному Xray заработают после повторной установки панели и настройки клиентов. Для Hysteria 2 выберите прежний UDP-порт. Прокиды и приёмы удаляются отдельно в `relay.sh`.

## Фильтрация трафика

**Подсети сканеров.** Блокируются новые входящие подключения из списков IPv4 и IPv6. SSH и адреса из `/etc/3x-ui-auto/guard-allow.cidr` исключены. Списки обновляются примерно раз в шесть часов. Переустановка сохраняет источники и исключения.

**Включить или переустановить блокировку подсетей:**

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -sguard y
```

**Проверить статус блокировки подсетей:**

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -sguard status
```

**Удалить блокировку подсетей:**

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -sguard uninstall
```

**BitTorrent.** Локальный [детектор VIBEHOST с nDPI](assets/vh-dpid) проверяет первые пакеты соединения, nftables блокирует подтверждённый поток. Шифрование может скрыть протокол. Правила маршрутизации, заданные в Xray, управляются через 3x-ui.

**Включить или переустановить фильтр BitTorrent:**

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -btguard y
```

**Проверить статус фильтра BitTorrent:**

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -btguard status
```

**Удалить фильтр BitTorrent:**

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -btguard uninstall
```

**Источники:**

- shadow-netlab — [госсети](https://raw.githubusercontent.com/shadow-netlab/traffic-guard-lists/refs/heads/main/public/government_networks.list), [сканеры](https://raw.githubusercontent.com/shadow-netlab/traffic-guard-lists/refs/heads/main/public/antiscanner.list), [SKIPA](https://raw.githubusercontent.com/shadow-netlab/traffic-guard-lists/refs/heads/main/public/skipa.list)
- C24Be — [blacklist.txt](https://raw.githubusercontent.com/C24Be/AS_Network_List/main/blacklists/blacklist.txt)
- CyberOK Skipa — [skipa_cidr.txt](https://raw.githubusercontent.com/tread-lightly/CyberOK_Skipa_ips/main/lists/skipa_cidr.txt)
- greatlists — [gn.lst](https://cdn.jsdelivr.net/gh/notacircle/greatlists@main/gn.lst), [sn.lst](https://cdn.jsdelivr.net/gh/notacircle/greatlists@main/sn.lst)

`/etc/3x-ui-auto/guard-sources.list` заменяет стандартные источники, по одному HTTPS URL на строку.

**Применить изменения после правки исключений:**

```bash
systemctl restart 3x-ui-guard.service
```
