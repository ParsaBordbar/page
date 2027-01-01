# Deploying page.raangi.ir

Static site — one `index.html`, no build step. Serve it from any web server.

## 1. DNS record

At your DNS provider for `raangi.ir`, add a record for the `page` subdomain:

| Type | Name | Value | TTL |
|------|------|-------|-----|
| A | `page` | `<your server IPv4>` | 3600 |
| AAAA | `page` | `<your server IPv6>` (optional) | 3600 |

If the site is behind a CDN / platform (Cloudflare, Netlify, …) use a `CNAME` to the target the platform gives you instead.

Verify after propagation:

```sh
dig +short page.raangi.ir A
curl -I https://page.raangi.ir/
```

## 2. TLS certificate

The page references local paths (`/python-docs/`, `/rust-docs/`, `/cargo/`), so it must be served from the same host those directories live on.

Use certbot:

```sh
sudo certbot --nginx -d page.raangi.ir
```

## 3. Server config

Copy the site files to the server, e.g.:

```sh
rsync -av --exclude DEPLOY.md --exclude nginx.conf.example \
  ./ user@server:/var/www/page/
```

Or clone directly on the server:

```sh
git clone https://github.com/ParsaBordbar/page.git /var/www/page
```

Then install the nginx config:

```sh
sudo cp /var/www/page/nginx.conf.example /etc/nginx/sites-available/page.raangi.ir
sudo ln -s /etc/nginx/sites-available/page.raangi.ir /etc/nginx/sites-enabled/
sudo nginx -t && sudo systemctl reload nginx
```

It serves `/var/www/page/` as the docroot and passes `/python-docs/`, `/rust-docs/` and `/cargo/` through from the same tree.

## 4. Files in this directory

| File | Purpose |
|------|---------|
| `index.html` | The page |
| `robots.txt` | Allow all crawlers |
| `sitemap.xml` | Single-URL sitemap for `page.raangi.ir` |
| `nginx.conf.example` | nginx server block |
