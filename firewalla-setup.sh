#!/bin/bash
# firewalla-setup.sh
# Docker + Tailscale + inbound sshd + outbound ProxyCommand (+ optional Zeek transport to RITA)
# for a Firewalla Gold/Purple.
#
# Run as the pi user, NOT with sudo (update_crontab.sh must run as pi):
#   bash firewalla-setup.sh <ts-hostname> [--rita <rita-fqdn-or-100.x-ip>] [--sensor <name>] [--logdir /log/blog/]
#
# Example:
#   bash firewalla-setup.sh eick-firewalla --rita eick-rita.example.ts.net
#   bash firewalla-setup.sh mht-grimes-gold --rita mhthrift-rita.example.ts.net --sensor mht-grimes-gold
#
# Safe to re-run: each stage checks current state before changing anything.
# Manual steps that are NOT covered: app pairing, MSP enrollment/rename, SPS rule set,
# and creating the dataimport account on the RITA box.

NAME=""
RITA=""
SENSOR=""
LOGDIR="/log/blog/"
TS_DIR="/home/pi/docker/tailscale"
COMPOSE_VERSION="2.27.1"   # same v2 release the working units run
USER_CRON="/home/pi/.firewalla/config/user_crontab"
SSHD_DROPIN_DIR="/home/pi/.router/config/sshd_config.d"
SSHD_DROPIN="$SSHD_DROPIN_DIR/99-tailscale-listen.conf"
RELOAD_SSHD="/home/pi/firerouter/plugins/sshd/reload_sshd.sh"
WARNINGS=0
CRON_CHANGED=0

info() { echo "==== $*"; }
ok()   { echo "OK: $*"; }
warn() { echo "WARN: $*" >&2; WARNINGS=$((WARNINGS + 1)); }
die()  { echo "FAIL: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: bash firewalla-setup.sh <ts-hostname> [--rita <host>] [--sensor <name>] [--logdir <dir>]

  <ts-hostname>   Tailscale/MSP device name, e.g. clientname-firewalla
  --rita <host>   RITA FQDN (ends in .ts.net) or 100.x IP. Enables the Zeek transport stage.
  --sensor <name> Only for a RITA box that takes logs from several Firewallas.
                  Logs go to /opt/zeek/remotelogs/<name>/ on RITA instead of the
                  shared default (Firewalla__1000), which every Firewalla uses.
                  Use the Firewalla's own name, e.g. mht-grimes-gold.
  --logdir <dir>  Local Zeek log directory (default /log/blog/)
EOF
  exit 1
}

add_cron_line() {
  # Adds an exact line to user_crontab only if it is not already there.
  touch "$USER_CRON"
  if [ -s "$USER_CRON" ] && [ -n "$(tail -c1 "$USER_CRON")" ]; then
    echo >> "$USER_CRON"
  fi
  if grep -qxF -- "$1" "$USER_CRON"; then
    ok "user_crontab already has: $1"
    return 1
  fi
  echo "$1" >> "$USER_CRON"
  ok "added to user_crontab: $1"
  return 0
}

# ---------------------------------------------------------------- args and preflight
while [ $# -gt 0 ]; do
  case "$1" in
    --rita)    [ -n "$2" ] || usage; RITA="$2"; shift 2 ;;
    --sensor)  [ -n "$2" ] || usage; SENSOR="$2"; shift 2 ;;
    --logdir)  [ -n "$2" ] || usage; LOGDIR="$2"; shift 2 ;;
    -h|--help) usage ;;
    -*)        die "Unknown option: $1" ;;
    *)         NAME="$1"; shift ;;
  esac
done

[ -n "$NAME" ] || usage
[ "$(id -u)" -ne 0 ] || die "Run as pi, not root or sudo."
[[ "$NAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "Hostname must be lowercase letters, digits and hyphens: $NAME"
if [ -n "$SENSOR" ]; then
  [ -n "$RITA" ] || die "--sensor needs --rita."
  [[ "$SENSOR" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "Sensor name must be lowercase letters, digits and hyphens: $SENSOR"
fi
case "$NAME" in *-firewalla|mht-*) ;; *) warn "Hostname does not end in -firewalla. It must match the MSP device name exactly." ;; esac

# ---------------------------------------------------------------- docker
info "Docker"
sudo systemctl start docker || die "Could not start docker."
sudo systemctl enable docker >/dev/null 2>&1
sudo docker info >/dev/null 2>&1 || die "Docker is not responding."
ok "docker running"
add_cron_line "@reboot sleep 30 && systemctl start docker" && CRON_CHANGED=1

# ---------------------------------------------------------------- tailscale container
info "Tailscale container"
if ! sudo docker compose version >/dev/null 2>&1; then
  # Some images (e.g. Gold Plus) ship without the v2 plugin. Never fall back to
  # docker-compose v1 (1.29.2 hits the ContainerConfig bug). Install the v2 binary
  # under /home/pi (persists) and link it where the docker CLI looks for plugins.
  case "$(uname -m)" in
    x86_64)        COMPOSE_ARCH="x86_64" ;;
    aarch64|arm64) COMPOSE_ARCH="aarch64" ;;
    *)             die "docker compose v2 plugin not found and no download for arch $(uname -m)." ;;
  esac
  COMPOSE_BIN="/home/pi/docker/bin/docker-compose"
  COMPOSE_PLUGIN="/usr/local/lib/docker/cli-plugins/docker-compose"
  if [ ! -x "$COMPOSE_BIN" ]; then
    warn "docker compose v2 plugin not found - installing v$COMPOSE_VERSION to $COMPOSE_BIN"
    sudo mkdir -p "$(dirname "$COMPOSE_BIN")"
    sudo chown pi:pi /home/pi/docker "$(dirname "$COMPOSE_BIN")"
    curl -fsSL "https://github.com/docker/compose/releases/download/v$COMPOSE_VERSION/docker-compose-linux-$COMPOSE_ARCH" -o "$COMPOSE_BIN.tmp" \
      || { rm -f "$COMPOSE_BIN.tmp"; die "Could not download docker compose v$COMPOSE_VERSION."; }
    chmod +x "$COMPOSE_BIN.tmp" && mv "$COMPOSE_BIN.tmp" "$COMPOSE_BIN"
  fi
  sudo mkdir -p "$(dirname "$COMPOSE_PLUGIN")"
  sudo ln -sf "$COMPOSE_BIN" "$COMPOSE_PLUGIN"
  sudo docker compose version >/dev/null 2>&1 || die "docker compose v2 still not working after install ($COMPOSE_BIN)."
fi
ok "$(sudo docker compose version 2>/dev/null | head -n1)"

sudo mkdir -p "$TS_DIR"
# Not recursive on purpose: leaves ./state alone.
sudo chown pi:pi /home/pi/docker "$TS_DIR"

COMPOSE="$TS_DIR/docker-compose.yml"
if [ -f "$COMPOSE" ]; then
  if grep -q "TS_HOSTNAME=$NAME\$" "$COMPOSE"; then
    ok "compose file exists with TS_HOSTNAME=$NAME (left unchanged)"
  else
    warn "compose file exists but TS_HOSTNAME is not $NAME. Left unchanged - check $COMPOSE"
  fi
else
  cat > "$COMPOSE" <<EOF
version: "3"
services:
  tailscale:
    image: tailscale/tailscale:latest
    container_name: tailscale
    network_mode: host
    cap_add:
      - NET_ADMIN
      - NET_RAW
    volumes:
      - ./state:/var/lib/tailscale
      - /dev/net/tun:/dev/net/tun
    environment:
      - TS_STATE_DIR=/var/lib/tailscale
      - TS_HOSTNAME=$NAME
      - TS_USERSPACE=false
    restart: unless-stopped
EOF
  ok "wrote $COMPOSE"
fi

sudo docker image inspect tailscale/tailscale:latest >/dev/null 2>&1 || sudo docker pull tailscale/tailscale:latest >/dev/null || die "Could not pull the tailscale image."
( cd "$TS_DIR" && sudo docker compose up -d ) || die "docker compose up failed."

sleep 8
if [ "$(sudo docker inspect -f '{{.State.Restarting}}' tailscale 2>/dev/null)" = "true" ]; then
  sudo docker logs --tail 15 tailscale 2>&1
  die "tailscale container is restart-looping. The usual cause is saved flags that do not match the compose file (see log above)."
fi
ok "container is up"

TS_IP=$(sudo docker exec tailscale tailscale ip -4 2>/dev/null | head -n1)
if [ -z "$TS_IP" ]; then
  info "Tailscale login required - open the URL below on another device and approve it"
  sudo timeout 600 docker exec tailscale tailscale up --accept-dns=false --hostname="$NAME" || die "tailscale up failed or timed out."
  TS_IP=$(sudo docker exec tailscale tailscale ip -4 2>/dev/null | head -n1)
fi
[ -n "$TS_IP" ] || die "No Tailscale IP after login."
ok "Tailscale IP: $TS_IP"
ip -4 addr show tailscale0 2>/dev/null | grep -q "$TS_IP" || warn "tailscale0 does not show $TS_IP on the host (userspace mode?)."

# ---------------------------------------------------------------- inbound sshd
info "sshd (inbound over Tailscale)"
sudo mkdir -p "$SSHD_DROPIN_DIR"
echo "ListenAddress $TS_IP" | sudo tee "$SSHD_DROPIN" >/dev/null
sudo bash "$RELOAD_SSHD" >/dev/null 2>&1

if ! grep -q "ListenAddress $TS_IP" /etc/ssh/sshd_config; then
  warn "Drop-in line did not appear in /etc/ssh/sshd_config after reload_sshd.sh."
fi
sudo sshd -t || die "sshd config test failed. sshd was NOT restarted."
sudo systemctl restart ssh
sleep 2
if ! sudo systemctl is-active --quiet ssh; then
  warn "sshd did not start with the drop-in. Rolling back."
  sudo rm -f "$SSHD_DROPIN"
  sudo bash "$RELOAD_SSHD" >/dev/null 2>&1
  sudo systemctl restart ssh
  die "sshd failed with the drop-in; rolled back. Investigate before retrying."
fi
if sudo ss -tln | grep -q "${TS_IP}:22[[:space:]]"; then
  ok "sshd is listening on ${TS_IP}:22"
else
  warn "sshd is NOT listening on ${TS_IP}:22. Run: sudo journalctl -u ssh -n 20"
fi
add_cron_line "@reboot sleep 120 && sudo /bin/bash $RELOAD_SSHD && sudo systemctl restart ssh" && CRON_CHANGED=1

# ---------------------------------------------------------------- outbound ssh through the container
info "Outbound SSH through the Tailscale container"
sudo docker exec tailscale tailscale nc --help 2>&1 | grep -qi usage || warn "tailscale nc not available in the container."
mkdir -p /home/pi/.ssh
chmod 700 /home/pi/.ssh
SSHCFG="/home/pi/.ssh/config"
# docker exec needs -i: without it stdin is not attached, tailscale nc exits at once, and ssh
# fails with "kex_exchange_identification: Connection closed by remote host".
if grep -q "docker exec tailscale tailscale nc" "$SSHCFG" 2>/dev/null; then
  sed -i 's/docker exec tailscale tailscale nc/docker exec -i tailscale tailscale nc/' "$SSHCFG" || die "could not update $SSHCFG"
  ok "added the missing -i to the ProxyCommand in $SSHCFG"
elif grep -q "tailscale nc" "$SSHCFG" 2>/dev/null; then
  ok "ProxyCommand block already in $SSHCFG"
else
  [ -s "$SSHCFG" ] && echo >> "$SSHCFG"
  cat >> "$SSHCFG" <<'EOF'
Host 100.*.*.* *.ts.net
    ProxyCommand sudo docker exec -i tailscale tailscale nc %h %p
    StrictHostKeyChecking no
EOF
  chmod 600 "$SSHCFG"
  ok "added ProxyCommand block to $SSHCFG"
fi

# ---------------------------------------------------------------- optional: zeek transport to RITA
if [ -n "$RITA" ]; then
  info "Zeek transport to $RITA"
  case "$RITA" in
    *.ts.net|100.*) ;;
    10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) info "RITA host is a LAN address: logs go over the local network, not Tailscale." ;;
    *) warn "RITA host is not a .ts.net name, 100.x IP or LAN IP, so the ProxyCommand will not apply to it." ;;
  esac

  KEY="/home/pi/.ssh/id_ed25519_dataimport"
  DEST="dataimport@$RITA"
  [ -f "$KEY" ] || ssh-keygen -t ed25519 -f "$KEY" -N '' -q || die "ssh-keygen failed."
  for f in id_rsa_dataimport id_rsa_dataimport.pub; do
    if [ -f "/home/pi/.ssh/$f" ] && [ ! -L "/home/pi/.ssh/$f" ]; then
      mv "/home/pi/.ssh/$f" "/home/pi/.ssh/$f.old"
      warn "Moved old /home/pi/.ssh/$f to $f.old"
    fi
  done
  ln -sf "$KEY" /home/pi/.ssh/id_rsa_dataimport
  ln -sf "$KEY.pub" /home/pi/.ssh/id_rsa_dataimport.pub

  SSHTEST="ssh -i $KEY -o BatchMode=yes -o PasswordAuthentication=no -o ConnectTimeout=20 $DEST true"
  if $SSHTEST 2>/dev/null; then
    ok "keyless login to $DEST works"
  else
    info "Installing the key on RITA - enter the dataimport password when prompted"
    ssh-copy-id -i "$KEY.pub" "$DEST" || die "ssh-copy-id failed. Does the dataimport account exist on RITA?"
    $SSHTEST 2>/dev/null || die "Key installed but keyless login still fails. On RITA, /home/dataimport and .ssh must be owned by dataimport:dataimport (700 on .ssh, 600 on authorized_keys)."
    ok "keyless login to $DEST works"
  fi

  # Firewalla rebuilds /usr/local/bin on reboot, so a copy there disappears and the
  # cron job fails silently. /home/pi survives reboots and upgrades.
  TRANSPORT_DIR="/home/pi/zeek-log-transport"
  TRANSPORT="$TRANSPORT_DIR/zeek_log_transport.sh"
  OLD_TRANSPORT="/usr/local/bin/zeek_log_transport.sh"
  mkdir -p "$TRANSPORT_DIR" || die "Could not create $TRANSPORT_DIR."
  if [ ! -s "$TRANSPORT" ]; then
    if [ -s "$OLD_TRANSPORT" ]; then
      cp "$OLD_TRANSPORT" "$TRANSPORT" || die "Could not copy transport script."
    else
      curl -fsSL https://raw.githubusercontent.com/activecm/zeek-log-transport/master/zeek_log_transport.sh -o "$TRANSPORT" || die "Could not download the transport script."
    fi
    ok "installed $TRANSPORT"
  else
    ok "$TRANSPORT already installed"
  fi
  chmod 755 "$TRANSPORT"

  # Earlier versions of this script pointed cron at /usr/local/bin. Drop those lines.
  if [ -f "$USER_CRON" ] && grep -qF "$OLD_TRANSPORT" "$USER_CRON"; then
    cp "$USER_CRON" "$USER_CRON.bak-transport"
    grep -vF "$OLD_TRANSPORT" "$USER_CRON.bak-transport" > "$USER_CRON"
    CRON_CHANGED=1
    warn "Removed old $OLD_TRANSPORT line(s) from user_crontab (backup: $USER_CRON.bak-transport)"
  fi

  # With --sensor, this Firewalla gets its own folder on RITA. Any other transport
  # line (old default folder, or a different sensor name) is replaced, so a re-run
  # never leaves two transports pushing the same logs.
  TRANSPORT_ARGS="--dest $DEST --localdir $LOGDIR"
  [ -n "$SENSOR" ] && TRANSPORT_ARGS="$TRANSPORT_ARGS --remotedir /opt/zeek/remotelogs/$SENSOR/"
  CRON_LINE="50 * * * * $TRANSPORT $TRANSPORT_ARGS"
  if [ -f "$USER_CRON" ] && grep -F "$TRANSPORT" "$USER_CRON" | grep -qvxF -- "$CRON_LINE"; then
    cp "$USER_CRON" "$USER_CRON.bak-sensor"
    grep -vF "$TRANSPORT" "$USER_CRON.bak-sensor" > "$USER_CRON"
    CRON_CHANGED=1
    warn "Replaced an existing transport line in user_crontab (backup: $USER_CRON.bak-sensor)"
  fi

  [ -d "$LOGDIR" ] || warn "Log directory $LOGDIR does not exist on this unit."
  # shellcheck disable=SC2086
  "$TRANSPORT" $TRANSPORT_ARGS
  rc=$?
  if [ "$rc" -eq 0 ]; then ok "test transfer finished without error"; else warn "test transfer exited with code $rc"; fi

  add_cron_line "$CRON_LINE" && CRON_CHANGED=1
fi

# ---------------------------------------------------------------- apply crontab
if [ "$CRON_CHANGED" -eq 1 ]; then
  info "Applying user_crontab"
  /home/pi/firewalla/scripts/update_crontab.sh >/dev/null 2>&1 || warn "update_crontab.sh returned an error."
fi
echo
echo "Active crontab entries added by this script:"
crontab -l 2>/dev/null | grep -E 'systemctl start docker|reload_sshd|zeek_log_transport' || echo "(none found)"

# ---------------------------------------------------------------- summary
info "Summary"
echo "Device name:   $NAME"
echo "Tailscale IP:  $TS_IP"
[ -n "$SENSOR" ] && echo "RITA sensor:   $SENSOR (logs land in /opt/zeek/remotelogs/$SENSOR/ on $RITA)"
echo "Test from your workstation:  ssh pi@$TS_IP"
if [ "$WARNINGS" -gt 0 ]; then
  echo "Finished with $WARNINGS warning(s). Read the WARN lines above."
else
  echo "Finished with no warnings."
fi
