#!/bin/sh
set -eu

rm -f /dev/shm/nginx.sock

caddy adapt \
    --config /etc/caddy/Caddyfile \
    --adapter caddyfile \
    --pretty \
    | sed 's|"bind_host": "unix//dev/shm/nginx.sock"|"bind_host": "0.0.0.0"|' \
    > /tmp/caddy.json

if ! grep -Fq '"bind_host": "0.0.0.0"' /tmp/caddy.json; then
    echo "Could not set the ACME challenge listener bind_host." >&2
    exit 1
fi

exec caddy run --config /tmp/caddy.json
