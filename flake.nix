{
  description = "NixOS module for running Authentik natively with nixpkgs packages";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      lib = nixpkgs.lib;
      supportedSystems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = lib.genAttrs supportedSystems;
    in
    {
      nixosModules = {
        default = import ./modules/authentik.nix;
        authentik = import ./modules/authentik.nix;
      };

      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.authentik;
          authentik = pkgs.authentik;
          authentik-proxy = pkgs.authentik.proxy;
        }
      );

      overlays.default = final: prev: {
        authentik = self.packages.${prev.system}.authentik;
        authentik-proxy = self.packages.${prev.system}.authentik-proxy;
      };

      # WHY: Buildbot builds `checks`; without them its eval fails outright.
      # Each example's system is built, which also builds its units' scripts.
      checks.x86_64-linux =
        lib.mapAttrs (_: c: c.config.system.build.toplevel) {
          inherit (self.nixosConfigurations) authentik-example authentik-container-example;
        }
        // {
          # INVARIANT: the container environment, as generated. The worker
          # must not share the server's ports (it crash-loops under host
          # networking), and a base URL defaults from domain without
          # overriding settings.
          container-environment =
            let
              example = self.nixosConfigurations.authentik-container-example;
              envOf = c: name: c.config.virtualisation.oci-containers.containers.${name}.environment;
              server = envOf example "authentik-server";
              worker = envOf example "authentik-worker";
              custom = example.extendModules {
                modules = [ { services.authentik.settings.AUTHENTIK_WEB__BASE_URL = "https://sso.example.test/auth/"; } ];
              };
              expect = what: cond: lib.assertMsg cond "container-environment: ${what}";
            in
            assert expect "worker health on loopback" (worker.AUTHENTIK_LISTEN__HTTP == "127.0.0.1:9001");
            assert expect "worker metrics on loopback" (worker.AUTHENTIK_LISTEN__METRICS == "127.0.0.1:9301");
            assert expect "server keeps its default ports" (!(server ? AUTHENTIK_LISTEN__HTTP) && !(server ? AUTHENTIK_LISTEN__METRICS));
            assert expect "base URL from domain" (server.AUTHENTIK_WEB__BASE_URL == "https://auth.example.test");
            assert expect "settings override the base URL" ((envOf custom "authentik-server").AUTHENTIK_WEB__BASE_URL == "https://sso.example.test/auth/");
            assert expect "no Redis in container mode" (!(lib.any (lib.hasPrefix "AUTHENTIK_REDIS__") (lib.attrNames server)));
            nixpkgs.legacyPackages.x86_64-linux.runCommand "authentik-container-environment" { } "touch $out";
        };

      # Container mode with a pinned image; evaluated by `nix flake check`.
      nixosConfigurations.authentik-container-example = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          self.nixosModules.authentik
          {
            networking.hostName = "authentik-container-example";
            system.stateVersion = "25.11";
            fileSystems."/" = {
              device = "none";
              fsType = "tmpfs";
            };
            boot.loader.grub.devices = [ "nodev" ];
            services.authentik = {
              enable = true;
              domain = "auth.example.test";
              blueprints.files."example.yaml" = "version: 1\nentries: []\n";
              container = {
                enable = true;
                image = "ghcr.io/goauthentik/server:2026.11.1";
                uid = 995;
                gid = 994;
              };
            };
          }
        ];
      };

      nixosConfigurations.authentik-example = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          self.nixosModules.authentik
          {
            networking.hostName = "authentik-example";
            system.stateVersion = "25.11";

            fileSystems."/" = {
              device = "none";
              fsType = "tmpfs";
            };

            boot.loader.grub.devices = [ "nodev" ];

            services.authentik = {
              enable = true;
              domain = "auth.example.test";
            };
          }
        ];
      };
    };
}
