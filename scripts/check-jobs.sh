#!/usr/bin/env bash
# For postgres, provide an empty database matching files() in
# examples/orders/src/setup.shiki and TEHAI_PG_PASSWORD.
# Pass native as the second argument to test a native executable.
set -euo pipefail
cd "$(dirname "$0")/.."
dialect=${1:-sqlite}
mode=${2:-interpreter}
app=examples/orders
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
case $dialect in
  sqlite) sql() { sqlite3 -batch -bail -init /dev/null "$tmp/app.sqlite3" "$1"; } ;;
  postgres)
    export PGPASSWORD=${TEHAI_PG_PASSWORD:?set the password of the tehai role}
    sql() { psql -X -q -A -t -v ON_ERROR_STOP=1 -h 127.0.0.1 -U tehai -d tehai -c "$1"; }
    ;;
  *) echo "usage: $0 [sqlite|postgres] [interpreter|native]" >&2; exit 2 ;;
esac
setup=$(shiki run "$app" --locked -- setup "$dialect")
printf '%s\n' "${setup%%$'\n'*}" > "$tmp/policy.json"
# Fails without changes when the tables already exist.
sql "${setup#*$'\n'}"
shiki check "$app" --locked --policy "$tmp/policy.json"
case $mode in
  interpreter) run() { shiki run "$app" --locked --policy "$tmp/policy.json" -- "$@"; } ;;
  native)
    shiki build "$app" --locked --target native -o "$tmp/orders"
    run() { "$tmp/orders" --policy "$tmp/policy.json" -- "$@"; }
    ;;
  *) echo "usage: $0 [sqlite|postgres] [interpreter|native]" >&2; exit 2 ;;
esac
expect() {
  if [[ $2 != "$3" ]]; then
    echo "$dialect: $1: expected <$2>, got <$3>" >&2
    exit 1
  fi
}

run verify

# One process takes a job and exits. Three others start together and share the rest.
run place 120
expect 'worker that vanished' 'vanished with attempt 1' "$(run vanish)"
start=$(( $(date +%s) * 1000 + 15000 ))
pids=()
for name in a b c; do
  run work "$name" "$start" > "$tmp/$name" &
  pids+=($!)
done
ok=1
for pid in "${pids[@]}"; do wait "$pid" || ok=0; done
[[ $ok == 1 ]]
cat "$tmp"/[abc]
expect 'orders delivered' 120 "$(sql 'SELECT count(DISTINCT number) FROM deliveries')"
expect 'deliveries without duplicates' 120 "$(sql 'SELECT count(*) FROM deliveries')"
expect 'workers that took part' 3 "$(sql 'SELECT count(DISTINCT worker) FROM deliveries')"
expect 'finished jobs' 120 "$(sql "SELECT count(*) FROM tehai_jobs WHERE queue = 'mail' AND state = 'done'")"
expect 'job taken over from the vanished worker' 1 "$(sql "SELECT count(*) FROM tehai_jobs WHERE queue = 'mail' AND attempt = 2")"
echo "$dialect $mode jobs OK"
