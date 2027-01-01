# page mirror — single deployment

Everything `page.raangi.ir` links, on one host:

| Path | Content |
|------|---------|
| `/` | the static page from this repo |
| `/python-docs/` | Python 3.15 / 3.14 / 3.13 docs, browsable + tar.bz2 archives |
| `/rust-docs/` | rust-docs, browsable + tar.gz archives |
| `/cargo/` | sparse Cargo registry: top 100 crates + dep closure, plus setup notes |

## Quickstart (Docker)

```sh
cd deploy
docker compose up -d --build
```

The first run downloads everything (~2 GB: rust-docs are ~1 GB extracted
per version, Python docs ~100 MB each, the capped Cargo set a few hundred
MB), then nginx starts. Browse at `http://server:8080/`. Change the port
with `HTTP_PORT=80 docker compose up -d`.

Refresh content any time (idempotent, only fetches what's missing):

```sh
docker compose run --rm sync
```

Weekly refresh via cron:

```cron
0 5 * * 1  cd /path/to/page/deploy && docker compose run --rm sync
```

## Configuration

`deploy/config.env` — public URL, which Python/Rust versions to mirror,
the rust-docs target triple, and how many top crates to include. Edit, then
`docker compose run --rm sync`.

## TLS (required for the Cargo mirror)

Cargo only talks to `sparse+` registries over HTTPS with a valid certificate.
Run the container on an internal port and put the host nginx in front with
certbot:

```sh
HTTP_PORT=8080 docker compose up -d --build
sudo certbot --nginx -d page.raangi.ir
```

Host proxy block:

```nginx
server {
    server_name page.raangi.ir;
    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host $host;
    }
    listen 443 ssl;  # managed by certbot
}
```

`PUBLIC_URL` in `config.env` must match the public name (default
`https://page.raangi.ir`) — it is baked into the registry's `config.json`.

## Without Docker

`sync/sync.sh` runs standalone; it needs `bash curl jq tar grep find`:

```sh
cd deploy
WWW_DIR=/var/www/page ../deploy/sync/sync.sh
```

Then install `../nginx.conf.example` into the host nginx as described in
`../DEPLOY.md`.

## Notes & limits

- **Cargo mirror scope**: the top `CARGO_TOP_N` crates by all-time downloads
  plus their dependency closure (capped at `CARGO_MAX_CRATES`, walked
  breadth-first so the top crates and their nearest deps come first), latest
  stable version of each (prereleases and yanked versions excluded). Crates
  outside the set 404 — users must remove the `replace-with` override before
  building projects that need anything else. Bump `CARGO_TOP_N` /
  `CARGO_MAX_CRATES` or re-run the sync to widen the set.
- **Index freshness**: every sync re-fetches all mirrored index entries
  (small JSON files), so new releases of mirrored crates appear on refresh.
- **Rust target**: rust-docs tarballs are per-target, but the docs content
  is identical — `x86_64-unknown-linux-gnu` is right for a server mirror.
- First `docker compose up` waits for the sync to finish before starting
  nginx. If the sync fails, fix (often just connectivity) and re-run
  `docker compose up -d --build`.
