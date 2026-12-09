#!/bin/bash
# One-container Stack for Railway: API, browser gateway, agent worker and a periodic jobs sweep
# share /opt/stack/storage (a Railway volume). Postgres is a separate Railway service.
set -euo pipefail
# Railway mounts volumes as root (RAILWAY_RUN_UID=0): fix ownership once, then run as the image user.
if [ "$(id -u)" = 0 ]; then
    chown stack:stack /opt/stack/storage
    find /opt/stack/storage -xdev ! -user stack -exec chown stack:stack {} +
    exec setpriv --reuid=stack --regid=stack --init-groups env HOME=/home/stack /bin/bash "$0" "$@"
fi
cd /opt/stack
JAC=/opt/stack/scripts/jac
mkdir -p storage/agents storage/discovery
umask 077
# Deployment config comes from a Railway variable, never from a client.
if [ -n "${STACK_AGENT_CONFIG_JSON:-}" ]; then printf '%s' "$STACK_AGENT_CONFIG_JSON" > storage/agents/config.json; fi
[ -s storage/discovery/worker-token ] || python3 -c 'import secrets; print(secrets.token_urlsafe(48))' > storage/discovery/worker-token
export STACK_AGENT_CONFIG=/opt/stack/storage/agents/config.json STACK_WORKER_API=http://127.0.0.1:8000
export JAC_SERVE_DOCS=false JAC_SERVE_GRAPH=false STACK_LINKEDIN_ENABLED=0

"$JAC" run --no-client --workers 1 --host 127.0.0.1 --port 8000 Stack &
for _ in $(seq 300); do
    python3 -c "from urllib.request import urlopen; import json; assert json.load(urlopen('http://127.0.0.1:8000/function/health', data=b'{}', timeout=3))['data']['result']['status'] == 'ok'" 2>/dev/null && break
    sleep 2
done
# Operator aid: STACK_PRINT_INVITE=1 prints one beta invite to the (private) deploy log.
if [ "${STACK_PRINT_INVITE:-0}" = 1 ]; then
    python3 -c "import json,os,urllib.request as u; r=u.Request('http://127.0.0.1:8000/function/agent_invite', json.dumps({'token':os.environ['STACK_AGENT_WORKER_TOKEN']}).encode(), {'content-type':'application/json'}); print('STACK_INVITE', json.load(u.urlopen(r))['data']['result']['invite'], flush=True)" || echo 'invite failed' >&2
fi
STACK_GATEWAY_BIND=0.0.0.0 STACK_GATEWAY_PORT="${PORT:-8080}" "$JAC" run --no-serve scripts/gateway-service.jac &
for _ in $(seq "${STACK_WORKER_REPLICAS:-2}"); do "$JAC" run --no-serve scripts/agent-worker.jac & done
# Jobs sweep at start, then every STACK_SWEEP_HOURS (default 12).
( while true; do "$JAC" run --no-serve scripts/jobs-sweep.jac || echo 'jobs sweep failed' >&2; sleep $(( ${STACK_SWEEP_HOURS:-12} * 3600 )); done ) &
# Any long-running service exiting restarts the container.
wait -n
exit 1
