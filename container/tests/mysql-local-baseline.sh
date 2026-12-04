#!/usr/bin/env bash
# Disposable-container integration: cache misses, hits, isolated writable copies,
# and seed invalidation. No source database or runtime credentials are captured.
set -Eeuo pipefail
trap 'printf "local MySQL baseline fixture failed at line %s\n" "$LINENO" >&2' ERR
scripts=/opt/sandboxer/scripts
work=$(mktemp -d /tmp/local-baseline-test.XXXXXXXX)
chmod 755 "$work"
cd "$work"
printf 'CREATE TABLE example(id INT PRIMARY KEY); INSERT INTO example VALUES(1); CREATE VIEW example_view AS SELECT id FROM example;\n' > seed.sql
zstd -q seed.sql -o seed.sql.zst
export SANDBOXER_PLAN="$work/plan.json" SANDBOXER_SCRIPTS="$scripts" SANDBOXER_DB_USER=app
export SANDBOXER_DB_PASSWORD=first-private-password
jq -n --arg seed "$work/seed.sql.zst" '{project:"demo",database:{driver:"mysql",name:"demo",cache_baseline:true,seed:{path:$seed}}}' > "$SANDBOXER_PLAN"
init() {
  export SANDBOXER_STATE="$work/$1" SANDBOXER_RUN="$work/run-$1"
  "$scripts/db/mysql-init.sh"
  if [[ "${2:-true}" == true ]]; then
    test -f "$SANDBOXER_RUN/mysql-local-baseline"
  else
    test ! -e "$SANDBOXER_RUN/mysql-local-baseline"
  fi
}
start=$(date +%s%3N)
init one
cold=$(($(date +%s%3N) - start))
start=$(date +%s%3N)
init two
warm=$(($(date +%s%3N) - start))
# Obsolete local recipes must fail direct cloning, not merely produce a new key.
cache=/opt/sandboxer/local-mysql-baselines
key=$("$scripts/db/prepare-mysql-baseline.sh" --key --local-dump "$cache" demo seed.sql.zst)
manifest="$cache/$key/manifest.json"
old_inputs=$(jq -cS '.inputs | .format=2' "$manifest")
old_key=$(printf '%s' "$old_inputs" | sha256sum | cut -d ' ' -f 1)
[[ "$old_key" != "$key" && $(jq -r .inputs.format "$manifest") == 4 ]]
cp -a "$cache/$key" "$cache/$old_key"
jq --arg key "$old_key" --argjson inputs "$old_inputs" '.key=$key | .inputs=$inputs' "$manifest" > "$cache/$old_key/manifest.json"
if SANDBOXER_MYSQL_BASELINES="$cache" "$scripts/db/clone-mysql-baseline.sh" "$old_key" demo "$work/obsolete/mysql"; then exit 1; fi
[[ ! -e "$work/obsolete/mysql" ]]
[[ ! -e "$work/one/data/mysql/auto.cnf" && ! -e "$work/two/data/mysql/auto.cnf" ]]
pid=
trap '[[ -z "$pid" ]] || { kill "$pid" 2>/dev/null || true; wait "$pid" || true; }' EXIT
boot() {
  export SANDBOXER_STATE="$work/$1" SANDBOXER_RUN="$work/run-$1"
  install -d -o mysql -g mysql "$work/runtime"
  export MYSQL_UNIX_PORT="$work/runtime/mysql.sock"
  client=(mysql --no-defaults --protocol=socket --socket="$MYSQL_UNIX_PORT" --batch --skip-column-names)
  mysqld --no-defaults --user=mysql --datadir="$work/$1/data/mysql" --socket="$MYSQL_UNIX_PORT" \
    --pid-file="$work/runtime/mysql.pid" --log-error="$work/runtime/mysql.log" \
    --skip-networking --mysqlx=OFF --skip-log-bin &
  pid=$!
  for ((i=0; i<200; i++)); do
    if "${client[@]}" -uroot -e 'SELECT 1' >/dev/null 2>&1; then break; fi
    kill -0 "$pid"; sleep .1
  done
  "$scripts/db/mysql.sh" provision
}
stop() {
  mysqladmin --no-defaults --protocol=socket --socket="$MYSQL_UNIX_PORT" -uroot shutdown
  wait "$pid"; pid=
}
rows() { MYSQL_PWD="$SANDBOXER_DB_PASSWORD" "${client[@]}" -uapp demo -e 'SELECT COUNT(*) FROM example_view'; }
boot one
uuid=$("${client[@]}" -uroot -e 'SELECT @@server_uuid')
[[ $(rows) == 1 ]]
MYSQL_PWD="$SANDBOXER_DB_PASSWORD" "${client[@]}" -uapp demo -e 'INSERT INTO example VALUES(2)'
stop
SANDBOXER_DB_PASSWORD=second-private-password
boot two
[[ $(rows) == 1 && $("${client[@]}" -uroot -e 'SELECT @@server_uuid') != "$uuid" ]]
[[ $("${client[@]}" -uroot -e "SELECT account_locked FROM mysql.user WHERE User='seed_loader' AND Host='localhost'") == Y ]]
if MYSQL_PWD=first-private-password "${client[@]}" -uapp demo -e 'SELECT 1' >/dev/null 2>&1; then exit 1; fi
stop
printf 'INSERT INTO example VALUES(3);\n' >> seed.sql
zstd -q -f seed.sql -o seed.sql.zst
# Two fresh sandboxes requesting the same changed seed share one atomic cache
# publication, but receive different writable data directories.
init three & third=$!
init four & fourth=$!
wait "$third"; wait "$fourth"
boot three
[[ $(rows) == 2 ]]
stop
boot four
[[ $(rows) == 2 ]]
stop
# Restart preserves the old clone even after the seed changes.
init one
boot one
[[ $(rows) == 2 && $("${client[@]}" -uroot -e 'SELECT @@server_uuid') == "$uuid" ]]
stop
printf 'Verified local cache miss/hit, changed-seed invalidation, private data/credentials/identity; cold=%sms warm=%sms\n' "$cold" "$warm"
# An explicit foreign definer cannot be prepared by the schema-scoped loader.
# Preserve the ordinary root restore behavior, its objects, and a visible warning.
printf "CREATE TABLE example(id INT PRIMARY KEY); INSERT INTO example VALUES(1); CREATE DEFINER='root'@'localhost' VIEW example_view AS SELECT id FROM example;\n" > seed.sql
zstd -q -f seed.sql -o seed.sql.zst
failed_key=$("$scripts/db/prepare-mysql-baseline.sh" --key --local-dump "$cache" demo seed.sql.zst)
init fallback false >fallback.log 2>&1
grep -q 'database cache unavailable; using ordinary isolated SQL restore' fallback.log
[[ ! -e "$cache/$failed_key" && ! -e "$cache/.$failed_key.partial" ]]
boot fallback
[[ $(rows) == 1 && $("${client[@]}" -uroot -e "SELECT DEFINER FROM information_schema.VIEWS WHERE TABLE_SCHEMA='demo' AND TABLE_NAME='example_view'") == root@localhost ]]
stop
printf 'Verified local default-definer views, obsolete local keys and visible foreign-definer restore fallback.\n'
