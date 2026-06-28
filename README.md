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
browser. The audio source is captured and streamed by
[`tau-radio`](https://github.com/tau-org/tau-radio), which runs on the
**performer's local machine** (not on the server), so it is a client of this stack.

**What's included:**

| Service | Role | Upstream |
| --- | --- | --- |
| **asciinema-server** | The control backend and web UI. Owns the main site, serves the live terminal stream and recordings, stores uploads in Garage. | <https://github.com/asciinema/asciinema-server> |
| **tau-tower** | Webradio server (an Icecast replacement). Ingests the live audio source from the `tau-radio` client over WebSocket and broadcasts Ogg/Opus to listeners. | <https://github.com/tau-org/tau-tower> |
| **Garage** | S3-compatible object store, asciinema's upload backend. Runs **internal-only** (loopback). | <https://garagehq.deuxfleurs.fr> |
| **Caddy** | Front reverse proxy. Single domain, path-based routing. Optional automatic HTTPS (off by default). | <https://caddyserver.com> |

**How it's wired:**

- Single domain, **path-based**: asciinema owns `/`; the live audio broadcast is
  carved out at `/<broadcastEndpoint>` (default `/tau.ogg`).
- The audio broadcast is served **same-origin**, so the asciinema player needs no
  CORS to fetch it. The `/tau.ogg` proxy disables buffering (`flush_interval -1`)
  for the live stream.
- The **source ingest** (a WebSocket from `tau-radio`) is inherently port-based
  (the client connects to `<host>:<ingestPort>`), so Caddy fronts it on a dedicated
  listener and proxies the upgrade to tau-tower.
- **Garage is loopback-only.** asciinema downloads objects from S3 server-side and
  re-serves them itself, so the browser never talks to Garage.

## Quick start

The happy path from zero to streaming. Each step links to the section with the
full detail. Steps 1 to 3 assume a NixOS host; on a stock Ubuntu/Debian VPS,
replace them with [Ubuntu / Debian](#ubuntu--debian-without-nixos) and pick up
from step 4.

1. **Add the flake and import the module.** Add `tau-stack` as a flake input, add
   `tau-stack.nixosModules.default` to your host, and set
   `services.tau-stack.enable = true` with a `domain`. See [Configuration](#configuration).
2. **Create the secret files.** Write the three root-owned env files (tower creds,
   Garage RPC secret, S3 key). Generate the S3 pair with
   `nix run github:tau-org/tau-stack#generate-s3-credentials`. See [Secrets](#secrets).
3. **Deploy over plain HTTP first.** `nixos-rebuild switch` with `tls = false`,
   then confirm the site loads and `tau-radio` can reach the ingest port. Only flip
   `tls = true` once that works and DNS resolves. See [HTTPS](#https).
4. **Log in and become admin.** Open the site, choose Sign up, enter an email, then
   read the magic link from the log:
   `journalctl -u asciinema-server -g 'url from email' -e`. The first account to
   register becomes admin. See [First login](#first-login).
5. **Authorize the asciinema CLI.** `export ASCIINEMA_SERVER_URL=https://<domain>`,
   run `asciinema auth`, and open the printed `connect` URL while logged in. Now
   `asciinema stream` works. See [Authorize the asciinema CLI](#authorize-the-asciinema-cli).
6. **Point the clients at the server.** Configure `tau-radio` and set your stream's
   audio source to `https://<domain>/tau.ogg`. See [Client configuration](#client-configuration).

## Configuration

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

Everything runs on one host, so size it accordingly: plan for **2 GB RAM minimum,
4 GB recommended**. asciinema-server runs on the Elixir/BEAM VM alongside
PostgreSQL, Garage, tau-tower, and Caddy.

You can set additional
[`services.asciinema.*`](https://docs.asciinema.org/manual/server/self-hosting/nixos/),
`services.garage.*`, or `services.caddy.*` settings to extend what the umbrella
configures. In particular, tune asciinema with extra environment variables straight
on its own option, they merge with the wiring keys the stack sets:

```nix
services.asciinema.environment = {
  SMTP_HOST = "smtp.example.com";
  SMTP_PORT = 587;
};
```

The stack owns the cross-service wiring, though, including all of tau-tower's config
and the loopback ports Caddy and the backends must agree on. Where these are tunable
they live under `services.tau-stack.*` (see [Options](#options)); overriding the
underlying service options directly will conflict at eval time or silently desync
Caddy from its backends.

### Options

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
| `garage.bucket` | `"tau"` | S3 bucket for asciinema's uploads. |
| `garage.region` | `"garage"` | Must match between Garage and asciinema's signing. |
| `garage.s3ApiPort` / `garage.rpcPort` | `3900` / `3901` | Loopback ports. |

## Secrets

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

It prints the two lines (equivalent to `openssl rand -hex 12`/`-hex 32`) for the
s3 env file.

### Wiring with sops-nix or agenix

Each `*File` option just wants a path to a decrypted env file, so encrypt each file
whole and point the option at its runtime path. With **agenix**:

```nix
age.secrets.tau-tower.file = ./secrets/tau-tower.env.age;
services.tau-stack.towerCredentialsFile = config.age.secrets.tau-tower.path;
```

With **sops-nix**, store each env file as a whole-file (binary) secret:

```nix
sops.secrets.tau-tower = {
  format = "binary";
  sopsFile = ./secrets/tau-tower.env; # sops-encrypted
};
services.tau-stack.towerCredentialsFile = config.sops.secrets.tau-tower.path;
```

Repeat for `garageRpcSecretFile` and `s3CredentialsFile`.

## Ubuntu / Debian (without NixOS)

You do not need NixOS to run the stack. On a stock Ubuntu/Debian VPS, Nix builds
the four services and an installer drops them in as ordinary systemd units. Nix
is the only thing you install by hand; PostgreSQL, the service users, the secrets,
and the units are all set up for you.

2 GB RAM runs the stack, but the **first install is heavier than steady state**:
it builds asciinema-server from source (an Elixir release plus a Rust component),
which is CPU- and memory-hungry and can take a while on a small VPS. Give the box
~4 GB of RAM (or add a couple of GB of swap) for that first build, then it runs
comfortably on less. Re-runs and upgrades reuse the build rather than rebuilding.

1. **Install Nix.** The Determinate Systems installer enables flakes out of the
   box:

   ```bash
   curl --proto '=https' --tlsv1.2 -sSf -L https://install.determinate.systems/nix | sh -s -- install
   ```

   The installer does not add `nix` to your current shell. Open a new shell (or
   run `. /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh`) before the
   next steps so `nix` is on `PATH`.

2. **Write `/etc/tau-stack/config`** with your host settings:

   ```ini
   # /etc/tau-stack/config
   DOMAIN=tau.example.com
   TLS=false
   # ACME_EMAIL=admin@example.com   # required when TLS=true
   ```

   Keep `TLS=false` for the first deploy; switch to `true` only once the site
   works over HTTP and DNS resolves (see [HTTPS](#https)).

3. **Run the installer** as root:

   ```bash
   sudo $(command -v nix) run github:tau-org/tau-stack#install-ubuntu
   ```

   It generates the three secrets into `/etc/tau-stack/secrets/*.env` (root,
   `0600`), installs and provisions PostgreSQL, writes the systemd units and
   `/etc/garage.toml`, and starts everything. It also registers a GC root at
   `/nix/var/nix/gcroots/tau-stack`, so the store paths the units reference
   survive `nix-collect-garbage`. It is idempotent: re-run it to upgrade after
   `nix flake update`, or to apply a changed config. Secrets are generated once
   and never rotated on re-runs.

4. **Open the firewall** for the public ports the installer prints: 80, plus 443
   when TLS is on, and 8001 for the stream ingest. For example:

   ```bash
   sudo ufw allow 80,443,8001/tcp
   ```

The stack runs as `garage.service`, `tau-stack-garage-provision.service`,
`tau-tower.service`, `asciinema-server.service`, and `caddy.service`, so the
[Login](#first-login), [Client configuration](#client-configuration), and
[Operations](#operations) sections all apply unchanged (inspect a service with
`journalctl -u <service>`). The generated tau-tower credentials live in
`/etc/tau-stack/secrets/tau-tower.env`; copy them into the tau-radio client.

## HTTPS

HTTPS is off by default. Enable it with `tls = true` plus `acmeEmail` (required),
which has Caddy obtain and renew certificates automatically over ACME.

Get the stack working over plain HTTP **first**, and only flip `tls = true` once
the deployment works end to end **including public DNS**: your `domain` must
already resolve to this server and be reachable on ports 80 and 443. Caddy runs
an ACME challenge on the first HTTPS boot, and repeated challenge failures (most
often unresolved DNS or a closed firewall) can get you **rate-limited or
temporarily banned** by Let's Encrypt, which then blocks issuance even after you
fix the cause. Validating HTTP and DNS before enabling TLS avoids burning those
limits.

For dry runs, point Caddy at Let's Encrypt's staging CA (far looser limits), then
remove the override once issuance succeeds:

```nix
services.caddy.acmeCA = "https://acme-staging-v02.api.letsencrypt.org/directory";
```

Staging certificates are not publicly trusted, so the browser will warn, but they
prove the ACME challenge works end to end without touching production limits.

## Login, admin, and CLI authorization

The stack does not configure SMTP (a solo artist does not need outgoing mail), so
asciinema cannot email login links. Instead it **writes each login link to the
server log**, and a fresh instance is bootstrapped entirely from there.

### First login

1. Open the site (`https://<domain>/`, or `http://` if `tls` is off) and use
   **Sign in / Sign up**. Enter an email address you control (it is never actually
   contacted).
2. Pull the link out of the server log:

   ```bash
   journalctl -u asciinema-server -g 'url from email' -e
   ```

   Open the logged URL whose path is `/users/new?t=...` the first time (a sign-up
   link, where you choose a username) or `/session/new?t=...` on later logins.
   Links are single-use and expire after about an hour.

The **first account to register automatically becomes admin** (asciinema logs
`granted admin to first registered user`), so there is no separate promotion step.
Once your account exists, you can close registration with
`services.asciinema.environment.SIGN_UP_DISABLED = true;`.

### Admin panel

asciinema's admin panel is enabled on the main (Caddy-fronted) site by default.
There it is login-gated and only reachable by users with the admin flag;
asciinema's separate *unauthenticated* admin port is never exposed by this
stack. Promote further admins from the panel or asciinema's [admin
docs](https://docs.asciinema.org/manual/server/self-hosting/admin/). To turn
the panel off, drop the variable on asciinema's own option:

```nix
services.asciinema.environment.ADMIN_PANEL_ON_MAIN_ENDPOINT = null;
```

### Authorize the asciinema CLI

Authorize the CLI so `asciinema stream --remote` and uploads work:

```bash
export ASCIINEMA_SERVER_URL=https://<domain>   # point the CLI at your server
asciinema auth                                 # prints https://<domain>/connect/<install-id>
```

Open the printed `connect` URL in your browser **while logged in** to link the CLI
to your account.

## Client configuration

On the performer's machine, point the clients at the deployment:

- **tau-radio** (`~/.config/tau/config.toml`): set `url` to your domain,
  `upstream_port` to `ingestPort` (8001), `tls = true` if HTTPS is on, and
  `username`/`password` to match `tau-tower.env`.
- **asciinema CLI**: point it at the server and authorize it, see
  [Authorize the asciinema CLI](#authorize-the-asciinema-cli) above.
- **asciinema stream audio**: the live audio is the tower broadcast at
  `https://<domain>/<broadcastEndpoint>` (e.g. `https://tau.example.com/tau.ogg`).
  Set it as the stream's audio URL either way:
  - In the web UI, on the stream's settings page.
  - On the command line when starting the stream:
    `asciinema stream --remote --audio-url https://<domain>/tau.ogg` creates a new
    stream with that audio URL; pass an existing stream id (`--remote <stream-id>`)
    to update that stream's audio URL instead.

## Operations

### Updating

Bump the pinned inputs in your own flake and rebuild:

```bash
nix flake update tau-stack      # or: nix flake update  (every input)
nixos-rebuild switch --flake .#myvps
```

tau-stack pins `asciinema-server` and `tau-tower` internally, so updating the
`tau-stack` input pulls their newer pins along with it.

### Backups

The state worth backing up:

- **PostgreSQL `asciinema` database** (accounts, recording/stream metadata,
  authorized CLIs). Dump it with `pg_dump asciinema`, or back up `/var/lib/postgresql`.
- **Garage data** at `/var/lib/garage` (`meta` + `data`): the stored recordings and
  uploads themselves.
- **Your secret env files** (kept in sops/agenix): losing `GARAGE_RPC_SECRET` or the
  S3 key cuts access to the Garage data.

The database references Garage objects by key, so back the two up together (or close
in time) to keep them consistent.

### Troubleshooting

Each service logs under its own systemd unit; start with `journalctl -u <unit>`.

- **No `url from email` line after signing up.** Enter an *email* (an unknown
  username returns "no user found"), make sure sign-up is not disabled
  (`SIGN_UP_DISABLED`), and check `journalctl -u asciinema-server`.
- **HTTPS / certificate errors.** Almost always DNS not resolving to this host, or
  ports 80/443 unreachable. See [HTTPS](#https) and `journalctl -u caddy`, and mind
  the ACME rate limits before retrying repeatedly.
- **`tau-radio` cannot connect.** Check `ingestPort` (default 8001) is open
  (`openFirewall`), that `url`/`tls` in the client match the deployment, and that
  `username`/`password` match `tau-tower.env`. See `journalctl -u tau-tower`.
- **No audio at `/tau.ogg`.** The mount blocks until a source connects, so listeners
  hear nothing until `tau-radio` is actually streaming; confirm the source is
  connected. An instant 404 instead means a routing problem, not a missing source.
- **Garage bucket or key missing.** Provisioning runs once at first boot and
  validates the S3 key format; check `journalctl -u tau-stack-garage-provision`.

## Development

Both component flakes are pinned from GitHub:

- `tau-tower` from `github:tau-org/tau-tower`, which ships the `services.tau-tower`
  NixOS module upstream.
- `asciinema-server` from its release tag
  `github:asciinema/asciinema-server/v20260626`, which ships the
  `services.asciinema` NixOS module.

### Tests

There's a full-stack NixOS VM test (Linux + KVM) that boots the whole thing, checks
every service is up, verifies Garage provisioning, and exercises Caddy's routing:

```bash
nix build .#checks.x86_64-linux.stack -L
```
