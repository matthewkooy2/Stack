# Stack VM deployment

Run the same Stack runtime image on the staging and production Ubuntu VMs.
It carries the pinned Jac and Python dependencies, compiled web assets, and
Compose definition. PostgreSQL runs in a separate local container. Take a
PostgreSQL backup and an upload backup before database changes.

## Host layout

- Install Docker Engine with the system-wide Compose plugin and enable Docker at boot.
- Install `deploy/apply-image` as root-owned `/usr/local/sbin/stack-apply-image`.
  Set up a separate restricted SSH key for each VM. The forced receiver accepts
  only `stack-image-release sha256:<digest>` and calls the root-owned script with
  that digest as one argument. It passes the registry credentials on standard
  input as two lines, the workflow's GitHub username and temporary token.
- Write `/etc/stack/compose.env` with a distinct, URI-safe `STACK_DB_PASSWORD`
  for each VM. Use `openssl rand -hex 32` for a fresh database. The PostgreSQL
  volume is named `stack_postgres`; changes to the env file alone do not reset an
  existing database password.
- Write private `/etc/stack/{api,gateway,worker,discovery}.env` files. Use
  `deploy/{api,worker,discovery}.env.example` for the applicable values.
  Compose supplies `JAC_DB_URL`, `STACK_WORKER_API` and the listener addresses.
  Put `STACK_SSO_HOST` and `STACK_SSO_CALLBACK_URL` in both API and gateway
  settings when configuring Google sign-in. Put Apple settings in API settings.
- Create `/var/lib/stack/storage` with mode 0700 owned by UID/GID 10001. It
  contains uploads and private configuration. Use
  `deploy/agent-config.example.json` for `agents/config.json` and create
  private `agents/worker-token` and `discovery/worker-token` files. Match the
  agent worker token in API/worker settings if populated in the environment.
  Keep the original auth and encryption keys with any restored staging accounts.
- Point each VM's own Cloudflare Tunnel to `http://127.0.0.1:8080`. With
  blue-green releases that port belongs to the Caddy reverse proxy, which forwards
  to the live color's gateway. The API, gateway and PostgreSQL ports stay inside
  the Compose network.

## Release

The previous source deployment uses `STACK_RELEASE_FORMAT=3`. Set the repository
variable to `4` after the VM receivers, private settings, and registry access are
ready.

A successful CI push to `main` builds and publishes a runtime image to
`ghcr.io/matthewkooy2/stack-runtime`, then deploys by digest to staging. The
existing Tailscale federation is scoped to the `stack-production` GitHub
environment. Both VM deploy jobs use that transport environment with different
SSH keys and forced relay accounts. Store the new keys there as
`STACK_STAGING_VM_SSH_KEY` and `STACK_PRODUCTION_VM_SSH_KEY`.

Open the successful staging run and copy its run ID. After testing staging, the
repo owner can dispatch **Release Stack VM image** on `main` with `production`
and that run ID. The job retrieves the recorded staging digest and promotes that
same image. For a rerun of current `main`, the manual `staging` dispatch uses a
successful CI result for that exact commit.

The receiver records the active release under `/opt/stack-deploy/current`.
Database restores and major-version upgrades are separate operations.

### Blue-green releases

Images that ship `compose.app.yaml` deploy without downtime. Two Compose files
split the VM:

- `compose.base.yaml`, project `stack`: PostgreSQL and the Caddy reverse proxy on
  `127.0.0.1:8080`. They stay up across releases. The database container, volume
  and network are the same ones the older single-file layout created.
- `compose.app.yaml`, project `stack-blue` or `stack-green`: the API, gateway and
  worker of one release. Services find each other through color aliases such as
  `stack-green-api`, never the plain service name, which both colors share.

`stack-apply-image` starts the other color's API and gateway beside the live one
and waits for their health checks. Only then does it rewrite
`/opt/stack-deploy/proxy/upstream.caddy` and reload Caddy, which keeps open
connections on the old color for up to 30 seconds. It checks the app through the
proxy, waits 30 seconds for in-flight requests, stops the old color, and then
starts the new worker, so background work runs on one color at a time.

- An unhealthy new release is removed; the live color keeps serving untouched.
- If the app does not answer through the proxy, the proxy is pointed back.
- If the new worker fails, users stay on the new release and the command fails
  so the workflow shows it. Start the worker by hand after fixing the cause.
- The old and new APIs overlap for up to a minute. They share account, sweep,
  collector and identity write turns through Postgres advisory locks (see
  `core/shared_locks.py`); each keeps its own catalog view. Gateway rate limits
  are per process, so a client can briefly get two allowances during a switch.

Changes to `compose.base.yaml`, such as a new Caddy image, recreate the proxy
during the switch and cause a short interruption. Ship them on their own.

#### Moving a VM to blue-green

1. Install the new `deploy/apply-image` as `/usr/local/sbin/stack-apply-image`.
   It still deploys images without `compose.app.yaml` the old way, so it can be
   installed before or after the first blue-green image reaches main.
2. Deploy the first blue-green image. It starts the blue color, then stops the
   old gateway and starts the proxy on port 8080. This one switch interrupts
   traffic for a few seconds. If the proxy cannot reach blue, the old gateway is
   restarted. After the switch the old API and worker containers are removed;
   the database and volumes stay.
3. After that, images from before blue-green are refused, because they would
   run without shared locks. Roll back by deploying an earlier blue-green digest.

## App Store release configuration

- Set the Apple Team ID, key ID, and container path to the Sign in with Apple
  key in the private API environment. Keep the key readable only by the Stack
  service under its mounted private storage. Use the same stable
  `STACK_CONNECTION_KEY` for encrypting Google connections and Apple refresh
  tokens. Confirm both App ID and Services ID exchanges if both logins are
  enabled. Existing iPhone builds that omit the authorization code need an
  update to sign in with Apple on this image.
- Point the API and worker at a working Stack-operated Ollama or LM Studio
  model using the private agent configuration. Confirm resume and coaching
  inference uses that model. The VM allows only local inference and private
  transcription. It disables LinkedIn review and externally hosted live voice.
  Check the worker's synthetic Whisper probe on the public response headers.
- Keep staging admission restricted. Set `invite_only` to the JSON boolean
  `false` in the private production config when public signup is ready.
  Verify a new account, prepare an admitted username/password review account
  with synthetic data, and exercise the signed iPhone build against production.
  Use `https://stackmvp.top/privacy` and `https://stackmvp.top/support` in
  App Store Connect after confirming they resolve from outside the network.

## Operations

Run these from a root shell on the selected VM to inspect the active deployment.

```sh
export STACK_IMAGE=$(cat /opt/stack-deploy/current/image)
export STACK_COLOR=$(cat /opt/stack-deploy/current/color)
app() { docker compose -p "stack-$STACK_COLOR" --project-directory /opt/stack-deploy --env-file /etc/stack/compose.env -f /opt/stack-deploy/current/compose.app.yaml "$@"; }
base() { docker compose -p stack --project-directory /opt/stack-deploy --env-file /etc/stack/compose.env -f /opt/stack-deploy/current/compose.base.yaml "$@"; }
app ps; base ps
app logs --tail 100
cat /opt/stack-deploy/proxy/upstream.caddy   # the color receiving traffic
```

For a release from before blue-green (no `current/color`), use
`docker compose --env-file /etc/stack/compose.env -f /opt/stack-deploy/current/compose.yaml`.

Run `app --profile jobs run --rm jobs` for an attended catalog sweep. Configure a timer on the designated collection
host if scheduled collection is needed.

Copy logical PostgreSQL backups and durable uploads to the chosen off-host
destination. A restore drill needs a separate environment and the relevant
runtime configuration, credentials, and encryption keys.


## Request traces in Grafana

On the Stack monitoring host, update the existing log collector and provisioned
dashboard after testing the candidate on staging. The existing Stack Logs
data source, timer, and cursor files can be reused.

```sh
sudo install -m 0750 deploy/monitoring/read-stack-logs.py /opt/stack-monitoring/logging/read-stack-logs.py
sudo install -m 0644 deploy/monitoring/stack-application-logs.json /opt/stack-monitoring/dashboards/stack-application-logs.json
sudo systemctl start stack-monitoring-logs.service
```

Open **Stack Application Logs** and search for the client's `X-Request-Id`.
The gateway forwards it to Jac, so the API access event shares that ID.
Search `application_error` for explicit failures in successful HTTP envelopes.
Gateway response inspection is bounded to 2 MiB of JSON and marks larger or
invalid JSON as `inspection_skipped`. OAuth popup requests made directly to a
provider are visible in the browser's Network tab. Only allowlisted metadata
is stored in Loki. Collection resumes from the current cursors.

## Initial data transfer

Use `deploy/remap-stack-namespace.sql` only on a restored database while the
application is stopped. Jac derives its typed graph namespace from the
absolute `main.jac` path. Supply the source and destination application
namespaces as `source_namespace` and `destination_namespace`.

For a fresh production database, use `deploy/export-shared-catalog.sql` to
export the shared catalog and `deploy/import-shared-catalog.sql` after the
target API has initialized its guest root. Run the import with `psql -f` and
pass the CSV on standard input. Set `catalog_module` to the destination
application namespace followed by `.core.catalog`. This transfers the shared
listings and catalog metadata without transferring user accounts or uploads.
