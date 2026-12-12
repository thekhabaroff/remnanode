# Remnanode с NGINX ACME TLS-ALPN-01

Самостоятельный проект для установки и сопровождения Remnanode с NGINX ACME. Исходный код публикуется в [thekhabaroff/remnanode](https://github.com/thekhabaroff/remnanode), ветка `master`.

Проект запускает три контейнера: `nginx`, `acme` и `remnanode`. Панель Remnawave здесь не устанавливается. NGINX использует официальный `nginx:latest`, а отдельный `acme` экспортирует выпущенные сертификаты для Xray.

## Архитектура

Существующий inbound Xray VLESS REALITY остаётся на публичном TCP-порту `443`. NGINX не занимает этот порт: он принимает TLS на общем Unix-сокете `/dev/shm/nginx.sock` и ожидает заголовок PROXY protocol.

Если TLS-handshake не принят как REALITY-соединение, Xray пересылает его на `target` из настроек REALITY. При `xver: 1` перед handshake отправляется заголовок PROXY. NGINX может показать сайт-заглушку или ответить на ACME challenge с ALPN `acme-tls/1`. Оба контейнера подключают один и тот же `/dev/shm`.

Установщик **не создаёт и не изменяет inbound Xray**. Существующий inbound остаётся на `0.0.0.0:443`; в его настройках REALITY уже должны быть заданы `target: /dev/shm/nginx.sock` и `xver: 1`. Остальные поля inbound, включая порт, ключи, short ID и serverNames, остаются такими, как настроены в панели.

```text
Интернет :443
    └── Xray REALITY
          ├── принято как REALITY ──> Xray
          └── другой TLS ── PROXY header + handshake ──> /dev/shm/nginx.sock
                                                          └── NGINX
                                                                ├── сайт-заглушка
                                                                └── ACME TLS-ALPN-01
```

## Требования

- Отдельная доступная панель Remnawave и созданная в ней нода.
- Debian 11/12 или Ubuntu 22.04/24.04 на сервере ноды; установщик запускается от root.
- Домен ноды с публичной A- и/или AAAA-записью, направленной прямо на этот сервер. Все опубликованные IP-адреса должны вести на ноду.
- Входящий публичный TCP `443` должен быть разрешён у хостера и в firewall сервера. Это порт Xray и одновременно порт проверки TLS-ALPN.
- Панель должна иметь доступ к TCP `2222`. Установщик добавляет правило UFW для IPv4 панели.
- Docker Engine и Compose plugin. При необходимости установщик ставит Docker.

При первой установке или если Docker не работает, установщик меняет системные настройки: устанавливает пакеты, при необходимости запускает официальный установщик Docker, настраивает registry mirrors и перезапускает Docker, включает UFW, добавляет SSH/443 и доступ панели к 2222, включает BBR и unattended-upgrades. Перезапуск Docker может прервать другие контейнеры, а включение UFW — закрыть неразрешённые входящие порты. Перед запуском на сервере с другими сервисами проверьте эти изменения.

Отключите DNS-прокси/CDN для домена ноды, например включите режим DNS only. TLS-ALPN handshake должен доходить до этого сервера. TCP-порт `80` для выбранного ACME challenge не используется.

TLS-ALPN-01 выпускает сертификат для конкретного имени и не поддерживает wildcard-сертификаты. Описание ACME-модуля доступно в [документации NGINX](https://nginx.org/en/docs/http/ngx_http_acme_module.html), формат проверки задан в [RFC 8737](https://www.rfc-editor.org/rfc/rfc8737.html).

## Установка

Архив временно распакуется в отдельный каталог. После завершения установщика каталог удалится, а управляющие файлы Remnanode останутся в `/usr/local/remnanode/`.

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

Выберите язык, пункт **Установить ноду**, затем введите:

1. Домен ноды из её карточки в панели.
2. Публичный IPv4-адрес панели.
3. `SECRET_KEY` ноды из карточки панели. Вставьте значение целиком и нажмите Enter два раза; затем установщик попросит его подтвердить.

После установки запускайте меню командой `rn` от root (или `sudo rn`). Если нода ещё не установлена, главное меню предлагает установить её; если в `/opt/remnanode` найден Compose-проект ноды, пункт меняется на управление. В подменю управления можно посмотреть статус, перезапустить сервисы, открыть логи, управлять Xray и сайтом-заглушкой или удалить ноду.

Удаление требует подтверждения, останавливает Compose-проект и удаляет `/opt/remnanode` целиком, включая `SECRET_KEY`, ACME state и сертификаты. Запись ноды в панели, `/var/www/html`, `/var/log/remnanode` и firewall-правила остаются.

`SECRET_KEY` хранится прямо в `/opt/remnanode/compose.yaml`; файл закрыт правами `600`. Конфигурация и состояние трёх контейнеров разложены так:

```text
/opt/remnanode/
├── compose.yaml
├── nginx/
│   ├── nginx.conf
│   └── ssl/          # ACME account/state и сертификаты NGINX
├── acme/
│   └── export.js     # копирует выпущенную пару сертификат/ключ для Xray
└── xray/
    ├── fullchain.pem
    └── privkey.key
```

Исходные файлы Compose, NGINX и ACME-экспортёра находятся в `src/runtime/`. Это обычные конфиги без секретов: установщик копирует их в `/opt/remnanode` и подставляет домен и `SECRET_KEY` только в серверные копии.

Запускаются три контейнера: `nginx`, `acme` и `remnanode`. `nginx` получает ACME state на запись; `acme` читает его без записи и от пользователя UID 101 перезаписывает файлы в `xray/`; `remnanode` получает файлы Xray только для чтения. Для этого используется отдельный контейнер `acme`, но отдельный `.env`, Dockerfile и стартовый supervisor не нужны. Compose передаёт домен в `acme`, а сгенерированный конфиг NGINX содержит тот же домен.

Сначала устанавливайте ноду без Hysteria2-инбаунда, который ссылается на эти файлы: Xray должен запуститься, чтобы REALITY передал TLS-ALPN запрос в NGINX. После выпуска сертификата включите Hysteria2; Xray перечитывает файлы с интервалом `ocspStapling` из конфига инбаунда.

Во время установки скрипт получает список файлов из [thekhabaroff/templates](https://github.com/thekhabaroff/templates), ветка `master`, выбирает случайный каталог с `index.html` и скачивает только файлы этого шаблона в `/var/www/html`. Остальные шаблоны не клонируются и не скачиваются. В меню управления нодой можно загрузить другой случайный шаблон или скопировать страницу с указанного сайта.

## Обновление установщика

Пункт меню `Проверить обновления` сравнивает версию установленного скрипта с `SCRIPT_VERSION` в ветке `master` этого репозитория. При выпуске изменений увеличивайте `SCRIPT_VERSION` в `start.sh`. Проверка не устанавливает обновление автоматически. Если новая версия доступна, обновите меню `rn` и его модули, повторно запустив установщик из временно распакованного архива:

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

## Образ NGINX и сертификаты

Контейнер `nginx` использует официальный `nginx:latest`. Контейнер `acme` запускает `export.js` на базе `remnawave/node:latest`, без сети и с UID/GID `101:101`. Сгенерированный основной конфиг NGINX загружает `/usr/lib/nginx/modules/ngx_http_acme_module.so` до блока `http {}`. См. [официальный образ](https://hub.docker.com/_/nginx) и его [Dockerfile для mainline Debian](https://github.com/nginx/docker-nginx/blob/master/mainline/debian/Dockerfile). Теги `latest` могут меняться; после проверки рабочего выпуска сертификата стоит закрепить протестированные версии образов или их digest.

NGINX использует production ACME endpoint Let's Encrypt и `challenge tls-alpn-01`. Модуль хранит данные аккаунта, сертификаты и закрытые ключи в `/var/cache/nginx/acme`; этот путь связан с каталогом сервера `/opt/remnanode/nginx/ssl`. NGINX сам управляет продлением. Certbot, Caddy, HTTP-01, DNS-01 и listener на порту 80 не настраиваются.

`acme/export.js` проверяет домен, срок сертификата и совпадение публичного/закрытого ключа. Затем он записывает обычные файлы `/opt/remnanode/xray/fullchain.pem` и `privkey.key`; контейнер Remnanode получает каталог только для чтения по пути `/var/lib/remnawave/configs/xray/ssl`. При продлении файлы перезаписываются, предыдущие копии не хранятся. Контейнер `acme` не имеет сети и не получает ACME state на запись; Remnanode не получает доступ к ACME account key.

Для Xray Hysteria2 используйте эти пути в блоке `certificates`:

```json
"certificates": [
  {
    "keyFile": "/var/lib/remnawave/configs/xray/ssl/privkey.key",
    "ocspStapling": 3600,
    "certificateFile": "/var/lib/remnawave/configs/xray/ssl/fullchain.pem"
  }
]
```

Если Hysteria2 включён до выпуска сертификата, Xray не сможет запуститься из-за отсутствующих файлов, а TLS-ALPN challenge не пройдёт. Поэтому сначала запускайте ноду без этого инбаунда, дождитесь подтверждения установленного сертификата и затем включайте Hysteria2.

Xray перечитывает файловые сертификаты периодически; при `ocspStapling: 3600` после ACME-продления новый сертификат может появиться в активном TLS контексте с задержкой до часа ([документация Xray](https://github.com/XTLS/Xray-docs-next/blob/main/docs/en/config/transports/tls.md)).

**Для штатной панели Remnawave нужен ещё и mount на стороне панели.** Панель читает файлы `keyFile` и `certificateFile` перед отправкой сертификатов ноде; [официальная инструкция](https://docs.rw/install/remnawave-node/) описывает mount каталога в Panel. Этот проект настраивает только mount в Remnanode. Если панель находится на другом сервере, ей потребуется отдельная безопасная доставка той же пары сертификат/ключ.

## Healthcheck и диагностика

Healthcheck есть у каждого контейнера. NGINX проверяет процесс, конфигурацию и Unix-сокет. `acme` проверяет, что экспортёр запущен, ACME state доступен для чтения, а каталог сертификатов Xray — для записи; проверка не ждёт первого сертификата. `remnanode` проверяет локальный API-порт `2222` и запущенный под s6 процесс Xray. Эти проверки не подтверждают доступность DNS/firewall извне или успешность ACME challenge. Docker не перезапускает контейнер только из-за статуса `unhealthy`; политика Compose перезапускает процесс, если он завершился.

Полезные команды на сервере ноды:

```bash
cd /opt/remnanode
docker compose ps
docker compose logs -f nginx
docker compose logs -f acme
docker compose logs -f remnanode
```

Если сертификат не выпускается, сначала проверьте, что все A/AAAA-записи указывают прямо на ноду, DNS-прокси отключён и входящий TCP `443` доходит до Xray. Затем изучите ошибки ACME в логах NGINX. В ходе локальной разработки **не запускалась проверка ACME staging**; перед рабочим использованием проверьте выпуск сертификата на тестовом домене и сервере.

## Область проекта и атрибуция

Проект развивается как самостоятельный node-only инструмент. Он включает установку Remnanode, NGINX ACME, загрузку сайтов-заглушек и управление Xray core на ноде. Шаблоны берутся из [thekhabaroff/templates](https://github.com/thekhabaroff/templates); эта коллекция основана на [forestsnet/sni-templates](https://github.com/forestsnet/sni-templates). Применимые лицензионные уведомления находятся в [LICENSE](LICENSE).
