# 3x-ui-auto

Устанавливает [3x-ui](https://github.com/MHSanaei/3x-ui) с nginx, Let’s Encrypt и сайтом-заглушкой. VLESS REALITY и XHTTP используют один домен и TCP 443. Hysteria 2, AdGuard Home, блокировка подсетей и фильтр BitTorrent включаются отдельно.

## Установка панели

Нужны Debian 12/13 или Ubuntu 24.04/26.04, доступ root и домен с A-записью на IPv4 сервера панели. Для выпуска сертификата нужен доступ извне к TCP 80.

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -install y
```

Введите домен и выберите нужные компоненты. В конце скрипт покажет адрес панели и данные для входа. Повторная установка после подтверждения удаляет прежнюю панель и клиентов. Сертификат того же домена используется повторно.

**Установить конкретную версию** — замените `v3.11.0` на нужную:

```bash
curl -fsSLo 3x-ui-auto.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/3x-ui-auto.sh &&
  bash 3x-ui-auto.sh -install y -version v3.11.0
```

**Порты.** UFW закрывает входящие порты по умолчанию. Установщик разрешает SSH, TCP 80/443 и UDP-порт Hysteria 2, если она включена. Enter в поле Hysteria 2 выбирает свободный случайный UDP-порт. Fail2ban (ограничение IP), блокировка подсетей и BitTorrent работают через nftables. При миграции старая таблица портов `xa_host` заменяется правилами UFW; остальные таблицы сохраняются. После удаления панели UFW остаётся включённым с доступом по SSH.

## Прокиды и приёмы

**На публичном VPS — настроить прокиды TCP/UDP и HTTPS-подписку:**

```bash
curl -fsSLo relay.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/relay.sh &&
  bash relay.sh edge
```

**На VPS с панелью — настроить приём TCP/UDP с IPv4 прокидчика:**

```bash
curl -fsSLo relay.sh \
  https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/relay.sh &&
  bash relay.sh receive
```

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
