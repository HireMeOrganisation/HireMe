# HireMe Releases

This repository builds and publishes combined **HireMe!** releases from the two
application repositories:

- [HireMe-Backend](https://github.com/HireMeOrganisation/HireMe-Backend) — .NET 10 Web API
- [HireMe-Frontend](https://github.com/HireMeOrganisation/HireMe-Frontend) — React + Vite web app

It contains no application source. The release workflow checks out both
repositories, builds them, publishes a multi-arch Docker image, packages the
outputs together, and publishes one GitHub Release.

## Versioning

The combined package version is:

```text
<backend version>-<frontend version>
```

| Part     | Source of truth                                       | Format          |
| -------- | ----------------------------------------------------- | --------------- |
| Backend  | `<AssemblyVersion>` in `HireMe-Backend/HireMe.csproj` | `W.X.Y.Z`       |
| Frontend | `version` in `HireMe-Frontend/package.json`           | `A.B.C`         |
| Combined | derived by this repository                            | `W.X.Y.Z-A.B.C` |

For example, backend `1.0.0.0` and frontend `1.0.0` produce version
`1.0.0.0-1.0.0`. That exact version is used for the release tag, release title,
Docker image tag, package directory and archive names.

## Docker image

Each release publishes a single combined image:

```text
ghcr.io/hiremeorganisation/hireme:<version>
```

The image is built for `linux/amd64` and `linux/arm64` and contains:

- the .NET 10 backend,
- the built SPA in `/app/wwwroot`,
- Chromium and its dependencies, from `mcr.microsoft.com/playwright/dotnet:v1.66.0-noble`.

Kestrel serves the SPA, API, `/config.js` and `/healthz` on the same origin on
port `8080`; no separate nginx container is needed. The container runs as UID
`1654` and stores its RSA keypair in `/data/keys`.

### Quick start — bundled PostgreSQL

Download these release assets into an empty directory:

- `compose.yaml` (image tag pinned to the release)
- `appsettings.Production.example.json`
- `env.example`
- `Caddyfile` (only needed for the optional `tls` profile)
- `compose.antigravity.yaml` and `Dockerfile.antigravity` (only for the optional
  [Antigravity account-login overlay](#antigravity-account-login-agy-cli))

```bash
cp env.example .env
cp appsettings.Production.example.json appsettings.Production.json

# Edit .env: at minimum set a strong POSTGRES_PASSWORD.
# Edit appsettings.Production.json: set PasswordSalt and
# DefaultAdminUserPassword; add Email/AI/Turnstile settings as needed.

docker compose up -d
```

Open `http://localhost:8080`. The first start creates the schema (EF Core
migrations run automatically), runs Hangfire tables and seeds the admin account:

- username: `admin`
- email: `admin@localhost`
- password: `DefaultAdminUserPassword` from your config file

The seeded password is only applied when the admin user is first created.

`compose.yaml` starts the app and a `postgres:17-alpine` service on an internal
Compose network. Postgres has no host port. Its credentials come from `.env`
and are passed to the app as `ConnectionStrings__DefaultConnection` and
`ConnectionStrings__HangfireConnection` environment overrides. Persisted state
is limited to the `pgdata` and `hireme_keys` volumes (plus Caddy's own volumes
if the optional TLS profile is enabled, and `antigravity_home` when using the
optional Antigravity overlay below). The app uses `shm_size: 1gb` for Chromium.

### HTTPS with the optional Caddy profile

```bash
HIREME_DOMAIN=hireme.example.com docker compose --profile tls up -d
```

Caddy listens on ports 80/443, obtains/renews certificates automatically and
proxies to the app on the internal network. `HIREME_DOMAIN` may be a hostname
or a full URL. The default (without the profile) exposes only HTTP on port
`8080` (`HIREME_HTTP_PORT`), so it does not conflict with an existing
Traefik/Caddy/nginx-proxy-manager/Cloudflare Tunnel setup. `EnableHttpsRedirection`
is `false` in the example config because TLS is expected to terminate at Caddy
or your own reverse proxy.

### External PostgreSQL

Use `compose.external-db.yaml` instead of `compose.yaml`:

```bash
docker compose -f compose.external-db.yaml up -d
```

That file omits the `db` service and all `ConnectionStrings__*` environment
overrides, so set `ConnectionStrings:DefaultConnection` and
`ConnectionStrings:HangfireConnection` in `appsettings.Production.json`.

### Using `docker run` without Compose

With an external database:

```bash
docker run -d --name hireme \
  -p 8080:8080 --shm-size=1g \
  -v "$PWD/appsettings.Production.json:/app/appsettings.Production.json:ro" \
  -v hireme_keys:/data/keys \
  ghcr.io/hiremeorganisation/hireme:<version>
```

The image is configured for non-root UID `1654`; if you bind-mount the keys
directory instead of using a named volume, make it writable by that UID.

### Antigravity account login (`agy` CLI)

The default image does not include Antigravity's local `agy` CLI. Two additional
release assets provide an opt-in overlay that installs `agy` and signs it in with
a Google account (Antigravity/Gemini plan session, not a Gemini API key):

- `Dockerfile.antigravity` — derived image based on the pinned HireMe image. It
  installs `agy`, runs as UID `1654`, sets `HOME=/home/app`, disables the CLI's
  self-update, and forces file-based token storage
  (`AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`) because the container has no OS keyring.
- `compose.antigravity.yaml` — Compose override that adds those environment
  variables and a persistent `antigravity_home` named volume at `/home/app`, so
  the OAuth token and `agy` config survive container recreations and upgrades.

The source copies are [`docker/Dockerfile.antigravity`](docker/Dockerfile.antigravity)
and [`deploy/compose.antigravity.yaml`](deploy/compose.antigravity.yaml); release
copies have the base image tag pinned to the release version.

The base HireMe image must be pullable on the build host: make the GHCR package
public (see the visibility note under [Triggering a release](#triggering-a-release))
or `docker login ghcr.io` first.

1. Build the overlay from the directory containing your deployment files (the
   release `Dockerfile.antigravity` has the pinned base tag):

   ```bash
   docker build -f Dockerfile.antigravity -t hireme:antigravity .
   ```

   From a repo checkout, use `docker build -f docker/Dockerfile.antigravity -t hireme:antigravity .`
   (the repo copy tracks the base image's `:latest` tag).

2. Start the stack with the override:

   ```bash
   docker compose -f compose.yaml -f compose.antigravity.yaml up -d

   # External PostgreSQL:
   # docker compose -f compose.external-db.yaml -f compose.antigravity.yaml up -d
   ```

3. Sign in once with your Google account:

   ```bash
   docker compose -f compose.yaml -f compose.antigravity.yaml exec app agy login --no-browser
   ```

   Open the printed `accounts.google.com` URL in your browser, sign in with the
   Google account that has your Antigravity/Gemini plan, then copy the
   authorization code (or full callback URL) from the final page and paste it at
   the `Paste the authorization code...` prompt. The OAuth redirect goes to
   `https://antigravity.google/oauth-callback`, so no port forwarding is needed.

4. Verify:

   ```bash
   docker compose -f compose.yaml -f compose.antigravity.yaml exec app agy login --status
   docker compose -f compose.yaml -f compose.antigravity.yaml exec app agy models
   ```

   `login --status` should exit 0 and show the signed-in account; `models` should
   list the models available to that account.

5. Confirm persistence across a recreate:

   ```bash
   docker compose -f compose.yaml -f compose.antigravity.yaml up -d --force-recreate
   docker compose -f compose.yaml -f compose.antigravity.yaml exec app agy login --status
   ```

   It should remain signed in. Use `docker compose ... down` without `-v` to keep
   the `antigravity_home` token volume; `down -v` deletes it and requires signing
   in again.

6. Configure HireMe: log in as an Op user, open **App Configuration**
   (`/dashboard/app-configuration`) and set **Heavy AI** and/or **Workhorse AI**
   to:

   - **Provider:** `Antigravity Agent (agy CLI)`
   - **agy Executable Path:** leave `agy` (or set `/usr/local/bin/agy`)
   - **Custom Agent:** blank unless you use one
   - **Fetch Models**, then choose a model (or leave blank for the CLI default)
   - **Test Connection**, then **Save**

   No backend restart is needed after login: each AI request spawns a new `agy`
   process with the same UID, `HOME=/home/app` and token volume. Do not set
   `GEMINI_API_KEY` or `modelProvider: gemini` for account mode.

Run the login through `docker compose ... exec` (or `docker exec` on the running
container with its default UID `1654`), not through a fresh `docker run` or
`exec -u root`, so it uses the persisted home, the force-file-storage env and the
right user. To sign out or switch accounts, run `agy logout` the same way and log
in again. The OAuth token in `antigravity_home` is a credential: protect the
volume like a secret.

## Configuration

The app reads `/app/appsettings.Production.json`, mounted read-only from
`./appsettings.Production.json`. Standard .NET environment variables override
the file (`ConnectionStrings__DefaultConnection`, `Frontend__ApiUrl`,
`Bootstrap__EnableTurnstile`, etc.).

### Runtime frontend config

No deployment-specific frontend values are baked into the Docker build:

- `GET /config.js` (anonymous, `Cache-Control: no-store`) is generated from
  `Frontend:ApiUrl` and `Frontend:DefaultLanguage` in the backend config and
  emits `window.__HIREME_CONFIG__`.
- `GET /Auth/GetPublicSettings` (anonymous) exposes `turnstileSiteKey` from
  `Turnstile:SiteKey`; the login page reads it from there.

For the combined image, leave `Frontend:ApiUrl` empty so the app calls the API
on its own origin. If you point it at a different origin, also configure
`AllowedOrigins` on the backend. `Frontend:DefaultLanguage` accepts `en`, `de`
or `pl`; leave it empty to use the browser language. `VITE_API_URL`,
`VITE_DEFAULT_LANGUAGE` and `VITE_TURNSTILE_SITE_KEY` remain only as local-dev
fallbacks in the frontend repository.

### Config reference

| Key                                                                           | Notes                                                                                     |
| ----------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| `ConnectionStrings:DefaultConnection`, `ConnectionStrings:HangfireConnection` | External DBs; overridden by Compose env in the bundled stack.                             |
| `PasswordSalt`                                                                | Set a long random value.                                                                  |
| `DefaultAdminUserPassword`                                                    | Password for the first-run `admin` account.                                               |
| `Frontend:ApiUrl`                                                             | Empty = same origin.                                                                      |
| `Frontend:DefaultLanguage`                                                    | `en`, `de`, `pl` or empty for browser detection.                                          |
| `Turnstile:SiteKey`, `Turnstile:SecretKey`                                    | Needed only when Turnstile is enabled. The site key is public and served to the frontend. |
| `Bootstrap:EnableTurnstile`                                                   | Default for a fresh DB only. Example sets `false`.                                        |
| `Bootstrap:EnableInviteOnly`                                                  | Default for a fresh DB only. Example sets `true`.                                         |
| `Bootstrap:InviteOnlyCode`                                                    | Default for a fresh DB only; empty generates a random code.                               |
| `EnableHttpsRedirection`                                                      | `false` by default; enable only when Kestrel itself terminates HTTPS.                     |
| `EnableSwagger`                                                               | Example sets `false`. Swagger is public when enabled.                                     |
| `Email:*`, `Ai:*`                                                             | SMTP/IMAP and AI provider keys; external services.                                        |

### Bootstrap and Turnstile defaults

`Bootstrap:EnableTurnstile`, `Bootstrap:EnableInviteOnly` and
`Bootstrap:InviteOnlyCode` are used only when the corresponding rows do not
exist in the database. After first start the database is the source of truth,
and runtime flags are managed from the **App Configuration** UI; changing the
config file later does not overwrite existing rows.

The example config sets `Bootstrap:EnableTurnstile` to `false`, so a fresh
self-hosted instance can log in and be configured without Cloudflare. With
Turnstile enabled, supply both keys and register the deployment hostname with
Cloudflare. Invite-only registration is kept on by default in the example; set
`Bootstrap:EnableInviteOnly` to `false` for open registration, or read the
generated invite code from **App Configuration** after logging in as Op.

`/healthz` is anonymous and reports `200` when PostgreSQL is reachable and
`503` otherwise. It is also used by the image's `HEALTHCHECK`.

The image includes Chromium and the Playwright node runtime. Antigravity's local
`agy` CLI is not baked into the default image; the optional
[Antigravity account-login overlay](#antigravity-account-login-agy-cli) installs
it and supports Google-account login. HTTP OpenAI-compatible providers and
OpenCode Go work without extra setup.

## Triggering a release

The workflow in [`.github/workflows/release.yml`](.github/workflows/release.yml)
runs:

- on pushes to `master` (including the first commit), and
- manually from **Actions → Release → Run workflow**.

Manual runs accept:

- `backend_ref` — HireMe-Backend branch, tag or commit (default `master`)
- `frontend_ref` — HireMe-Frontend branch, tag or commit (default `master`)
- `overwrite_existing` — rebuild and replace the image and assets if a release
  with the same version already exists (default off)

The workflow resolves the version in a `prepare` job. If a release with that
version already exists, it exits successfully without building unless
`overwrite_existing` is enabled. Otherwise:

1. `docker` builds and pushes the multi-arch image to GHCR, tagged with the
   combined version and `latest`.
2. `smoke` pulls that image, starts the bundled-Postgres Compose stack and runs
   [`scripts/smoke-image.sh`](scripts/smoke-image.sh) against it: health, runtime
   config, Turnstile site key, SPA fallback, 404s, auth gates, admin login,
   bootstrap DB defaults and Op endpoints. It also builds the
   `Dockerfile.antigravity` overlay and checks that `agy` runs and prints the
   Google-account login prompt (the OAuth exchange itself is interactive).
3. `release` builds the combined archive and publishes/updates the GitHub
   Release with the archives, checksums and version-pinned deployment assets.

Version bumps happen in the component repositories, so after changing the
backend `AssemblyVersion` or frontend `package.json` version, run the workflow
manually (or push a commit to this repository's `master` branch).

The workflow requests `contents: write` for `GITHUB_TOKEN` (release/tag
creation) and `packages: write` in the Docker job (GHCR push). If the repository
or organization restricts workflow token permissions, adjust **Settings →
Actions → General → Workflow permissions**.

The GHCR package must be public for unauthenticated `docker compose pull`.
GHCR packages are private when first published, and package visibility can only
be changed in the GitHub UI: open the
[package settings](https://github.com/orgs/HireMeOrganisation/packages/container/hireme/settings),
click **Change visibility** under **Danger Zone** and choose **Public**. This is
a one-time step per package, not per release. Until it is done (or for a
private package), authenticate with a token that has `read:packages` using
`docker login ghcr.io` before pulling.

## Release assets

Each release is tagged with the combined version and has these assets:

- `HireMe-<version>.tar.gz` — combined archive
- `HireMe-<version>.zip` — combined archive
- `SHA256SUMS` — checksums of the two archives
- `compose.yaml` — bundled-Postgres stack, image pinned to `<version>`
- `compose.external-db.yaml` — external-Postgres stack, image pinned to `<version>`
- `Caddyfile` — config for the optional `tls` profile
- `appsettings.Production.example.json` — example config
- `env.example` — example `.env` for Compose
- `compose.antigravity.yaml` — optional override for the Antigravity `agy`
  account-login overlay
- `Dockerfile.antigravity` — overlay image that installs `agy` for
  Google-account login (base image tag pinned to `<version>`)

Both archives contain:

```text
HireMe-<version>/
├── README.md
├── VERSION
├── manifest.json
├── LICENSE
├── backend/           # `dotnet publish -c Release` output + Playwright Node (linux-x64, linux-arm64)
├── frontend/          # Vite production build (`dist/`)
└── licenses/          # component licensing policies and third-party notices
```

The `backend/` directory includes the Playwright Node runtime for both
`linux-x64` and `linux-arm64`, so the archive can serve either Linux
architecture when invoked with `dotnet HireMe.dll`.

The source templates for the deployment assets live in
[`deploy/`](deploy/). `compose.yaml` in the repository uses
`${HIREME_VERSION:-latest}`; the copies attached to releases have the release
version substituted in place. [`docker/Dockerfile.antigravity`](docker/Dockerfile.antigravity)
tracks the base image's `:latest` tag in the repository; the release copy has
the release version substituted in place.

## Building locally

Requirements: .NET 10 SDK, Node.js 22+, npm, `zip`, `tar` and a SHA-256 utility
(`sha256sum` or `shasum`). Building the Docker image also needs Docker with
Buildx.

```bash
git clone https://github.com/HireMeOrganisation/HireMe-Backend .build/backend
git clone https://github.com/HireMeOrganisation/HireMe-Frontend .build/frontend

# Release archives + rendered deploy assets in dist/ (no GitHub publishing):
PUBLISH=0 ./scripts/release.sh

# Combined Docker image:
docker build -f docker/Dockerfile -t hireme:dev .

# Optional Antigravity account-login overlay (installs agy; base :latest):
docker build -f docker/Dockerfile.antigravity -t hireme:antigravity .
```

To publish a release locally, set `PUBLISH=1` and provide `GH_TOKEN` (or
`GITHUB_TOKEN`); GitHub Actions does this automatically. The Docker push is a
separate workflow job using `docker/build-push-action`; local builds do not
push.

[`scripts/release.sh`](scripts/release.sh) accepts these optional environment
variables: `BACKEND_SRC`, `FRONTEND_SRC`, `BACKEND_REF`, `FRONTEND_REF`,
`BACKEND_COMMIT`, `FRONTEND_COMMIT`, `DEPLOY_SRC`, `DOCKER_SRC`, `DIST_DIR`,
`PUBLISH`, `OVERWRITE`, `REPO`, `TARGET` and `VERSION_ONLY`.

The container smoke test can also be run locally against an existing server:

```bash
SMOKE_BASE_URL=http://127.0.0.1:8080 ./scripts/smoke-image.sh
```

## License

HireMe! is licensed under the **GNU Affero General Public License v3.0 only**
(`AGPL-3.0-only`); see [LICENSE](LICENSE). The backend and frontend are under
the same license, and their third-party notices and licensing policies are
included in each release package under `licenses/`.
