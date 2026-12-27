# nix-authentik

`nix-authentik` provides a reusable NixOS module for running [Authentik](https://goauthentik.io/) natively from the packages already available in `nixpkgs`.

This flake does not try to replace `nixpkgs` packaging. Instead, it fills the operational gap:
- systemd services for `ak server` and `ak worker`
- a dedicated migration unit for first boot and upgrades
- optional local PostgreSQL provisioning
- optional local Redis provisioning
- filesystem layout for persistent state and media
- runtime secret handling for the Authentik secret key and bootstrap password
- optional first-boot generation of persistent local secrets when no secret files
  are supplied

## Why this exists

`nixpkgs` already ships:
- `pkgs.authentik`
- `pkgs.authentik.proxy`
- `pkgs.authentik.outposts.{proxy,ldap,radius}`

What it does not currently provide is a NixOS service module that turns those packages into a clean deployment model.

## Scope

This first version is intentionally narrow:
- native Authentik server and worker services
- external or locally managed PostgreSQL
- external or locally managed Redis
- environment-based Authentik settings

It does not yet try to make Authentik applications, providers, or outposts declarative.

It now supports:
- managed blueprints
- runtime-rendered blueprints
- declarative OIDC application/provider pairs

That means applications and providers can be declared through Authentik's
native blueprint system without hand-driving the admin UI.

## Quick Start

Add the flake as an input:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nix-authentik.url = "github:deepwatrcreatur/nix-authentik";
  };
}
```

Then import the module:

```nix
{
  imports = [
    nix-authentik.nixosModules.default
  ];

  services.authentik = {
    enable = true;
    domain = "auth.example.com";
    secretKeyFile = /run/secrets/authentik-secret-key;
    bootstrap.passwordFile = /run/secrets/authentik-bootstrap-password;
    applications.oidc.paperless = {
      slug = "paperless-ngx";
      displayName = "Paperless NGX";
      launchUrl = "https://paperless.example.com/";
      clientIdFile = /run/secrets/paperless-oidc-client-id;
      clientSecretFile = /run/secrets/paperless-oidc-client-secret;
      redirectUris = [
        "https://paperless.example.com/accounts/oidc/authentik/login/callback/"
      ];
    };
  };
}
```

## Example

The flake includes a minimal example NixOS configuration:

```bash
nix build .#nixosConfigurations.authentik-example.config.system.build.toplevel
```

## Main Options

### `services.authentik.enable`
Enable the Authentik module.

### `services.authentik.secretKeyFile`
Optional file path containing the Authentik secret key.

If omitted, the module generates and persists a local secret key in
`/var/lib/authentik/secrets/secret-key` on first boot.

### `services.authentik.bootstrap.passwordFile`
Optional file path containing the bootstrap admin password.

If omitted, the module can generate and persist a local bootstrap password on
first boot.

### `services.authentik.domain`
Optional public domain used to set `AUTHENTIK_HOST`.

### `services.authentik.settings`
Extra Authentik environment variables, keyed by the full environment name:

```nix
services.authentik.settings = {
  AUTHENTIK_LISTEN__HTTP = "0.0.0.0:9000";
};
```

### `services.authentik.database.createLocally`
When enabled, the module provisions PostgreSQL locally and configures Authentik to use `/run/postgresql`.

### `services.authentik.redis.createLocally`
When enabled, the module provisions a local Redis instance and configures Authentik to use it over loopback TCP.

### `services.authentik.blueprints.files`
Additional Authentik blueprint YAML files to merge into the managed blueprint
directory.

### `services.authentik.applications.oidc`
Declarative OIDC application/provider pairs rendered into runtime blueprints.

Use this for the common case where you want Authentik to expose an OAuth/OIDC
application with a confidential client secret stored on disk:

```nix
services.authentik.applications.oidc.paperless = {
  slug = "paperless-ngx";
  displayName = "Paperless NGX";
  launchUrl = "https://paperless.example.com/";
  clientIdFile = /run/secrets/paperless-oidc-client-id;
  clientSecretFile = /run/secrets/paperless-oidc-client-secret;
  redirectUris = [
    "https://paperless.example.com/accounts/oidc/authentik/login/callback/"
  ];
};
```

Set exactly one of:
- `clientId` for a static client ID declared in Nix
- `clientIdFile` for a runtime-provided client ID from a secret or generated file

### `services.authentik.blueprints.extraDirs`
Additional directories whose `.yaml` files should be merged into the managed
blueprint directory before Authentik starts. This is useful when a blueprint
needs to be rendered at runtime from secrets.

### `services.authentik.blueprints.rendered`
Low-level escape hatch for custom runtime-rendered blueprints.

This is still available for unusual integrations, but standard OAuth/OIDC apps
should prefer `services.authentik.applications.oidc`.

### `services.authentik.container`

Runs `ak server` and `ak worker` from Authentik's official OCI image under
Podman instead of the nixpkgs package, for when nixpkgs lags the release you
need. The module still provisions PostgreSQL, the secret key, the bootstrap
password and your blueprints.

```nix
services.authentik.container = {
  enable = true;
  image = "ghcr.io/goauthentik/server:2026.11.1";
  imageFile = pkgs.dockerTools.pullImage {
    imageName = "ghcr.io/goauthentik/server";
    imageDigest = "sha256:...";
    hash = "sha256-...";
    finalImageTag = "2026.11.1";
  };
  # The containers run as these IDs, which the module assigns to
  # services.authentik.user/group, so PostgreSQL peer authentication on the
  # mounted socket keeps working. On an existing host use its current IDs.
  uid = 995;
  gid = 994;
};
```

- Host networking; the server listens where it would natively (9000, 9443,
  metrics 9300). The worker's own health and metrics endpoints (2026.5+) are
  moved to `127.0.0.1:9001` and `127.0.0.1:9301` (`workerHealthPort`,
  `workerMetricsPort`), since on the server's ports it cannot bind.
- `mediaDir` is mounted at `/data` (`AUTHENTIK_STORAGE__FILE__PATH`).
- `AUTHENTIK_WEB__BASE_URL` is `https://<domain>`: 2026.11 does not boot
  without a base URL. Set `domain`, or set it yourself in `settings`.
- Each custom blueprint is mounted at `/blueprints/<file>`, the path it has
  natively, so existing blueprint instances keep matching. The image's own
  system blueprints are used, never the nixpkgs package's.
- Secrets reach the containers through `secrets/container.env` (0600), not
  the command line.
- The server applies migrations at start; there is no `authentik-migrate`
  unit, and Redis is not started (Authentik 2025.10+ does not use it).
- `blueprints.extraDirs` is not supported in this mode.

Switching an existing native install to the container upgrades its database
in place, and Authentik cannot downgrade: back up PostgreSQL first.

Authentik also refuses to skip a release line (2025.12 straight to 2026.11
stops before migrating). For a database several lines behind, list the
releases in between, oldest first:

```nix
services.authentik.container.upgradeSteps = [
  { version = "2026.2.7"; image = "ghcr.io/goauthentik/server:2026.2.7"; imageFile = ...; }
  { version = "2026.5.10"; image = "ghcr.io/goauthentik/server:2026.5.10"; imageFile = ...; }
  { version = "2026.8.7"; image = "ghcr.io/goauthentik/server:2026.8.7"; imageFile = ...; }
];
```

Before the server starts, `authentik-upgrade-steps.service` reads the
database's recorded version and runs each newer step's `server` on loopback
ports (19000, 19443, 19300) until it reports ready, which migrates the
database to that release. Steps already passed are skipped, as is a fresh
database. It needs `database.createLocally`.

`blueprints.files` are copied into the blueprints directory, not linked:
Authentik refuses a blueprint whose real path is outside it.

## First-Boot Secrets

For quick starts and dedicated hosts, the module can manage its own persistent
local secrets:

- `secretKeyFile = null` generates `/var/lib/authentik/secrets/secret-key`
- `bootstrap.passwordFile = null` generates `/var/lib/authentik/secrets/bootstrap-password`

These files are created once with restrictive permissions and then reused across
restarts and rebuilds.

## Boot Flow

The module now models the initial startup sequence explicitly:

1. `authentik-prepare-secrets.service` ensures persistent local secrets exist.
2. `authentik-migrate.service` runs `ak migrate`.
3. `authentik-server.service` starts only after migrations complete.
4. `authentik-worker.service` starts after both migration and server startup.

That avoids the first-boot race where server or worker come up against a
half-migrated database.

## Managed Blueprints

`nix-authentik` now manages a merged blueprint directory under
`/var/lib/authentik/blueprints` and points Authentik at it via
`/etc/authentik/config.yml`.

That managed directory contains:
- Authentik's packaged default blueprints
- any `services.authentik.blueprints.files`
- any directories listed in `services.authentik.blueprints.extraDirs`

This keeps the native Authentik defaults intact while allowing additional
declarative application/provider blueprints.

## Declarative OIDC Applications

`services.authentik.applications.oidc` builds on the runtime blueprint system
and generates the Authentik provider/application YAML for you.

Each OIDC application entry:
- reads its client secret from a runtime file
- renders a managed blueprint under `/var/lib/authentik/blueprints-rendered`
- merges that rendered blueprint into Authentik's managed blueprint directory

This keeps the application structure in the flake instead of pushing raw
Auth­entik blueprint YAML into each consuming repo.

The managed and rendered blueprint directories are created with restrictive
permissions so rendered OIDC client secrets do not end up world-readable on
disk.

## Development Direction

Likely next steps:
- declarative reverse-proxy helpers
- first-class outpost support
- optional declarative bootstrap helpers
- integration examples for Paperless, Grafana, and Caddy forward auth
