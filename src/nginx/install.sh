#!/bin/bash
# Node-only install: Xray keeps public TCP/443 and REALITY relays fallback
# ClientHello data through /dev/shm/nginx.sock using PROXY protocol.

prepare_acme_storage() {
    local root=/opt/remnanode/nginx
    local new_state="$root/ssl" new_certs=/opt/remnanode/xray

    migrate_acme_directory "$new_state" \
        /opt/remnanode/acme/state /opt/remnanode/acme-state || return 1
    migrate_acme_directory "$new_certs" \
        /opt/remnanode/nginx/xray /opt/remnanode/acme/xray /opt/remnanode/xray-certs || return 1

    mkdir -p "$new_state" "$new_certs" || return 1
    chown 101:101 "$new_state" "$new_certs" || return 1
    chmod 700 "$new_state" "$new_certs" || return 1
}

migrate_acme_directory() {
    local target="$1" source found=""
    shift

    for source in "$@"; do
        if [ -e "$source" ] || [ -L "$source" ]; then
            if [ -n "$found" ]; then
                echo -e "${COLOR_RED}${LANG[ACME_STORAGE_CONFLICT]}${COLOR_RESET}" >&2
                return 1
            fi
            found="$source"
        fi
    done

    if [ -e "$target" ] || [ -L "$target" ]; then
        if [ -n "$found" ]; then
            echo -e "${COLOR_RED}${LANG[ACME_STORAGE_CONFLICT]}${COLOR_RESET}" >&2
            return 1
        fi
        return 0
    fi

    if [ -n "$found" ]; then
        mkdir -p "$(dirname "$target")" || return 1
        mv -- "$found" "$target" || return 1
    else
        mkdir -p "$target" || return 1
    fi
}

write_node_compose() {
    local template_file="$1" compose_file=/opt/remnanode/compose.yaml compose_tmp
    local compose_line secret_line secret_marker_count domain_marker_count

    [ -f "$template_file" ] || return 1
    secret_marker_count=$(grep -Foc '__NODE_SECRET_KEY__' "$template_file" || true)
    domain_marker_count=$(grep -Foc '__SELFSTEAL_DOMAIN__' "$template_file" || true)
    [ "$secret_marker_count" -eq 1 ] && [ "$domain_marker_count" -eq 1 ] || {
        echo -e "${COLOR_RED}Compose source file must contain one secret and one domain marker.${COLOR_RESET}" >&2
        return 1
    }

    compose_tmp=$(mktemp /opt/remnanode/.compose.yaml.XXXXXX) || return 1
    if ! (
        umask 077
        while IFS= read -r compose_line || [ -n "$compose_line" ]; do
            if [[ "$compose_line" == *"__NODE_SECRET_KEY__"* ]]; then
                while IFS= read -r secret_line; do
                    secret_line="${secret_line//\$/\$\$}"
                    printf '        %s\n' "$secret_line" || exit 1
                done < <(printf '%s' "$NODE_SECRET_KEY")
                continue
            fi
            compose_line="${compose_line//__SELFSTEAL_DOMAIN__/$SELFSTEAL_DOMAIN}"
            printf '%s\n' "$compose_line" || exit 1
        done < "$template_file"
    ) > "$compose_tmp"; then
        rm -f "$compose_tmp"
        return 1
    fi

    chmod 600 "$compose_tmp" || { rm -f "$compose_tmp"; return 1; }
    if ! docker compose -f "$compose_tmp" config -q >/dev/null 2>&1; then
        rm -f "$compose_tmp"
        return 1
    fi
    mv -f "$compose_tmp" "$compose_file" || { rm -f "$compose_tmp"; return 1; }
}

write_nginx_config() {
    local template_file="$1" config_file=/opt/remnanode/nginx/nginx.conf config_tmp
    local config_line domain_marker_count

    [ -f "$template_file" ] || return 1
    domain_marker_count=$(grep -Foc '__SELFSTEAL_DOMAIN__' "$template_file" || true)
    [ "$domain_marker_count" -eq 1 ] || {
        echo -e "${COLOR_RED}NGINX source file must contain one domain marker.${COLOR_RESET}" >&2
        return 1
    }

    config_tmp=$(mktemp /opt/remnanode/nginx/.nginx.conf.XXXXXX) || return 1
    if ! (
        while IFS= read -r config_line || [ -n "$config_line" ]; do
            config_line="${config_line//__SELFSTEAL_DOMAIN__/$SELFSTEAL_DOMAIN}"
            printf '%s\n' "$config_line" || exit 1
        done < "$template_file"
    ) > "$config_tmp"; then
        rm -f "$config_tmp"
        return 1
    fi

    chmod 644 "$config_tmp" || { rm -f "$config_tmp"; return 1; }
    mv -f "$config_tmp" "$config_file" || { rm -f "$config_tmp"; return 1; }
}

install_node_nginx() {
    local NODE_SECRET_KEY="" secret_line confirm_secret source_root runtime_root
    mkdir -p /opt/remnanode /opt/remnanode/nginx /opt/remnanode/acme /var/www/html /var/log/remnanode
    cd /opt/remnanode || return 1

    reading "${LANG[SELFSTEAL]}" SELFSTEAL_DOMAIN || return 1
    if [[ ! "$SELFSTEAL_DOMAIN" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; then
        echo -e "${COLOR_RED}${LANG[DOMAIN_INVALID]}${COLOR_RESET}"
        return 1
    fi

    check_domain "$SELFSTEAL_DOMAIN" true
    local domain_check_result=$?
    if [ "$domain_check_result" -eq 2 ]; then
        echo -e "${COLOR_RED}${LANG[ABORT_MESSAGE]}${COLOR_RESET}"
        return 1
    fi

    while true; do
        reading "${LANG[PANEL_IP_PROMPT]}" PANEL_IP || return 1
        if echo "$PANEL_IP" | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' >/dev/null && \
           [[ $(echo "$PANEL_IP" | tr '.' '\n' | wc -l) -eq 4 ]] && \
           [[ ! $(echo "$PANEL_IP" | tr '.' '\n' | grep -vE '^[0-9]{1,3}$') ]] && \
           [[ ! $(echo "$PANEL_IP" | tr '.' '\n' | grep -E '^(25[6-9]|2[6-9][0-9]|[3-9][0-9]{2})$') ]]; then
            break
        fi
        echo -e "${COLOR_RED}${LANG[IP_ERROR]}${COLOR_RESET}"
    done

    while true; do
        printf ' %s' "$(question "${LANG[NODE_SECRET_KEY_PROMPT]}")"
        NODE_SECRET_KEY=""
        while true; do
            IFS= read -r secret_line || return 1
            if [ -z "$secret_line" ]; then
                [ -n "$NODE_SECRET_KEY" ] && break
                continue
            fi
            NODE_SECRET_KEY+="${secret_line}"$'\n'
        done
        break
    done

    if ! reading_yn "${LANG[NODE_SECRET_KEY_CONFIRM]}" confirm_secret; then
        echo -e "${COLOR_RED}${LANG[ABORT_MESSAGE]}${COLOR_RESET}"
        return 1
    fi

    source_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    runtime_root="$(cd -- "$source_root/../runtime" && pwd)" || return 1
    if [ ! -f "$runtime_root/compose.yaml" ] || \
       [ ! -f "$runtime_root/nginx/nginx.conf" ] || \
       [ ! -f "$runtime_root/acme/export.js" ]; then
        echo -e "${COLOR_RED}Runtime configuration files are missing from ${runtime_root}${COLOR_RESET}"
        return 1
    fi

    prepare_acme_storage || return 1

    cp -f "$runtime_root/acme/export.js" /opt/remnanode/acme/export.js || return 1
    chmod 644 /opt/remnanode/acme/export.js || return 1
    write_nginx_config "$runtime_root/nginx/nginx.conf" || return 1

    write_node_compose "$runtime_root/compose.yaml" || {
        echo -e "${COLOR_RED}Could not generate a valid Compose file.${COLOR_RESET}" >&2
        return 1
    }
    unset NODE_SECRET_KEY

    ufw allow 443/tcp comment 'HTTPS' >/dev/null 2>&1 || true
    ufw allow from "$PANEL_IP" to any port 2222 proto tcp comment 'Remnanode' >/dev/null 2>&1 || true
    ufw reload >/dev/null 2>&1 || true
}

installation_node() {
    local compose_pid
    check_node_not_running
    echo -e "${COLOR_YELLOW}${LANG[INSTALLING_NODE]}${COLOR_RESET}"
    sleep 1

    load_templates_module || return 1
    randomhtml_fetch_random || return 1
    if ! install_node_nginx; then
        randomhtml_cleanup_work_dir
        return 1
    fi
    if ! randomhtml_apply "$RandomHTML" "/var/www/html" "$TEMPLATE_DISPLAY_NAME"; then
        randomhtml_cleanup_work_dir
        return 1
    fi
    randomhtml_cleanup_work_dir

    echo -e "${COLOR_YELLOW}${LANG[STARTING_NODE]}${COLOR_RESET}"
    cd /opt/remnanode || return 1
    docker compose -f compose.yaml up -d --remove-orphans >/dev/null 2>&1 &
    compose_pid=$!
    spinner "$compose_pid" "${LANG[WAITING]}"
    if ! wait "$compose_pid"; then
        echo -e "${COLOR_RED}Could not start the Remnanode Compose project.${COLOR_RESET}" >&2
        return 1
    fi

    rm -f /opt/remnanode/docker-compose.yml /opt/remnanode/.env \
        /opt/remnanode/acme-domain.env /opt/remnanode/export_acme_cert.js \
        /opt/remnanode/acme/export_acme_cert.js /opt/remnanode/nginx/export.js \
        /opt/remnanode/acme-exporter/export.js \
        /opt/remnanode/nginx/Dockerfile /opt/remnanode/nginx/start.sh /opt/remnanode/nginx/.dockerignore \
        /opt/remnanode/nginx.conf
    rmdir /opt/remnanode/acme-exporter 2>/dev/null || true

    printf "${COLOR_YELLOW}${LANG[NODE_CHECK]}${COLOR_RESET}\n"
    local max_attempts=20
    local attempt=1
    local delay=15
    local node_health_status container_id

    while [ "$attempt" -le "$max_attempts" ]; do
        printf "${COLOR_YELLOW}${LANG[NODE_ATTEMPT]}${COLOR_RESET}\n" "$attempt" "$max_attempts"
        container_id=$(docker compose -f /opt/remnanode/compose.yaml ps -q remnanode 2>/dev/null | head -n 1)
        node_health_status="missing"
        if [ -n "$container_id" ]; then
            node_health_status=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' \
                "$container_id" 2>/dev/null || echo "unknown")
        fi
        if [ "$node_health_status" = "healthy" ]; then
            step_ok "${LANG[NODE_LAUNCHED]}"
            (cd /opt/remnanode && docker compose -f compose.yaml ps)
            if [ ! -s /opt/remnanode/xray/fullchain.pem ] || [ ! -s /opt/remnanode/xray/privkey.key ]; then
                echo -e "${COLOR_YELLOW}${LANG[NODE_ACME_RETRY]}${COLOR_RESET}"
                if ! docker compose -f /opt/remnanode/compose.yaml exec -T nginx nginx -s reload >/dev/null 2>&1; then
                    echo -e "${COLOR_YELLOW}${LANG[NODE_ACME_RELOAD_FAIL]}${COLOR_RESET}"
                fi

                echo -e "${COLOR_YELLOW}${LANG[NODE_ACME_WAIT]}${COLOR_RESET}"
                local acme_max_attempts=24 acme_attempt=1 acme_delay=5
                while [ "$acme_attempt" -le "$acme_max_attempts" ]; do
                    if [ -s /opt/remnanode/xray/fullchain.pem ] && [ -s /opt/remnanode/xray/privkey.key ]; then
                        step_ok "${LANG[NODE_ACME_READY]}"
                        return 0
                    fi
                    sleep "$acme_delay"
                    acme_attempt=$((acme_attempt + 1))
                done

                echo -e "${COLOR_YELLOW}${LANG[NODE_CERT_PENDING]}${COLOR_RESET}"
            fi
            return 0
        fi
        printf "${COLOR_RED}${LANG[NODE_UNAVAILABLE]}${COLOR_RESET}\n" "$node_health_status"
        if [ "$attempt" -eq "$max_attempts" ]; then
            printf "${COLOR_RED}${LANG[NODE_NOT_CONNECTED]}${COLOR_RESET}\n" "$max_attempts"
            echo -e "${COLOR_YELLOW}${LANG[CHECK_CONFIG]}${COLOR_RESET}"
            (cd /opt/remnanode && docker compose -f compose.yaml ps)
            return 1
        fi
        sleep "$delay"
        attempt=$((attempt + 1))
    done
}
