#!/bin/sh
set -e

SITES="${SITES:-lota}"
ACME_EMAIL="${ACME_EMAIL:-}"

site_upper() {
    echo "$1" | tr '[:lower:]' '[:upper:]'
}

site_value() {
    upper=$(site_upper "$1")
    eval echo "\$${upper}_$2"
}

render_sites() {
    rm -f /etc/nginx/conf.d/*.conf
    cp /etc/nginx/tpl/00-default.conf /etc/nginx/conf.d/00-default.conf

    for site in ${SITES}; do
        domain=$(site_value "$site" DOMAIN)
        aliases=$(site_value "$site" ALIASES)
        upstream=$(site_value "$site" UPSTREAM)
        api_upstream=$(site_value "$site" API_UPSTREAM)
        api_path=$(site_value "$site" API_PATH)
        unlogged=$(site_value "$site" UNLOGGED)

        if [ -z "$domain" ] || [ -z "$upstream" ]; then
            echo "Skip site ${site}: DOMAIN or UPSTREAM is empty."
            continue
        fi

        DOMAIN="$domain"
        DOMAIN_ALIASES="$aliases"
        UPSTREAM="$upstream"

        if [ -n "$api_upstream" ]; then
            # Default API path is /api/
            if [ -z "$api_path" ]; then
                api_path="api"
            fi

            API_LOCATION=$(cat <<EOF
location /${api_path}/ {
    proxy_pass http://${api_upstream}/;
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$remote_addr;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_read_timeout 300s;
    proxy_send_timeout 300s;
}
EOF
)
        else
            API_LOCATION=""
        fi

        # <SITE>_UNLOGGED: space-separated path prefixes that carry keys or tokens. Requests under them
        # are not logged, and the site's other requests are logged without their query string
        if [ -n "$unlogged" ]; then
            unlogged_pattern=$(echo $unlogged | tr ' ' '|')
            LOG_SETTINGS=$(cat <<EOF
set \$log_request 1;
    if (\$uri ~ "^(${unlogged_pattern})") { set \$log_request 0; }
    access_log /var/log/nginx/access.log no_query if=\$log_request;
EOF
)
        else
            LOG_SETTINGS=""
        fi

        export DOMAIN DOMAIN_ALIASES UPSTREAM API_LOCATION LOG_SETTINGS

        if [ -f "/etc/letsencrypt/live/${domain}/fullchain.pem" ]; then
            envsubst '${DOMAIN} ${DOMAIN_ALIASES} ${UPSTREAM} ${API_LOCATION} ${LOG_SETTINGS}' \
                < /etc/nginx/tpl/ssl.conf.template \
                > /etc/nginx/conf.d/${site}.conf
        else
            envsubst '${DOMAIN} ${DOMAIN_ALIASES} ${UPSTREAM} ${API_LOCATION} ${LOG_SETTINGS}' \
                < /etc/nginx/tpl/http.conf.template \
                > /etc/nginx/conf.d/${site}.conf
        fi
    done
}

request_certs() {
    if [ -z "$ACME_EMAIL" ]; then
        echo "ACME_EMAIL is not set. Let's Encrypt is skipped."
        return
    fi

    echo "Waiting for nginx before requesting certificates..."
    sleep 25

    while true; do
        for site in ${SITES}; do
            domain=$(site_value "$site" DOMAIN)
            aliases=$(site_value "$site" ALIASES)

            if [ -z "$domain" ]; then
                continue
            fi

            echo "Running certbot for ${domain} ${aliases}..."
            CERTBOT_DOMAINS="-d ${domain}"

            for extra in ${aliases}; do
                CERTBOT_DOMAINS="${CERTBOT_DOMAINS} -d ${extra}"
            done

            if certbot certonly \
                --webroot \
                --webroot-path /var/www/certbot \
                ${CERTBOT_DOMAINS} \
                --email "$ACME_EMAIL" \
                --agree-tos \
                --no-eff-email \
                --keep-until-expiring \
                --non-interactive \
                --expand; then
                echo "Certificate is ready for ${domain}."
            else
                echo "certbot failed for ${domain}."
            fi
        done

        sleep 12h
    done
}

mkdir -p /var/www/certbot /etc/nginx/conf.d
render_sites

(
    while true; do
        sleep 20
        render_sites
        nginx -s reload >/dev/null 2>&1 || true
    done
) &

(
    request_certs
) &

exec nginx -g "daemon off;"
