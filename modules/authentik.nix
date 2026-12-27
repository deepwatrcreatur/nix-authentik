{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.authentik;
  generatedSecretsDir = "${cfg.stateDir}/secrets";
  managedBlueprintsDir = "${cfg.stateDir}/blueprints";
  renderedBlueprintsDir = "${cfg.stateDir}/blueprints-rendered";
  defaultOauthScopeMappings = [
    "goauthentik.io/providers/oauth2/scope-openid"
    "goauthentik.io/providers/oauth2/scope-email"
    "goauthentik.io/providers/oauth2/scope-profile"
    "goauthentik.io/providers/oauth2/scope-offline_access"
  ];
  usesManagedSecretKey = cfg.secretKeyFile == null;
  usesManagedBootstrapPassword = cfg.bootstrap.enable && cfg.bootstrap.passwordFile == null;
  needsNetworkOnline = !(cfg.database.createLocally && cfg.redis.createLocally);
  storedBlueprintsDir = pkgs.linkFarmFromDrvs "authentik-extra-blueprints" (
    lib.mapAttrsToList (
      name: value:
      pkgs.writeText name (
        if builtins.isPath value then builtins.readFile value else value
      )
    ) cfg.blueprints.files
  );
  effectiveSecretKeyFile =
    if cfg.secretKeyFile != null then cfg.secretKeyFile else "${generatedSecretsDir}/secret-key";
  effectiveBootstrapPasswordFile =
    if cfg.bootstrap.passwordFile != null then cfg.bootstrap.passwordFile else "${generatedSecretsDir}/bootstrap-password";

  boolString = value: if value then "true" else "false";

  renderValue =
    value:
    if builtins.isBool value then
      boolString value
    else
      toString value;

  packagedBlueprintsDir = pkgs.runCommand "authentik-packaged-blueprints-dir" {
    nativeBuildInputs = [ pkgs.gnused ];
  } ''
    set -eu

    env_paths="$(${pkgs.gnugrep}/bin/grep -oE '/nix/store/[^[:space:]]*-python[^[:space:]]*-env' ${cfg.package}/bin/ak | ${pkgs.coreutils}/bin/sort -u || true)"
    if [ "$(${pkgs.coreutils}/bin/printf '%s\n' "$env_paths" | ${pkgs.gnugrep}/bin/grep -c . || true)" -ne 1 ]; then
      echo "Expected exactly one Authentik Python environment in ${cfg.package}/bin/ak, got:" >&2
      ${pkgs.coreutils}/bin/printf '%s\n' "$env_paths" >&2
      exit 1
    fi
    env_path="$(${pkgs.coreutils}/bin/printf '%s\n' "$env_paths")"

    blueprint_dir="$env_path/blueprints"
    if [ ! -d "$blueprint_dir" ]; then
      echo "Packaged blueprints directory does not exist under Authentik Python environment: $blueprint_dir" >&2
      exit 1
    fi

    printf '%s' "$blueprint_dir" > "$out"
  '';

  renderExports =
    attrs:
    lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg (renderValue value)}") attrs
    );

  mkRenderedOidcApplicationScript =
    name:
    oidcCfg:
    let
      oidcSpec = builtins.toJSON {
        slug = oidcCfg.slug;
        displayName = oidcCfg.displayName;
        launchUrl = oidcCfg.launchUrl;
        clientId = oidcCfg.clientId;
        clientIdFile = if oidcCfg.clientIdFile == null then null else toString oidcCfg.clientIdFile;
        clientSecretFile = toString oidcCfg.clientSecretFile;
        redirectUris = oidcCfg.redirectUris;
        authorizationFlowSlug = oidcCfg.authorizationFlowSlug;
        invalidationFlowSlug = oidcCfg.invalidationFlowSlug;
        propertyMappings = oidcCfg.propertyMappings;
        signingKeyName = oidcCfg.signingKeyName;
      };
    in
    ''
      export AUTHENTIK_OIDC_BLUEPRINT_SPEC=${lib.escapeShellArg oidcSpec}
      ${pkgs.python3}/bin/python - <<'PY'
import json
import os
from pathlib import Path

spec = json.loads(os.environ["AUTHENTIK_OIDC_BLUEPRINT_SPEC"])
target = Path(os.environ["AUTHENTIK_BLUEPRINT_OUTPUT"])
client_id = spec.get("clientId")
client_id_file = spec.get("clientIdFile")
client_secret = Path(spec["clientSecretFile"]).read_text().strip()

if client_id_file:
    client_id = Path(client_id_file).read_text().strip()

if not client_id:
    raise SystemExit("OIDC client ID is empty")

if not client_secret:
    raise SystemExit(f"OIDC client secret file is empty: {spec['clientSecretFile']}")

property_mappings = "\n".join(
    f"        - !Find [authentik_providers_oauth2.scopemapping, [managed, {mapping}]]"
    for mapping in spec["propertyMappings"]
)
redirect_uris = "\n".join(
    f"        - matching_mode: strict\n          url: {uri}"
    for uri in spec["redirectUris"]
)
launch_url = spec["launchUrl"] or ""
meta_launch_url = (
    f"      meta_launch_url: {launch_url}\n"
    if launch_url
    else ""
)

target.write_text(
    "version: 1\n"
    f"metadata:\n  name: {spec['displayName']}\n"
    "entries:\n"
    "  - model: authentik_providers_oauth2.oauth2provider\n"
    f"    id: {spec['slug']}_provider\n"
    "    identifiers:\n"
    f"      name: {spec['slug']}\n"
    "    attrs:\n"
    f"      authorization_flow: !Find [authentik_flows.flow, [slug, {spec['authorizationFlowSlug']}]]\n"
    f"      invalidation_flow: !Find [authentik_flows.flow, [slug, {spec['invalidationFlowSlug']}]]\n"
    "      client_type: confidential\n"
    f"      client_id: {client_id}\n"
    f"      client_secret: {client_secret}\n"
    "      redirect_uris:\n"
    f"{redirect_uris}\n"
    "      property_mappings:\n"
    f"{property_mappings}\n"
    f"      signing_key: !Find [authentik_crypto.certificatekeypair, [name, {spec['signingKeyName']}]]\n"
    "  - model: authentik_core.application\n"
    "    identifiers:\n"
    f"      slug: {spec['slug']}\n"
    "    attrs:\n"
    f"      provider: !KeyOf {spec['slug']}_provider\n"
    f"      name: {spec['displayName']}\n"
    f"{meta_launch_url}"
)
PY
    '';

  baseEnvironment =
    {
      AUTHENTIK_ERROR_REPORTING__ENABLED = false;
      AUTHENTIK_POSTGRESQL__HOST =
        if cfg.database.createLocally then "/run/postgresql" else cfg.database.host;
      AUTHENTIK_POSTGRESQL__NAME = cfg.database.name;
      AUTHENTIK_POSTGRESQL__USER = cfg.database.user;
      AUTHENTIK_REDIS__HOST =
        if cfg.redis.createLocally then "127.0.0.1" else cfg.redis.host;
      AUTHENTIK_REDIS__PORT =
        if cfg.redis.createLocally then config.services.redis.servers.authentik.port else cfg.redis.port;
    }
    // lib.optionalAttrs (cfg.domain != null) {
      AUTHENTIK_HOST = "https://${cfg.domain}";
    }
    // cfg.settings;

  mkAkScript =
    command:
    pkgs.writeShellScript "authentik-${lib.replaceStrings [ " " ] [ "-" ] command}" ''
      set -eu
      export TMPDIR=/dev/shm
      export PYTHONDONTWRITEBYTECODE=1
      export PYTHONUNBUFFERED=1
      ${renderExports baseEnvironment}
      export AUTHENTIK_SECRET_KEY="$(<${effectiveSecretKeyFile})"
      ${lib.optionalString (cfg.database.passwordFile != null) ''
        export AUTHENTIK_POSTGRESQL__PASSWORD="$(<${cfg.database.passwordFile})"
      ''}
      ${lib.optionalString cfg.bootstrap.enable ''
        export AUTHENTIK_BOOTSTRAP_PASSWORD="$(<${effectiveBootstrapPasswordFile})"
      ''}
      ${lib.optionalString (cfg.bootstrapEmail != null) ''
        export AUTHENTIK_BOOTSTRAP_EMAIL=${lib.escapeShellArg cfg.bootstrapEmail}
      ''}
      exec ${cfg.package}/bin/ak ${command}
    '';

  localRedisPortDefault = 6379;
in
{
  options.services.authentik = {
    enable = lib.mkEnableOption "Auth­entik identity provider";

    package = lib.mkPackageOption pkgs "authentik" { };

    user = lib.mkOption {
      type = lib.types.str;
      default = "authentik";
      description = "User account under which Authentik runs.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "authentik";
      description = "Group account under which Authentik runs.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/authentik";
      description = "Base directory for Authentik state.";
    };

    mediaDir = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.stateDir}/media";
      description = "Directory for Authentik media uploads.";
    };

    domain = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "auth.example.com";
      description = "Public Authentik domain used for AUTHENTIK_HOST.";
    };

    secretKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Path to a file containing the Authentik secret key.

        Leave this as `null` to let the module generate and persist a local
        secret in `${generatedSecretsDir}` on first boot.
      '';
    };

    bootstrapEmail = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "admin@example.com";
      description = "Optional bootstrap admin email address.";
    };

    bootstrap = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to provide bootstrap admin credentials on first startup.";
      };

      passwordFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = ''
          Optional file containing the bootstrap admin password.

          Leave this as `null` to let the module generate and persist a local
          bootstrap password in `${generatedSecretsDir}` on first boot.
        '';
      };
    };

    settings = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.oneOf [
          lib.types.str
          lib.types.int
          lib.types.bool
        ]
      );
      default = { };
      example = {
        AUTHENTIK_LISTEN__HTTP = "0.0.0.0:9000";
      };
      description = ''
        Extra Authentik environment variables.

        Keys should be full Authentik environment names, such as
        `AUTHENTIK_EMAIL__HOST` or `AUTHENTIK_LISTEN__HTTP`.
      '';
    };

    database = {
      createLocally = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to provision PostgreSQL locally on this machine.";
      };

      host = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = "PostgreSQL host when not creating PostgreSQL locally.";
      };

      name = lib.mkOption {
        type = lib.types.str;
        default = "authentik";
        description = "PostgreSQL database name.";
      };

      user = lib.mkOption {
        type = lib.types.str;
        default = cfg.user;
        description = "PostgreSQL database user.";
      };

      passwordFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Optional PostgreSQL password file.";
      };
    };

    redis = {
      createLocally = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to provision Redis locally on this machine.";
      };

      host = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = "Redis host when not creating Redis locally.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = localRedisPortDefault;
        description = "Redis TCP port when not creating Redis locally.";
      };
    };

    worker = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to run the Authentik worker service.";
      };
    };

    container = {
      enable = lib.mkEnableOption ''
        running the server and worker from Authentik's official OCI image
        under Podman, instead of the nixpkgs package. PostgreSQL, secrets and
        blueprints stay managed by this module. The image ships its own
        system blueprints and runs migrations at server start
      '';

      image = lib.mkOption {
        type = lib.types.str;
        example = "ghcr.io/goauthentik/server:2026.11.1";
        description = "Image reference the containers run, matching `imageFile`.";
      };

      imageFile = lib.mkOption {
        type = lib.types.nullOr lib.types.package;
        default = null;
        description = ''
          Image archive to load instead of pulling, such as
          `pkgs.dockerTools.pullImage { ... }`. Pins the image in the Nix store
          so boots and rollbacks need no registry.
        '';
      };

      uid = lib.mkOption {
        type = lib.types.int;
        description = ''
          Numeric uid the containers run as, assigned to `services.authentik.user`
          (by default; a different explicit uid fails an assertion), so
          PostgreSQL peer authentication over the mounted socket sees that user.
          Pick one that is free on the host and keep it: files are owned by it.
        '';
      };

      gid = lib.mkOption {
        type = lib.types.int;
        description = "Numeric gid the containers run as, assigned to `services.authentik.group` like `uid`.";
      };

      extraOptions = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Extra `podman run` options for both containers.";
      };

      workerHealthPort = lib.mkOption {
        type = lib.types.port;
        default = 9001;
        description = "Loopback port for the worker's own health endpoint (`/-/health/ready/`).";
      };

      workerMetricsPort = lib.mkOption {
        type = lib.types.port;
        default = 9301;
        description = "Loopback port for the worker's metrics.";
      };

      upgradeSteps = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              version = lib.mkOption {
                type = lib.types.str;
                example = "2026.2.7";
                description = "Release in the image, `YEAR.MINOR.PATCH`.";
              };
              image = lib.mkOption {
                type = lib.types.str;
                description = "Image reference, as for `container.image`.";
              };
              imageFile = lib.mkOption {
                type = lib.types.nullOr lib.types.package;
                default = null;
                description = "Image archive, as for `container.imageFile`.";
              };
            };
          }
        );
        default = [ ];
        description = ''
          Releases to pass through, oldest first, before `container.image`
          starts. Authentik refuses to skip a release line (2025.12 to 2026.5
          fails before migrating), so a database several releases behind has
          to run each one in between. Before the server starts, every step
          newer than the database's recorded version runs `server` once on
          loopback ports until it reports ready, which migrates the database
          to that release. Steps the database has passed are skipped, as is
          everything on a fresh database. Needs `database.createLocally`.
        '';
      };
    };

    applications.oidc = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            options = {
              slug = lib.mkOption {
                type = lib.types.str;
                default = name;
                description = "Authentik application and provider slug.";
              };

              displayName = lib.mkOption {
                type = lib.types.str;
                default = name;
                description = "Human-readable Authentik application name.";
              };

              launchUrl = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Optional application launch URL shown in the Authentik UI.";
              };

              clientId = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Static OIDC client ID exposed by the application.";
              };

              clientIdFile = lib.mkOption {
                type = lib.types.nullOr lib.types.path;
                default = null;
                description = "Optional file containing the OIDC client ID at runtime.";
              };

              clientSecretFile = lib.mkOption {
                type = lib.types.path;
                description = "Path to a file containing the OIDC client secret.";
              };

              redirectUris = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                description = "Allowed OIDC redirect URIs for this application.";
              };

              authorizationFlowSlug = lib.mkOption {
                type = lib.types.str;
                default = "default-provider-authorization-implicit-consent";
                description = "Authentik authorization flow slug to attach to this provider.";
              };

              invalidationFlowSlug = lib.mkOption {
                type = lib.types.str;
                default = "default-provider-invalidation-flow";
                description = "Authentik invalidation flow slug to attach to this provider.";
              };

              propertyMappings = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = defaultOauthScopeMappings;
                description = "Managed OAuth2 scope mappings to attach to this provider.";
              };

              signingKeyName = lib.mkOption {
                type = lib.types.str;
                default = "authentik Self-signed Certificate";
                description = "Authentik certificate keypair name used to sign tokens.";
              };

              fileName = lib.mkOption {
                type = lib.types.str;
                default = "${name}.yaml";
                description = "Filename to generate for this OIDC application blueprint.";
              };
            };
          }
        )
      );
      default = { };
      example = {
        paperless = {
          slug = "paperless-ngx";
          displayName = "Paperless NGX";
          launchUrl = "https://paperless.example.com/";
          clientId = "paperless-ngx";
          clientSecretFile = /run/secrets/paperless-oidc-client-secret;
          redirectUris = [
            "https://paperless.example.com/accounts/oidc/authentik/login/callback/"
          ];
        };
      };
      description = ''
        Declarative OIDC applications/providers to render into Authentik
        blueprints at runtime.
      '';
    };

    blueprints = {
      files = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.oneOf [
            lib.types.lines
            lib.types.path
          ]
        );
        default = { };
        example = {
          "paperless.yaml" = ''
            version: 1
            metadata:
              name: Paperless
            entries: []
          '';
        };
        description = ''
          Additional Authentik blueprint YAML files to merge into the managed
          blueprint directory.
        '';
      };

      extraDirs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "/var/lib/authentik/blueprints-local" ];
        description = ''
          Additional directories whose `.yaml` blueprint files should be merged
          into the managed blueprint directory before Authentik starts.

          This can be used for runtime-rendered blueprints that include secrets.
        '';
      };

      rendered = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule (
            { name, ... }:
            {
              options = {
                fileName = lib.mkOption {
                  type = lib.types.str;
                  default = "${name}.yaml";
                  description = "Filename to write under the rendered blueprints directory.";
                };

                script = lib.mkOption {
                  type = lib.types.lines;
                  description = ''
                    Shell script fragment that writes the rendered blueprint to
                    `$AUTHENTIK_BLUEPRINT_OUTPUT`.
                  '';
                };
              };
            }
          )
        );
        default = { };
        example = {
          paperless = {
            fileName = "paperless-ngx.yaml";
            script = ''
              cat > "$AUTHENTIK_BLUEPRINT_OUTPUT" <<'EOF'
              version: 1
              metadata:
                name: Paperless NGX
              entries: []
              EOF
            '';
          };
        };
        description = ''
          Runtime-rendered blueprint files that should be generated before
          Authentik prepares its managed blueprint directory.

          Prefer `services.authentik.applications.oidc` for standard OAuth/OIDC
          application/provider pairs and use this lower-level escape hatch for
          custom blueprint generation.
        '';
      };
    };
  };

  config =
    let
      hasRenderedBlueprints = cfg.blueprints.rendered != { } || cfg.applications.oidc != { };
      containerMode = cfg.container.enable;
      # INVARIANT: in container mode each custom blueprint is mounted at the
      # path it had natively (/blueprints/<file>), so existing blueprint
      # instances keep matching their files; the image's own blueprints stay.
      customBlueprintNames =
        lib.attrNames cfg.blueprints.files
        ++ lib.mapAttrsToList (_: r: r.fileName) cfg.blueprints.rendered
        ++ lib.mapAttrsToList (_: o: o.fileName) cfg.applications.oidc;
      containerEnvFile = "${generatedSecretsDir}/container.env";
      containerDeps =
        [ "authentik-prepare-blueprints.service" "authentik-prepare-secrets.service" ]
        ++ lib.optional cfg.database.createLocally "postgresql.service";
      runtimeUnits =
        if containerMode then
          [ "podman-authentik-server.service" ] ++ lib.optional cfg.worker.enable "podman-authentik-worker.service"
        else
          [ "authentik-server.service" ] ++ lib.optional cfg.worker.enable "authentik-worker.service";
      # UPSTREAM: 2026.11 will not boot its web workers without a base URL;
      # derive one from domain unless settings (in baseEnvironment) set it.
      containerEnvironment =
        lib.optionalAttrs (cfg.domain != null) { AUTHENTIK_WEB__BASE_URL = "https://${cfg.domain}"; }
        // baseEnvironment
        // {
          AUTHENTIK_POSTGRESQL__HOST = if cfg.database.createLocally then "/run/postgresql" else cfg.database.host;
          AUTHENTIK_STORAGE__FILE__PATH = "/data";
        };
      # GOTCHA: since 2026.5 the worker serves its own health and metrics
      # endpoints, by default on the server's ports; with host networking the
      # second one to start fails to bind, so the worker gets loopback ports.
      workerPorts = {
        AUTHENTIK_LISTEN__HTTP = "127.0.0.1:${toString cfg.container.workerHealthPort}";
        AUTHENTIK_LISTEN__METRICS = "127.0.0.1:${toString cfg.container.workerMetricsPort}";
      };
      mkContainer = command: {
        inherit (cfg.container) image imageFile;
        cmd = [ command ];
        user = "${toString cfg.container.uid}:${toString cfg.container.gid}";
        environment = lib.mapAttrs (_: renderValue) (
          lib.filterAttrs (name: _: !(lib.hasPrefix "AUTHENTIK_REDIS__" name)) containerEnvironment
          // lib.optionalAttrs (command == "worker") workerPorts
        );
        environmentFiles = [ containerEnvFile ];
        volumes =
          [ "${cfg.mediaDir}:/data" ]
          ++ lib.optional cfg.database.createLocally "/run/postgresql:/run/postgresql"
          ++ map (name: "${managedBlueprintsDir}/${name}:/blueprints/${name}:ro") customBlueprintNames;
        # WHY: host networking reaches the local PostgreSQL and listens on the
        # host's ports as the native units did; TMPDIR is /dev/shm in the image.
        # GOTCHA: the image's healthcheck runs as transient systemd units that
        # fail while the server is still migrating, failing the deploy;
        # systemd supervises the container already.
        extraOptions = [
          "--network=host"
          "--shm-size=512m"
          "--no-healthcheck"
        ] ++ cfg.container.extraOptions;
      };
      stepName = "authentik-upgrade-step";
      # WHY: the step runs while the real server is down, but on its own
      # loopback ports, so a mistake cannot answer on the service's ports.
      stepPorts = {
        AUTHENTIK_LISTEN__HTTP = "127.0.0.1:19000";
        AUTHENTIK_LISTEN__HTTPS = "127.0.0.1:19443";
        AUTHENTIK_LISTEN__METRICS = "127.0.0.1:19300";
      };
      upgradeStepsScript =
        let
          server = mkContainer "server";
          runArgs = lib.escapeShellArgs (
            [ "--rm" "--detach" "--name" stepName "--user" server.user "--env-file" containerEnvFile ]
            ++ lib.concatLists (lib.mapAttrsToList (k: v: [ "--env" "${k}=${v}" ]) (server.environment // stepPorts))
            ++ lib.concatMap (v: [ "--volume" v ]) server.volumes
            ++ server.extraOptions
          );
          step = s: ''
            if older "$(line "$current")" "$(line ${lib.escapeShellArg s.version})"; then
              echo "authentik-upgrade-steps: $current -> ${s.version}"
              ${lib.optionalString (s.imageFile != null) "podman load --quiet --input ${s.imageFile}"}
              podman rm --force --ignore ${stepName} >/dev/null
              podman run ${runArgs} ${lib.escapeShellArg s.image} server >/dev/null
              until curl -sf -o /dev/null http://${stepPorts.AUTHENTIK_LISTEN__HTTP}/-/health/ready/; do
                if [ "$(podman inspect --format '{{.State.Running}}' ${stepName} 2>/dev/null)" != true ]; then
                  echo "authentik-upgrade-steps: ${s.version} exited before it was ready" >&2
                  exit 1
                fi
                sleep 5
              done
              podman stop --time 60 ${stepName} >/dev/null
              current=$(recorded)
              if [ "$(line "$current")" != "$(line ${lib.escapeShellArg s.version})" ]; then
                echo "authentik-upgrade-steps: database records $current after ${s.version}" >&2
                exit 1
              fi
            fi
          '';
        in
        pkgs.writeShellScript "authentik-upgrade-steps" ''
          set -euo pipefail
          recorded() {
            ${pkgs.util-linux}/bin/runuser -u postgres -- ${config.services.postgresql.package}/bin/psql \
              -d ${lib.escapeShellArg cfg.database.name} -Atc \
              "select version from authentik_version_history order by timestamp desc limit 1" 2>/dev/null || true
          }
          line() { echo "$1" | cut -d. -f1,2; }
          older() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]; }
          trap 'podman rm --force --ignore ${stepName} >/dev/null 2>&1 || true' EXIT

          current=$(recorded)
          if [ -z "$current" ]; then
            echo "authentik-upgrade-steps: no recorded version (fresh database), nothing to do"
            exit 0
          fi
          ${lib.concatMapStrings step cfg.container.upgradeSteps}
          echo "authentik-upgrade-steps: database at $current"
        '';
      effectiveBlueprintExtraDirs =
        lib.optionals hasRenderedBlueprints [ renderedBlueprintsDir ] ++ cfg.blueprints.extraDirs;
      renderBlueprintsScript = pkgs.writeShellScript "authentik-render-blueprints" ''
        set -euo pipefail
        umask 0077

        install -d -m 0750 ${lib.escapeShellArg renderedBlueprintsDir}
        ${pkgs.findutils}/bin/find ${lib.escapeShellArg renderedBlueprintsDir} -mindepth 1 -delete

        ${lib.concatMapStringsSep "\n" (
          name:
          let
            renderedCfg = cfg.blueprints.rendered.${name};
          in
          ''
            (
              export AUTHENTIK_BLUEPRINT_OUTPUT=${lib.escapeShellArg "${renderedBlueprintsDir}/${renderedCfg.fileName}"}
              ${renderedCfg.script}
            )
          ''
        ) (builtins.attrNames cfg.blueprints.rendered)}

        ${lib.concatMapStringsSep "\n" (
          name:
          let
            oidcCfg = cfg.applications.oidc.${name};
          in
          ''
            (
              export AUTHENTIK_BLUEPRINT_OUTPUT=${lib.escapeShellArg "${renderedBlueprintsDir}/${oidcCfg.fileName}"}
              ${mkRenderedOidcApplicationScript name oidcCfg}
            )
          ''
        ) (builtins.attrNames cfg.applications.oidc)}
      '';
    in
    lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.database.createLocally || cfg.database.host != "";
        message = "services.authentik.database.host must be set when PostgreSQL is external.";
      }
      {
        assertion = cfg.redis.createLocally || cfg.redis.host != "";
        message = "services.authentik.redis.host must be set when Redis is external.";
      }
      {
        assertion = cfg.container.upgradeSteps == [ ] || (containerMode && cfg.database.createLocally);
        message = "services.authentik.container.upgradeSteps needs container.enable and database.createLocally.";
      }
      {
        assertion =
          !containerMode
          || (
            config.users.users.${cfg.user}.uid == cfg.container.uid
            && config.users.groups.${cfg.group}.gid == cfg.container.gid
          );
        message = "services.authentik.container.uid/gid must match the ${cfg.user} account's uid and ${cfg.group} group's gid.";
      }
      {
        assertion = !containerMode || cfg.blueprints.extraDirs == [ ];
        message = "services.authentik.blueprints.extraDirs is not supported with services.authentik.container.enable; use blueprints.files or blueprints.rendered.";
      }
      {
        assertion = !containerMode || cfg.database.passwordFile == null || !cfg.database.createLocally;
        message = "services.authentik.container uses peer authentication on the local PostgreSQL socket; database.passwordFile is for an external database.";
      }
      {
        assertion = cfg.bootstrap.enable || cfg.bootstrap.passwordFile == null;
        message = "services.authentik.bootstrap.passwordFile is only valid when bootstrap is enabled.";
      }
      {
        assertion =
          lib.all (
            oidcCfg: (oidcCfg.clientId != null) != (oidcCfg.clientIdFile != null)
          ) (builtins.attrValues cfg.applications.oidc);
        message = ''
          Each services.authentik.applications.oidc entry must set exactly one of
          clientId or clientIdFile.
        '';
      }
    ];

    # INVARIANT: in container mode the host account has the container's IDs,
    # or PostgreSQL peer authentication and the mounted files stop matching.
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.group;
      home = cfg.stateDir;
      createHome = true;
    } // lib.optionalAttrs containerMode { uid = lib.mkDefault cfg.container.uid; };

    users.groups.${cfg.group} = lib.optionalAttrs containerMode { gid = lib.mkDefault cfg.container.gid; };

    environment.etc."authentik/config.yml".text = ''
      blueprints_dir: ${managedBlueprintsDir}
    '';

    services.postgresql = lib.mkIf cfg.database.createLocally {
      enable = true;
      ensureDatabases = [ cfg.database.name ];
      ensureUsers = [
        {
          name = cfg.database.user;
          ensureDBOwnership = true;
        }
      ];
    };

    # WHY: Authentik 2025.10 and later keep their cache and tasks in PostgreSQL.
    services.redis.servers.authentik = lib.mkIf (cfg.redis.createLocally && !containerMode) {
      enable = true;
      user = cfg.user;
      group = cfg.group;
      bind = "127.0.0.1";
      port = localRedisPortDefault;
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0750 ${cfg.user} ${cfg.group} -"
      "d ${cfg.mediaDir} 0750 ${cfg.user} ${cfg.group} -"
      "d ${generatedSecretsDir} 0750 ${cfg.user} ${cfg.group} -"
      "d ${managedBlueprintsDir} 0750 ${cfg.user} ${cfg.group} -"
    ] ++ lib.optionals hasRenderedBlueprints [
      "d ${renderedBlueprintsDir} 0750 root root -"
    ];

    systemd.services.authentik-prepare-secrets = {
      description = "Prepare persistent Authentik secrets";
      before = runtimeUnits;
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        Group = cfg.group;
        ExecStart = pkgs.writeShellScript "authentik-prepare-secrets" ''
          set -eu

          install -d -m 0750 ${lib.escapeShellArg generatedSecretsDir}

          ${lib.optionalString usesManagedSecretKey ''
            if [ ! -s ${lib.escapeShellArg effectiveSecretKeyFile} ]; then
              umask 0077
              ${pkgs.openssl}/bin/openssl rand -hex 64 > ${lib.escapeShellArg effectiveSecretKeyFile}
            fi
          ''}

          ${lib.optionalString (!usesManagedSecretKey) ''
            if [ ! -s ${lib.escapeShellArg effectiveSecretKeyFile} ]; then
              echo "Configured services.authentik.secretKeyFile is missing or empty: ${effectiveSecretKeyFile}" >&2
              exit 1
            fi
          ''}

          ${lib.optionalString usesManagedBootstrapPassword ''
            if [ ! -s ${lib.escapeShellArg effectiveBootstrapPasswordFile} ]; then
              umask 0077
              ${pkgs.openssl}/bin/openssl rand -base64 24 > ${lib.escapeShellArg effectiveBootstrapPasswordFile}
            fi
          ''}

          ${lib.optionalString (cfg.bootstrap.enable && !usesManagedBootstrapPassword) ''
            if [ ! -s ${lib.escapeShellArg effectiveBootstrapPasswordFile} ]; then
              echo "Configured services.authentik.bootstrap.passwordFile is missing or empty: ${effectiveBootstrapPasswordFile}" >&2
              exit 1
            fi
          ''}

          ${lib.optionalString containerMode ''
            # SECURITY: secrets reach the containers through an env file, never argv.
            umask 0077
            tmp=${lib.escapeShellArg containerEnvFile}.tmp
            {
              printf 'AUTHENTIK_SECRET_KEY=%s\n' "$(tr -d '\n' < ${lib.escapeShellArg effectiveSecretKeyFile})"
              ${lib.optionalString cfg.bootstrap.enable ''
                printf 'AUTHENTIK_BOOTSTRAP_PASSWORD=%s\n' "$(tr -d '\n' < ${lib.escapeShellArg effectiveBootstrapPasswordFile})"
              ''}
              ${lib.optionalString (cfg.database.passwordFile != null) ''
                printf 'AUTHENTIK_POSTGRESQL__PASSWORD=%s\n' "$(tr -d '\n' < ${lib.escapeShellArg cfg.database.passwordFile})"
              ''}
              ${lib.optionalString (cfg.bootstrapEmail != null) ''
                printf 'AUTHENTIK_BOOTSTRAP_EMAIL=%s\n' ${lib.escapeShellArg cfg.bootstrapEmail}
              ''}
            } > "$tmp"
            mv "$tmp" ${lib.escapeShellArg containerEnvFile}
          ''}
        '';
        ReadWritePaths = [
          cfg.stateDir
          generatedSecretsDir
        ];
      };
      path = [ pkgs.coreutils ];
    };

    systemd.services.authentik-prepare-blueprints = {
      description = "Prepare Authentik blueprints directory";
      before = [ "authentik-migrate.service" ] ++ runtimeUnits;
      after = lib.optionals hasRenderedBlueprints [ "authentik-render-blueprints.service" ];
      requires = lib.optionals hasRenderedBlueprints [ "authentik-render-blueprints.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "root";
        Group = "root";
        ExecStart = pkgs.writeShellScript "authentik-prepare-blueprints" ''
          set -eu

          if [ -L ${lib.escapeShellArg managedBlueprintsDir} ]; then
            echo "Refusing to operate on symlinked blueprint directory: ${managedBlueprintsDir}" >&2
            exit 1
          fi

          if [ -e ${lib.escapeShellArg managedBlueprintsDir} ] && [ ! -d ${lib.escapeShellArg managedBlueprintsDir} ]; then
            echo "Blueprint path exists but is not a directory: ${managedBlueprintsDir}" >&2
            exit 1
          fi

          install -d -m 0750 ${lib.escapeShellArg managedBlueprintsDir}
          ${pkgs.findutils}/bin/find ${lib.escapeShellArg managedBlueprintsDir} -mindepth 1 -delete

          ${lib.optionalString (!containerMode) ''
            packaged_blueprints_dir="$(cat ${packagedBlueprintsDir})"
            cp -a --no-preserve=ownership "$packaged_blueprints_dir"/. ${lib.escapeShellArg managedBlueprintsDir}/
          ''}

          ${lib.optionalString (cfg.blueprints.files != { }) ''
            # GOTCHA: copy the files, not linkFarm's store symlinks. Authentik
            # rejects a blueprint whose real path is outside blueprints_dir.
            cp -RL --no-preserve=ownership,mode ${storedBlueprintsDir}/. ${lib.escapeShellArg managedBlueprintsDir}/
          ''}

          ${lib.concatMapStringsSep "\n" (
            dir: ''
              if [ -d ${lib.escapeShellArg dir} ]; then
                cp -a --no-preserve=ownership ${lib.escapeShellArg dir}/. ${lib.escapeShellArg managedBlueprintsDir}/
              else
                echo "Warning: configured blueprint directory is missing: ${dir}" >&2
              fi
            ''
          ) effectiveBlueprintExtraDirs}

          chown -R ${lib.escapeShellArg cfg.user}:${lib.escapeShellArg cfg.group} ${lib.escapeShellArg managedBlueprintsDir}
          chmod -R u=rwX,g=rX,o= ${lib.escapeShellArg managedBlueprintsDir}
        '';
        ReadWritePaths = [ cfg.stateDir ];
      };
    };

    systemd.services.authentik-render-blueprints = lib.mkIf hasRenderedBlueprints {
      description = "Render Authentik runtime blueprints";
      before = [ "authentik-prepare-blueprints.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "root";
        Group = "root";
        ExecStart = renderBlueprintsScript;
        ReadWritePaths = [ cfg.stateDir ];
      };
    };

    systemd.services.authentik-migrate = lib.mkIf (!containerMode) {
      description = "Auth­entik database migrations";
      before = [
        "authentik-server.service"
      ] ++ lib.optionals cfg.worker.enable [
        "authentik-worker.service"
      ];
      after =
        [ "authentik-prepare-blueprints.service" "authentik-prepare-secrets.service" ]
        ++ lib.optionals needsNetworkOnline [ "network-online.target" ]
        ++ lib.optionals (!needsNetworkOnline) [ "network.target" ]
        ++ lib.optionals cfg.database.createLocally [ "postgresql.service" ]
        ++ lib.optionals cfg.redis.createLocally [ "redis-authentik.service" ];
      requires = [ "authentik-prepare-blueprints.service" "authentik-prepare-secrets.service" ];
      wants =
        lib.optionals needsNetworkOnline [ "network-online.target" ]
        ++
        lib.optionals cfg.database.createLocally [ "postgresql.service" ]
        ++ lib.optionals cfg.redis.createLocally [ "redis-authentik.service" ];
      serviceConfig = {
        User = cfg.user;
        Group = cfg.group;
        WorkingDirectory = cfg.stateDir;
        Type = "oneshot";
        ExecStart = mkAkScript "migrate";
        Restart = "no";
        RemainAfterExit = true;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [
          cfg.stateDir
          cfg.mediaDir
        ];
      };
    };

    systemd.services.authentik-server = lib.mkIf (!containerMode) {
      description = "Auth­entik server";
      wantedBy = [ "multi-user.target" ];
      after = [
        "authentik-prepare-blueprints.service"
        "authentik-prepare-secrets.service"
        "authentik-migrate.service"
      ] ++ lib.optionals needsNetworkOnline [ "network-online.target" ]
        ++ lib.optionals (!needsNetworkOnline) [ "network.target" ]
        ++ lib.optionals cfg.database.createLocally [ "postgresql.service" ]
        ++ lib.optionals cfg.redis.createLocally [ "redis-authentik.service" ];
      requires = [
        "authentik-prepare-blueprints.service"
        "authentik-prepare-secrets.service"
        "authentik-migrate.service"
      ];
      wants = lib.optionals needsNetworkOnline [ "network-online.target" ]
        ++ lib.optionals cfg.database.createLocally [ "postgresql.service" ]
        ++ lib.optionals cfg.redis.createLocally [ "redis-authentik.service" ];
      serviceConfig = {
        User = cfg.user;
        Group = cfg.group;
        WorkingDirectory = cfg.stateDir;
        ExecStart = mkAkScript "server";
        Restart = "on-failure";
        RestartSec = 5;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [
          cfg.stateDir
          cfg.mediaDir
        ];
      };
    };

    systemd.services.authentik-worker = lib.mkIf (cfg.worker.enable && !containerMode) {
      description = "Auth­entik worker";
      wantedBy = [ "multi-user.target" ];
      after = [
        "authentik-prepare-blueprints.service"
        "authentik-prepare-secrets.service"
        "authentik-migrate.service"
        "authentik-server.service"
      ];
      requires = [
        "authentik-prepare-blueprints.service"
        "authentik-prepare-secrets.service"
        "authentik-migrate.service"
      ];
      wants = [ "authentik-server.service" ];
      serviceConfig = {
        User = cfg.user;
        Group = cfg.group;
        WorkingDirectory = cfg.stateDir;
        ExecStart = mkAkScript "worker";
        Restart = "on-failure";
        RestartSec = 5;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [
          cfg.stateDir
          cfg.mediaDir
        ];
      };
    };
    
    virtualisation.podman.enable = lib.mkIf containerMode true;
    virtualisation.oci-containers = lib.mkIf containerMode {
      backend = "podman";
      containers = {
        authentik-server = mkContainer "server";
      } // lib.optionalAttrs cfg.worker.enable {
        authentik-worker = mkContainer "worker";
      };
    };

    systemd.services.authentik-upgrade-steps = lib.mkIf (containerMode && cfg.container.upgradeSteps != [ ]) {
      description = "Migrate the Authentik database through intermediate releases";
      after = containerDeps;
      requires = containerDeps;
      before = runtimeUnits;
      path = [ config.virtualisation.podman.package pkgs.curl pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = upgradeStepsScript;
        # One release's migrations can take a while on a large events table.
        TimeoutStartSec = "1h";
      };
    };

    systemd.services.podman-authentik-server = lib.mkIf containerMode {
      after =
        containerDeps
        ++ [ "network-online.target" ]
        ++ lib.optional (cfg.container.upgradeSteps != [ ]) "authentik-upgrade-steps.service";
      requires = containerDeps ++ lib.optional (cfg.container.upgradeSteps != [ ]) "authentik-upgrade-steps.service";
      wants = [ "network-online.target" ];
    };

    # The server applies migrations; the worker starts once it is up.
    systemd.services.podman-authentik-worker = lib.mkIf (containerMode && cfg.worker.enable) {
      after = containerDeps ++ [ "podman-authentik-server.service" ];
      requires = containerDeps;
      wants = [ "podman-authentik-server.service" ];
    };
};
}
