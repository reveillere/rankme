# First install of a server. TLS and ports 80/443 are handled by the edge
# proxy, a separate project (github.com/reveillere/vps-edge, Caddy): install
# it as its README says. rankme only joins its `edge` docker network.
sudo docker network create edge 2>/dev/null || true
sudo systemctl stop nginx 2>/dev/null || true
sudo docker compose -f docker-compose.prod.yml up -d --build
