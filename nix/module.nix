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
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.tau-stack;

  # Shared rendering (routing, provisioning, service config) used by both this
  # module and the Ubuntu/Debian systemd profile, so they can never drift.
  common = import ./common.nix { inherit pkgs lib; };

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

  # First-boot Garage provisioning (shared with the Ubuntu path; see common.nix).
  provisionScript = common.provisionScript {
    bucket = cfg.garage.bucket;
    keyName = cfg.garage.keyName;
  };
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
      # The wiring keys (URL_HOST/URL_SCHEME/PORT/S3_*) come from common.nix so
      # they match the Ubuntu path. BIND_ALL left unset => binds 127.0.0.1;
      # Caddy fronts it. attrsOf, so operators can add their own keys via
      # services.asciinema.environment directly; those merge with these.
      environment =
        common.asciinemaWiringEnv {
          domain = cfg.domain;
          inherit scheme;
          bucket = cfg.garage.bucket;
          region = cfg.garage.region;
          s3Endpoint = garageS3Endpoint;
        }
        // {
          # Serve the admin panel on the main (Caddy-fronted) site, where it is
          # login- and admin-flag-gated, instead of the separate unauthenticated
          # admin port (which we never expose). mkDefault so operators can disable
          # it with services.asciinema.environment.ADMIN_PANEL_ON_MAIN_ENDPOINT.
          ADMIN_PANEL_ON_MAIN_ENDPOINT = lib.mkDefault 1;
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
      # metadata_dir/data_dir omitted so the module's /var/lib/garage
      # StateDirectory defaults apply. Shared with the Ubuntu path via common.nix.
      settings = common.garageSettings {
        region = cfg.garage.region;
        s3ApiPort = cfg.garage.s3ApiPort;
        rpcPort = cfg.garage.rpcPort;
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
      # goes to asciinema (its router has no catch-alls, so this is safe). The
      # routing body comes from common.nix so it matches the Ubuntu Caddyfile.
      virtualHosts.${siteAddress}.extraConfig = common.caddyMainBody {
        mount = mountPath;
      };

      # Source ingest: the tau-radio WebSocket. Caddy proxies the upgrade.
      virtualHosts.${ingestAddress}.extraConfig = common.caddyIngestBody { };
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
