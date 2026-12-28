#!/usr/bin/env bash
# Smoke + hardening tests for node (runtime and dev variants).
source "$(dirname "$0")/../../../scripts/lib-test.sh"
version="${2:?usage: test.sh <image-ref> <version> [variant]}"
variant="${3:-}"

v="$(run --entrypoint node "$IMG" --version)"
[[ "$v" == "v$version."* ]] && pass "node $v" || fail "unexpected version: $v"

if [[ "$variant" == "dev" ]]; then
  # The path a build stage takes: corepack fetches the pinned pnpm, pnpm
  # installs dev and prod dependencies and runs a script through the shell.
  out="$(run --entrypoint /bin/sh "$IMG" -c '
    set -e; mkdir -p /tmp/p && cd /tmp/p
    cat > package.json <<JSON
{"name":"t","private":true,"packageManager":"pnpm@10.8.0",
 "scripts":{"build":"node build.js && echo done"},
 "devDependencies":{"is-number":"7.0.0"}}
JSON
    echo "console.log(\"built\", require(\"is-number\")(1))" > build.js
    corepack enable
    pnpm --version
    pnpm install >/dev/null
    pnpm run build' 2>&1)" || { echo "$out"; fail "corepack/pnpm build"; }
  grep -qx '10.8.0' <<<"$out" && pass "corepack provides the pinned pnpm" || { echo "$out"; fail "pnpm version"; }
  grep -qx 'built true' <<<"$out" && grep -qx 'done' <<<"$out" \
    && pass "pnpm install and script work" || { echo "$out"; fail "pnpm build"; }
  exit 0
fi

assert_nonroot
assert_no_setuid
assert_no_shell
c="$(docker create "$IMG")"
managers="$(docker export "$c" | tar -tf - | grep -E '(^|/)(apk|npm|npx|corepack|pnpm|yarn)$' || true)"
docker rm "$c" >/dev/null
[[ -z "$managers" ]] && pass "no package manager" || fail "package manager present: $managers"
[[ "$(run "$IMG" -p 'new Intl.NumberFormat("de-DE").format(1234.5)')" == "1.234,5" ]] \
  && pass "full ICU data" || fail "ICU data incomplete"

# Serve with a read-only rootfs and no capabilities; check health with node.
app="$(mktemp -d)"; chmod 755 "$app"
cat >"$app/server.js" <<'JS'
const server = require("http").createServer((_, res) => res.end("ok " + process.pid));
server.listen(3000, "0.0.0.0");
process.on("SIGTERM", () => server.close(() => { console.log("drained"); process.exit(0); }));
JS
chmod 644 "$app/server.js"
cid="$(docker run -d --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
  -v "$app:/app:ro" "$IMG" server.js)"
trap 'docker rm -f "$cid" >/dev/null; rm -rf "$app"' EXIT
health() { docker exec "$cid" node -e \
  'fetch("http://127.0.0.1:3000/").then(r => r.text()).then(console.log).catch(() => process.exit(1))'; }
got=""
for _ in $(seq 1 20); do got="$(health 2>/dev/null)" && break; sleep 0.5; done
[[ "$got" == "ok 1" ]] && pass "serves as PID 1, health check with node (read-only rootfs, no capabilities)" \
  || { docker logs "$cid"; fail "server: '$got'"; }
docker stop -t 10 "$cid" >/dev/null
[[ "$(docker inspect "$cid" --format '{{.State.ExitCode}}')" == 0 && "$(docker logs "$cid")" == drained ]] \
  && pass "SIGTERM reaches node" || fail "no clean stop on SIGTERM"
