#!/usr/bin/env bash
# One-time setup of F1Tracker on a fresh Oracle Cloud VM running Ubuntu or Oracle Linux
# (Ampere A1 or AMD, Always Free works).
# Run it on the VM:
#   curl -fsSL https://raw.githubusercontent.com/ksbn/F1-race-tracking-app/main/deploy/oracle/setup.sh | bash
# Optional: curl ... | DOMAIN=f1.example.com bash   (otherwise <public-ip>.sslip.io is used)
# Safe to run again: it updates the code and restarts the stack.
set -euo pipefail

REPO="${REPO:-https://github.com/ksbn/F1-race-tracking-app.git}"
APP_DIR="${APP_DIR:-/opt/f1tracker}"
STACK="$APP_DIR/deploy/oracle"
. /etc/os-release
case "${ID:-}" in
  ubuntu|debian) OS=debian ;;
  ol|rhel|centos|rocky|almalinux) OS=rhel ;;
  *) echo "Unsupported OS: ${PRETTY_NAME:-unknown}. Use Ubuntu or Oracle Linux." >&2; exit 1 ;;
esac
echo "==> Detected ${PRETTY_NAME:-$ID}"

echo "==> Adding swap if the VM has none"
# The Always Free E2.1.Micro has 1 GB of memory; 2 GB of swap keeps dnf/apt and the Docker build from running out of it.
if [ -z "$(swapon --show)" ]; then
  sudo dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile >/dev/null
  sudo swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
fi

if [ "$OS" = debian ]; then
  export DEBIAN_FRONTEND=noninteractive
  echo "==> Installing packages"
  sudo apt-get update -qq
  echo "iptables-persistent iptables-persistent/autosave_v4 boolean true" | sudo debconf-set-selections
  echo "iptables-persistent iptables-persistent/autosave_v6 boolean true" | sudo debconf-set-selections
  sudo -E apt-get install -y -qq git curl iptables-persistent >/dev/null

  echo "==> Opening ports 80 and 443 in the VM firewall"
  # Oracle's Ubuntu images ship iptables rules that reject everything except SSH,
  # even when the VCN security list allows the port. Done before Docker is installed,
  # so the saved rules do not include Docker's own chains.
  changed=0
  for rule in "-p tcp --dport 80" "-p tcp --dport 443" "-p udp --dport 443"; do
    # shellcheck disable=SC2086
    if ! sudo iptables -C INPUT $rule -j ACCEPT 2>/dev/null; then
      sudo iptables -I INPUT 1 $rule -j ACCEPT
      changed=1
    fi
  done
  if [ "$changed" = 1 ]; then
    sudo netfilter-persistent save >/dev/null
  fi
else
  echo "==> Installing packages"
  sudo dnf install -y -q git dnf-plugins-core  # curl is preinstalled (curl-minimal) >/dev/null

  echo "==> Opening ports 80 and 443 in the VM firewall"
  # Oracle Linux images run firewalld with only SSH open, even when the VCN security list allows the port.
  if command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
    sudo firewall-cmd --quiet --permanent --add-service=http --add-service=https --add-port=443/udp
    sudo firewall-cmd --quiet --reload
  fi
fi

echo "==> Installing Docker"
if ! command -v docker >/dev/null; then
  if [ "$OS" = debian ]; then
    curl -fsSL https://get.docker.com | sudo sh >/dev/null
  else
    # get.docker.com does not support Oracle Linux; Docker's CentOS repository works for it
    sudo dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
    sudo dnf remove -y -q podman buildah runc >/dev/null 2>&1 || true  # conflict with docker-ce if present
    sudo dnf install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
  fi
fi
sudo systemctl enable --now docker

echo "==> Getting the code into $APP_DIR"
if [ -d "$APP_DIR/.git" ]; then
  git -C "$APP_DIR" fetch --quiet origin main
  git -C "$APP_DIR" reset --quiet --hard origin/main
else
  sudo mkdir -p "$APP_DIR"
  sudo chown "$USER:$USER" "$APP_DIR"
  git clone --quiet "$REPO" "$APP_DIR"
fi

echo "==> Writing $STACK/.env"
if [ ! -f "$STACK/.env" ]; then
  cp "$STACK/.env.example" "$STACK/.env"
fi
if [ -n "${DOMAIN:-}" ]; then
  sed -i "s|^DOMAIN=.*|DOMAIN=$DOMAIN|" "$STACK/.env"
elif ! grep -q '^DOMAIN=.' "$STACK/.env"; then
  ip="$(curl -fsS https://api.ipify.org)"
  sed -i "s|^DOMAIN=.*|DOMAIN=$ip.sslip.io|" "$STACK/.env"
fi
domain="$(grep '^DOMAIN=' "$STACK/.env" | cut -d= -f2)"

echo "==> Building and starting the app"
sudo docker compose -f "$STACK/compose.yaml" up -d --build
sudo docker image prune -f >/dev/null

echo
echo "Done. Open https://$domain (the certificate can take a minute on first start)."
echo "Logs: sudo docker compose -f $STACK/compose.yaml logs -f"
