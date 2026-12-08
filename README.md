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
