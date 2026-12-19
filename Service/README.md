# Run MacInteractionKit

The service includes the website, account and app registration, collector, analytics and replay player. One Django process serves all of them. The Swift package has no server or Docker dependencies.

## On your Mac

Run from the repository root with Docker and the current Docker Compose plugin.

```sh
docker compose up -d --build --wait
open http://localhost:8118/
```

[Sign up locally](http://localhost:8118/signup/), enter your app’s display name and copy the generated Swift snippet. The local SDK target and browser must be on the same computer. For a different local port, put `MIK_PORT=8210` in a root `.env` file before starting. Use `docker compose stop` to stop and `docker compose start` to resume.

## On your server

Use a domain you control, public DNS pointing at this host and open ports 80 and 443. The HTTPS overlay uses Caddy for certificates and reverse proxying. Start in the repository root.

1. Set `MIK_URL=https://analytics.example.com` in `.env`, substituting your own origin without a path.
2. Run the commands below. For a private instance, set `MIK_SIGNUP=closed` before starting and create a user with the command below. Leave signup open to allow other developers to register independently.
3. Check `/health/` and `/ready/`, register your project and test one opted-in session on a development build.

```sh
export COMPOSE_FILE=compose.yaml:compose.https.yaml
docker compose up -d --build --wait
docker compose ps
# Only needed when bootstrapping a closed instance
docker compose exec kit python manage.py createsuperuser --username owner --email ''
```

Keep `COMPOSE_FILE` set for the remaining commands on HTTPS installations. Caddy keeps certificate state in separate volumes. If a reverse proxy already owns ports 80 and 443, use the base Compose file with `MIK_URL` set to HTTPS. Forward requests to `127.0.0.1:8118`. Preserve the Host header and **overwrite** `X-Forwarded-Proto` with `https` and `X-Real-IP` with the actual client address. Apply a request body limit and rate limits at the proxy. Never expose Gunicorn directly.

## Capacity and operations

The default deployment targets a single host with local persistent storage. Use one Gunicorn worker for the in-process request counters. SQLite uses write-ahead logging. Keep the data volume on local disk. Monitor free space, HTTP 429/503 responses, CPU and memory before increasing the limits. There is no automatic failover or managed backup service.

| Root `.env` variable | Default | Purpose |
| --- | --- | --- |
| `MIK_URL` | `http://localhost:8118` | Browser and SDK origin. Non-loopback requires HTTPS. |
| `MIK_SIGNUP` | `open` | Set to `closed` to prevent new registrations. |
| `MIK_RETENTION_DAYS` | 14 | Rolling retention by server receipt time. Expired rows are hidden immediately and pruned hourly. |
| `MIK_MAX_APPS` | 10 | Registered apps per account. |
| `MIK_MAX_EVENTS` | 500000 | Stored events per app, including rows waiting for pruning. |
| `MIK_MAX_FRAME_MB` | 512 | Stored screenshot bytes per app. Further uploads get HTTP 429 with `Retry-After: 3600`. |
| `MIK_MAX_DB_MB` | 4096 | Pause ingestion when live SQLite pages reach this many MiB. |
| `MIK_MIN_FREE_MB` | 256 | Pause ingestion if free space falls below this many MiB. |

Use `GET /health/` for liveness and monitor `GET /ready/` separately for ingestion readiness. The readiness probe needs no credentials and returns uncached JSON. HTTP 200 with `{"ok": true}` means both storage checks pass. Alert on HTTP 503 with `{"ok": false}` and check free space on the data volume and live SQLite page usage against the configured limits. Docker uses `/health/` for its health check.

Total disk usage can exceed the configured database limit. Keep headroom for the WAL, pending writes, snapshots and other services. An hour at 10 pointer samples per second can add up to 36,000 events per window. Movement is disabled by default. Keep recording opt-in and use static IDs only.

Use `docker compose logs --tail=60 kit` for diagnostics, `docker compose exec kit python manage.py prune` for immediate cleanup and `docker compose exec kit python manage.py changepassword USERNAME` for a verified account recovery. There is no email reset flow. Operators can access the database. Protect backups, login credentials and administrative access accordingly.

## Upgrade and restore

Keep the same directory and project name. The server migrates the database automatically on startup. Never remove your production volume during an upgrade.

```sh
umask 077
backup="../mik-$(date +%Y%m%d-%H%M%S).tar.gz"
docker compose exec -T kit python manage.py backup > "$backup" &&
  tar -tzf "$backup" &&
  git pull --ff-only &&
  docker compose up -d --build --wait
```

The archive contains a consistent SQLite snapshot and the service signing key. Store a private copy off the server. Schedule regular backups separately and periodically test recovery. Use only trusted backups. Restore into a **new, empty** Compose project first, using the source version from the backup. This example uses a local port and the base file only. Start from a clean checkout without a production `.env`.

```sh
export COMPOSE_FILE=compose.yaml COMPOSE_PROJECT_NAME=mik-recovery MIK_PORT=8220
docker compose build kit
docker compose run --rm --no-deps -T --entrypoint sh kit -ec '
  test ! -e /data/service.sqlite3 && test ! -e /data/signing.key || exit 1
  umask 077
  tar -xzf - -C /data service.sqlite3 signing.key
  chmod 600 /data/service.sqlite3 /data/signing.key
' < "$backup"
docker compose up -d --wait
```

Sign in at [localhost:8220](http://localhost:8220/) and check an export before routing traffic to restored storage. Restoring a snapshot also restores old app keys and account state. Apply any intervening key revocations or deletions. To update the embedded recorder, update the Swift package in Xcode and ship a new Mac app build. For SDK 1.5.0 visual playback, upgrade the collector first because older collectors reject layout events. Existing integrations stay nonvisual until the app explicitly enables `visualReplay`. Layout snapshots contain generic control roles and whole-point rectangles, are bounded to 128 controls, and update on layout changes. They contain no pixels, video, accessibility text, labels or values. Layout events use storage and bandwidth. Visual playback does not require macOS screen-recording permission or a mandatory external paid service. Keep sensitive views paused, disclose this capture and get appropriate permission.

## Wire contract

The SDK posts JSON to `/v1/batch` using `Authorization: Bearer mik_…`. An app key is deliberately public and grants upload access only. It cannot authenticate an installation or prove that an event is genuine. Never authorize sensitive actions from analytics. Rotating the key cuts off every build using the old key.

A batch has one `events` array of 1–100 schema 1 events and a 128 KiB size limit. See the [validator](kit/validation.py) and [synthetic trace](../sample-events.ndjson). Requests validate atomically. Retries deduplicate by app, recording UUID and sequence number. Success returns 204. Browser requests carrying Origin or Sec-Fetch-Site are rejected. HTTP 429 indicates a rate or app limit. When a storage limit blocks an upload, the service returns HTTP 503 with `Retry-After: 60`. The SDK buffers a bounded queue in memory, so interrupted delivery can leave gaps.

SDK 1.5.0 can emit schema 1 `layout` events with a required viewport `[width, height]` and nodes shaped like `[{"role":"AXButton","rect":[x,y,width,height],"id":"task.add"}]`. The optional static ID is supplied by `.interactionID`. Unnamed controls use placeholders. Empty nodes clear the layout. Snapshots are bounded to 128 controls and sent when layout changes. Standard controls are discovered generically in the app’s own window. Custom canvases need explicit hints. The collector stores this geometry with the session. It cannot guarantee every control is captured or infer its outcome reliably. Older recordings keep their section and click narrative, without recoverable exact UI.

SDK 1.6.0 can opt in to screenshots (`screenshots: true`). Upgrade the collector before enabling them, because older collectors reject `frame` events with HTTP 400. A schema 1 `frame` event has required `viewport` `[width, height]` (integer points, 1–100000), `pixels` `[width, height]` (integers, 1–8192) and `frame`, the lowercase hex SHA-256 of the JPEG. The SDK uploads the bytes separately with `PUT /v1/frames/<sha256>`, using the same bearer key and `Content-Type: image/jpeg`. Bodies are at most 1 MiB. The collector answers 415 for another content type, 413 for an oversized body, 400 when the hash does not match, the data is not a baseline or progressive JPEG, or its dimensions are outside 1–8192, 403 for requests with Origin or Sec-Fetch-Site, 401 for an unknown key, 429 at 120 uploads per minute per app or once `MIK_MAX_FRAME_MB` is reached, and 503 when a storage limit pauses ingestion. Success is always 204 and uploads are idempotent per app and hash. The event and its bytes can arrive in either order, or the bytes may never arrive, and the player falls back to outlines.

Frames are stored in the database, per app and by hash, so many events can share one image. Only the owner can fetch them at `/apps/<id>/frames/<sha256>.jpg`. Deleting a recording removes frames that no remaining `frame` event names, and deleting an app or account removes all of them. `manage.py prune` removes frames no retained `frame` event names once they are more than an hour old, which leaves time for bytes that arrive before their event. Frame events count toward `MIK_MAX_EVENTS`. The NDJSON export includes `frame` events with their hashes and no image bytes, while backups contain the images.

Recordings are per window, not unique people. Count `sectionEntered` for visits. Sum the incremental durations from `sectionTime` checkpoints and `sectionLeft` tails. UTC trend buckets use receipt time. Session duration is the maximum elapsed time observed. The dashboard ranks up to 100 entries per category and lists the latest sessions first. Long sessions play in pages. The owner can export all retained events as newline-delimited JSON.

## Development checks

```sh
docker compose exec -T kit python manage.py test
docker compose exec -T kit python manage.py makemigrations --check --dry-run
node --check Service/static/kit/site.js
node --check Service/static/kit/replay.js
node --check Service/static/kit/profile.js
```

For a non-container development server use Python 3.12 or 3.13 in a virtual environment. From `Service`, install with `python -m pip install --require-hashes -r requirements.txt`, run `python manage.py migrate`, `python manage.py collectstatic --noinput`, then `python manage.py runserver 127.0.0.1:8118`. Run `python manage.py prune` periodically. Production installations use Gunicorn and a trusted HTTPS proxy. Regenerate the dependency lock from the repository root with `uv pip compile Service/requirements.in --generate-hashes --no-header -o Service/requirements.txt` and review changes before deploying.
