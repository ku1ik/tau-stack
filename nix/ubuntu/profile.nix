# Plain-systemd deployment profile for Ubuntu/Debian (non-NixOS) hosts.
#
# Produces a directory of artifacts that nix/ubuntu/install.sh drops onto the
# host: systemd unit files (referencing the Nix-built service binaries by store
# path), /etc config, and the Garage provisioning oneshot. The routing,
# provisioning and service env all come from common.nix, so this stays in lock
# step with the NixOS module.
#
# Host-specific values (domain, scheme, ACME email) are emitted as @PLACEHOLDER@
# tokens; the installer substitutes them from /etc/tau-stack/config at install
# time. Secrets are never baked in: units read them from /etc/tau-stack/secrets
# via systemd EnvironmentFile.
{
  pkgs,
  asciinemaPkg,
  towerPkg,
  garagePkg ? pkgs.garage,
  caddyPkg ? pkgs.caddy,
}:
let
  lib = pkgs.lib;
  common = import ../common.nix { inherit pkgs lib; };

  # Fixed host paths the installer also knows about.
  secretsDir = "/etc/tau-stack/secrets";
  stateDir = "/var/lib";

  envFileText =
    attrs: lib.concatStringsSep "\n" (lib.mapAttrsToList (k: v: "${k}=${toString v}") attrs) + "\n";

  # --- Garage ---
  garageToml = common.garageConfigToml (
    common.garageSettings {
      metadataDir = "${stateDir}/garage/meta";
      dataDir = "${stateDir}/garage/data";
    }
  );

  garageUnit = pkgs.writeText "garage.service" ''
    [Unit]
    Description=Garage S3 object store (tau-stack)
    After=network.target

    [Service]
    Type=simple
    DynamicUser=true
    StateDirectory=garage
    StateDirectoryMode=0700
    Environment=GARAGE_CONFIG_FILE=/etc/garage.toml
    EnvironmentFile=${secretsDir}/garage.env
    ExecStart=${garagePkg}/bin/garage server
    Restart=on-failure
    RestartSec=5

    [Install]
    WantedBy=multi-user.target
  '';

  provisionUnit = pkgs.writeText "tau-stack-garage-provision.service" ''
    [Unit]
    Description=Provision Garage layout, bucket and key for tau-stack
    After=garage.service
    Requires=garage.service
    Before=asciinema-server.service

    [Service]
    Type=oneshot
    RemainAfterExit=true
    Environment=GARAGE_CONFIG_FILE=/etc/garage.toml
    Environment=PATH=${
      lib.makeBinPath [
        garagePkg
        pkgs.coreutils
        pkgs.gnused
        pkgs.gnugrep
      ]
    }
    # GARAGE_RPC_SECRET (CLI auth) + S3 creds (key import) come from here.
    EnvironmentFile=${secretsDir}/garage.env
    EnvironmentFile=${secretsDir}/s3.env
    ExecStart=${common.provisionScript { }}

    [Install]
    WantedBy=multi-user.target
  '';

  # --- tau-tower ---
  # Secret-free tower.toml in the store; tau-tower finds it at
  # $XDG_CONFIG_HOME/tau/tower.toml and overlays creds from the environment.
  towerConfigDir = pkgs.runCommand "tau-tower-config" { } ''
    install -Dm444 ${(pkgs.formats.toml { }).generate "tower.toml" (common.towerSettings { })} \
      "$out/tau/tower.toml"
  '';

  towerUnit = pkgs.writeText "tau-tower.service" ''
    [Unit]
    Description=tau-tower webradio broadcast server (tau-stack)
    After=network.target

    [Service]
    Type=simple
    DynamicUser=true
    Environment=XDG_CONFIG_HOME=${towerConfigDir}
    EnvironmentFile=${secretsDir}/tau-tower.env
    ExecStart=${towerPkg}/bin/tau-tower
    Restart=on-failure
    RestartSec=5
    ProtectSystem=strict
    ProtectHome=true
    PrivateTmp=true
    NoNewPrivileges=true
    ProtectKernelTunables=true
    ProtectKernelModules=true
    ProtectControlGroups=true
    RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
    RestrictNamespaces=true
    LockPersonality=true

    [Install]
    WantedBy=multi-user.target
  '';

  # --- asciinema server ---
  # Generate + persist SECRET_KEY_BASE and the Erlang cookie in the data dir
  # (mirrors the upstream NixOS module) so they survive restarts. tr's stderr is
  # silenced: head closes the pipe at N bytes, so tr hits a harmless EPIPE.
  asciinemaSecretGen = pkgs.writeShellScript "asciinema-server-secrets" ''
    umask 077
    test -n "''${SECRET_KEY_BASE:-}" || test -s "$HOME/secret_key_base" ||
      tr -dc A-Za-z0-9 </dev/urandom 2>/dev/null | head -c 64 >"$HOME/secret_key_base"
    test -n "''${RELEASE_COOKIE:-}" || test -s "$HOME/release_cookie" ||
      tr -dc A-Za-z0-9 </dev/urandom 2>/dev/null | head -c 32 >"$HOME/release_cookie"
  '';

  asciinemaStart = pkgs.writeShellScript "asciinema-server-start" ''
    [ -n "''${SECRET_KEY_BASE:-}" ] || SECRET_KEY_BASE="$(cat "$HOME/secret_key_base")"; export SECRET_KEY_BASE
    [ -n "''${RELEASE_COOKIE:-}" ] || RELEASE_COOKIE="$(cat "$HOME/release_cookie")"; export RELEASE_COOKIE
    exec ${asciinemaPkg}/bin/server
  '';

  # Non-secret wiring env (placeholders substituted by the installer). The
  # release shells out to rsvg-convert/pngquant/fd/which by bare name.
  asciinemaEnvIn = pkgs.writeText "asciinema.env.in" (
    envFileText (
      common.asciinemaWiringEnv {
        domain = "@DOMAIN@";
        scheme = "@SCHEME@";
      }
      // {
        ADMIN_PANEL_ON_MAIN_ENDPOINT = 1;
        ERL_EPMD_ADDRESS = "127.0.0.1";
        HOME = "${stateDir}/asciinema";
        DATA_DIR = "${stateDir}/asciinema";
        CACHE_PATH = "/var/cache/asciinema";
        RELEASE_TMP = "/run/asciinema";
        # Local PostgreSQL over the unix socket with peer auth (Debian's socket
        # dir is /run/postgresql); the installer creates the asciinema role + db.
        DATABASE_URL = "ecto://asciinema@localhost/asciinema?socket_dir=/run/postgresql";
        # The special tools the release shells out to by bare name, then the host
        # system path so standard utilities (sh, env, ...) stay reachable.
        PATH =
          lib.makeBinPath [
            pkgs.librsvg
            pkgs.pngquant
            pkgs.fd
            pkgs.which
            pkgs.coreutils
          ]
          + ":/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
      }
    )
  );

  asciinemaUnit = pkgs.writeText "asciinema-server.service" ''
    [Unit]
    Description=asciinema server (tau-stack)
    After=network-online.target postgresql.service tau-stack-garage-provision.service
    Wants=network-online.target tau-stack-garage-provision.service
    Requires=postgresql.service

    [Service]
    User=asciinema
    Group=asciinema
    StateDirectory=asciinema
    CacheDirectory=asciinema
    RuntimeDirectory=asciinema
    RuntimeDirectoryMode=0700
    EnvironmentFile=/etc/tau-stack/asciinema.env
    EnvironmentFile=${secretsDir}/s3.env
    ExecStartPre=${asciinemaSecretGen}
    ExecStart=${asciinemaStart}
    Restart=on-failure
    RestartSec=5
    ProtectSystem=strict
    ReadWritePaths=${stateDir}/asciinema
    ProtectHome=true
    PrivateTmp=true
    NoNewPrivileges=true

    [Install]
    WantedBy=multi-user.target
  '';

  # --- Caddy ---
  # Two Caddyfile variants; the installer picks one per the host's TLS setting
  # and substitutes @DOMAIN@/@ACME_EMAIL@.
  caddyfileHttp = pkgs.writeText "Caddyfile.http" (
    common.caddyfile {
      siteAddress = "http://@DOMAIN@";
      ingestAddress = ":${toString common.ports.ingest}";
    }
  );

  caddyfileTls = pkgs.writeText "Caddyfile.tls" (
    common.caddyfile {
      siteAddress = "@DOMAIN@";
      ingestAddress = "@DOMAIN@:${toString common.ports.ingest}";
      acmeEmail = "@ACME_EMAIL@";
    }
  );

  caddyUnit = pkgs.writeText "caddy.service" ''
    [Unit]
    Description=Caddy reverse proxy (tau-stack)
    After=network-online.target
    Wants=network-online.target

    [Service]
    Type=simple
    DynamicUser=true
    StateDirectory=caddy
    # Caddy stores ACME certs under $XDG_DATA_HOME/caddy => /var/lib/caddy.
    Environment=XDG_DATA_HOME=${stateDir}
    ExecStart=${caddyPkg}/bin/caddy run --config /etc/caddy/Caddyfile --adapter caddyfile
    ExecReload=${caddyPkg}/bin/caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile --force
    AmbientCapabilities=CAP_NET_BIND_SERVICE
    Restart=on-failure
    RestartSec=5

    [Install]
    WantedBy=multi-user.target
  '';
in
pkgs.runCommand "tau-stack-systemd-profile" { } ''
  install -Dm644 ${garageUnit}     $out/systemd/garage.service
  install -Dm644 ${provisionUnit}  $out/systemd/tau-stack-garage-provision.service
  install -Dm644 ${towerUnit}      $out/systemd/tau-tower.service
  install -Dm644 ${asciinemaUnit}  $out/systemd/asciinema-server.service
  install -Dm644 ${caddyUnit}      $out/systemd/caddy.service

  install -Dm644 ${garageToml}     $out/etc/garage.toml
  install -Dm644 ${caddyfileHttp}  $out/etc/caddy/Caddyfile.http
  install -Dm644 ${caddyfileTls}   $out/etc/caddy/Caddyfile.tls
  install -Dm644 ${asciinemaEnvIn} $out/etc/tau-stack/asciinema.env.in
''
