#!/usr/bin/env bash
#
# Build the combined HireMe release package and publish it as a GitHub Release.
#
# Package version: <backend version>-<frontend version>
#   - backend version:  AssemblyVersion from HireMe-Backend/HireMe.csproj (W.X.Y.Z)
#   - frontend version: version from HireMe-Frontend/package.json (A.B.C)
#
# Optional environment overrides:
#   BACKEND_SRC, FRONTEND_SRC   source checkouts (default: .build/backend, .build/frontend)
#   BACKEND_REF, FRONTEND_REF   ref labels recorded in the manifest (default: master)
#   BACKEND_COMMIT, FRONTEND_COMMIT  commit overrides (default: HEAD of the checkout)
#   DEPLOY_SRC                  deployment template directory (default: deploy)
#   DOCKER_SRC                  Dockerfile directory (default: docker)
#   DIST_DIR                    output directory (default: dist)
#   PUBLISH                     1 to create/update the GitHub Release, 0 to only build (default: 1)
#   OVERWRITE                   "true" to replace assets of an existing release (default: false)
#   REPO                        release repository (default: $GITHUB_REPOSITORY or HireMeOrganisation/HireMe)
#   TARGET                      commit-ish for a new release tag (default: $GITHUB_SHA)
#   VERSION_ONLY                1 to print version fields and exit without building/publishing
#   GH_TOKEN or GITHUB_TOKEN    required when PUBLISH=1

set -euo pipefail

export DOTNET_CLI_TELEMETRY_OPTOUT="${DOTNET_CLI_TELEMETRY_OPTOUT:-1}"
export DOTNET_NOLOGO="${DOTNET_NOLOGO:-1}"
export DOTNET_SKIP_FIRST_TIME_EXPERIENCE="${DOTNET_SKIP_FIRST_TIME_EXPERIENCE:-1}"

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

note() {
  printf '==> %s\n' "$*"
}

abspath() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s/%s\n' "$PWD" "$1" ;;
  esac
}

BACKEND_SRC="$(abspath "${BACKEND_SRC:-.build/backend}")"
FRONTEND_SRC="$(abspath "${FRONTEND_SRC:-.build/frontend}")"
DIST_DIR="$(abspath "${DIST_DIR:-dist}")"
BACKEND_REF="${BACKEND_REF:-master}"
FRONTEND_REF="${FRONTEND_REF:-master}"
PUBLISH="${PUBLISH:-1}"
OVERWRITE="${OVERWRITE:-false}"
VERSION_ONLY="${VERSION_ONLY:-0}"
REPO="${REPO:-${GITHUB_REPOSITORY:-HireMeOrganisation/HireMe}}"
TARGET="${TARGET:-${GITHUB_SHA:-}}"
DEPLOY_SRC="$(abspath "${DEPLOY_SRC:-deploy}")"
DOCKER_SRC="$(abspath "${DOCKER_SRC:-docker}")"

[ -f "$BACKEND_SRC/HireMe.csproj" ] || die "backend checkout not found at $BACKEND_SRC"
[ -f "$FRONTEND_SRC/package.json" ] || die "frontend checkout not found at $FRONTEND_SRC"

for tool in dotnet node npm tar zip; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  die "required tool not found: sha256sum or shasum"
fi

# Read the two component versions from their single sources of truth.
backend_version="$(
  dotnet msbuild "$BACKEND_SRC/HireMe.csproj" -getProperty:AssemblyVersion -nologo |
    tr -d '\r' | awk 'NF { value = $0 } END { print value }'
)" || die "failed to read AssemblyVersion from backend HireMe.csproj"

frontend_version="$(
  node -e '
    const fs = require("node:fs");
    const pkg = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    process.stdout.write(String(pkg.version ?? ""));
  ' "$FRONTEND_SRC/package.json" | tr -d '\r\n'
)" || die "failed to read version from frontend package.json"

[[ "$backend_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  die "backend AssemblyVersion must be W.X.Y.Z, got: '${backend_version}'"
[[ "$frontend_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  die "frontend package.json version must be A.B.C, got: '${frontend_version}'"

version="${backend_version}-${frontend_version}"

if [ "$VERSION_ONLY" = "1" ]; then
  printf 'version=%s\nbackend_version=%s\nfrontend_version=%s\n' \
    "$version" "$backend_version" "$frontend_version"
  exit 0
fi

[ -d "$DEPLOY_SRC" ] || die "deployment templates not found at $DEPLOY_SRC"
[ -f "$DOCKER_SRC/Dockerfile.antigravity" ] ||
  die "Antigravity overlay Dockerfile not found at $DOCKER_SRC/Dockerfile.antigravity"
note "Package version: $version (backend $backend_version, frontend $frontend_version)"

existing_release=false
if [ "$PUBLISH" = "1" ]; then
  command -v gh >/dev/null 2>&1 || die "GitHub CLI (gh) is required when PUBLISH=1"
  [ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ] ||
    die "GH_TOKEN or GITHUB_TOKEN is required when PUBLISH=1"

  if gh release view "$version" --repo "$REPO" >/dev/null 2>&1; then
    if [ "$OVERWRITE" != "true" ]; then
      note "Release $version already exists in $REPO; skipping build."
      if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
        {
          printf '### Release `%s` already exists\n\n' "$version"
          printf 'Skipped building. Run the workflow manually with `overwrite_existing` enabled to rebuild and replace its assets.\n'
        } >>"$GITHUB_STEP_SUMMARY"
      fi
      exit 0
    fi
    existing_release=true
    note "Release $version already exists; overwrite requested, assets will be replaced."
  fi
fi

lookup_commit() {
  local directory="$1" override="${2:-}"
  if [ -n "$override" ]; then
    printf '%s\n' "$override"
    return 0
  fi
  git -C "$directory" rev-parse HEAD 2>/dev/null || true
}

backend_commit="$(lookup_commit "$BACKEND_SRC" "${BACKEND_COMMIT:-}")"
frontend_commit="$(lookup_commit "$FRONTEND_SRC" "${FRONTEND_COMMIT:-}")"

if [ "$PUBLISH" = "1" ]; then
  [[ "$backend_commit" =~ ^[0-9a-f]{40}$ ]] ||
    die "could not determine backend commit in $BACKEND_SRC"
  [[ "$frontend_commit" =~ ^[0-9a-f]{40}$ ]] ||
    die "could not determine frontend commit in $FRONTEND_SRC"
fi

backend_commit="${backend_commit:-unknown}"
frontend_commit="${frontend_commit:-unknown}"

if [ "$PUBLISH" = "1" ] && [ "$existing_release" = "false" ] && [ -z "$TARGET" ]; then
  TARGET="$(git rev-parse HEAD 2>/dev/null || true)"
  [ -n "$TARGET" ] || die "TARGET or GITHUB_SHA is required to create a release"
fi

stage_name="HireMe-${version}"
stage="$DIST_DIR/$stage_name"
rm -rf "$DIST_DIR"
mkdir -p "$stage/backend" "$stage/frontend" "$stage/licenses"

note "Building backend $backend_version from $BACKEND_REF ($backend_commit)"
dotnet publish "$BACKEND_SRC/HireMe.csproj" -c Release -o "$stage/backend" --nologo
[ -f "$stage/backend/HireMe.dll" ] || die "backend publish did not produce HireMe.dll"

# dotnet publish copies only the Playwright Node runtime for the build host.
# The backend is otherwise architecture-neutral and the image supports both
# linux/amd64 and linux/arm64, so include both Linux Node runtimes in the
# release archive as well.
playwright_version="$(
  node -e '
    const fs = require("node:fs");
    const deps = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    const entry = Object.keys(deps.libraries || {}).find((name) => name.startsWith("Microsoft.Playwright/"));
    process.stdout.write(entry ? entry.split("/")[1] : "");
  ' "$stage/backend/HireMe.deps.json"
)"
[ -n "$playwright_version" ] || die "could not determine Microsoft.Playwright version from HireMe.deps.json"
nuget_root="${NUGET_PACKAGES:-$HOME/.nuget/packages}"
playwright_node_root="$nuget_root/microsoft.playwright/$playwright_version/.playwright/node"
for platform in linux-x64 linux-arm64; do
  [ -f "$playwright_node_root/$platform/node" ] ||
    die "Playwright $platform Node runtime not found at $playwright_node_root/$platform/node"
  mkdir -p "$stage/backend/.playwright/node/$platform"
  cp -R "$playwright_node_root/$platform/." "$stage/backend/.playwright/node/$platform/"
  chmod +x "$stage/backend/.playwright/node/$platform/node"
  note "Including Playwright Node runtime for $platform ($playwright_version)"
done

note "Building frontend $frontend_version from $FRONTEND_REF ($frontend_commit)"
(
  cd "$FRONTEND_SRC"
  npm install --no-audit --no-fund
  npm run build
)
[ -f "$FRONTEND_SRC/dist/index.html" ] || die "frontend build did not produce dist/index.html"
cp -R "$FRONTEND_SRC/dist/." "$stage/frontend/"

printf '%s\n' "$version" >"$stage/VERSION"

cp "$BACKEND_SRC/LICENSE" "$stage/LICENSE"
for component in backend frontend; do
  if [ "$component" = "backend" ]; then
    component_src="$BACKEND_SRC"
  else
    component_src="$FRONTEND_SRC"
  fi
  if [ -f "$component_src/THIRD-PARTY-NOTICES.md" ]; then
    cp "$component_src/THIRD-PARTY-NOTICES.md" "$stage/licenses/THIRD-PARTY-NOTICES.$component.md"
  fi
  if [ -f "$component_src/LICENSING.md" ]; then
    cp "$component_src/LICENSING.md" "$stage/licenses/LICENSING.$component.md"
  fi
done

MANIFEST_PATH="$stage/manifest.json" \
  VERSION="$version" \
  BACKEND_VERSION="$backend_version" \
  FRONTEND_VERSION="$frontend_version" \
  BACKEND_REF="$BACKEND_REF" \
  FRONTEND_REF="$FRONTEND_REF" \
  BACKEND_COMMIT="$backend_commit" \
  FRONTEND_COMMIT="$frontend_commit" \
  node <<'NODE'
const fs = require("node:fs");
const env = process.env;
const manifest = {
  name: "HireMe",
  version: env.VERSION,
  backend: {
    repository: "https://github.com/HireMeOrganisation/HireMe-Backend",
    version: env.BACKEND_VERSION,
    ref: env.BACKEND_REF,
    commit: env.BACKEND_COMMIT,
  },
  frontend: {
    repository: "https://github.com/HireMeOrganisation/HireMe-Frontend",
    version: env.FRONTEND_VERSION,
    ref: env.FRONTEND_REF,
    commit: env.FRONTEND_COMMIT,
  },
  builtAt: new Date().toISOString(),
};
fs.writeFileSync(env.MANIFEST_PATH, JSON.stringify(manifest, null, 2) + "\n");
NODE

PACKAGE_README="$stage/README.md" \
  VERSION="$version" \
  BACKEND_VERSION="$backend_version" \
  FRONTEND_VERSION="$frontend_version" \
  BACKEND_COMMIT="$backend_commit" \
  FRONTEND_COMMIT="$frontend_commit" \
  node <<'NODE'
const fs = require("node:fs");
const env = process.env;
const lines = [
  `# HireMe ${env.VERSION}`,
  "",
  "Combined release of the HireMe backend and frontend.",
  "",
  `- **Backend:** \`${env.BACKEND_VERSION}\` — \`HireMe-Backend\` @ \`${env.BACKEND_COMMIT}\``,
  `- **Frontend:** \`${env.FRONTEND_VERSION}\` — \`HireMe-Frontend\` @ \`${env.FRONTEND_COMMIT}\``,
  "",
  "## Contents",
  "",
  "- `backend/` — published .NET 10 web API with Playwright Node runtimes for `linux-x64` and `linux-arm64`. Run it with `dotnet HireMe.dll` (or `./HireMe` on a matching Linux architecture).",
  "- `frontend/` — static production build; runtime frontend configuration comes from the backend's `/config.js` (`apiUrl`, `defaultLanguage`) and `/Auth/GetPublicSettings` (`turnstileSiteKey`), not build-time env values.",
  "- `manifest.json` — machine-readable versions and source commits.",
  "- `VERSION` — combined package version.",
  "- `LICENSE` and `licenses/` — AGPL-3.0-only license, licensing policies and third-party notices.",
  "",
  "## Requirements",
  "",
  "- .NET 10 runtime, PostgreSQL and production settings/environment variables for the backend; see the backend README.",
  "- Playwright Chromium for PDF rendering and JavaScript-rendered job pages when running the raw package; the published Docker image already includes Chromium.",
  "- A static web server for `frontend/`. For Docker deployments, `backend/` serves the SPA same-origin; use the published image and compose files instead.",
  "",
  "Docker image: `ghcr.io/hiremeorganisation/hireme:<version>` — see the release assets `compose.yaml`, `compose.external-db.yaml`, `appsettings.Production.example.json` and `env.example`.",
  "Optional Antigravity account-login overlay: release assets `Dockerfile.antigravity` (base tag pinned to this release) and `compose.antigravity.yaml`; see https://github.com/HireMeOrganisation/HireMe#antigravity-account-login-agy-cli.",
  "",
  "Setup guides:",
  "- https://github.com/HireMeOrganisation/HireMe-Backend#getting-started",
  "- https://github.com/HireMeOrganisation/HireMe-Frontend#getting-started",
  "",
];
fs.writeFileSync(env.PACKAGE_README, lines.join("\n"));
NODE

if [[ "$backend_commit" =~ ^[0-9a-f]{40}$ ]]; then
  backend_source="[\`${BACKEND_REF}\` @ \`${backend_commit:0:7}\`](https://github.com/HireMeOrganisation/HireMe-Backend/commit/${backend_commit})"
else
  backend_source="\`${BACKEND_REF}\` @ \`${backend_commit}\`"
fi
if [[ "$frontend_commit" =~ ^[0-9a-f]{40}$ ]]; then
  frontend_source="[\`${FRONTEND_REF}\` @ \`${frontend_commit:0:7}\`](https://github.com/HireMeOrganisation/HireMe-Frontend/commit/${frontend_commit})"
else
  frontend_source="\`${FRONTEND_REF}\` @ \`${frontend_commit}\`"
fi

RELEASE_NOTES="$DIST_DIR/release-notes.md" \
  VERSION="$version" \
  BACKEND_VERSION="$backend_version" \
  FRONTEND_VERSION="$frontend_version" \
  BACKEND_SOURCE="$backend_source" \
  FRONTEND_SOURCE="$frontend_source" \
  node <<'NODE'
const fs = require("node:fs");
const env = process.env;
const lines = [
  `# HireMe ${env.VERSION}`,
  "",
  "Combined release of the HireMe backend and frontend.",
  "",
  `- **Backend:** ${env.BACKEND_VERSION} — ${env.BACKEND_SOURCE}`,
  `- **Frontend:** ${env.FRONTEND_VERSION} — ${env.FRONTEND_SOURCE}`,
  "",
  "## Docker image",
  "",
  `- \`ghcr.io/hiremeorganisation/hireme:${env.VERSION}\` — \`linux/amd64\`, \`linux/arm64\``,
  "",
  "## Assets",
  "",
  `- \`HireMe-${env.VERSION}.tar.gz\``,
  `- \`HireMe-${env.VERSION}.zip\``,
  "- `SHA256SUMS`",
  "- `compose.yaml` — bundled-Postgres Compose stack, image tag pinned to this release",
  "- `compose.external-db.yaml` — external-Postgres Compose stack, image tag pinned to this release",
  "- `Caddyfile` — optional `tls` profile reverse proxy",
  "- `appsettings.Production.example.json` — example config file",
  "- `env.example` — example `.env` for Compose",
  "- `compose.antigravity.yaml` — optional override for the Antigravity `agy` account-login overlay",
  "- `Dockerfile.antigravity` — derived image that installs `agy` for Google-account login (base tag pinned to this release)",
  "",
  "The package contains `backend/` (.NET 10 publish output), `frontend/` (static Vite build), `manifest.json`, `VERSION`, `README.md`, `LICENSE` and `licenses/` (licensing policies and third-party notices).",
  "",
  "Quick start: place the attached files in one directory, copy `env.example` to `.env` and set the database password, copy `appsettings.Production.example.json` to `appsettings.Production.json` and fill in secrets, then run `docker compose up -d`. For built-in HTTPS set `HIREME_DOMAIN` and run `docker compose --profile tls up -d`.",
  "",
  "Optional Antigravity account login: `docker build -f Dockerfile.antigravity -t hireme:antigravity .`, add `-f compose.antigravity.yaml` to the Compose commands, then run `agy login --no-browser` inside the app container. Full steps: https://github.com/HireMeOrganisation/HireMe#antigravity-account-login-agy-cli",
  "",
];
fs.writeFileSync(env.RELEASE_NOTES, lines.join("\n"));
NODE

# Render version-pinned deployment assets for the GitHub Release.
note "Rendering deployment assets"
deploy_out="$DIST_DIR/deploy"
mkdir -p "$deploy_out"
for deploy_file in Caddyfile appsettings.Production.example.json env.example compose.antigravity.yaml; do
  cp "$DEPLOY_SRC/$deploy_file" "$deploy_out/$deploy_file"
done
for deploy_file in compose.yaml compose.external-db.yaml; do
  HIREME_VERSION="$version" node -e '
    const fs = require("node:fs");
    const input = fs.readFileSync(process.argv[1], "utf8");
    const output = input.replaceAll("${HIREME_VERSION:-latest}", process.env.HIREME_VERSION);
    fs.writeFileSync(process.argv[2], output);
  ' "$DEPLOY_SRC/$deploy_file" "$deploy_out/$deploy_file"
  if grep -q "HIREME_VERSION" "$deploy_out/$deploy_file"; then
    die "deploy template rendering failed for $deploy_file"
  fi
done
HIREME_VERSION="$version" node -e '
  const fs = require("node:fs");
  const input = fs.readFileSync(process.argv[1], "utf8");
  const output = input.replaceAll(
    "ghcr.io/hiremeorganisation/hireme:latest",
    "ghcr.io/hiremeorganisation/hireme:" + process.env.HIREME_VERSION);
  fs.writeFileSync(process.argv[2], output);
' "$DOCKER_SRC/Dockerfile.antigravity" "$deploy_out/Dockerfile.antigravity"
if grep -q "hireme:latest" "$deploy_out/Dockerfile.antigravity"; then
  die "overlay Dockerfile rendering failed for Dockerfile.antigravity"
fi

note "Creating archives"
(
  cd "$DIST_DIR"
  tar -czf "HireMe-${version}.tar.gz" "$stage_name"
  zip -qr "HireMe-${version}.zip" "$stage_name"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "HireMe-${version}.tar.gz" "HireMe-${version}.zip" >SHA256SUMS
  else
    shasum -a 256 "HireMe-${version}.tar.gz" "HireMe-${version}.zip" >SHA256SUMS
  fi
)

if [ "$PUBLISH" = "1" ]; then
  release_url="https://github.com/${REPO}/releases/tag/${version}"
  assets=(
    "$DIST_DIR/HireMe-${version}.tar.gz"
    "$DIST_DIR/HireMe-${version}.zip"
    "$DIST_DIR/SHA256SUMS"
    "$deploy_out/compose.yaml"
    "$deploy_out/compose.external-db.yaml"
    "$deploy_out/Caddyfile"
    "$deploy_out/appsettings.Production.example.json"
    "$deploy_out/env.example"
    "$deploy_out/compose.antigravity.yaml"
    "$deploy_out/Dockerfile.antigravity"
  )

  if [ "$existing_release" = "true" ]; then
    note "Updating existing release $version"
    gh release upload "$version" --repo "$REPO" --clobber "${assets[@]}"
    gh release edit "$version" --repo "$REPO" \
      --title "HireMe $version" \
      --notes-file "$DIST_DIR/release-notes.md" \
      --latest
  else
    note "Creating release $version"
    gh release create "$version" --repo "$REPO" \
      --target "$TARGET" \
      --title "HireMe $version" \
      --notes-file "$DIST_DIR/release-notes.md" \
      --latest \
      "${assets[@]}"
  fi

  note "Published $release_url"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      printf '### Published `%s`\n\n' "$version"
      printf -- '- Release: %s\n' "$release_url"
      printf -- '- Backend: `%s` (`%s`)\n' "$backend_version" "${backend_commit:0:7}"
      printf -- '- Frontend: `%s` (`%s`)\n' "$frontend_version" "${frontend_commit:0:7}"
      printf -- '- Docker image: `ghcr.io/hiremeorganisation/hireme:%s`\n' "$version"
    } >>"$GITHUB_STEP_SUMMARY"
  fi
else
  note "PUBLISH=0: skipped GitHub Release publishing."
  note "Package ready: $DIST_DIR/HireMe-${version}.tar.gz"
  note "Package ready: $DIST_DIR/HireMe-${version}.zip"
  note "Deploy assets ready: $deploy_out/"
fi
