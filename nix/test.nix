# Full-stack NixOS VM test: boots services.tau-stack end to end with plain
# (test-only) secret files and asserts every service is up, Garage is
# provisioned, and Caddy's path routing reaches both backends.
{ self }:
{ lib, pkgs, ... }:
let
  # Test-only secrets: plain files in the store, which is fine for a VM test.
  # The S3 access key id/secret use Garage's expected format (GK + 24 hex / 64
  # hex) so `garage key import` accepts them.
  towerCreds = pkgs.writeText "tau-tower.env" ''
    TAU_TOWER_USERNAME=testuser
    TAU_TOWER_PASSWORD=testpass
  '';
  garageEnv = pkgs.writeText "garage.env" ''
    GARAGE_RPC_SECRET=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  '';
  s3Creds = pkgs.writeText "s3.env" ''
    S3_ACCESS_KEY_ID=GK0123456789abcdef01234567
    S3_SECRET_ACCESS_KEY=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  '';
in
{
  name = "tau-stack";

  nodes.machine =
    { ... }:
    {
      imports = [ self.nixosModules.default ];

      services.tau-stack = {
        enable = true;
        domain = "localhost";
        tls = false;
        towerCredentialsFile = towerCreds;
        garageEnvironmentFile = garageEnv;
        s3CredentialsFile = s3Creds;

        # Passthrough to services.asciinema.environment. The S3_REGION entry
        # is stack-owned and must be ignored (the merge lets stack keys win).
        asciinema.environment = {
          MAX_RECORDING_DURATION = 120;
          S3_REGION = "should-be-ignored";
        };
      };

      environment.systemPackages = [ pkgs.curl ];
      virtualisation.memorySize = 4096;
      virtualisation.diskSize = 8192;
    };

  testScript = ''
    start_all()

    # All four services (plus their dependencies) come up.
    machine.wait_for_unit("postgresql.service")
    machine.wait_for_unit("garage.service")
    machine.wait_for_unit("tau-stack-garage-provision.service")
    machine.wait_for_unit("tau-tower.service")
    machine.wait_for_unit("asciinema-server.service")
    machine.wait_for_unit("caddy.service")

    # Garage was provisioned: bucket created and the user's key imported.
    machine.succeed("garage bucket list | grep -qw tau")
    machine.succeed("garage key list | grep -q GK0123456789abcdef01234567")
    machine.succeed("garage bucket info tau | grep -q GK0123456789abcdef01234567")

    # asciinema.environment passthrough reached the unit, and a stack-owned key
    # (S3_REGION) won over the user's attempt to override it.
    env = machine.succeed("systemctl show -p Environment asciinema-server.service")
    assert "MAX_RECORDING_DURATION=120" in env, f"passthrough env var missing: {env}"
    assert "S3_REGION=garage" in env, f"stack-owned S3_REGION not preserved: {env}"
    assert "should-be-ignored" not in env, f"user override clobbered a stack key: {env}"

    # The admin panel is enabled on the main endpoint by default.
    assert "ADMIN_PANEL_ON_MAIN_ENDPOINT=1" in env, f"admin panel default not set: {env}"

    # Backends are listening on loopback.
    machine.wait_for_open_port(4000)  # asciinema
    machine.wait_for_open_port(6001)  # tau-tower broadcast
    machine.wait_for_open_port(6000)  # tau-tower ingest
    machine.wait_for_open_port(3900)  # garage s3 api (internal)

    # Caddy is up and serving the public ports.
    machine.wait_for_open_port(80)
    machine.wait_for_open_port(8001)  # ingest listener

    # "/" routes to asciinema through Caddy.
    machine.succeed("curl -sfL http://localhost/ | grep -qi asciinema")

    # "/tau.ogg" routes to tau-tower's streaming mount, which blocks before
    # sending response headers until a source connects. A misroute to asciinema
    # would 404 immediately. So the request MUST time out (curl exit 28),
    # positively proving the route reaches tau-tower and not asciinema.
    rc, _ = machine.execute("curl --max-time 5 -s -o /dev/null http://localhost/tau.ogg")
    assert rc == 28, f"expected /tau.ogg to reach tau-tower's blocking mount (curl exit 28), got {rc}"
  '';
}
