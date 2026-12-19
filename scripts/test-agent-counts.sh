#!/bin/bash
# Exercise the actual watcher against disposable local state, without pmset.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp" T3CODE_HOME="$tmp/t3 home" GARY_TOOLS_DATA_DIR="$tmp/gary"
export PATH="$tmp:/usr/bin:/bin"
mkdir -p "$T3CODE_HOME/userdata"
db="$T3CODE_HOME/userdata/statev2.sqlite"
runtime="$T3CODE_HOME/userdata/server-runtime.json"
cat > "$tmp/herdr" <<'STUB'
#!/bin/bash
echo "${HERDR_RESPONSE:-}"
STUB
chmod +x "$tmp/herdr"
check() {
  actual=$(/bin/bash scripts/lidguard.sh --agent-counts)
  [ "$actual" = "$1" ] || { echo "$2: expected $1, got $actual"; exit 1; }
}
check '0 0 0' missing
printf '{"pid":%s,"startedAt":"2026-01-01T00:00:00.000Z"}' "$$" > "$runtime"
sqlite3 "$db" <<'SQL'
CREATE TABLE orchestration_v2_projection_threads(thread_id, archived_at, deleted_at);
CREATE TABLE orchestration_v2_projection_runs(thread_id, status, requested_at DEFAULT '2026-02-01', completed_at);
CREATE TABLE orchestration_v2_projection_runtime_requests(thread_id, status, created_at, resolved_at);
INSERT INTO orchestration_v2_projection_threads VALUES (1,NULL,NULL),(2,NULL,NULL),(3,'archived',NULL),(4,NULL,'deleted'),(5,NULL,NULL),(6,NULL,NULL);
INSERT INTO orchestration_v2_projection_runs(thread_id,status) VALUES (1,'running'),(2,'running'),(3,'running'),(4,'running'),(5,'completed'),(6,'running');
UPDATE orchestration_v2_projection_runs SET requested_at='2025-12-01' WHERE thread_id=6;
INSERT INTO orchestration_v2_projection_runtime_requests VALUES (2,'pending','2026-02-02',NULL);
SQL
check '1 1 1' active-and-waiting
sqlite3 "$db" "UPDATE orchestration_v2_projection_runtime_requests SET resolved_at='2026-02-03'"
check '2 0 2' resumed
export HERDR_RESPONSE='{"result":{"agents":[{"agent_status":"working"},{"agent_status":"blocked"}]}}'
check '3 1 2' combined
sqlite3 "$db" "UPDATE orchestration_v2_projection_runs SET status='completed' WHERE thread_id IN (1,2)"
check '1 1 0' finished
sqlite3 "$db" "UPDATE orchestration_v2_projection_runs SET status='running' WHERE thread_id=1"
sed -i '' 's/"pid":[0-9]*/"pid":99999999/' "$runtime"
check '1 1 0' dead-server
printf '{"pid":%s,"startedAt":"2026-01-01T00:00:00.000Z"}' "$$" > "$runtime"
sqlite3 "$db" 'DROP TABLE orchestration_v2_projection_runs'
check '1 1 0' unknown-schema
echo "Sleep Guard agent checks passed"
