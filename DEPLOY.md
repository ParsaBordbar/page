# Deploying page.raangi.ir

The page is static — one `index.html`, no build step — but it links to
mirrored content that lives on the same host: Python docs, Rust docs and a
Cargo sparse registry. `deploy/` handles all of it.

## 1. DNS record

At your DNS provider for `raangi.ir`, add a record for the `page` subdomain:

| Type | Name | Value | TTL |
|------|------|-------|-----|
| A | `page` | `<your server IPv4>` | 3600 |
| AAAA | `page` | `<your server IPv6>` (optional) | 3600 |

Verify after propagation:

```sh
dig +short page.raangi.ir A
curl -I https://page.raangi.ir/
```

## 2. Deploy

### Option A — one command (Docker)

The page references local paths (`/python-docs/`, `/rust-docs/`, `/cargo/`), so
it must be served from the same host those directories live on. The compose
stack fills a shared `www/` volume with the page plus all mirrored content and
serves it:

```sh
git clone https://github.com/ParsaBordbar/page.git
cd page/deploy
docker compose up -d --build
```

The first run downloads ~1–2 GB, then nginx starts on port 8080 (override with
`HTTP_PORT=80`). Refresh content with `docker compose run --rm sync`. Details,
cron and configuration: `deploy/README.md`.

### Option B — by hand

Copy the repo to the server and fill the content directories:

```sh
git clone https://github.com/ParsaBordbar/page.git /var/www/page
cd /var/www/page
deploy/sync/sync.sh            # needs bash, curl, jq, tar
```

The sync script is idempotent — re-run it to refresh; it only fetches what is
missing. Configure versions in `deploy/config.env`.

Then install the nginx config (it already contains the Cargo registry
location blocks the sync script's output needs):

```sh
sudo cp /var/www/page/nginx.conf.example /etc/nginx/sites-available/page.raangi.ir
sudo ln -s /etc/nginx/sites-available/page.raangi.ir /etc/nginx/sites-enabled/
sudo nginx -t && sudo systemctl reload nginx
```

## 3. TLS certificate

Cargo only talks to `sparse+` registries over HTTPS with a valid certificate,
and `PUBLIC_URL` in `deploy/config.env` (default `https://page.raangi.ir`) is
baked into the registry config — so TLS is required, not optional.

Option A: run the container on an internal port (`HTTP_PORT=8080`) and proxy
through the host nginx, then `sudo certbot --nginx -d page.raangi.ir`
(a ready proxy block is in `deploy/README.md`).

Option B: directly on the host nginx:

```sh
sudo certbot --nginx -d page.raangi.ir
```

## 4. Files in this directory

| File | Purpose |
|------|---------|
| `index.html` | The page |
| `robots.txt` | Allow all crawlers |
| `sitemap.xml` | Single-URL sitemap for `page.raangi.ir` |
| `nginx.conf.example` | nginx server block (host install, includes Cargo registry blocks) |
| `deploy/` | Single-deployment stack: `docker-compose.yml`, sync script, container nginx config, settings |
| `deploy/README.md` | Full guide for the Docker deployment |
