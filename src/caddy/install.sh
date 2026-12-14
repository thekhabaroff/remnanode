#!/bin/bash
# Install a node whose Xray REALITY inbound keeps public TCP/443 and relays
# non-REALITY TLS through /dev/shm/nginx.sock with a PROXY protocol header.

install_node_caddy() {
    local NODE_SECRET_KEY="" SECRET_KEY_YAML panel_confirm
    local source_root compose_file caddyfile caddy_entrypoint cert_dir cert_file key_file
    local compose_template compose_generated compose_line

    load_templates_module || return 1
    mkdir -p /var/www/html /var/log/remnanode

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

    printf ' %s' "$(question "${LANG[NODE_SECRET_KEY_PROMPT]}")"
    IFS= read -r NODE_SECRET_KEY || return 1
    if [ -z "$NODE_SECRET_KEY" ] || [[ "$NODE_SECRET_KEY" == *$'\n'* ]]; then
        echo -e "${COLOR_RED}${LANG[NODE_SECRET_KEY_INVALID]}${COLOR_RESET}"
        return 1
    fi
    if ! reading_yn "${LANG[NODE_SECRET_KEY_CONFIRM]}" panel_confirm; then
        echo -e "${COLOR_RED}${LANG[ABORT_MESSAGE]}${COLOR_RESET}"
        return 1
    fi

    printf "${LANG[NODE_CERT_PATH_NOTICE]}\n" "$SELFSTEAL_DOMAIN" "$SELFSTEAL_DOMAIN"
    if ! reading_yn "${LANG[NODE_CERT_PATH_CONFIRM]}" panel_confirm; then
        echo -e "${COLOR_YELLOW}${LANG[NODE_CERT_PATH_ABORT]}${COLOR_RESET}"
        return 1
    fi

    source_root="${LOCAL_SRC_DIR:-${DIR_REMNANODE}src}"
    compose_file="/opt/remnanode/compose.yaml"
    compose_template="$source_root/caddy/compose.yaml"
    caddyfile="/opt/remnanode/Caddyfile"
    caddy_entrypoint="/opt/remnanode/caddy/entrypoint.sh"
    if [ ! -s "$compose_template" ] || \
       [ ! -s "$source_root/caddy/Caddyfile" ] || \
       [ ! -s "$source_root/caddy/entrypoint.sh" ]; then
        printf "${COLOR_RED}${LANG[MODULE_LOAD_FAILED]}${COLOR_RESET}\n" "caddy runtime files"
        return 1
    fi

    SECRET_KEY_YAML=$(printf '%s' "$NODE_SECRET_KEY" | jq -Rs .) || return 1
    SECRET_KEY_YAML=${SECRET_KEY_YAML%$'\n'}
    SECRET_KEY_YAML=${SECRET_KEY_YAML//\$/\$\$}

    mkdir -p /opt/remnanode/caddy/data || return 1
    chmod 700 /opt/remnanode /opt/remnanode/caddy /opt/remnanode/caddy/data
    cp -f "$source_root/caddy/Caddyfile" "$caddyfile" || return 1
    cp -f "$source_root/caddy/entrypoint.sh" "$caddy_entrypoint" || return 1
    compose_generated="${compose_file}.tmp"
    (umask 077; : > "$compose_generated") || return 1
    while IFS= read -r compose_line || [ -n "$compose_line" ]; do
        compose_line=${compose_line//__SELFSTEAL_DOMAIN__/$SELFSTEAL_DOMAIN}
        compose_line=${compose_line//__NODE_SECRET_KEY__/$SECRET_KEY_YAML}
        printf '%s\n' "$compose_line" >> "$compose_generated" || {
            rm -f "$compose_generated"
            return 1
        }
    done < "$compose_template"
    if ! mv -f "$compose_generated" "$compose_file"; then
        rm -f "$compose_generated"
        echo -e "${COLOR_RED}${LANG[NODE_CONFIG_GENERATION_FAILED]}${COLOR_RESET}"
        return 1
    fi
    if grep -qE '__SELFSTEAL_DOMAIN__|__NODE_SECRET_KEY__' "$compose_file"; then
        echo -e "${COLOR_RED}${LANG[NODE_CONFIG_GENERATION_FAILED]}${COLOR_RESET}"
        return 1
    fi
    chmod 600 "$compose_file"
    chmod 644 "$caddyfile"
    chmod 755 "$caddy_entrypoint"
    unset NODE_SECRET_KEY SECRET_KEY_YAML

    configure_node_firewall "$PANEL_IP"

    randomhtml || return 1

    start_node_after_certificate "$SELFSTEAL_DOMAIN"
}

configure_node_firewall() {
    local panel_ip="$1"
    local -a failed_rules=()

    if ! command -v ufw >/dev/null 2>&1; then
        failed_rules+=("UFW")
    else
        allow_ufw_rule 443/tcp Anywhere 'Remnanode HTTPS' || failed_rules+=("443/tcp")
        allow_ufw_rule 2222/tcp "$panel_ip" Remnanode || failed_rules+=("2222/tcp from $panel_ip")
        ufw reload >/dev/null 2>&1 || failed_rules+=("UFW reload")
    fi

    if (( ${#failed_rules[@]} > 0 )); then
        printf "${COLOR_RED}${LANG[NODE_FIREWALL_WARNING]}${COLOR_RESET}\n" "${failed_rules[*]}"
    fi
}

start_node_after_certificate() {
    local domain="$1"
    local cert_dir="/opt/remnanode/caddy/data/certificates/acme-v02.api.letsencrypt.org-directory/$domain"
    local cert_file="$cert_dir/$domain.crt" key_file="$cert_dir/$domain.key"
    local attempt max_attempts=90 caddy_state node_state

    echo -e "${COLOR_YELLOW}${LANG[NODE_CADDY_START]}${COLOR_RESET}"
    if ! (cd /opt/remnanode && docker compose up -d caddy); then
        echo -e "${COLOR_RED}${LANG[NODE_CADDY_START_FAILED]}${COLOR_RESET}"
        (cd /opt/remnanode && docker compose logs --tail=80 caddy)
        return 1
    fi

    printf "${COLOR_YELLOW}${LANG[NODE_CERT_WAIT]}${COLOR_RESET}\n" "$domain"
    for ((attempt = 1; attempt <= max_attempts; attempt++)); do
        if [ -s "$cert_file" ] && [ -s "$key_file" ]; then
            break
        fi
        caddy_state=$(docker inspect --format '{{.State.Status}}' caddy 2>/dev/null || true)
        if [ "$caddy_state" != "running" ]; then
            printf "${COLOR_RED}${LANG[NODE_CADDY_STOPPED]}${COLOR_RESET}\n" "$caddy_state"
            break
        fi
        if (( attempt % 6 == 0 )); then
            printf "${COLOR_YELLOW}${LANG[NODE_CERT_ATTEMPT]}${COLOR_RESET}\n" "$attempt" "$max_attempts"
        fi
        sleep 10
    done

    if [ ! -s "$cert_file" ] || [ ! -s "$key_file" ]; then
        echo -e "${COLOR_RED}${LANG[NODE_CERT_PENDING]}${COLOR_RESET}"
        (cd /opt/remnanode && docker compose logs --tail=100 caddy)
        printf "${COLOR_YELLOW}${LANG[NODE_CERT_RETRY_COMMAND]}${COLOR_RESET}\n"
        return 1
    fi
    echo -e "${COLOR_GREEN}${LANG[NODE_CERT_READY]}${COLOR_RESET}"

    echo -e "${COLOR_YELLOW}${LANG[STARTING_NODE]}${COLOR_RESET}"
    if ! (cd /opt/remnanode && docker compose up -d remnanode); then
        echo -e "${COLOR_RED}${LANG[NODE_START_FAILED]}${COLOR_RESET}"
        (cd /opt/remnanode && docker compose logs --tail=100 caddy remnanode)
        return 1
    fi

    printf "${COLOR_YELLOW}${LANG[NODE_CHECK]}${COLOR_RESET}\n"
    max_attempts=20
    for ((attempt = 1; attempt <= max_attempts; attempt++)); do
        node_state=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' remnanode 2>/dev/null || true)
        if [ "$node_state" = "healthy" ]; then
            step_ok "${LANG[NODE_LAUNCHED]}"
            return 0
        fi
        printf "${COLOR_YELLOW}${LANG[NODE_ATTEMPT]}${COLOR_RESET}\n" "$attempt" "$max_attempts"
        printf "${COLOR_RED}${LANG[NODE_UNAVAILABLE]}${COLOR_RESET}\n" "${node_state:-not created}"
        if [ "$attempt" -lt "$max_attempts" ]; then
            sleep 15
        fi
    done

    printf "${COLOR_RED}${LANG[NODE_NOT_CONNECTED]}${COLOR_RESET}\n" "$max_attempts"
    echo -e "${COLOR_YELLOW}${LANG[CHECK_CONFIG]}${COLOR_RESET}"
    (cd /opt/remnanode && docker compose logs --tail=100 caddy remnanode)
    return 1
}

resume_node_installation() {
    local compose_file="${1:-/opt/remnanode/compose.yaml}" domain

    [ -s "$compose_file" ] || {
        echo -e "${COLOR_RED}${LANG[NODE_RESUME_CONFIG_MISSING]}${COLOR_RESET}"
        return 1
    }
    domain=$(sed -n 's/^[[:space:]]*ACME_DOMAIN:[[:space:]]*"\([^"]*\)".*/\1/p' "$compose_file" | head -n 1)
    if [[ ! "$domain" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; then
        echo -e "${COLOR_RED}${LANG[NODE_RESUME_CONFIG_MISSING]}${COLOR_RESET}"
        return 1
    fi

    start_node_after_certificate "$domain"
}

installation_node() {
    local SELFSTEAL_DOMAIN PANEL_IP

    check_node_not_running
    echo -e "${COLOR_YELLOW}${LANG[INSTALLING_NODE]}${COLOR_RESET}"
    sleep 1

    install_node_caddy || return 1
}
