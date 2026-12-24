# Dinner Log: notes for Claude

Flask + SQLite family dinner log, photos on disk. Mobile-first server-rendered pages (Jinja), no JS framework.
It has no login of its own: it runs behind a reverse proxy or tunnel that authenticates (Cloudflare Access, a VPN).
With `CF_TEAM_DOMAIN` + `CF_AUD` set it also verifies Cloudflare Access's token on every request (opt-in).
README.md is the user-facing guide; this file is how to work on the code. Its sibling is Cookbook Collection
(github.com/SDNick484/cookbook-collection): separate app, separate database. The contract between the two is
`docs/seam.md` in that repo; read it before touching ids, `/api/history`, or links into the catalog.

## Map
| File | What's in it |
|---|---|
| `app.py` | Everything, top to bottom: config (`DATA_DIR`, `APP_TZ` via `_load_tz`, `local_today`), `SCHEMA` and the inline upgrade of old databases (runs at import), Access gate (`CF_*`, `LAN_*`, `AccessKeys` key cache, `access_claims`, `lan_access`, `@bearer_route` / `@public_route`, `require_access`), `refuse_cross_site_writes` (CSRF guard), `db()`, photos (`IMAGE_FORMATS`, `open_image`, `load_photo`, `write_thumb`, `thumb_file`, `photo_size`, `save_photos`, `remove_photo_files`), cookbook id/uid parsing and `parse_meal_params`, Cookbook Collection client (`COOKBOOK_*`, `cookbook_book`, `title_key`, caches, `/cookbook/recipes`), link helpers (`cookbook_search_url`, `cookbook_uid_url`, `catalog_url`), template filters, "Pick for tonight" (`local_dishes`, `fetch_cookbook_picks`, `catalog_dish`, `pick_for_tonight`), "Last time" (`_name_key`, `previous_times`, `last_time_panel`), the feed (`index`, keyset paging on `(day, id)`), meal CRUD (`/new`, `/meal/<id>`, `/edit`, `/delete`; `set_shared` applies the share boxes), `/last-time` (JSON for the form's panel), `/photos/<file>`, `/api/history` (`history_rows`, `history_token_refusal`, `bearer_refusal`), `/api/restaurant-visits` (`restaurant_visits`, Hometown Table's feed, its own `VISITS_TOKEN`, keyset-paged on meal id, restaurant name/location/day/dish only), `/api/photos/<file>` (`shared_photo`), `/healthz` (JSON: `status`, and `commit` from `deployed_commit`), `/sw.js` |
| `backup.py` | `python3 backup.py [--skip-if PATH]`: SQLite snapshot + integrity check + retention, copy to `BACKUP_TARGET`. Stdlib only, doesn't import `app`. Shipped; `deploy/dinner-log-backup` is its nightly cron wrapper |
| `backfill_uids.py` | One-off `python3 -m backfill_uids [--dry-run]`: stamps catalog uids on meals logged with only the integer ids. Shipped in the installer |
| `backfill_thumbs.py` | One-off `python3 -m backfill_thumbs [--dry-run]`: writes the missing 480 px `<name>-t.jpg` thumbnails for photos from before they existed. Idempotent; exit 1 if any photo is missing or unreadable. Shipped in the installer |
| `templates/` | `denied.html` (the Access 403 page, standalone), `base.html`, `index.html` (feed, filters, pick card, catch-up pills), `detail.html`, `form.html` (create/edit, recipe picker, builds the "Last time" panel in JS), `_pick_notes.html`, `_last_time.html` (the panel for detail and the pick card; keep it in step with the JS in `form.html`) |
| `static/` | `style.css`, `sw.js` (network-first service worker, cache name `dinner-log-v3`; also answers the share target's `POST /share` with a one-time stash in the unversioned `dinner-log-share` cache, swept after a day; it skips `/last-time`), manifest and icons |
| `.github/` | `workflows/ci.yml` (lint, pytest 3.12-3.14 x HEIC, Alpine installer under real OpenRC on 3.24 + non-blocking `latest`, Docker image, `release`: `deploy/rehearse.sh`), `workflows/contract.yml` (the seam with cookbook-collection `main`, also nightly), `scripts/` (`openrc-container.sh`, `check-installed.sh`, `check-docker.sh`, `start-seam.sh`), `dependabot.yml`. Keep the Alpine pin in `ci.yml` at the release production runs |
| `deploy/` | `build.sh` -> `dist/setup-dinner-log.sh` (one-file Alpine/OpenRC installer; **not** the release build), `install-alpine.sh`, `dinner-log.initd` (the OpenRC script, tracked), `app.toml` + `release-build.sh` + `rehearse.sh` (ha-deploy's release mode, see Deployment), `history-token.sh` (`CONF [NAME [COMMENT]]`: makes `HISTORY_TOKEN`, and `VISITS_TOKEN` via the name argument), `dinner-log-backup` (cron job), `docker-entrypoint.sh`, `requirements-heic.txt` (the optional `pillow-heif` pin; Docker `HEIC` build arg, installer `DINNER_HEIC=1`) |
| `tests/` | pytest (`pytest.ini` pins the rootdir, so node ids read `tests/...`). `conftest.py` installs `strict_skips.py`: with `CI_STRICT=1` any skip fails the run except node-id globs in `CI_ALLOW_SKIP` (self-tests in `test_strict_skips.py`). `contract/` checks the seam over HTTP against running apps and skips without `CONTRACT_*` settings (`.github/scripts/start-seam.sh` sets them). `test_app.py` has `load_app(data_dir)`; the rest build on it: `test_history*.py` (history feed and token), `test_visits.py` (restaurant-visits feed), `test_uids.py`, `test_backfill.py`, `test_recipe_picker.py`, `test_suggest.py` (picker), `test_links.py` (catalog links, same-day grouping), `test_last_time.py` (same-dish matching, panel, `/last-time`), `test_photos.py` (decoder allow-list, HEIC with and without the plugin), `test_photo_share.py` (the `shared` flag, the edit toggle, `photos` in `/api/history`, the shared-only `/api/photos/<file>`), `test_thumbs.py`, `test_backfill_thumbs.py`, `test_photo_cache.py`, `test_photo_size.py` (the gallery's `width` and `height`), `test_security.py`, `test_share.py` (`/share` fallback, `share_prefill`), `test_manifest.py` (manifest validity; share target in step with `/share`, `form.html` and `sw.js`), `test_access.py` (Access gate, key cache, LAN rules; skipped without PyJWT), `test_backup.py`, `test_paging.py`, `test_config.py`, `test_build.py` (the installer payload), `test_release.py` (the manifest, the release build, the init script, `COMMIT` in the installer), `test_hygiene.py` (public-repo hygiene, same rules as Cookbook Collection's) |

## Commands
```sh
python -m pytest -q                                  # full suite, ~6 s
CI_STRICT=1 python -m pytest -q                      # as CI runs it: any skip fails the run
sh deploy/build.sh                                   # -> dist/setup-dinner-log.sh (OUT=<path> to move it); needs python3
docker run --rm -v "$PWD:/src:ro" alpine:3.24 sh /src/deploy/rehearse.sh   # the CI `release` job; tests committed HEAD
DATA_DIR=$(mktemp -d) python app.py                  # dev server on :8000
docker compose up --build                            # reads .env (copy .env.example)
```
Deps: `pip install -r requirements.txt pytest`. The Alpine installer's package list lives in `deploy/install-alpine.sh`.

## Conventions
- Single gunicorn worker (`-w 1 --threads 4`), so the process-local caches (`_cookbook_cache`, `_recipe_cache`) are fine here.
  Don't add a second worker without moving them.
- Schema changes are additive and happen inline at import: add the column to `SCHEMA` (fresh databases) and an
  `ALTER TABLE` guarded by `PRAGMA table_info` (existing ones). Existing rows get NULL; fill them with a script
  like `backfill_uids.py`. State the migration impact in the PR.
- Stable ids: store the catalog's `uid`s (32 lowercase hex, `parse_cookbook_uid`); the integer ids are legacy and can be
  reused after a catalog delete. Only meals with a catalog source (`CATALOG_SOURCES`) keep ids.
- `/api/history` is a contract with Cookbook Collection. New fields are additive and keep `HISTORY_VERSION = 1`; bump
  only for a breaking change, and upgrade Cookbook Collection first.
- Links into the catalog: use `catalog_url(item, recipe=...)` / `cookbook_uid_url`. They return `""` without a
  `COOKBOOK_URL` or a valid uid, so keep the name-search fallback (`cookbook_search_url`). Recipe websites
  (`source_type='online'`) are editor-only in the catalog, so those links go through `/admin`.
- Auth: with the Access gate off (the default) the proxy in front is the only gate; with it on, `require_access` checks
  every request, static files and photos included. Every POST also goes through `refuse_cross_site_writes`; don't
  loosen either. A route another server calls with a bearer token gets `@bearer_route` and checks its token itself;
  `@public_route` is for `/healthz` only. Never exempt by path; `test_access.py::test_exemptions_are_explicit` pins the
  list. The LAN rule trusts only the socket peer: don't add ProxyFix or trust X-Forwarded-For. Say what a new route
  exposes in its PR.
- Shared photos: `photos.shared` is the only way a photo leaves for Cookbook Collection, where it becomes public on a
  public book's recipe. Default 0, set only by the edit form's boxes. `SHARED_PHOTO_SQL` (history, `/api/photos/<file>`)
  and `share_eligible()` (the form) are the same rule: a cookbook or website dinner, or one with a catalog uid. Keep
  them alike, and keep `/api/photos/<file>` answering 404 for anything not shared right now (never 403, never a redirect).
- "Last time" (`previous_times`): two dinners are the same dish when both carry a recipe uid and the uids are equal, or when
  either lacks one and `_name_key` matches. Same name under different uids is two recipes. Keep it symmetric. `/last-time`
  returns notes: it stays behind the normal gate (never a `@bearer_route`), clips notes in `last_time_panel`, and `sw.js`
  must keep skipping it, since the worker ignores `no-store`. Render its notes in JS with `textContent` only.
- Photos: `load_photo` opens uploads only as `IMAGE_FORMATS` (JPEG, PNG, WebP, and HEIF when `pillow_heif` is installed;
  never widen it, Pillow's other decoders are an attack surface), checks the header pixel count before decoding and
  draft-decodes any `JpegImageFile` (that includes MPO). `save_photos` downscales to `MAX_PHOTO_EDGE`, re-encodes JPEG,
  drops EXIF (incl. GPS) and writes a `THUMB_EDGE` thumbnail beside it (`thumb_name`: `x.jpg` -> `x-t.jpg`, derived, no
  column). Templates use `thumb_file()` for the feed and the form, which falls back to the full image until a thumbnail
  exists. `/photos/<file>` is `private, ..., immutable`: never `public`. Originals never touch the repo or the data dir. Keep `data/` out of git.
- A new runtime file (module, script) goes in three places: the `cp` line in `deploy/build.sh`, `APP_FILES` in
  `deploy/install-alpine.sh`, and a `COPY` in the `Dockerfile`; `test_build.py::test_payload_is_the_app_only` pins the
  installer's contents. `deploy/release-build.sh` has no list of its own: it reads `APP_FILES`, so keep that line in
  its `APP_FILES="..."` form. `CLAUDE.md`, `README.md`, `tests/` are dev-only and are not shipped.
- A new env var goes in `.env.example`, the README table, and `set_conf` in `deploy/install-alpine.sh` (as `export NAME`,
  so the OpenRC service sees it). Compose passes `.env` through; only add a Dockerfile `ENV` for a default. Settings are
  read at import time: tests set them with `monkeypatch.setenv` *before* `load_app`, or patch the module attribute after
  (`monkeypatch.setattr(a, "COOKBOOK_URL", ...)`).
- Tests: `load_app(tmp_path)` re-imports `app` bound to a fresh `DATA_DIR`. Never make real network calls: patch
  `fetch_cookbook_picks`, `urllib.request.urlopen` or the `cookbook_*` helpers. Test data-model and parsing logic
  properly; don't over-test the UI.
- Keep READMEs accurate: update the README when setup steps, env vars or behaviour change.
- Public repo (MIT): no real hostnames, IPs, container/VM IDs, tunnel IDs, tokens, family names or personal paths in
  code, docs, examples or commit messages. Use `cookbooks.example.com` / `dinner.example.com` and loopback addresses.
  `tests/test_hygiene.py` fails on container/VM IDs and home-directory paths in tracked files; hostnames, names and
  emails can't be listed there without publishing them, so check your diff for those yourself.
- Conventional commits (`feat:`, `fix:`, `docs:`), small and reviewable.

## Deployment
- `deploy/` holds what [ha-deploy](https://github.com/SDNick484/ha-deploy)'s release mode needs to deploy every green
  merge to `main` (its `docs/contract.md` is the format):
  - `app.toml`: the manifest (service user, packages, data directories, build command, init script).
  - `release-build.sh`: the unprivileged build of one release. It copies `APP_FILES` into `$HADEPLOY_OUT`. There is no
    venv, and it must not write `COMMIT`. `deploy/build.sh` is something else: the one-file installer.
  - `dinner-log.initd`: the OpenRC script, used by the installer and by the deployer. It runs from
    `/opt/dinner-log/current` when that exists and from `/opt/dinner-log` otherwise. The port and the bind address are
    `DINNER_PORT` and `DINNER_BIND` in `/etc/conf.d/dinner-log`.
  - `rehearse.sh`: the CI `release` job. It runs a real install, adopt, deploy, and rollback in an Alpine container, and
    tests the committed `HEAD`.
- The manifest is public: no addresses, hostnames, or secrets in it. Host-specific values belong in the deploy host's
  registry.
- A new Alpine package goes in the `apk add` in `deploy/install-alpine.sh` and in `apk_packages` in `deploy/app.toml`
  (`test_release.py` compares them). A path that does not change what a release holds may go in `ignore_paths`.
- `/healthz` must keep reporting `commit` (the first line of `COMMIT` beside `app.py`, read on every request) with no
  login: the deployer rolls back a release that does not report its own commit.
- Anything that names a path under `/opt/dinner-log` (the backup job, a README command) must work in both layouts:
  prefer `/opt/dinner-log/current` when it exists. `rehearse.sh` runs each one after the plain install's files are gone.
- Root-run cron jobs stay out of the manifest (its cron runs as the service user). The installer installs
  `/etc/periodic/daily/dinner-log-backup`, and a deploy does not update it: after a change to
  `deploy/dinner-log-backup`, the installer has to be run on the host again.
- On a host with `/opt/dinner-log/current` the installer must not unpack the app, replace the init script, or restart
  the service. `/opt/dinner-log/vendor` (`DINNER_HEIC=1`) lives beside the releases and is never part of one.
- Without ha-deploy the flow is as before: merge, then `sh deploy/build.sh` and hand over `dist/setup-dinner-log.sh`.
  The installer is safe to rerun: it keeps the database, photos and `/etc/conf.d/dinner-log`.
