# tau-stack installer for Ubuntu/Debian (non-NixOS) hosts.
#
# Body only: it is wrapped by pkgs.writeShellApplication, which prepends the
# shebang + `set -euo pipefail` and exposes $TAU_STACK_PROFILE (the Nix-built
# systemd profile). Run it as root via `sudo nix run .#install-ubuntu`.
#
# Reads /etc/tau-stack/config, generates secrets into /etc/tau-stack/secrets,
# provisions PostgreSQL, installs the systemd units, and starts the stack. It
# is idempotent: re-run after `nix flake update` to upgrade.

if [ "$(id -u)" -ne 0 ]; then
  echo "tau-stack: must run as root (try: sudo nix run .#install-ubuntu)" >&2
  exit 1
fi

CONFIG=/etc/tau-stack/config
if [ ! -f "$CONFIG" ]; then
  echo "tau-stack: missing $CONFIG. Create it first (see README, 'Ubuntu/Debian'):" >&2
  echo "  DOMAIN=tau.example.com" >&2
  echo "  TLS=false" >&2
  echo "  # ACME_EMAIL=admin@example.com   # required when TLS=true" >&2
  exit 1
fi

# shellcheck source=/dev/null
. "$CONFIG"

: "${DOMAIN:?tau-stack: set DOMAIN in $CONFIG}"
TLS="${TLS:-false}"
if [ "$TLS" = "true" ]; then
  SCHEME=https
  : "${ACME_EMAIL:?tau-stack: set ACME_EMAIL in $CONFIG when TLS=true}"
else
  SCHEME=http
fi

echo "tau-stack: installing for domain '$DOMAIN' (tls=$TLS)"

# --- secrets: generate once, never rotate on re-run ---
SECRETS=/etc/tau-stack/secrets
install -d -m 700 /etc/tau-stack "$SECRETS"

if [ ! -e "$SECRETS/tau-tower.env" ]; then
  ( umask 077
    printf 'TAU_TOWER_USERNAME=%s\nTAU_TOWER_PASSWORD=%s\n' \
      "tau" "$(openssl rand -hex 16)" > "$SECRETS/tau-tower.env" )
  echo "tau-stack: generated $SECRETS/tau-tower.env (copy these creds into the tau-radio client)"
fi

if [ ! -e "$SECRETS/garage.env" ]; then
  ( umask 077
    printf 'GARAGE_RPC_SECRET=%s\n' "$(openssl rand -hex 32)" > "$SECRETS/garage.env" )
  echo "tau-stack: generated $SECRETS/garage.env"
fi

if [ ! -e "$SECRETS/s3.env" ]; then
  ( umask 077
    printf 'S3_ACCESS_KEY_ID=GK%s\nS3_SECRET_ACCESS_KEY=%s\n' \
      "$(openssl rand -hex 12)" "$(openssl rand -hex 32)" > "$SECRETS/s3.env" )
  echo "tau-stack: generated $SECRETS/s3.env"
fi

# --- PostgreSQL: distro package, asciinema role + db (peer auth) ---
if ! command -v psql >/dev/null 2>&1; then
  echo "tau-stack: installing PostgreSQL via apt..."
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y postgresql
fi
systemctl enable --now postgresql

if ! getent passwd asciinema >/dev/null; then
  useradd --system --home-dir /var/lib/asciinema --shell /usr/sbin/nologin asciinema
fi

if ! runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='asciinema'" | grep -q 1; then
  runuser -u postgres -- createuser asciinema
fi
if ! runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_database WHERE datname='asciinema'" | grep -q 1; then
  runuser -u postgres -- createdb -O asciinema asciinema
fi

# --- config files (substitute host-specific placeholders) ---
sed -e "s|@DOMAIN@|$DOMAIN|g" -e "s|@SCHEME@|$SCHEME|g" \
  "$TAU_STACK_PROFILE/etc/tau-stack/asciinema.env.in" > /etc/tau-stack/asciinema.env
chmod 644 /etc/tau-stack/asciinema.env

install -Dm644 "$TAU_STACK_PROFILE/etc/garage.toml" /etc/garage.toml

install -d -m 755 /etc/caddy
if [ "$TLS" = "true" ]; then
  sed -e "s|@DOMAIN@|$DOMAIN|g" -e "s|@ACME_EMAIL@|$ACME_EMAIL|g" \
    "$TAU_STACK_PROFILE/etc/caddy/Caddyfile.tls" > /etc/caddy/Caddyfile
else
  sed -e "s|@DOMAIN@|$DOMAIN|g" \
    "$TAU_STACK_PROFILE/etc/caddy/Caddyfile.http" > /etc/caddy/Caddyfile
fi

# --- GC root: the unit files reference /nix/store paths, so pin the profile
# (and transitively its whole closure) against `nix-collect-garbage`. On
# upgrade re-runs this repoints to the new profile, freeing the old closure. ---
install -d -m 755 /nix/var/nix/gcroots
ln -sfn "$TAU_STACK_PROFILE" /nix/var/nix/gcroots/tau-stack

# --- systemd units ---
for unit in garage tau-stack-garage-provision tau-tower asciinema-server caddy; do
  install -Dm644 "$TAU_STACK_PROFILE/systemd/$unit.service" "/etc/systemd/system/$unit.service"
done

systemctl daemon-reload
systemctl enable --now \
  garage.service \
  tau-stack-garage-provision.service \
  tau-tower.service \
  asciinema-server.service \
  caddy.service

PUBLIC_PORTS="80"
if [ "$TLS" = "true" ]; then PUBLIC_PORTS="80, 443"; fi

echo
echo "tau-stack: done. Services started for $SCHEME://$DOMAIN"
echo "  - secrets in $SECRETS (root, 0600); tau-radio creds are in tau-tower.env"
echo "  - open ports $PUBLIC_PORTS and 8001 (stream ingest) in your firewall (e.g. ufw allow)"
echo "  - first login: journalctl -u asciinema-server -g 'url from email' -e   (see README)"
