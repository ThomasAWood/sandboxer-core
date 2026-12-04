#!/usr/bin/env bash
# Run only inside a disposable, network-disabled MySQL sandbox image. Exercise
# independent rows/identities, executable stored objects after clone/restart,
# locked schema-only definer accounts, obsolete artifacts and failed-copy recovery.
set -Eeuo pipefail
trap 'printf "mysql baseline test failed at line %s\n" "$LINENO" >&2' ERR
scripts=/opt/sandboxer/scripts
prepare="$scripts/db/prepare-mysql-baseline.sh"
clone="$scripts/db/clone-mysql-baseline.sh"
root=/opt/sandboxer/mysql-baselines
work=$(mktemp -d /tmp/prepared-proof.XXXXXXXX)
chmod 755 "$work"
cd "$work"
cat >seed.sql <<'SQL'
CREATE TABLE example(id INT PRIMARY KEY);
INSERT INTO example VALUES(1);
CREATE TABLE insert_audit(id INT PRIMARY KEY);
CREATE VIEW example_view AS SELECT id FROM example;
CREATE PROCEDURE insert_example(IN next_id INT) INSERT INTO example VALUES(next_id);
CREATE FUNCTION example_count() RETURNS INT READS SQL DATA RETURN (SELECT COUNT(*) FROM example);
CREATE TRIGGER example_insert AFTER INSERT ON example FOR EACH ROW INSERT INTO insert_audit VALUES(NEW.id);
CREATE TABLE event_audit(ticks INT NOT NULL);
INSERT INTO event_audit VALUES(0);
CREATE EVENT example_event ON SCHEDULE EVERY 1 SECOND DISABLE DO UPDATE event_audit SET ticks=ticks+1;
SQL
key=$("$prepare" "$root" demo seed.sql)
[[ $("$prepare" --key "$root" demo seed.sql) == "$key" ]]
[[ $("$prepare" --key "$root" other seed.sql) != "$key" ]]
cp seed.sql another.sql; echo '-- next revision' >>another.sql
[[ $("$prepare" --key "$root" demo another.sql) != "$key" ]]
manifest="$root/$key/manifest.json"
# A key from the former recipe must fail even if its content checksum matches.
old_inputs=$(jq -cS '.inputs | .format=1' "$manifest")
old_key=$(printf '%s' "$old_inputs" | sha256sum | cut -d ' ' -f 1)
[[ "$old_key" != "$key" ]]
cp -a "$root/$key" "$root/$old_key"
jq --arg key "$old_key" --argjson inputs "$old_inputs" '.key=$key | .inputs=$inputs' "$manifest" > "$root/$old_key/manifest.json"
if "$clone" "$old_key" demo "$work/obsolete/mysql"; then exit 1; fi
[[ ! -e obsolete/mysql ]]

# A foreign/dangling DEFINER must never yield a published artifact.
printf "CREATE DEFINER='missing'@'localhost' VIEW bad_view AS SELECT 1 AS value;\n" > bad.sql
bad_key=$("$prepare" --key "$root" demo bad.sql)
if "$prepare" "$root" demo bad.sql >bad.out 2>bad.err; then exit 1; fi
[[ ! -e "$root/$bad_key" && ! -e "$root/.$bad_key.partial" && -s bad.err ]]
mkdir -p one/.mysql-prepared.partial one/mysql two
touch one/.mysql-prepared.partial/interrupted
"$clone" "$key" demo "$work/one/mysql" & first=$!
"$clone" "$key" demo "$work/one/mysql" & second=$!
wait "$first"; wait "$second"
[[ ! -e one/.mysql-prepared.partial && ! -e one/mysql/interrupted && ! -e one/mysql/auto.cnf ]]
"$clone" "$key" demo "$work/two/mysql"
if "$clone" "$key" wrong "$work/wrong/mysql"; then exit 1; fi
[[ ! -e wrong/mysql ]]
mkdir -p unknown/mysql; echo keep >unknown/mysql/existing
if "$clone" "$key" demo "$work/unknown/mysql"; then exit 1; fi
[[ $(cat unknown/mysql/existing) == keep ]]
cp "$manifest" original.json
jq '.inputs.mysql_version="0.0.0"' original.json > "$manifest"
if "$clone" "$key" demo "$work/incompatible/mysql"; then exit 1; fi
[[ ! -e incompatible/mysql ]]
cat original.json > "$manifest"
# A truncated physical file must never be published, even with valid inputs.
printf x >"$root/$key/data/unexpected"
if "$clone" "$key" demo "$work/corrupt/mysql"; then exit 1; fi
[[ ! -e corrupt/mysql && ! -e corrupt/.mysql-prepared.partial ]]
rm "$root/$key/data/unexpected"

export SANDBOXER_PLAN="$work/plan.json" SANDBOXER_SCRIPTS="$scripts" SANDBOXER_DB_USER=app
export SANDBOXER_DB_PASSWORD="synthetic'quote\\slash"
jq -n --arg key "$key" '{project:"demo",database:{driver:"mysql",name:"demo",prepared_baseline:$key}}' > "$SANDBOXER_PLAN"
export MYSQL_UNIX_PORT="$work/mysql.sock"
client=(mysql --no-defaults --protocol=socket --socket="$MYSQL_UNIX_PORT" --batch --skip-column-names)
pid=
trap '[[ -z "$pid" ]] || { kill "$pid" 2>/dev/null || true; wait "$pid" || true; }' EXIT
start() {
  # The socket and pid are outside every datadir.
  install -d -o mysql -g mysql "$work/runtime"
  MYSQL_UNIX_PORT="$work/runtime/mysql.sock"
  client=(mysql --no-defaults --protocol=socket --socket="$MYSQL_UNIX_PORT" --batch --skip-column-names)
  mysqld --no-defaults --user=mysql --datadir="$work/$1/mysql" --socket="$MYSQL_UNIX_PORT" \
    --pid-file="$work/runtime/mysql.pid" --log-error="$work/runtime/mysql.log" \
    --skip-networking --mysqlx=OFF --skip-log-bin &
  pid=$!
  for ((i=0; i<200; i++)); do
    if "${client[@]}" -uroot -e 'SELECT 1' >/dev/null 2>&1; then return; fi
    kill -0 "$pid"; sleep .1
  done
  return 1
}
stop() {
  mysqladmin --no-defaults --protocol=socket --socket="$MYSQL_UNIX_PORT" -uroot shutdown
  wait "$pid"; pid=
}
rows() { MYSQL_PWD="$SANDBOXER_DB_PASSWORD" "${client[@]}" -uapp demo -e 'SELECT COUNT(*) FROM example'; }
app_sql() { MYSQL_PWD="$SANDBOXER_DB_PASSWORD" "${client[@]}" -uapp demo -e "$1"; }
check_objects() {
  local expected=$1 ticks=0
  [[ $(app_sql 'SELECT COUNT(*) FROM example_view') == "$expected" ]]
  [[ $(app_sql 'SELECT example_count()') == "$expected" ]]
  [[ $("${client[@]}" -uroot -e "SELECT account_locked FROM mysql.user WHERE User='seed_loader' AND Host='localhost'") == Y ]]
  [[ $("${client[@]}" -uroot -e "SELECT LENGTH(authentication_string) FROM mysql.user WHERE User='seed_loader' AND Host='localhost'") == 0 ]]
  [[ $("${client[@]}" -uroot -e "SELECT COUNT(*) FROM information_schema.USER_PRIVILEGES WHERE GRANTEE=\"'seed_loader'@'localhost'\" AND PRIVILEGE_TYPE <> 'USAGE'") == 0 ]]
  [[ $("${client[@]}" -uroot -e "SELECT COUNT(*) FROM information_schema.SCHEMA_PRIVILEGES WHERE GRANTEE=\"'seed_loader'@'localhost'\" AND TABLE_SCHEMA <> 'demo'") == 0 ]]
  if "${client[@]}" --skip-password -useed_loader -e 'SELECT 1' >/dev/null 2>&1; then exit 1; fi
  # Root enables scheduling while preserving the object's original definer.
  "${client[@]}" -uroot demo -e "UPDATE event_audit SET ticks=0; SET GLOBAL event_scheduler=ON; ALTER DEFINER='seed_loader'@'localhost' EVENT example_event ENABLE;"
  for ((attempt=0; attempt<100; attempt++)); do
    ticks=$(app_sql 'SELECT ticks FROM event_audit')
    [[ "$ticks" -gt 0 ]] && break
    sleep .1
  done
  "${client[@]}" -uroot demo -e "ALTER DEFINER='seed_loader'@'localhost' EVENT example_event DISABLE; SET GLOBAL event_scheduler=OFF;"
  [[ "$ticks" -gt 0 ]]
}

start one
uuid=$("${client[@]}" -uroot -e 'SELECT @@server_uuid')
[[ $("${client[@]}" -uroot -e "SELECT COUNT(*) FROM mysql.user WHERE User='app'") == 0 ]]
"$scripts/db/mysql.sh" provision
[[ $(rows) == 1 ]]
if SANDBOXER_DB_USER=seed_loader "$scripts/db/mysql.sh" provision >/dev/null 2>&1; then exit 1; fi
check_objects 1
app_sql 'CALL insert_example(2)'
[[ $(app_sql 'SELECT COUNT(*) FROM insert_audit WHERE id=2') == 1 ]]
SANDBOXER_DB_PASSWORD=rotated
"$scripts/db/mysql.sh" provision
[[ $(rows) == 2 ]]
stop
# A new baseline key cannot overwrite an already initialized volume.
"$clone" "$(printf '%064d' 0)" demo "$work/one/mysql"
start two
[[ $("${client[@]}" -uroot -e 'SELECT @@server_uuid') != "$uuid" ]]
"$scripts/db/mysql.sh" provision
[[ $(rows) == 1 ]]
check_objects 1
stop
start one
[[ $("${client[@]}" -uroot -e 'SELECT @@server_uuid') == "$uuid" && $(rows) == 2 ]]
check_objects 2
app_sql 'CALL insert_example(3)'
[[ $(app_sql 'SELECT COUNT(*) FROM insert_audit WHERE id=3') == 1 && $(rows) == 3 ]]
stop
[[ $("$prepare" "$root" demo seed.sql) == "$key" ]]
echo "Verified two private MySQL servers, independent rows and identities, and interrupted-copy recovery."
echo "Verified stored views, routines, triggers and events after clone/restart; locked schema-only definer, obsolete keys and foreign definers."
