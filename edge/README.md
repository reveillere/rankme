# Edge proxy (Caddy)

The single entry point of the server for every site it hosts. Caddy owns
ports 80/443, gets and renews every TLS certificate by itself, and routes
by host name:

```
Internet :80/:443 → caddy ─┬─ rankme.fr, www.rankme.fr → rankme-proxy:80 (rankme's nginx) → anubis → front/api
                           ├─ elio.reveillere.fr       → static files in $SITES_DIR/elio
                           └─ <next site>              → <container>:<port> on the `edge` network
```

rankme's own nginx (`reverse-proxy/nginx.conf.prod`) publishes no port any
more: it joins the external `edge` docker network under the alias
`rankme-proxy`, and keeps its own Anubis routing and security headers.

## First install

```sh
docker network create edge            # once per server, shared by every project
cd ~/rankme/edge && docker compose up -d
```

## Adding a site

1. Point the DNS record of the new name to this server.
2. Static site: copy the files into `$SITES_DIR/<name>/` (default
   `/home/ubuntu/sites`), e.g. `rsync -av --delete dist/ vps:sites/<name>/`.
   Application: its own compose project with no `ports:`, joined to the
   `edge` network (`networks: { edge: { external: true } }`), with
   memory limits (this server has ~3.7 GB of RAM and rankme uses most of it).
3. Add a block to `Caddyfile`, then reload without downtime:
   `docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile`

Static files are picked up as soon as they are copied: no reload needed.

## Testing next to the live proxy

`EDGE_HTTP_PORT` / `EDGE_HTTPS_PORT` move the published ports off 80/443.
Certificates cannot be issued on other ports, so for a test run use a
copy of the Caddyfile with a global block `{ http_port 8080 https_port 8443
local_certs }`, then check with
`curl -k --resolve rankme.fr:8443:127.0.0.1 https://rankme.fr:8443/`.
