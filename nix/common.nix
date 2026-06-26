# Deployment-agnostic rendering for the tau-stack wiring.
#
# Single source of truth for the parts that must stay identical across both
# deployment paths: the NixOS module (nix/module.nix) and the plain-systemd
# Ubuntu/Debian profile (nix/ubuntu/profile.nix). It owns the stable ports and
# defaults, the Garage provisioning script, the Caddy routing, and the service
# config/env. Drift here is exactly the kind that breaks silently, so both
# paths render from these helpers rather than copying the values.
#
# Functions take concrete values. The NixOS path passes evaluated config; the
# Ubuntu profile passes "@PLACEHOLDER@" strings that the installer substitutes
# with the host's values at install time.
{ pkgs, lib }:
rec {
  # Loopback ports. Stable defaults; both paths share them so the Caddy routing
  # and the backends can never disagree.
  ports = {
    asciinema = 4000;
    towerListen = 6000;
    towerBroadcast = 6001;
    garageS3Api = 3900;
    garageRpc = 3901;
    ingest = 8001;
  };

  # Garage object-store defaults.
  garage = {
    bucket = "tau";
    keyName = "tau";
    region = "garage";
  };

  broadcastEndpoint = "tau.ogg";

  # "tau.ogg" / "/tau.ogg" -> "/tau.ogg".
  mountPath = endpoint: "/" + lib.removePrefix "/" endpoint;

  garageS3Endpoint = "http://127.0.0.1:${toString ports.garageS3Api}";

  # Garage daemon settings (the NixOS `services.garage.settings` attrs, and the
  # body of /etc/garage.toml on Ubuntu). metadata_dir/data_dir are only set when
  # asked: NixOS leaves them at the module's /var/lib/garage StateDirectory
  # defaults, Ubuntu sets them explicitly.
  garageSettings =
    {
      region ? garage.region,
      s3ApiPort ? ports.garageS3Api,
      rpcPort ? ports.garageRpc,
      metadataDir ? null,
      dataDir ? null,
    }:
    {
      db_engine = "lmdb";
      replication_factor = 1; # Garage 1.x single-node spelling.
      rpc_bind_addr = "127.0.0.1:${toString rpcPort}";
      rpc_public_addr = "127.0.0.1:${toString rpcPort}";
      s3_api = {
        api_bind_addr = "127.0.0.1:${toString s3ApiPort}";
        s3_region = region;
      };
    }
    // lib.optionalAttrs (metadataDir != null) { metadata_dir = metadataDir; }
    // lib.optionalAttrs (dataDir != null) { data_dir = dataDir; };

  garageConfigToml = settings: (pkgs.formats.toml { }).generate "garage.toml" settings;

  # First-boot Garage provisioning: cluster layout, bucket, and key import, all
  # idempotent. The CLI talks to the node over RPC using GARAGE_RPC_SECRET and
  # reads /etc/garage.toml. Identical on both paths.
  provisionScript =
    {
      bucket ? garage.bucket,
      keyName ? garage.keyName,
    }:
    pkgs.writeShellScript "tau-stack-garage-provision" ''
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
      # `garage layout show` prints node IDs truncated, so match the id prefix.
      if ! garage layout show 2>/dev/null | grep -q "''${node_id:0:16}"; then
        garage layout assign -z dc1 -c 1G "$node_id"
        ver=$(garage layout show 2>/dev/null \
          | sed -n 's/.*apply --version \([0-9]\+\).*/\1/p' | head -1)
        garage layout apply --version "''${ver:-1}"
      fi

      # Bucket: `create` errors if it exists, so guard on the listing.
      if ! garage bucket list 2>/dev/null | grep -qw "${bucket}"; then
        garage bucket create "${bucket}"
      fi

      # Key: import the user-supplied S3 credentials verbatim so asciinema's keys
      # match exactly. Guarded on the access key id.
      if ! garage key list 2>/dev/null | grep -q "$S3_ACCESS_KEY_ID"; then
        garage key import --yes -n "${keyName}" \
          "$S3_ACCESS_KEY_ID" "$S3_SECRET_ACCESS_KEY"
      fi

      # Grant the key full access to the bucket (idempotent to re-apply).
      garage bucket allow --read --write --owner \
        "${bucket}" --key "$S3_ACCESS_KEY_ID"
    '';

  # Caddy main-site routing body: carve the broadcast mount out to tau-tower,
  # everything else to asciinema. flush_interval -1 disables proxy buffering for
  # the live audio stream. Used as the NixOS vhost extraConfig and inside the
  # full Ubuntu Caddyfile.
  caddyMainBody =
    {
      mount ? mountPath broadcastEndpoint,
      asciinemaPort ? ports.asciinema,
      towerBroadcastPort ? ports.towerBroadcast,
    }:
    ''
      handle ${mount} {
        reverse_proxy 127.0.0.1:${toString towerBroadcastPort} {
          flush_interval -1
        }
      }
      handle {
        reverse_proxy 127.0.0.1:${toString asciinemaPort}
      }
    '';

  # Caddy source-ingest body: proxy the tau-radio WebSocket upgrade to tower.
  caddyIngestBody =
    {
      towerListenPort ? ports.towerListen,
    }:
    ''
      reverse_proxy 127.0.0.1:${toString towerListenPort}
    '';

  # A complete Caddyfile (Ubuntu path; NixOS uses services.caddy instead).
  # siteAddress/ingestAddress/acmeEmail are the host-specific bits the installer
  # fills in; the routing bodies and ports come from the shared helpers above.
  caddyfile =
    {
      siteAddress,
      ingestAddress,
      acmeEmail ? null,
      mount ? mountPath broadcastEndpoint,
    }:
    lib.optionalString (acmeEmail != null) ''
      {
        email ${acmeEmail}
      }
    ''
    + ''

      ${siteAddress} {
      ${caddyMainBody { inherit mount; }}}

      ${ingestAddress} {
      ${caddyIngestBody { }}}
    '';

  # asciinema non-secret wiring env. The static keys (ports, bucket, region,
  # endpoint) come from here; URL_HOST/URL_SCHEME are host-specific, so callers
  # pass the domain and scheme (concrete on NixOS, placeholders on Ubuntu).
  asciinemaWiringEnv =
    {
      domain,
      scheme,
      bucket ? garage.bucket,
      region ? garage.region,
      s3Endpoint ? garageS3Endpoint,
      asciinemaPort ? ports.asciinema,
    }:
    {
      URL_HOST = domain;
      URL_SCHEME = scheme;
      PORT = asciinemaPort;
      S3_BUCKET = bucket;
      S3_REGION = region;
      S3_ENDPOINT = s3Endpoint;
    };

  # tau-tower config (the body of tower.toml). Credentials are left empty;
  # tau-tower overlays them from the environment, keeping this file secret-free.
  # CORS is omitted: the player fetches the stream same-origin through Caddy.
  towerSettings =
    {
      listenPort ? ports.towerListen,
      broadcastPort ? ports.towerBroadcast,
      endpoint ? broadcastEndpoint,
    }:
    {
      username = "";
      password = "";
      listen_port = listenPort;
      broadcast_port = broadcastPort;
      broadcast_endpoint = endpoint;
    };
}
