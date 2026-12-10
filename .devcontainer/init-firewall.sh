#!/bin/bash
# Default-deny egress firewall for the dev container, adapted from Anthropic's reference
# Claude Code devcontainer. Allows package registries, VS Code extensions, Claude, and
# Google Antigravity, and deliberately does NOT allow GitHub, so nothing in the container
# can fetch from or push to it.
#
# IPs are resolved once, when this runs (every container start). If a CDN rotates addresses
# and something starts failing, re-run: sudo /usr/local/bin/init-firewall.sh
set -euo pipefail
IFS=$'\n\t'

ALLOWED_DOMAINS=(
  # Python packages
  pypi.org
  files.pythonhosted.org
  # Node packages
  registry.npmjs.org
  # Claude Code: API, login, telemetry and error reporting
  api.anthropic.com
  claude.ai
  console.anthropic.com
  platform.claude.com
  statsig.com
  sentry.io
  # Google Antigravity: sign-in, OAuth, and profile
  accounts.google.com
  oauth2.googleapis.com
  www.googleapis.com
  lh3.googleusercontent.com
  antigravity.google
  # Google Antigravity: agent and Cloud Code APIs
  cloudcode-pa.googleapis.com
  daily-cloudcode-pa.googleapis.com
  aicode.googleapis.com
  aiplatform.googleapis.com
  # Google Antigravity: backend/CLI binary downloads and updates
  antigravity-cli-auto-updater-974169037036.us-central1.run.app
  edgedl.me.gvt1.com
  storage.googleapis.com
  # VS Code server and marketplace
  marketplace.visualstudio.com
  vscode.blob.core.windows.net
  update.code.visualstudio.com
  main.vscode-cdn.net
)

# Extension downloads are served from per-publisher hosts; keep this in sync with the
# publishers of the extensions in devcontainer.json (and their dependencies).
EXTENSION_PUBLISHERS=(ms-python svelte anthropic google)
for publisher in "${EXTENSION_PUBLISHERS[@]}"; do
  ALLOWED_DOMAINS+=("$publisher.gallery.vsassets.io" "$publisher.gallerycdn.vsassets.io")
done

# Fetch GitHub's published ranges before locking down, so they can be rejected outright even
# if one ever overlaps an allowed CDN address. Best effort: the default-deny policy below
# already blocks GitHub when this fetch fails.
gh_ranges=$(curl -fsS --connect-timeout 5 https://api.github.com/meta 2>/dev/null \
  | jq -r '(.web + .api + .git)[] | select(test(":") | not)' 2>/dev/null \
  | aggregate -q 2>/dev/null || true)
if [ -z "$gh_ranges" ]; then
  # On a re-run GitHub is already blocked, so keep the ranges from last time.
  gh_ranges=$(ipset list blocked-github 2>/dev/null | grep -E '^[0-9]' || true)
fi

# Extract Docker DNS rules before flushing
DOCKER_DNS_RULES=$(iptables-save -t nat | grep "127\.0\.0\.11" || true)

iptables -F
iptables -X
iptables -t nat -F
iptables -t nat -X
iptables -t mangle -F
iptables -t mangle -X
ipset destroy allowed-domains 2>/dev/null || true
ipset destroy blocked-github 2>/dev/null || true

# Restore only Docker's internal DNS resolution
if [ -n "$DOCKER_DNS_RULES" ]; then
  echo "Restoring Docker DNS rules..."
  iptables -t nat -N DOCKER_OUTPUT 2>/dev/null || true
  iptables -t nat -N DOCKER_POSTROUTING 2>/dev/null || true
  echo "$DOCKER_DNS_RULES" | xargs -L 1 iptables -t nat
fi

# DNS (only to the configured resolvers, over UDP and TCP since long CNAME chains get truncated
# replies) and localhost. No outbound SSH, unlike the reference script: that is how git reaches GitHub.
for ns in $(awk '/^nameserver/ {print $2}' /etc/resolv.conf | grep -E '^[0-9.]+$' || true); do
  iptables -A OUTPUT -d "$ns" -p udp --dport 53 -j ACCEPT
  iptables -A OUTPUT -d "$ns" -p tcp --dport 53 -j ACCEPT
done
iptables -A INPUT -p udp --sport 53 -j ACCEPT
iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT
# Needed this early on a re-run, when the DROP policies are still in place: replies to TCP DNS
# lookups below would otherwise be dropped.
iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT

ipset create allowed-domains hash:net
ipset create blocked-github hash:net

if [ -n "$gh_ranges" ]; then
  while read -r cidr; do
    if [[ "$cidr" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/[0-9]{1,2}$ ]]; then
      ipset add blocked-github "$cidr"
    fi
  done <<<"$gh_ranges"
  echo "Blocking $(ipset list blocked-github | grep -c '/') GitHub ranges"
else
  echo "WARNING: could not fetch GitHub IP ranges; relying on default deny"
fi

for domain in "${ALLOWED_DOMAINS[@]}"; do
  ips=$(dig +noall +answer A "$domain" | awk '$4 == "A" {print $5}' || true)
  if [ -z "$ips" ]; then
    # Fails closed: the domain just stays blocked. The checks at the end catch essential ones.
    echo "WARNING: Failed to resolve $domain; leaving it blocked"
    continue
  fi
  while read -r ip; do
    if [[ ! "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
      echo "ERROR: Invalid IP from DNS for $domain: $ip"
      exit 1
    fi
    echo "Allowing $ip for $domain"
    ipset add -exist allowed-domains "$ip"
  done <<<"$ips"
done

HOST_IP=$(ip route | grep default | cut -d" " -f3)
if [ -z "$HOST_IP" ]; then
  echo "ERROR: Failed to detect host IP"
  exit 1
fi
HOST_NETWORK=$(echo "$HOST_IP" | sed "s/\.[0-9]*$/.0\/24/")
echo "Host network detected as: $HOST_NETWORK"
iptables -A INPUT -s "$HOST_NETWORK" -j ACCEPT
iptables -A OUTPUT -d "$HOST_NETWORK" -j ACCEPT

iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT DROP

iptables -A OUTPUT -m set --match-set blocked-github dst -j REJECT --reject-with icmp-admin-prohibited
iptables -A OUTPUT -m set --match-set allowed-domains dst -j ACCEPT
iptables -A OUTPUT -j REJECT --reject-with icmp-admin-prohibited

# Everything above is IPv4 only, so shut IPv6 off entirely rather than leave it as a bypass.
if ! {
  ip6tables -F &&
    ip6tables -A INPUT -i lo -j ACCEPT &&
    ip6tables -A OUTPUT -o lo -j ACCEPT &&
    ip6tables -P INPUT DROP &&
    ip6tables -P FORWARD DROP &&
    ip6tables -P OUTPUT DROP
}; then
  if ip -6 addr show scope global | grep -q inet6; then
    echo "ERROR: Failed to block IPv6 egress"
    exit 1
  fi
  echo "ip6tables unavailable, but there is no global IPv6 address"
fi

echo "Firewall configured; verifying..."
fail=0
for url in https://example.com https://github.com https://api.github.com/zen \
  https://codeload.github.com https://objects.githubusercontent.com; do
  if curl -fsS --connect-timeout 5 -o /dev/null "$url" 2>/dev/null; then
    echo "ERROR: $url is reachable"
    fail=1
  else
    echo "OK: $url is blocked"
  fi
done
for url in https://pypi.org/simple/ https://registry.npmjs.org/ https://api.anthropic.com \
  https://antigravity.google https://marketplace.visualstudio.com; do
  if curl -sS --connect-timeout 5 -o /dev/null "$url" 2>/dev/null; then
    echo "OK: $url is reachable"
  else
    echo "ERROR: $url is unreachable"
    fail=1
  fi
done
exit "$fail"
