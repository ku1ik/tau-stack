This project is funded through [NGI Zero Core](https://nlnet.nl/core), a fund established by [NLnet](https://nlnet.nl) with financial support from the European Commission's [Next Generation Internet](https://ngi.eu) program. Learn more at the [NLnet project page](https://nlnet.nl/project/Tau).

[<img src="https://nlnet.nl/logo/banner.png" alt="NLnet foundation logo" width="20%" />](https://nlnet.nl)
[<img src="https://nlnet.nl/image/logos/NGI0_tag.svg" alt="NGI Zero Logo" width="20%" />](https://nlnet.nl/core)

# tau-stack

A Nix flake providing a NixOS module that ties together everything needed to
self-host the **tau** live-coding webradio on a single VPS (Linode, DigitalOcean,
Hetzner, AWS EC2, …).

The use case: musicians who perform live sets in a terminal (driving SuperCollider,
vim/emacs, etc.) broadcast their performance as a **live terminal stream with
synchronized live audio**. Viewers watch the terminal and hear the music in their
browser.

## What's in the stack

| Service | Role | Upstream |
| --- | --- | --- |
| **asciinema-server** | The control backend and web UI. Owns the main site, serves the live terminal stream and recordings, stores uploads in Garage. | <https://github.com/asciinema/asciinema-server> |
| **tau-tower** | Webradio server (an Icecast replacement). Ingests the live audio source from the `tau-radio` client over WebSocket and broadcasts Ogg/Opus to listeners. | <https://github.com/tau-org/tau-tower> |
| **Garage** | S3-compatible object store, used as asciinema's upload backend. Runs **internal-only** (loopback) for now. | <https://garagehq.deuxfleurs.fr> |
| **Caddy** | Front reverse proxy. Single domain, path-based routing. Optional automatic HTTPS (off by default). | <https://caddyserver.com> |

The audio source is captured and streamed from
[`tau-radio`](https://github.com/tau-org/tau-radio), which runs on the **performer's
local machine** (not on the server).

## Topology

```
 performer's machine          VPS (this stack)
 ┌───────────┐   ws(s)   ┌─────────────────────────────────────────────┐
 │ tau-radio │──────────▶│ Caddy :ingestPort ──▶ tau-tower :6000 (in)   │
 └───────────┘           │                                              │
                         │ Caddy :80/:443                               │
 ┌───────────┐   https   │   ├─ /tau.ogg ───────▶ tau-tower :6001 (out) │
 │ browser   │──────────▶│   └─ /        ───────▶ asciinema  :4000      │
 │ (viewer)  │           │                          │  S3 (loopback)    │
 └───────────┘           │                          └─▶ Garage :3900    │
                         │                       PostgreSQL (local)     │
                         └─────────────────────────────────────────────┘
```

**Routing decisions baked in:**

- Single domain, **path-based**: asciinema owns `/`; the live audio broadcast is
  carved out at `/<broadcastEndpoint>` (default `/tau.ogg`). asciinema's router has
  no catch-all routes, so this carve-out is safe.
- The audio broadcast is served **same-origin**, so the asciinema player needs no
  CORS to fetch it. The `/tau.ogg` proxy disables buffering (`flush_interval -1`)
  for the live stream.
- The **source ingest** (a WebSocket from `tau-radio`) is inherently port-based
  (the client connects to `<host>:<ingestPort>`), so Caddy fronts it on a dedicated
  listener and proxies the upgrade to tau-tower.
- **Garage is loopback-only.** asciinema downloads objects from S3 server-side and
  re-serves them itself, so the browser never talks to Garage. Public S3 / website
  exposure can be added later (e.g. when `tau-radio` gains direct recording upload).

## Usage

Add the flake as an input and import the module:

```nix
{
  inputs.tau-stack.url = "github:tau-org/tau-stack"; # or a local path during dev

  outputs = { self, nixpkgs, tau-stack, ... }: {
    nixosConfigurations.myvps = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        tau-stack.nixosModules.default
        {
          services.tau-stack = {
            enable = true;
            domain = "tau.example.com";

            # HTTPS is off by default; enable for a public deployment:
            # tls = true;
            # acmeEmail = "admin@example.com";

            # File-based secrets (see below). Wire these to sops-nix/agenix.
            towerCredentialsFile = "/run/secrets/tau-tower.env";
            garageRpcSecretFile  = "/run/secrets/garage.env";
            s3CredentialsFile    = "/run/secrets/s3.env";
          };
        }
      ];
    };
  };
}
```

That single block brings up asciinema-server (with a local PostgreSQL), tau-tower,
Garage (provisioned with a bucket + key at first boot), and Caddy wired together.

### Options (summary)

| Option | Default | Notes |
| --- | --- | --- |
| `domain` | (required) | Public hostname; becomes asciinema's `URL_HOST` and the Caddy site. |
| `tls` | `false` | Enable automatic HTTPS via Caddy/ACME. |
| `acmeEmail` | `null` | Required when `tls = true`. |
| `ingestPort` | `8001` | Public port the `tau-radio` source connects to. |
| `broadcastEndpoint` | `"tau.ogg"` | Mount path of the live audio (served at `/<endpoint>`). |
| `openFirewall` | `true` | Open 80, 443 (when `tls`), and `ingestPort`. |
| `towerCredentialsFile` | (required) | Env file: `TAU_TOWER_USERNAME`, `TAU_TOWER_PASSWORD`. |
| `garageRpcSecretFile` | (required) | Env file: `GARAGE_RPC_SECRET`. |
| `s3CredentialsFile` | (required) | Env file: `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`. |
| `asciinema.environment` | `{}` | Extra entries merged into `services.asciinema.environment` (mail, rate limits, etc). Stack-owned keys win. |
| `garage.bucket` | `"tau"` | Bucket for stack uploads (asciinema recordings now, client audio later). |
| `garage.region` | `"garage"` | Must match between Garage and asciinema's signing. |
| `garage.s3ApiPort` / `garage.rpcPort` | `3900` / `3901` | Loopback ports. |

You can still set any `services.asciinema.*`, `services.tau-tower.*`,
`services.garage.*`, or `services.caddy.*` option directly to override or extend
what the umbrella configures.

### Admin panel

asciinema's admin panel is enabled on the main (Caddy-fronted) site by default
(`ADMIN_PANEL_ON_MAIN_ENDPOINT=1`). There it is login-gated and only reachable by
users with the admin flag; everyone else gets a 404. asciinema's separate
*unauthenticated* admin port is never exposed by this stack. To turn the panel
off, drop the variable via the passthrough option:

```nix
services.tau-stack.asciinema.environment.ADMIN_PANEL_ON_MAIN_ENDPOINT = null;
```

Grant a user admin rights with asciinema's own tooling (see its
[admin docs](https://docs.asciinema.org/manual/server/self-hosting/admin/)).

### Secrets

All secrets are **file-based**: each option takes a path to a root-owned env file
kept out of the Nix store. Manage them with [sops-nix](https://github.com/Mic92/sops-nix)
or [agenix](https://github.com/ryantm/agenix); the module stays agnostic.

```ini
# tau-tower.env: shared link between tau-radio and tau-tower
TAU_TOWER_USERNAME=pick-a-name
TAU_TOWER_PASSWORD=pick-a-secret

# garage.env: openssl rand -hex 32
GARAGE_RPC_SECRET=<32-byte hex>

# s3.env: shared by Garage and asciinema
S3_ACCESS_KEY_ID=GK<24 hex chars>
S3_SECRET_ACCESS_KEY=<64 hex chars>
```

The S3 access key id must be in Garage's key format (`GK` + 24 hex; the secret is
64 hex). The same key is imported into Garage at first boot and handed to asciinema,
so the two always match; a malformed value is rejected at first boot with a clear
error. Generate a correctly formatted pair with the bundled helper:

```bash
nix run github:tau-org/tau-stack#generate-s3-credentials
```

It just prints the two lines (equivalent to `openssl rand -hex 12`/`-hex 32`),
ready to drop into the s3 env file:

```ini
S3_ACCESS_KEY_ID=GK<24 hex chars>
S3_SECRET_ACCESS_KEY=<64 hex chars>
```

### Client configuration

On the performer's machine, point the clients at the deployment:

- **tau-radio** (`~/.config/tau/config.toml`): set `url` to your domain,
  `upstream_port` to `ingestPort` (8001), `tls = true` if HTTPS is on, and
  `username`/`password` to match `tau-tower.env`.
- **asciinema** stream: set the stream's audio source to
  `https://<domain>/<broadcastEndpoint>` (e.g. `https://tau.example.com/tau.ogg`).
- **asciinema CLI**: `export ASCIINEMA_API_URL=https://<domain>`.

## Development

Both component flakes are pinned from GitHub:

- `tau-tower` from `github:tau-org/tau-tower`, which ships the `services.tau-tower`
  NixOS module upstream.
- `asciinema-server` from its release tag
  `github:asciinema/asciinema-server/v20260616`, which ships the
  `services.asciinema` NixOS module.

### Tests

There's a full-stack NixOS VM test (Linux + KVM) that boots the whole thing, checks
every service is up, verifies Garage provisioning, and exercises Caddy's routing:

```bash
nix build .#checks.x86_64-linux.stack -L
```

tau-tower ships its own module VM test as well:

```bash
nix build github:tau-org/tau-tower#checks.x86_64-linux.nixos-module -L
```
