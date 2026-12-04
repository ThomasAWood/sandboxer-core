#!/usr/bin/env bash
# The host sends current build definitions over stdin, never in process args.
# Keep immutable boot/runtime settings, but do not build from stale config after
# someone edits sandboxer.yaml. The temporary plan belongs only to this call.
set -euo pipefail
label=${1:?usage: reload-static.sh LABEL}
scripts=${SANDBOXER_SCRIPTS:-/opt/sandboxer/scripts}
boot_plan=${SANDBOXER_PLAN:-/sandboxer/plan.json}
build_umask=$(umask)
umask 077
reload_dir=$(mktemp -d "${SANDBOXER_RUN:-/run/sandboxer}/reload-static.XXXXXXXX")
trap 'rm -rf -- "$reload_dir"' EXIT
trap 'exit 1' HUP INT TERM
cat > "$reload_dir/request.json"
jq -e 'type == "object" and (.services | type == "array") and (.env | type == "object")' "$reload_dir/request.json" >/dev/null
jq --slurpfile request "$reload_dir/request.json" \
  '.services = $request[0].services | .env = $request[0].env' \
  "$boot_plan" > "$reload_dir/plan.json"
export SANDBOXER_PLAN="$reload_dir/plan.json"
# docker exec normally has no computed environment, but an embedder may have
# supplied this flag. Always derive it from this invocation's current plan.
unset SANDBOXER_ENV_READY
# The plan remains private, but the project's own build must retain the caller's
# normal file permissions (for example 0644 assets served by a separate user).
umask "$build_umask"
"$scripts/build-static.sh" "$label"
