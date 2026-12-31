#!/usr/bin/env bash
# Run make test from the repository root as an unprivileged user on Linux.
# Requires Bash, GNU coreutils, awk, grep, sed, and flock.

set -eEuo pipefail

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    return 1
}

if ((EUID == 0)); then
    fail 'Run the suite as an unprivileged user, as required by WDT.'
fi

repo=$(cd -- "${BASH_SOURCE[0]%/*}/.." && pwd -P)
suite=$(mktemp -d)
suite=$(cd -- "$suite" && pwd -P)
trap 'rm -rf -- "$suite"' EXIT
[[ $suite != *:* ]] || fail 'The temporary directory path cannot contain a colon.'

# Keep CLI dispatch and behavior intact while redirecting both host paths.
nginx_setting="readonly NGINX_DIR=\"\$WDT_TEST_ROOT/nginx\""
certbot_plugin="\"\$WDT_TEST_ROOT/certbot-plugin\""
sed -e "s|^readonly NGINX_DIR=/etc/nginx\$|$nginx_setting|" \
    -e "s|/usr/lib/python3/dist-packages/certbot_nginx|$certbot_plugin|" \
    "$repo/wdt" > "$suite/wdt"
grep -Fxq "$nginx_setting" "$suite/wdt"
grep -Fq "$certbot_plugin" "$suite/wdt"

site=one.example.test
other_site=two.example.test
http_input=$'One.Example.Test.\n03000\nn'
tls_input="$site"$'\n3000\nyowner@example.test\ny'

contains() {
    grep -Fq -- "$2" "$1" || fail "Expected '$2' in $1"
}

absent() {
    [[ ! -e $1 && ! -L $1 ]] || fail "Expected $1 to be absent"
}

run_cli() {
    local expected=$1 command=$2 input=$3 status=0
    printf '%s' "$input" > "$root/input"
    rm -f -- "$root/observed/"*
    timeout --kill-after=2s 10s env -i PATH="$root/bin" LC_ALL=C HOME="$root/home" TMPDIR="$root/tmp" \
        WDT_TEST_ROOT="$root" WDT_TEST_SITE="$site" FNM_DIR="$root/fnm" bash "$suite/wdt" "$command" \
        < "$root/input" > "$root/stdout" 2> "$root/stderr" || status=$?
    absent "$root/unexpected"
    [[ $status == "$expected" ]] || fail "$command exited $status, expected $expected"
    if ((expected != 0)) && grep -Eq 'The setup for .* is complete\.|TLS certificates were retained\.' "$root/stdout"; then
        fail "$command reported completion after failing"
    fi
}

reject_without_setup() {
    run_cli 1 "$1" "$2"
    contains "$root/$3" "$4"
    [[ ! -s $root/calls ]] || fail 'Rejection invoked an external operation'
    local files=(*)
    (("${#files[@]}" == 0)) || fail 'Rejection wrote project files'
}

check_site() {
    local domain=$1 port=$2
    contains "$available/$domain" "# WDT managed site: $domain"
    contains "$available/$domain" "server_name $domain www.$domain;"
    contains "$available/$domain" "upstream ${domain//./_}_nodejs_upstream {"
    contains "$available/$domain" "server 127.0.0.1:$port;"
    contains "$available/$domain" "proxy_pass http://${domain//./_}_nodejs_upstream/;"
    [[ $(readlink -- "$enabled/$domain") == "$available/$domain" ]] || fail "Incorrect enabled link for $domain"
}

no_staging() {
    local stages=("$available"/.wdt.* "$enabled"/.wdt.*)
    (("${#stages[@]}" == 0)) || fail 'Nginx staging directories remain'
}

nginx_calls() {
    local expected=$1 actual
    actual=$(grep -Ex 'sudo (nginx -t|systemctl reload nginx)' "$root/calls") || true
    [[ $actual == "$expected" ]] || fail "Unexpected Nginx validation/reload sequence: $actual"
}

check_restored_service_state() {
    local link=$1 command
    for command in nginx systemctl; do
        cmp "$root/original-site" "$root/observed/$command.site"
        [[ $(cat -- "$root/observed/$command.link") == "$link" ]]
    done
}

validation() {
    reject_without_setup install $'../escape\n' stderr 'valid DNS hostname'
    reject_without_setup uninstall $'a..example.test\n' stderr 'valid DNS hostname'
    local port
    for port in 0 65536 99999999999999999999 3e3; do
        reject_without_setup install "$site"$'\n'"$port"$'\n' stderr 'decimal number from 1 to 65535'
    done
    reject_without_setup install "$site"$'\n3000\ny\n' stderr 'Email is required'
    absent "$available/$site"
    absent "$enabled/$site"
}

cancellation_and_eof() {
    printf '# WDT managed site: %s\n' "$site" > "$available/$site"
    ln -s "../sites-available/$site" "$enabled/$site"
    reject_without_setup uninstall "$site"$'\nn' stdout 'Uninstall cancelled'
    reject_without_setup uninstall "$site"$'\n\n' stdout 'Uninstall cancelled'
    reject_without_setup uninstall "$site"$'\n' stderr 'Unexpected end of input'
    local input
    for input in '' "$site"$'\n' "$site"$'\n3000\n' "$site"$'\n3000\ny' "$site"$'\n3000\nyowner@example.test\n'; do
        reject_without_setup install "$input" stderr 'Unexpected end of input'
    done
    cmp <(printf '# WDT managed site: %s\n' "$site") "$available/$site"
    [[ $(readlink -- "$enabled/$site") == "../sites-available/$site" ]]
}

foreign_sites() {
    local foreign='server { listen 80; }'
    printf '%s\n' "$foreign" > "$available/$site"
    ln -s "../sites-available/$site" "$enabled/$site"
    reject_without_setup install "$http_input" stderr 'unmanaged Nginx site'
    run_cli 1 uninstall "$site"$'\ny'
    contains "$root/stderr" 'unmanaged Nginx site'
    cmp <(printf '%s\n' "$foreign") "$available/$site"
    [[ $(readlink -- "$enabled/$site") == "../sites-available/$site" ]]
    [[ $(cat -- "$root/calls") == 'sudo -n true' ]]

    mv -- "$available/$site" "$available/foreign"
    rm -- "$enabled/$site"
    printf 'server {\n    server_name\n        "WWW.ONE.EXAMPLE.TEST.";\n}\n' > "$available/foreign"
    : > "$root/calls"
    reject_without_setup install "$http_input" stderr "already declares $site"
    absent "$available/$site"
    absent "$enabled/$site"
}

failed_commands_and_retry() {
    touch "$root/fail-npm"
    run_cli 1 install "$http_input"
    contains "$root/stderr" 'Failed to initialize package.json'
    [[ $(cat -- "$root/calls") == $'node -e \nnpm init -y' ]]
    absent app.js
    absent "$available/$site"

    # Hide the Nginx discovery command to exercise package setup.
    rm -- "$root/bin/nginx"
    touch "$root/fail-apt-get" "$root/npm-background"
    run_cli 1 install "$http_input"
    contains "$root/stderr" 'Failed to install package nginx'
    absent "$available/$site"
    absent "$enabled/$site"
    absent app.js
    [[ -d node_modules/express ]]

    # The npm worker must still be running when we try to take the lock.
    local worker lock_status=0
    read -r worker < "$root/npm-worker"
    kill -0 "$worker" || fail 'npm worker exited before the lock check'
    flock -n "$root/nginx" true || lock_status=$?
    kill "$worker"
    ((lock_status == 0)) || fail 'npm worker retained the Nginx lock'

    : > "$root/calls"
    run_cli 0 install "$http_input"
    check_site "$site" 3000
    contains "$root/stdout" "The setup for $site is complete."
    [[ -f app.js ]]
    if grep -q '^npm ' "$root/calls"; then
        fail 'Retry repeated completed npm work'
    fi
    no_staging
}

port_conflict_and_retry() {
    touch "$root/busy-port-3000"
    run_cli 1 install "$http_input"
    contains "$root/stderr" 'Port 3000 is already in use on 127.0.0.1.'
    absent app.js
    absent "$available/$site"
    absent "$enabled/$site"

    local retry_input="$site"$'\n3001\nn'
    run_cli 0 install "$retry_input"
    check_site "$site" 3001
    contains app.js 'const port = 3001'
    contains "$root/stdout" 'run "node app.js"'

    cp -- app.js "$root/original-app"
    cp -- "$available/$site" "$root/original-site"
    touch "$root/busy-port-3001"
    : > "$root/calls"
    run_cli 0 install "$retry_input"
    run_cli 1 install "$site"$'\n80\nn'
    contains "$root/stderr" 'Port 80 is reserved for Nginx'
    run_cli 1 install "$http_input"
    contains "$root/stderr" 'recorded port'
    run_cli 1 install "$other_site"$'\n3001\nn'
    contains "$root/stderr" 'already uses port 3001'
    run_cli 1 install "$site"$'\n3001\nyowner@example.test\nn'
    contains "$root/stderr" 'HTTPS request differs'
    [[ $(cat -- "$root/calls") == 'node -e ' ]] || fail 'Expected only a Node runtime check'
    cmp -- "$root/original-app" app.js
    cmp -- "$root/original-site" "$available/$site"
    check_site "$site" 3001

    : > "$root/calls"
    local original_app
    original_app=$(cat -- app.js)
    printf '%s\0%s\n\n' "${original_app%%const port*}const" " port${original_app#*const port}" > app.js
    run_cli 1 install "$retry_input"
    contains "$root/stderr" 'Cannot verify that the existing app.js serves port 3001'
    cp -- "$root/original-app" app.js
    [[ ! -s $root/calls ]] || fail 'App rejection invoked an external operation'

    touch "$root/broken-node"
    run_cli 1 install "$retry_input"
    contains "$root/stderr" 'Node.js is unavailable or unusable after setup'
    nginx_calls ''
    rm -- "$root/broken-node"

    rm -- "$root/bin/node"
    ln -s "$repo/tests/fake-command.sh" "$root/bin/fnm"
    touch "$root/fail-fnm"
    run_cli 1 install "$retry_input"
    contains "$root/stderr" 'Failed to install Node.js LTS'
    run_cli 1 install "$retry_input"
    contains "$root/stderr" 'Node.js is unavailable or unusable after setup'
    nginx_calls ''
    ln -s "$repo/tests/fake-command.sh" "$root/bin/node"
    : > "$root/calls"

    sed -i "s/server_name $site www.$site;/server_name $site\n www.$site extra.example.test;/" "$available/$site"
    run_cli 1 install "$retry_input"
    contains "$root/stderr" 'differs from its install state'
    cp -- "$root/original-site" "$available/$site"
    rm -- "$root/nginx/.wdt/$site"
    run_cli 1 install "$retry_input"
    contains "$root/stderr" 'cannot reinstall sites created by older versions'
    [[ ! -s $root/calls ]] || fail 'Rejection invoked an external operation'
    cmp -- "$root/original-site" "$available/$site"
    no_staging
}

custom_app_install_and_retry() {
    printf '%s\n' 'import express from "express"' 'express().listen(3000, "127.0.0.1")' > app.js
    cp -- app.js "$root/original-app"
    run_cli 1 install "$http_input"$'n\n'
    contains "$root/stderr" 'Existing app port confirmation declined'
    [[ ! -s $root/calls ]] || fail 'Declined app triggered provisioning'
    absent "$available/$site"

    run_cli 0 install "$http_input"$'y\n'
    contains "$root/calls" 'node --check app.js'
    absent package.json
    absent node_modules
    cmp "$root/original-app" app.js
    check_site "$site" 3000

    : > "$root/calls"
    run_cli 0 install "$http_input"
    [[ $(cat -- "$root/calls") == 'node -e ' ]] || fail 'Expected only a Node runtime check'
    : > "$root/calls"
    sed -i 's/3000/3001/' app.js
    run_cli 1 install "$http_input"
    contains "$root/stderr" 'The confirmed app.js has changed'
    [[ ! -s $root/calls ]] || fail 'App rejection invoked an external operation'
    check_site "$site" 3000
}

install_rollback() {
    touch "$root/fail-nginx"
    run_cli 1 install "$http_input"
    contains "$root/stderr" 'Injected nginx failure'
    contains "$root/stderr" "Nginx configuration test failed for $site"
    absent "$available/$site"
    absent "$enabled/$site"
    nginx_calls 'sudo nginx -t'
    contains "$root/observed/nginx.site" "# WDT managed site: $site"
    [[ $(cat -- "$root/observed/nginx.link") == "$available/$site" ]]
    no_staging

    : > "$root/calls"
    run_cli 1 install "$site"$'\n3001\nn'
    contains "$root/stderr" 'Cannot verify that the existing app.js serves port 3001'
    [[ ! -s $root/calls ]] || fail 'Rejected port after rollback invoked an external operation'
    absent "$available/$site"
    absent "$enabled/$site"

    touch "$root/fail-mv"
    run_cli 1 install "$http_input"
    contains "$root/stderr" 'Cannot record install state'
    absent "$available/$site"
    absent "$enabled/$site"
    absent "$root/nginx/.wdt/$site"
    nginx_calls $'sudo nginx -t\nsudo systemctl reload nginx\nsudo nginx -t\nsudo systemctl reload nginx'

    run_cli 0 install "$http_input"
    check_site "$site" 3000
    cp -- "$available/$site" "$root/original-site"

    # Simulate interruption after the site was published but before activation completed.
    mv -- "$root/nginx/.wdt/$site" "$root/nginx/.wdt/.$site"
    : > "$root/calls"
    run_cli 0 install "$http_input"
    nginx_calls $'sudo nginx -t\nsudo systemctl reload nginx'
    absent "$root/nginx/.wdt/.$site"
    cmp "$root/original-site" "$available/$site"

    rm -- "$enabled/$site"
    : > "$root/calls"
    touch "$root/fail-systemctl"
    run_cli 1 install "$http_input"
    contains "$root/stderr" "Failed to reload Nginx for $site"
    contains "$root/stderr" "Restored the previous Nginx site files for $site."
    nginx_calls $'sudo nginx -t\nsudo systemctl reload nginx\nsudo nginx -t\nsudo systemctl reload nginx'
    cmp "$root/original-site" "$available/$site"
    cmp "$root/original-site" "$root/observed/systemctl.site"
    absent "$root/observed/systemctl.link"
    absent "$enabled/$site"
    no_staging

    # An interruption can leave the link in place along with the activation record.
    [[ -f $root/nginx/.wdt/.$site && -f $root/nginx/.wdt/$site ]]
    ln -s -- "$available/$site" "$enabled/$site"
    : > "$root/calls"
    run_cli 0 install "$http_input"
    nginx_calls $'sudo nginx -t\nsudo systemctl reload nginx'
    absent "$root/nginx/.wdt/.$site"
    cmp "$root/original-site" "$available/$site"
    check_site "$site" 3000
    no_staging
}

uninstall_rollback_and_retry() {
    run_cli 0 install "$http_input"
    rm -- "$enabled/$site"
    ln -s "../sites-available/$site" "$enabled/$site"
    cp -- "$available/$site" "$root/original-site"

    local failed_command
    for failed_command in nginx systemctl; do
        : > "$root/calls"
        touch "$root/fail-$failed_command"
        run_cli 1 uninstall "$site"$'\ny'
        contains "$root/stderr" "Injected $failed_command failure"
        contains "$root/stderr" "Restored the previous Nginx site files for $site."
        cmp "$root/original-site" "$available/$site"
        [[ $(readlink -- "$enabled/$site") == "../sites-available/$site" ]]
        if [[ $failed_command == nginx ]]; then
            nginx_calls 'sudo nginx -t'
            absent "$root/observed/nginx.site"
            absent "$root/observed/nginx.link"
        else
            nginx_calls $'sudo nginx -t\nsudo systemctl reload nginx\nsudo nginx -t\nsudo systemctl reload nginx'
            check_restored_service_state "../sites-available/$site"
        fi
        no_staging
    done

    touch "$root/fail-rm"
    run_cli 1 uninstall "$site"$'\ny'
    contains "$root/stderr" 'Cannot remove install state'
    absent "$available/$site"
    absent "$enabled/$site"
    [[ -f $root/nginx/.wdt/$site ]]

    # A foreign file at the old path cannot reserve its stale upstream port.
    printf 'server { listen 5000; }\n' > "$available/$site"
    run_cli 0 install "$other_site"$'\n3000\nn'
    check_site "$other_site" 3000
    rm -- "$available/$site"

    # Missing paths could also mean the previous process died before reload.
    : > "$root/calls"
    touch "$root/fail-nginx"
    run_cli 1 uninstall "$site"$'\ny'
    contains "$root/stderr" 'Nginx configuration test failed'
    [[ -f $root/nginx/.wdt/$site ]]
    nginx_calls 'sudo nginx -t'

    : > "$root/calls"
    run_cli 0 uninstall "$site"$'\ny'
    contains "$root/stdout" "Removed the Nginx site for $site."
    absent "$available/$site"
    absent "$enabled/$site"
    absent "$root/nginx/.wdt/$site"
    nginx_calls $'sudo nginx -t\nsudo systemctl reload nginx'
    no_staging
}

shared_renewal() {
    printf '15 2 * * * /usr/bin/backup\n' > "$root/crontab"
    cp -- "$root/crontab" "$root/expected-crontab"
    printf '0 5 * * * /usr/bin/certbot renew --quiet\n' >> "$root/expected-crontab"

    touch "$root/fail-certbot"
    run_cli 1 install "$tls_input"
    contains "$root/stderr" "Certbot failed to configure HTTPS for $site"
    check_site "$site" 3000
    absent "$root/certificates/$site"
    cmp <(printf '15 2 * * * /usr/bin/backup\n') "$root/crontab"

    cp -- "$available/$site" "$root/original-site"
    : > "$root/calls"
    printf '\n# Unexpected change while HTTPS is pending\n' >> "$available/$site"
    run_cli 1 install "$tls_input"
    contains "$root/stderr" 'differs from its install state'
    [[ ! -s $root/calls ]] || fail 'Uncertain HTTPS retry invoked an external operation'
    cp -- "$root/original-site" "$available/$site"
    touch "$root/fail-mv"
    run_cli 1 install "$tls_input"
    contains "$root/stderr" 'Cannot record install state'
    cmp "$root/original-site" "$root/observed/certbot.site"
    nginx_calls ''
    contains "$available/$site" 'listen 443 ssl; # managed by Certbot'
    cmp <(printf '15 2 * * * /usr/bin/backup\n') "$root/crontab"

    cp -- "$available/$site" "$root/https-site"
    : > "$root/calls"
    run_cli 0 install "$tls_input"
    if grep -Eq '^sudo certbot ' "$root/calls"; then
        fail 'Retry repeated completed certificate setup'
    fi
    nginx_calls ''
    absent "$root/nginx/.wdt/.$site"
    cmp "$root/https-site" "$available/$site"
    cmp "$root/expected-crontab" "$root/crontab"

    : > "$root/calls"
    run_cli 0 install "${tls_input%?}n"
    run_cli 1 install "$http_input"
    contains "$root/stderr" 'HTTPS request differs'
    run_cli 1 install "$site"$'\n443\nyowner@example.test\nn'
    contains "$root/stderr" 'Port 443 is reserved for Nginx'
    [[ $(cat -- "$root/calls") == 'node -e ' ]] || fail 'Expected only a Node runtime check'
    cmp "$root/https-site" "$available/$site"

    mkdir -- "$root/other-project"
    cd -- "$root/other-project"
    : > "$root/calls"
    run_cli 0 i "$other_site"$'\n3001\nyowner@example.test\ny'
    check_site "$other_site" 3001
    cmp "$root/expected-crontab" "$root/crontab"
    [[ $(grep '^crontab ' "$root/calls") == 'crontab -l' ]]
    cp -- "$available/$other_site" "$root/other-site"

    : > "$root/calls"
    run_cli 0 u "$site"$'\ny'
    absent "$available/$site"
    absent "$enabled/$site"
    absent "$root/nginx/.wdt/$site"
    check_site "$other_site" 3001
    [[ -f $root/nginx/.wdt/$other_site ]]
    cmp "$root/other-site" "$available/$other_site"
    cmp "$root/expected-crontab" "$root/crontab"
    cmp <(printf '%s\n' "$site" "www.$site") "$root/certificates/$site"
    cmp <(printf '%s\n' "$other_site" "www.$other_site") "$root/certificates/$other_site"
    if grep -Eq '^(sudo certbot|crontab) ' "$root/calls"; then
        fail 'Uninstall touched certificate or renewal state'
    fi
}

run_case() (
    local case_name=$1
    root="$suite/$case_name"
    available="$root/nginx/sites-available"
    enabled="$root/nginx/sites-enabled"
    mkdir -p -- "$available" "$enabled" "$root"/{bin,certbot-plugin,certificates,home,observed,project,tmp}
    touch "$root"/{calls,stdout,stderr}
    trap 'printf "\n%s failed at line %s\n" "$case_name" "$LINENO" >&2
          cat -- "$root/stdout" "$root/stderr" "$root/calls" >&2
          if [[ -f $root/unexpected ]]; then cat -- "$root/unexpected" >&2; fi' ERR
    local name
    # The CLI inherits only these commands. Unknown external commands cannot
    # fall back to the host PATH, and fake sudo never elevates privileges.
    for name in awk bash cat cmp flock grep head mkdir mktemp readlink realpath rm sha256sum stat; do
        [[ -x /usr/bin/$name ]] || fail "Missing test prerequisite /usr/bin/$name"
        ln -s "/usr/bin/$name" "$root/bin/$name"
    done
    for name in certbot crontab nginx node npm sudo whoami; do
        ln -s "$repo/tests/fake-command.sh" "$root/bin/$name"
    done
    cd -- "$root/project"
    shopt -s nullglob dotglob
    "$case_name"
    printf 'PASS: %s\n' "$case_name"
)

run_case validation
run_case cancellation_and_eof
run_case foreign_sites
run_case failed_commands_and_retry
run_case port_conflict_and_retry
run_case custom_app_install_and_retry
run_case install_rollback
run_case uninstall_rollback_and_retry
run_case shared_renewal
