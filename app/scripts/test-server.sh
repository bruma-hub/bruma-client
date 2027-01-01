#!/bin/sh
# SPDX-FileCopyrightText: 2026 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Disposable Nextcloud server for tests: up | down | app-password | url
set -eu

name=bruma-test-server
url=http://127.0.0.1:18080
state_dir=$(cd "$(dirname "$0")/.." && pwd)/build/test-server
password_file=$state_dir/password

container_id() {
    docker ps --all --quiet --filter "name=^$name\$"
}

create() {
    mkdir -p "$state_dir"
    (umask 077 && openssl rand -hex 24 > "$password_file")
    NEXTCLOUD_ADMIN_PASSWORD=$(cat "$password_file")
    export NEXTCLOUD_ADMIN_PASSWORD
    # The password is inherited by name so that it never appears in a process argument.
    docker run --detach --name "$name" --publish 127.0.0.1:18080:80 \
        --env SQLITE_DATABASE=nextcloud.sqlite \
        --env NEXTCLOUD_ADMIN_USER=admin \
        --env NEXTCLOUD_ADMIN_PASSWORD \
        --env "NEXTCLOUD_TRUSTED_DOMAINS=127.0.0.1 localhost" \
        nextcloud >/dev/null
}

wait_until_ready() {
    seconds=0
    until curl --silent --fail --max-time 5 "$url/status.php" | grep -q '"installed":true'; do
        seconds=$((seconds + 1))
        if [ "$seconds" -ge 300 ]; then
            echo "Server did not answer in time; see: docker logs $name" >&2
            exit 1
        fi
        sleep 1
    done
}

up() {
    existing=$(container_id)
    if [ -z "$existing" ]; then
        create
    else
        docker start "$name" >/dev/null
    fi
    wait_until_ready
}

down() {
    existing=$(container_id)
    if [ -n "$existing" ]; then
        # --volumes removes only the anonymous volume this container created.
        docker rm --force --volumes "$name" >/dev/null
    fi
    rm -f "$password_file"
}

app_password() {
    NC_PASS=$(cat "$password_file")
    export NC_PASS
    output=$(docker exec --user www-data --env NC_PASS "$name" \
        php occ user:auth-tokens:add --password-from-env admin)
    # occ prints a label line before the token.
    printf '%s\n' "$output" | tail -n 1
}

case "${1:-}" in
    up) up ;;
    down) down ;;
    app-password) app_password ;;
    url) echo "$url" ;;
    *)
        echo "Usage: $0 up | down | app-password | url" >&2
        exit 64
        ;;
esac
