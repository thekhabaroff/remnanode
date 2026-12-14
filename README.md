# Remnanode с Caddy

Remnanode устанавливает и обслуживает ноду Remnawave. Сайт-заглушка раздаётся через Caddy, который сам выпускает и продлевает сертификат Let's Encrypt по TLS-ALPN-01. Панель Remnawave устанавливается отдельно.

Проект запускает два контейнера: `caddy` и `remnanode`. Публичный TCP-порт `443` остаётся у Xray и его REALITY inbound.

## Как работает схема

При принятом REALITY handshake Xray обрабатывает подключение сам. Остальной TLS-handshake Xray передаёт на `target` из REALITY с заголовком PROXY protocol, если указано `xver: 1`. Caddy принимает его через общий Unix-сокет, раздаёт сайт-заглушку и отвечает на TLS-ALPN-01 challenge.

```text
Интернет :443
    └── Xray REALITY
          ├── REALITY ──> Xray
          └── другой TLS + PROXY header ──> /dev/shm/nginx.sock
                                             └── Caddy
                                                  ├── сайт из /var/www/html
                                                  └── ACME TLS-ALPN-01
```

Установщик не меняет inbound. Существующий inbound должен слушать `0.0.0.0:443` и иметь `target: /dev/shm/nginx.sock`, `xver: 1`. Остальные параметры REALITY сохраняются. Имя сокета оставлено таким же, чтобы не менять существующую конфигурацию.

Первая выдача сертификата проходит до старта Remnanode: Caddy временно принимает TLS-ALPN challenge на TCP/443, пока Xray ещё не запущен. При продлении Xray снова передаёт неподходящий для REALITY handshake в тот же сокет Caddy. Стартовый скрипт явно задаёт `bind_host: 0.0.0.0` для ACME listener: иначе Caddyfile-адаптер использует адрес Unix-сокета как TCP host для challenge.

## Требования

- Отдельная доступная панель Remnawave и созданная в ней нода.
- Debian 11/12 или Ubuntu 22.04/24.04; установщик запускается от root.
- Домен ноды с A- и/или AAAA-записями, направленными прямо на сервер ноды. Все опубликованные адреса должны вести на эту ноду.
- Входящий TCP/443 разрешён у хостера и в firewall. Для TLS-ALPN-01 отключите DNS-прокси/CDN.
- Панель должна иметь доступ к TCP/2222. Установщик добавит UFW-правило для IPv4 панели.
- Docker Engine и Compose plugin. Если их нет, установщик поставит Docker.

TLS-ALPN-01 не использует порт 80 и не выдаёт wildcard-сертификаты. Подробнее: [автоматический HTTPS в Caddy](https://caddyserver.com/docs/automatic-https) и [RFC 8737](https://www.rfc-editor.org/rfc/rfc8737.html).

При первой установке или если Docker не работает установщик меняет системные настройки: устанавливает пакеты, при необходимости запускает официальный установщик Docker, настраивает registry mirrors и перезапускает Docker, включает UFW, добавляет SSH/443 и доступ панели к 2222, включает BBR и unattended-upgrades. Перезапуск Docker может прервать другие контейнеры, а включение UFW — закрыть неразрешённые входящие порты.

## Установка

Архив временно распакуется в отдельный каталог. После завершения управляющие файлы Remnanode останутся в `/usr/local/remnanode/`.

```bash
set -euo pipefail
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
curl -fsSL https://github.com/thekhabaroff/remnanode/archive/refs/heads/master.tar.gz \
  | tar -xz --strip-components=1 -C "$tmpdir"
if [ "$(id -u)" -eq 0 ]; then
  bash "$tmpdir/start.sh"
else
  sudo bash "$tmpdir/start.sh"
fi
```

Выберите язык, затем пункт **Установить ноду**. Установщик попросит домен ноды, IP панели и `SECRET_KEY` из карточки ноды. При вводе ключ отображается в терминале; в Compose-файл он сохраняется с правами `600`.

Перед запуском установщик покажет пути для сертификатов. Укажите их в настройках Hysteria2 в панели или отключите Hysteria2 inbound. После подтверждения Caddy запускается первым и получает сертификат; Remnanode стартует только после появления обоих файлов.

```json
"certificates": [
  {
    "keyFile": "/var/lib/remnawave/configs/xray/ssl/<домен-ноды>.key",
    "ocspStapling": 3600,
    "certificateFile": "/var/lib/remnawave/configs/xray/ssl/<домен-ноды>.crt"
  }
]
```

Для `finland.cryptonetworks.me` замените `<домен-ноды>` на `finland.cryptonetworks.me`. Путь находится внутри контейнера Remnanode; Compose монтирует сертификат и ключ Caddy туда только для чтения. `ocspStapling` менять не нужно: Xray проверяет файлы и подхватывает новую пару автоматически. При значении `3600` это происходит в течение часа после обновления; перезапускать Xray не требуется.

После установки запускайте меню командой `rn` от root (или `sudo rn`). Если нода установлена, меню предлагает управление: статус, перезапуск, логи, управление Xray и сайтом-заглушкой, удаление ноды. Удаление полностью убирает `/opt/remnanode`, включая `SECRET_KEY`, ACME state и сертификаты; `/var/www/html`, `/var/log/remnanode`, firewall-правила и запись ноды в панели остаются.

## Файлы на сервере

```text
/opt/remnanode/
├── compose.yaml       # Caddy и Remnanode; здесь хранится SECRET_KEY
├── Caddyfile          # Caddy и TLS-ALPN-01
└── caddy/
    ├── entrypoint.sh  # адаптация Caddyfile с TCP bind для ACME listener
    └── data/          # постоянное хранилище Caddy: ACME account и сертификаты
```

Текущая пара сертификат/ключ находится в каталоге Caddy, соответствующем домену и ACME issuer. В контейнер Remnanode монтируется только каталог конкретного домена, не весь ACME state. Пара доступна внутри Remnanode как `<домен>.crt` и `<домен>.key`; Caddy обновляет её на месте при продлении.

Исходные файлы установки находятся вместе в `src/caddy/`: установщик, Caddyfile, Compose и entrypoint Caddy. Установщик подставляет домен и `SECRET_KEY` в серверную копию.

## Проверка состояния

У обоих контейнеров есть healthcheck. Caddy проверяет конфигурацию, Unix-сокет и файлы сертификата. Remnanode проверяет API-порт `2222` и запущенный процесс Xray. Статус `unhealthy` сам по себе не перезапускает контейнер.

```bash
cd /opt/remnanode
docker compose ps
docker compose logs -f caddy
docker compose logs -f remnanode
```

Если сертификат не выпускается, проверьте DNS A/AAAA, отключение прокси/CDN и доступность TCP/443. Установка оставляет Caddy запущенным, чтобы он продолжал повторять ACME-запросы; его логи доступны командой выше.

Для обновления меню `rn` повторно запустите установщик из новой версии архива. Проверка обновлений только сообщает о новой версии и не устанавливает её автоматически.

## Шаблоны и область проекта

Во время установки скрипт выбирает случайный сайт из [thekhabaroff/templates](https://github.com/thekhabaroff/templates), ветка `master`, и скачивает только его в `/var/www/html`. В меню управления можно выбрать другой шаблон или скопировать сайт по URL.

Remnanode — самостоятельный node-only проект. Он устанавливает ноду, Caddy, сайты-заглушки и инструменты управления Xray core. Применимые лицензионные уведомления исходных шаблонов перечислены в [LICENSE](LICENSE).

На тестовой ноде проверены первичная выдача Let’s Encrypt, монтирование пары `.crt`/`.key` в Remnanode, состояние `healthy` обоих контейнеров и ответ сайта-заглушки HTTP 200 через Xray. Автоматическое продление через REALITY fallback пока не проверено отдельным ACME challenge.
