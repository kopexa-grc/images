#!/usr/bin/env bash
# Smoke + hardening tests for php-apache (runtime and dev variants).
source "$(dirname "$0")/../../../scripts/lib-test.sh"
variant="${3:-}"

# Command output is read into variables before it is searched: `cmd | grep -q`
# closes the pipe at the first match, cmd then fails with "broken pipe" and
# pipefail reports that as a failed test.
modules="$(run --entrypoint /usr/bin/php "$IMG" -m)"
for ext in apcu bcmath ctype curl dom exif fileinfo gd iconv intl mbstring mysqli \
           openssl pcntl PDO pdo_mysql posix redis SimpleXML sockets sodium xml zip "Zend OPcache"; do
  grep -qx "$ext" <<<"$modules" || fail "php extension missing: $ext"
done
pass "php extensions present"
syntax="$(run --entrypoint /usr/bin/httpd "$IMG" -t -f /etc/kopexa/httpd/httpd.conf 2>&1 || true)"
grep -q "Syntax OK" <<<"$syntax" \
  && pass "httpd config valid" || fail "httpd -t failed"

if [[ "$variant" == "dev" ]]; then
  run --entrypoint /usr/bin/composer "$IMG" --version >/dev/null && pass "composer works"
  run --entrypoint /usr/bin/node "$IMG" --version >/dev/null && pass "node works"
  out="$(run --entrypoint /bin/sh "$IMG" -c '
    set -e; mkdir /tmp/p && cd /tmp/p
    npm --version; npx --version
    echo "{\"name\":\"t\",\"private\":true,\"dependencies\":{\"is-number\":\"7.0.0\"}}" > package.json
    npm install --package-lock-only --no-audit --no-fund
    npm ci --no-audit --no-fund
    node -e "require(\"is-number\")"
    corepack enable; pnpm --version' 2>&1)" \
    && pass "corepack provides pnpm and npm" || { echo "$out"; fail "corepack"; }
  exit 0
fi

assert_nonroot
assert_no_setuid
assert_no_shell

# Serve a page with a read-only rootfs, all caps dropped.
www="$(mktemp -d)"; chmod 755 "$www"
echo '<?php echo "ok ", PHP_VERSION;' >"$www/index.php"
echo 'secret' >"$www/.env"
chmod 644 "$www"/index.php "$www"/.env
cid="$(docker run -d --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
  -v "$www:/app/public:ro" -p 127.0.0.1::8080 "$IMG")"
trap 'docker rm -f "$cid" >/dev/null; rm -rf "$www"' EXIT
port="$(docker port "$cid" 8080/tcp | head -1 | sed 's/.*://')"
for _ in $(seq 1 20); do curl -fs "localhost:$port/healthz" >/dev/null && break; sleep 0.5; done

code() { curl -s -o /dev/null -w '%{http_code}' -X "${2:-GET}" "localhost:$port$1"; }
[[ "$(curl -s "localhost:$port/")" == ok\ 8.* ]] && pass "serves PHP" || { docker logs "$cid"; fail "PHP not served"; }
[[ "$(code /healthz)" == 200 ]] && pass "/healthz 200" || fail "/healthz"
[[ "$(code /.env)" == 403 ]] && pass "dotfiles denied" || fail "dotfile served"
[[ "$(code / TRACE)" == 405 ]] && pass "TRACE disabled" || fail "TRACE allowed"
[[ "$(code / PROPFIND)" == 403 ]] && pass "uncommon methods denied" || fail "PROPFIND allowed"
headers="$(curl -sI "localhost:$port/")"
grep -qi '^server: apache\s*$' <<<"$headers" && pass "no version in Server header" || fail "Server header leaks version"
! grep -qi '^x-powered-by' <<<"$headers" && pass "no X-Powered-By" || fail "X-Powered-By present"

# Sessions: files by default, Redis/Valkey when configured (shared between replicas).
[[ "$(run --entrypoint /usr/bin/php "$IMG" -r 'echo ini_get("session.save_handler"), " ", ini_get("session.save_path");')" == "files /tmp" ]] \
  && pass "sessions default to files in /tmp" || fail "session defaults"
net="php-session-test-$$"
docker network create "$net" >/dev/null
docker run -d --rm --name "$net-valkey" --network "$net" "${VALKEY_TEST_IMAGE:-valkey/valkey:9.0-alpine}" valkey-server --requirepass s3cret >/dev/null
sleep 2
got="$(run --network "$net" -e PHP_SESSION_SAVE_HANDLER=redis -e "PHP_SESSION_SAVE_PATH=tcp://$net-valkey:6379?auth=s3cret" \
  --entrypoint /usr/bin/php "$IMG" -r 'session_start(); $id = session_id(); $_SESSION["n"] = 42; session_write_close();
    $_SESSION = []; session_id($id); session_start(); echo $_SESSION["n"] ?? "lost";' 2>&1 || true)"
docker rm -f "$net-valkey" >/dev/null 2>&1; docker network rm "$net" >/dev/null 2>&1
[[ "$got" == 42 ]] && pass "sessions in Valkey (php-redis)" || fail "redis sessions: $got"

