# tau-stack umbrella NixOS module.
#
# Composes the four services of the tau self-hosting stack:
#   * asciinema-server: the primary web app, owns "/"
#   * tau-tower: live Ogg/Opus audio broadcast, carved out at /<endpoint>
#   * Garage: S3 object store, INTERNAL (loopback) only; asciinema's upload backend
#   * Caddy: single-domain, path-based reverse proxy
#
# Secrets are file-based: every secret is a path to a root-owned env file kept
# out of the Nix store (wire it up with sops-nix/agenix yourself).
{ inputs }:
{ config, lib, pkgs, ... }:
let
  cfg = config.services.tau-stack;

  scheme = if cfg.tls then "https" else "http";

  # Caddy site address. An explicit "http://" prefix turns OFF auto-HTTPS for
  # that host; a bare hostname makes Caddy obtain a certificate.
  siteAddress = if cfg.tls then cfg.domain else "http://${cfg.domain}";

  # Public listener for the tau-radio source stream (a WebSocket). With TLS we
  # bind the hostname so Caddy serves the cert; without it, all interfaces.
  ingestAddress =
    if cfg.tls then "${cfg.domain}:${toString cfg.ingestPort}" else ":${toString cfg.ingestPort}";

  mountPath = "/" + (lib.removePrefix "/" cfg.broadcastEndpoint);

  garageS3Endpoint = "http://127.0.0.1:${toString cfg.garage.s3ApiPort}";

  # First-boot Garage provisioning: cluster layout, bucket, and key import, all
  # idempotent. The CLI talks to the node over RPC using GARAGE_RPC_SECRET (from
  # garageRpcSecretFile) and reads /etc/garage.toml written by the module.
  provisionScript = pkgs.writeShellScript "tau-stack-garage-provision" ''
    set -euo pipefail
    export GARAGE_CONFIG_FILE=/etc/garage.toml

    : "''${S3_ACCESS_KEY_ID:?S3_ACCESS_KEY_ID missing from s3CredentialsFile}"
    : "''${S3_SECRET_ACCESS_KEY:?S3_SECRET_ACCESS_KEY missing from s3CredentialsFile}"

    # Reject a malformed key here, with a clear message, rather than letting
    # `garage key import` fail cryptically. Garage keys are GK + 24 hex / 64 hex.
    if [[ ! "$S3_ACCESS_KEY_ID" =~ ^GK[0-9a-f]{24}$ ]]; then
      echo "tau-stack: S3_ACCESS_KEY_ID must be 'GK' followed by 24 hex chars (Garage key format)" >&2
      exit 1
    fi
    if [[ ! "$S3_SECRET_ACCESS_KEY" =~ ^[0-9a-f]{64}$ ]]; then
      echo "tau-stack: S3_SECRET_ACCESS_KEY must be 64 hex chars" >&2
      exit 1
    fi

    # Wait for the node to answer RPC after garage.service starts.
    for _ in $(seq 1 60); do
      if garage status >/dev/null 2>&1; then break; fi
      echo "tau-stack: waiting for garage rpc..."
      sleep 2
    done

    node_id=$(garage node id -q | cut -d@ -f1)

    # Assign + apply a single-node layout if this node has no role yet.
    if ! garage layout show 2>/dev/null | grep -q "$node_id"; then
      garage layout assign -z dc1 -c 1G "$node_id"
      ver=$(garage layout show 2>/dev/null \
        | sed -n 's/.*apply --version \([0-9]\+\).*/\1/p' | head -1)
      garage layout apply --version "''${ver:-1}"
    fi

    # Bucket: `create` errors if it exists, so guard on the listing.
    if ! garage bucket list 2>/dev/null | grep -qw "${cfg.garage.bucket}"; then
      garage bucket create "${cfg.garage.bucket}"
    fi

    # Key: import the user-supplied S3 credentials verbatim so asciinema's keys
    # match exactly. Guarded on the access key id.
    if ! garage key list 2>/dev/null | grep -q "$S3_ACCESS_KEY_ID"; then
      garage key import --yes -n "${cfg.garage.keyName}" \
        "$S3_ACCESS_KEY_ID" "$S3_SECRET_ACCESS_KEY"
    fi

    # Grant the key full access to the bucket (idempotent to re-apply).
    garage bucket allow --read --write --owner \
      "${cfg.garage.bucket}" --key "$S3_ACCESS_KEY_ID"
  '';
in
{
  imports = [
    inputs.asciinema-server.nixosModules.default
    inputs.tau-tower.nixosModules.default
  ];

  options.services.tau-stack = {
    enable = lib.mkEnableOption "the tau self-hosting stack (asciinema-server + tau-tower + Garage + Caddy)";

    domain = lib.mkOption {
      type = lib.types.str;
      example = "tau.example.com";
      description = ''
        Public hostname the stack is served on. Becomes asciinema's URL_HOST and
        the Caddy site address. Use "localhost" for local testing.
      '';
    };

    tls = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Enable HTTPS. When true, Caddy obtains certificates automatically (set
        acmeEmail) and asciinema generates https URLs. Disabled by default, so
        the stack is served over plain HTTP, only sensible behind a trusted
        network or for testing.
      '';
    };

    acmeEmail = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Contact email for ACME/Let's Encrypt; required when tls = true.";
    };

    ingestPort = lib.mkOption {
      type = lib.types.port;
      default = 8001;
      description = ''
        Public TCP port the tau-radio source client connects to (over
        WebSocket). Caddy terminates TLS here (when enabled) and proxies to
        tau-tower's listen port.
      '';
    };

    broadcastEndpoint = lib.mkOption {
      type = lib.types.str;
      default = "tau.ogg";
      description = ''
        Mount path of the live audio broadcast. Served same-origin at
        /<broadcastEndpoint> and proxied to tau-tower's broadcast port; point
        the asciinema stream's audio source at this URL.
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open the public Caddy ports (80, 443 when tls, and ingestPort) in the firewall.";
    };

    towerCredentialsFile = lib.mkOption {
      type = lib.types.path;
      example = "/run/secrets/tau-tower.env";
      description = ''
        Env file with the shared tau-radio<->tau-tower credentials as
        TAU_TOWER_USERNAME and TAU_TOWER_PASSWORD. Kept out of the Nix store.
      '';
    };

    garageRpcSecretFile = lib.mkOption {
      type = lib.types.path;
      example = "/run/secrets/garage.env";
      description = ''
        Env file with Garage's RPC secret as `GARAGE_RPC_SECRET=<32-byte hex>`
        (generate with `openssl rand -hex 32`). Used by both the Garage server
        and the provisioning CLI. Kept out of the Nix store.
      '';
    };

    s3CredentialsFile = lib.mkOption {
      type = lib.types.path;
      example = "/run/secrets/s3.env";
      description = ''
        Env file with the S3 credentials shared between Garage and asciinema:

        ```
        S3_ACCESS_KEY_ID=GK...
        S3_SECRET_ACCESS_KEY=...
        ```

        The access key id must be in Garage's key format (`GK` + 24 hex chars;
        the secret is 64 hex chars). These are imported into Garage at first
        boot and handed to asciinema as its S3 credentials, so the two always
        match. Kept out of the Nix store.
      '';
    };

    asciinema.environment = lib.mkOption {
      type = with lib.types; attrsOf (nullOr (oneOf [ bool int str ]));
      default = { };
      example = {
        SMTP_HOST = "smtp.example.com";
        SMTP_PORT = 587;
      };
      description = ''
        Extra entries merged into services.asciinema.environment, for asciinema
        settings the stack does not manage itself (mail, rate limits, etc). See
        the asciinema-server docs for the available variables.

        These override the stack's overridable defaults (such as
        ADMIN_PANEL_ON_MAIN_ENDPOINT; set a key to null to drop it), but not the
        wiring keys the stack owns (URL_HOST, URL_SCHEME, PORT, S3_*), which
        always take precedence.
      '';
    };

    garage = {
      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.garage;
        defaultText = lib.literalExpression "pkgs.garage";
        description = "Garage package to run (the module has no default).";
      };
      bucket = lib.mkOption {
        type = lib.types.str;
        default = "tau";
        description = "S3 bucket for stack uploads (asciinema recordings now, client audio later).";
      };
      region = lib.mkOption {
        type = lib.types.str;
        default = "garage";
        description = "S3 region name; must match between Garage and asciinema's request signing.";
      };
      keyName = lib.mkOption {
        type = lib.types.str;
        default = "tau";
        description = "Human-readable name for the imported S3 access key in Garage.";
      };
      s3ApiPort = lib.mkOption {
        type = lib.types.port;
        default = 3900;
        description = "Loopback port for Garage's S3 API (asciinema connects here).";
      };
      rpcPort = lib.mkOption {
        type = lib.types.port;
        default = 3901;
        description = "Loopback port for Garage's internal RPC.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.tls || cfg.acmeEmail != null;
        message = "services.tau-stack: set acmeEmail when tls = true (required for ACME).";
      }
    ];

    # --- asciinema server (primary web app, owns "/") ---
    services.asciinema = {
      enable = true;
      # Local PostgreSQL is provisioned by the asciinema module (its default).
      # S3 keys are secret, so they come from the env file.
      environmentFile = cfg.s3CredentialsFile;
      # Precedence low to high: overridable stack defaults, then the user's
      # asciinema.environment, then stack-owned keys the wiring depends on.
      environment =
        {
          # Serve the admin panel on the main (Caddy-fronted) site, where it is
          # login- and admin-flag-gated, instead of the separate unauthenticated
          # admin port (which we never expose). Override with null to disable.
          ADMIN_PANEL_ON_MAIN_ENDPOINT = 1;
        }
        // cfg.asciinema.environment
        // {
          URL_HOST = cfg.domain;
          URL_SCHEME = scheme;
          PORT = 4000;
          # BIND_ALL left unset => binds 127.0.0.1; Caddy fronts it.
          S3_BUCKET = cfg.garage.bucket;
          S3_REGION = cfg.garage.region;
          S3_ENDPOINT = garageS3Endpoint;
        };
    };

    # asciinema's first uploads need the bucket and key present; order it after
    # provisioning (soft, so a slow provision doesn't block asciinema's boot).
    systemd.services.asciinema-server = {
      after = [ "tau-stack-garage-provision.service" ];
      wants = [ "tau-stack-garage-provision.service" ];
    };

    # --- tau-tower (live audio broadcast) ---
    services.tau-tower = {
      enable = true;
      listenPort = 6000;
      broadcastPort = 6001;
      broadcastEndpoint = cfg.broadcastEndpoint;
      # The player fetches the stream same-origin through Caddy, so CORS isn't
      # strictly needed; allow the site origin anyway for flexibility.
      corsAllowList = [ "${scheme}://${cfg.domain}" ];
      credentialsFile = cfg.towerCredentialsFile;
      openFirewall = false;
    };

    # --- Garage (internal S3 object store, loopback only) ---
    services.garage = {
      enable = true;
      package = cfg.garage.package;
      environmentFile = cfg.garageRpcSecretFile;
      settings = {
        # metadata_dir/data_dir left at their /var/lib/garage defaults so the
        # module manages StateDirectory ownership for us.
        db_engine = "lmdb";
        replication_factor = 1; # Garage 1.x single-node spelling.
        rpc_bind_addr = "127.0.0.1:${toString cfg.garage.rpcPort}";
        rpc_public_addr = "127.0.0.1:${toString cfg.garage.rpcPort}";
        s3_api = {
          api_bind_addr = "127.0.0.1:${toString cfg.garage.s3ApiPort}";
          s3_region = cfg.garage.region;
        };
      };
    };

    systemd.services.tau-stack-garage-provision = {
      description = "Provision Garage layout, bucket and key for tau-stack";
      after = [ "garage.service" ];
      requires = [ "garage.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [
        cfg.garage.package
        pkgs.coreutils
        pkgs.gnused
        pkgs.gnugrep
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # GARAGE_RPC_SECRET (CLI auth) + S3 creds (key import) come from here.
        EnvironmentFile = [
          cfg.garageRpcSecretFile
          cfg.s3CredentialsFile
        ];
        ExecStart = provisionScript;
      };
    };

    # --- Caddy (single-domain, path-based reverse proxy) ---
    services.caddy = {
      enable = true;
      email = lib.mkIf (cfg.acmeEmail != null) cfg.acmeEmail;

      # Main site: carve the broadcast mount out to tau-tower; everything else
      # goes to asciinema (its router has no catch-alls, so this is safe).
      # flush_interval -1 disables proxy buffering for the live audio stream.
      virtualHosts.${siteAddress}.extraConfig = ''
        handle ${mountPath} {
          reverse_proxy 127.0.0.1:6001 {
            flush_interval -1
          }
        }
        handle {
          reverse_proxy 127.0.0.1:4000
        }
      '';

      # Source ingest: the tau-radio WebSocket. Caddy proxies the upgrade.
      virtualHosts.${ingestAddress}.extraConfig = ''
        reverse_proxy 127.0.0.1:6000
      '';
    };

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall (
      [
        80
        cfg.ingestPort
      ]
      ++ lib.optional cfg.tls 443
    );
  };
}
