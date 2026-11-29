#!/usr/bin/env bash
# Build and (re)start the stack. Used by setup.sh and the "Deploy to Oracle Cloud" Action.
set -euo pipefail
cd "$(dirname "$0")"
RELAY_SUBNET=172.30.0.0/24  # must match the network in compose.yaml

# Docker cannot change the address range of an existing network, so a stack created before
# compose.yaml fixed it has to be taken down once (volumes, and so lap history, are kept).
have="$(sudo docker network inspect f1tracker_default -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' 2>/dev/null || true)"
if [ -n "$have" ] && [ "$have" != "$RELAY_SUBNET" ]; then
  echo "Recreating the Docker network with $RELAY_SUBNET (was $have)"
  sudo docker compose -f compose.yaml down
fi
sudo docker compose -f compose.yaml up -d --build
sudo docker image prune -f >/dev/null
