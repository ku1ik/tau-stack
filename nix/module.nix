# tau-stack umbrella NixOS module.
#
# Composes the two services of the tau self-hosting stack:
#   * asciinema-server: the primary web app, owns "/"
#   * tau-tower: live Ogg/Opus audio broadcast, carved out at /<endpoint>
#
# Secrets are file-based: every secret is a path to a root-owned env file kept
# out of the Nix store (wire it up with sops-nix/agenix yourself).
{ inputs }:
{ config, lib, pkgs, ... }:
let
  cfg = config.services.tau-stack;

  scheme = if cfg.tls then "https" else "http";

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

    broadcastEndpoint = lib.mkOption {
      type = lib.types.str;
      default = "tau.ogg";
      description = ''
        Mount path of the live audio broadcast. Served same-origin at
        /<broadcastEndpoint> and proxied to tau-tower's broadcast port; point
        the asciinema stream's audio source at this URL.
      '';
    };

    towerCredentialsFile = lib.mkOption {
      type = lib.types.path;
      example = "/run/secrets/tau-tower.env";
      description = ''
        Env file with the shared tau-radio<->tau-tower credentials as
        TAU_TOWER_USERNAME and TAU_TOWER_PASSWORD. Kept out of the Nix store.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # --- asciinema server (primary web app, owns "/") ---
    services.asciinema = {
      enable = true;
      # Local PostgreSQL is provisioned by the asciinema module (its default).
      environment = {
        URL_HOST = cfg.domain;
        URL_SCHEME = scheme;
        PORT = 4000;
        # BIND_ALL left unset => binds 127.0.0.1; Caddy fronts it.
      };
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
  };
}
