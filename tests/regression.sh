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
        WDT_TEST_ROOT="$root" WDT_TEST_SITE="$site" bash "$suite/wdt" "$command" \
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
    [[ $(cat -- "$root/calls") == 'npm init -y' ]]
    absent app.js
    absent "$available/$site"

    # Hide the Nginx discovery command to exercise package setup.
    rm -- "$root/bin/nginx"
    touch "$root/fail-apt-get"
    run_cli 1 install "$http_input"
    contains "$root/stderr" 'Failed to install package nginx'
    absent "$available/$site"
    absent "$enabled/$site"
    absent app.js
    [[ -d node_modules/express ]]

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
    touch "$root/busy-port-3001"
    run_cli 0 install "$retry_input"
    cmp -- "$root/original-app" app.js
    check_site "$site" 3001
    no_staging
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

    run_cli 0 install "$http_input"
    check_site "$site" 3000
    printf '\n# Local site configuration\n' >> "$available/$site"
    cp -- "$available/$site" "$root/original-site"

    : > "$root/calls"
    touch "$root/fail-systemctl"
    run_cli 1 install "$http_input"
    contains "$root/stderr" "Failed to reload Nginx for $site"
    contains "$root/stderr" "Restored the previous Nginx site files for $site."
    nginx_calls $'sudo nginx -t\nsudo systemctl reload nginx\nsudo nginx -t\nsudo systemctl reload nginx'
    check_restored_service_state "$available/$site"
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

    run_cli 0 uninstall "$site"$'\ny'
    contains "$root/stdout" "Removed the Nginx site for $site."
    absent "$available/$site"
    absent "$enabled/$site"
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

    run_cli 0 install "$tls_input"
    check_site "$site" 3000
    cmp "$root/expected-crontab" "$root/crontab"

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
    check_site "$other_site" 3001
    cmp "$root/other-site" "$available/$other_site"
    cmp "$root/expected-crontab" "$root/crontab"
    cmp <(printf '%s\n' "$site" "www.$site") "$root/certificates/$site"
    cmp <(printf '%s\n' "$other_site" "www.$other_site") "$root/certificates/$other_site"
    if grep -Eq '^(sudo certbot|crontab) ' "$root/calls"; then
        fail 'Uninstall touched certificate or renewal state'
    fi
}

run_case() (
    root="$suite/$1"
    available="$root/nginx/sites-available"
    enabled="$root/nginx/sites-enabled"
    mkdir -p -- "$available" "$enabled" "$root"/{bin,certbot-plugin,certificates,home,observed,project,tmp}
    touch "$root"/{calls,stdout,stderr}
    trap 'printf "\n%s failed at line %s\n" "$1" "$LINENO" >&2
          cat -- "$root/stdout" "$root/stderr" "$root/calls" >&2
          if [[ -f $root/unexpected ]]; then cat -- "$root/unexpected" >&2; fi' ERR
    local name
    # The CLI inherits only these commands. Unknown external commands cannot
    # fall back to the host PATH, and fake sudo never elevates privileges.
    for name in awk bash cat flock grep head mkdir mktemp readlink realpath rm stat; do
        [[ -x /usr/bin/$name ]] || fail "Missing test prerequisite /usr/bin/$name"
        ln -s "/usr/bin/$name" "$root/bin/$name"
    done
    for name in certbot crontab nginx node npm sudo whoami; do
        ln -s "$repo/tests/fake-command.sh" "$root/bin/$name"
    done
    cd -- "$root/project"
    shopt -s nullglob dotglob
    "$1"
    printf 'PASS: %s\n' "$1"
)

run_case validation
run_case cancellation_and_eof
run_case foreign_sites
run_case failed_commands_and_retry
run_case port_conflict_and_retry
run_case install_rollback
run_case uninstall_rollback_and_retry
run_case shared_renewal
