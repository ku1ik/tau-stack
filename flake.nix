{
  description = "tau-stack: self-hosting stack for the tau live-coding webradio (asciinema-server + tau-tower + Garage + Caddy)";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs?ref=nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";

    # Component flakes from GitHub. asciinema is pinned to a release tag;
    # tau-tower tracks its default branch (the lock pins the exact commit).
    # Each keeps its own nixpkgs on purpose: asciinema's mixRelease has
    # version-sensitive fixed-output hashes, so we do not force `follows`.
    asciinema-server.url = "github:asciinema/asciinema-server/v20260626";
    tau-tower.url = "github:tau-org/tau-tower";
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      flake-utils,
      ...
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};

        # Prints a correctly formatted S3 key pair (Garage native format:
        # GK + 24 hex id, 64 hex secret) for s3CredentialsFile.
        generateS3Credentials = pkgs.writeShellApplication {
          name = "generate-s3-credentials";
          runtimeInputs = [ pkgs.openssl ];
          text = ''
            printf 'S3_ACCESS_KEY_ID=GK%s\nS3_SECRET_ACCESS_KEY=%s\n' \
              "$(openssl rand -hex 12)" "$(openssl rand -hex 32)"
          '';
        };

        # Plain-systemd deployment for Ubuntu/Debian (Linux only): a profile of
        # rendered units + config, and an installer that drops them on the host.
        ubuntuProfile = import ./nix/ubuntu/profile.nix {
          inherit pkgs;
          asciinemaPkg = inputs.asciinema-server.packages.${system}.default;
          towerPkg = inputs.tau-tower.packages.${system}.default;
        };
        installUbuntu = pkgs.writeShellApplication {
          name = "tau-stack-install-ubuntu";
          runtimeInputs = [ pkgs.openssl ];
          text = ''
            TAU_STACK_PROFILE=${ubuntuProfile}
            export TAU_STACK_PROFILE
          ''
          + builtins.readFile ./nix/ubuntu/install.sh;
        };
      in
      {
        # Full-stack VM test (Linux only, needs KVM).
        checks = pkgs.lib.optionalAttrs pkgs.stdenv.isLinux {
          stack = pkgs.testers.runNixOSTest (import ./nix/test.nix { inherit self; });
        };

        apps = {
          # `nix run .#generate-s3-credentials` -> a key pair for s3CredentialsFile.
          generate-s3-credentials = flake-utils.lib.mkApp {
            drv = generateS3Credentials;
          };
        }
        // pkgs.lib.optionalAttrs pkgs.stdenv.isLinux {
          # `sudo nix run .#install-ubuntu` on an Ubuntu/Debian host.
          install-ubuntu = flake-utils.lib.mkApp {
            drv = installUbuntu;
          };
        };

        packages = {
          generate-s3-credentials = generateS3Credentials;
        }
        // pkgs.lib.optionalAttrs pkgs.stdenv.isLinux {
          tau-stack-systemd-profile = ubuntuProfile;
          install-ubuntu = installUbuntu;
        };

        formatter = pkgs.nixfmt-tree;
      }
    )
    // {
      nixosModules.default = import ./nix/module.nix { inherit inputs; };
    };
}
