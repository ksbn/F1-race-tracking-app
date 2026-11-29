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
RELAY_SUBNET=172.30.0.0/24  # the stack's Docker network (compose.yaml); the home relay listens on its gateway
RELAY_PORT=1080
. /etc/os-release
case "${ID:-}" in
  ubuntu|debian) OS=debian ;;
  ol|rhel|centos|rocky|almalinux) OS=rhel ;;
  *) echo "Unsupported OS: ${PRETTY_NAME:-unknown}. Use Ubuntu or Oracle Linux." >&2; exit 1 ;;
esac
echo "==> Detected ${PRETTY_NAME:-$ID}"

echo "==> Adding swap if the VM has less than 2 GB"
# The Always Free E2.1.Micro has 1 GB of memory; 2 GB of swap keeps dnf/apt and the Docker build from running out of it.
# Some Oracle images already have a small swap, so check the total, not just whether any exists.
swap_kb="$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)"
if [ "${swap_kb:-0}" -lt 1900000 ] && ! swapon --show=NAME --noheadings | grep -qx /swapfile; then
  [ -f /swapfile ] || sudo dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile >/dev/null
  sudo swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
fi
free -h | sed -n '1,3p'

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
  # The last rule lets the app container reach the home relay tunnel on the Docker gateway.
  for rule in "-p tcp --dport 80" "-p tcp --dport 443" "-p udp --dport 443" "-s $RELAY_SUBNET -p tcp --dport $RELAY_PORT"; do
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
  # dnf loads metadata for every enabled repository; Oracle's images enable many, which is more than
  # 1 GB of memory can hold. Only BaseOS and AppStream (plus Docker's repository) are needed here.
  major="${VERSION_ID%%.*}"
  if [ "$ID" = ol ]; then
    DNF_REPOS="--disablerepo=* --enablerepo=ol${major}_baseos_latest,ol${major}_appstream"
  else
    DNF_REPOS=""
  fi
  # The Oracle Cloud Agent also uses a lot of memory; pause it while packages install.
  if systemctl is-active --quiet oracle-cloud-agent 2>/dev/null; then
    sudo systemctl stop oracle-cloud-agent
    trap 'sudo systemctl start oracle-cloud-agent' EXIT
  fi

  echo "==> Installing packages"
  # curl is preinstalled (curl-minimal)
  if ! command -v git >/dev/null || ! dnf config-manager --help >/dev/null 2>&1; then
    # shellcheck disable=SC2086
    sudo dnf install -y -q $DNF_REPOS git dnf-plugins-core >/dev/null
  fi

  echo "==> Opening ports 80 and 443 in the VM firewall"
  # Oracle Linux images run firewalld with only SSH open, even when the VCN security list allows the port.
  if command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
    sudo firewall-cmd --quiet --permanent --add-service=http --add-service=https
    sudo firewall-cmd --quiet --permanent --add-port=443/udp  # HTTP/3; firewall-cmd rejects ports and services in one call
    # lets the app container reach the home relay tunnel on the Docker gateway
    sudo firewall-cmd --quiet --permanent --add-rich-rule="rule family=ipv4 source address=$RELAY_SUBNET port port=$RELAY_PORT protocol=tcp accept"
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
    # shellcheck disable=SC2086
    sudo dnf remove -y -q $DNF_REPOS podman buildah runc >/dev/null 2>&1 || true  # conflict with docker-ce if present
    # shellcheck disable=SC2086
    sudo dnf install -y -q ${DNF_REPOS:+$DNF_REPOS,docker-ce-stable} docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
  fi
fi
sudo systemctl enable --now docker

echo "==> Allowing the home relay tunnel"
# The home relay (deploy/home-relay/) opens a SOCKS tunnel that must listen on the Docker gateway, not only on
# localhost, so the app container can use it. Its SSH key may only open that one tunnel (see authorized_keys).
echo "GatewayPorts clientspecified" | sudo tee /etc/ssh/sshd_config.d/10-f1-relay.conf >/dev/null
if ! sudo sshd -T 2>/dev/null | grep -qi '^gatewayports clientspecified'; then
  # this sshd_config does not include sshd_config.d; set it in the main file instead
  echo "GatewayPorts clientspecified" | sudo tee -a /etc/ssh/sshd_config >/dev/null
fi
sudo sshd -t
sudo systemctl reload sshd 2>/dev/null || sudo systemctl reload ssh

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
bash "$STACK/up.sh"

echo
echo "Done. Open https://$domain (the certificate can take a minute on first start)."
echo "Logs: sudo docker compose -f $STACK/compose.yaml logs -f"
