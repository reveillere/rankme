# First install of a server. TLS certificates are handled by the edge proxy
# (edge/, Caddy) -- no certbot step any more.
sudo docker network create edge 2>/dev/null || true
sudo systemctl stop nginx 2>/dev/null || true
sudo docker compose -f docker-compose.prod.yml up -d --build
(cd edge && sudo docker compose up -d)
