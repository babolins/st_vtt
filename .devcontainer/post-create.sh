#!/usr/bin/env bash
set -euo pipefail

# postCreate runs before postStart, so bring the firewall up now to install dependencies behind it.
sudo /usr/local/bin/init-firewall.sh

uv sync
(cd frontend && npm ci && npm run build)

if [ ! -f config.json ]; then
  cp config.example.json config.json
  echo "Created config.json from config.example.json; edit users and secret."
fi
