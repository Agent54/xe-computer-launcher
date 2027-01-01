# Xe Computer

<p align="center">
  <img src="macos/Artwork/xe-computer-icon-preview.png" width="180" alt="Xe Computer icon">
</p>

Xe Computer is a local development environment for web apps on Apple Silicon
Macs running macOS Tahoe. This repository contains Xe Launcher, the menu bar
app that manages the browser, Xe Computer IWA, and container environment.

This is experimental software. Use disposable projects and browser accounts.

## Install

Download the [latest release](https://github.com/Agent54/xe-computer-launcher/releases/latest)
and open the DMG to install Xe Launcher.

## Architecture

The browser and container environment have independent lifecycles:

- **macOS launcher:** owns installation, permissions, updates and supervision.
- **Helium and the Xe Computer IWA:** provide the application UI and browser
  runtime, independently of the container VM.
- **Host Compose server and Workerd:** keep the UI, management API and local
  routing available while the VM restarts or is unavailable.
- **SmolVM:** runs Docker and `compose-relay`. The host Compose gateway uses the
  relay's Unix socket to connect to container IPs inside the VM.

See [gateway architecture and development](workerd/README.md) for routing,
TLS and browser automation boundaries.

Docker builds use the bundled native ARM64 Buildx client and a dedicated
BuildKit container inside SmolVM. `macos/ContainerTools.lock` pins Docker,
Buildx and the expected ARM64 BuildKit image. Docker and the BuildKit archive
are built into the SmolVM artifact by that repository's
`examples/docker-compose/prepare-runtime.sh`; the launcher bundles only the
host Buildx client and configuration. The Buildx entrypoint prepares the guest
builder only for `build` or `bake`. VM startup, plugin discovery and maintenance
do not start it, and its restart policy is `no`. The launcher selects `xe`
explicitly and rejects missing or mismatched Buildx. Compose rejects classic
builds. About lists all three component versions.

Docker uses the containerd image store. This bundled Docker starts and manages
containerd itself, storing its image contents and snapshots at
`/storage/docker/containerd/daemon` on the VM's persistent disk. No separate
containerd service or additional startup mounts are needed.

A VM created from a different runtime image is not started or migrated. The
launcher stops it and asks whether to archive it, which moves the whole
`smol` folder to `archive/<datetime>/smol`, replace it by deleting that folder,
or leave it unchanged. The new VM starts empty. Docker volumes are not backed
up yet. Docker images, containers, networks, build cache, `/storage/workspaces`
and other changes inside the VM do not carry over. The Compose folder,
settings and browser profiles stay on the Mac.

## Storage and trust boundaries

The selected Compose folder is shared with the VM at `/stacks`. Compose file
discovery and builds run on the Mac; host bind mounts are translated into that
shared tree. Project paths and bind sources must remain inside it, including
symlink targets. **Compose files are still trusted host input:** env files,
includes and build contexts can read outside the shared folder. These path
checks are not a sandbox for untrusted projects.

Agent harnesses use a separate VM-local workspaces directory at
`/storage/workspaces` on the VM's persistent ext4 disk (outside `/stacks`),
allowed through Compose via `--guest-allow-path /storage/workspaces` and
bind-mounted into containers at `/workspace`.

Launcher state, browser profiles and VM disks live under
`~/Library/Application Support/dev.xe.computer`, separately from projects.
Changing the Compose folder does not migrate existing projects. VM disks can
grow but cannot shrink. Uninstall archives launcher data under that directory's
`archive/` folder; external Compose projects are preserved.

The tray has separate Xe Computer and Chrome Engine menus above the Environment
selector. Environments choose the released IWA or a development URL and share
browser data when they use the same engine. Helium uses `profiles/default`;
other engine variants use their own profile folders. Hold Option for New
Environment, Override URL, browser variants and the existing advanced controls.
If Xe Launcher finds older environment-specific browser profiles at startup,
**Not Now** leaves them in place. **Archive Old Profiles** moves the listed
folders to `archive/<timestamp>/profiles/` and saves their original browser
paths and matching app shims in `archive/<timestamp>/README.txt`. The shims
stay in place and still point to the old paths. Archiving does not merge
browser data into shared profiles. There is no automatic restore.

Hold Option when opening the tray menu for **Restart Xe** and **Uninstall…**.
Both require verified shutdown of every component. Uninstall retains earlier
archives and moves the approved launcher bundle to Trash. A shared lifecycle
lock excludes other launcher copies during runtime and uninstall. Restart keeps
the every-launch experimental-software prompt; choose **Continue** to start
components again.

Container startup is owned by the host coordinator rather than Docker's
boot-time restart mechanism. An explicit startup list and requests for an app
can start services without bringing up unrelated replicas or dependencies.

The launcher automatically prunes unused images and build cache, including
more recent cache under critical disk pressure. Unused tagged images are not
durable storage. Containers and volumes are preserved. Docker's size-budget
build-cache GC is disabled so launcher maintenance owns the age-based pruning
policy for both Docker and the dedicated BuildKit builder.

Errors add one **Issues Detected** entry to the tray. Selecting it clears the
notice and opens **System Logs** filtered to warnings and errors from all sources.
The launcher also opens dedicated dialogs automatically when VM memory or disk
space runs low or the VM runs out of memory. These dialogs offer resource
increases when the host has enough capacity.

## Local networking

Compose UI and apps share HTTP/HTTPS listeners: either 80/443 or 5196/5194.
The UI is at `compose-ui.localhost`; service and port-selector hostnames are
documented in [port routes](workerd/README.md#port-routes). Port 8094 is private
management, not an alternative application listener.

Ports 80/443 require administrator approval for a small `launchd` socket
helper; Workerd itself remains unprivileged. HTTPS for the UI and HTTP app
aliases requires trusting a per-installation local CA for the current user.
That trust affects other browsers in the same account.

For custom listener ports, edit `app_http_port` and `app_https_port` in
`~/Library/Application Support/dev.xe.computer/settings.json` and restart the
launcher. Use either the 80/443 pair or two ports above 1023.

### Xe Connect preview

Hold Option in the menu and choose **Xe Connect…** to start the bundled
[xe-connect](https://github.com/Agent54/xe-connect) agent and pair computers:
generate a ticket on one computer and paste it under **Join Remote** on the
other. This early preview shares no apps. The agent only listens on Unix sockets
in `~/.xe/run/xe-connect/`, and each paired computer answers any service
request (such as `hello.app.localhost`) with only its device name and the
requested service name. Use **Test a Paired Computer** to send one.
**Open Admin UI…** opens xe-connect's diagnostics at
`compose-ui.localhost/_xe/ui/`. The agent stops when the launcher quits.

## Building from source

Follow the [development setup](https://github.com/Agent54/xe-darc/blob/main/INSTALL.md).
You also need Deno 2, Python 3, and an authenticated GitHub CLI with read access
to `Agent54/smol-compose` and `Agent54/compose-server`.

```sh
make -C macos BUILD_CONFIG=debug bundle
```

`make` and `make bundle` prepare components once, build and run the runtime tests,
then package the tested launcher using the same `BUILD_CONFIG` (release by
default). Use `make -C macos BUILD_CONFIG=debug test` for host tests only.

This ordering does not itself clean previous local outputs. CI uses a clean
checkout. The self-hosted Mac still supplies its toolchains and retained macOS
permissions; optional VM tests can be skipped when their prerequisites are
unavailable.

Component builds normally use checksum-pinned releases. To work across repos,
pass these overrides to `make`:

| Override | Local source |
| --- | --- |
| `COMPOSE_SERVER_SOURCE_DIR` | Compose checkout (builds `docker-compose` with embedded web UI plus Linux ARM64 `compose-relay`); requires Go and Deno |
| `XE_CONNECT_SOURCE_DIR` | xe-connect checkout; requires Rust and Deno |
| `SMOLVM_COMPOSE_ARTIFACT` | Verified `.smolmachine` from SmolVM's `EXPORT_PACK=1 examples/docker-compose/verify.sh`; its `.builder.lock` must be alongside it |

The embedded-builder component releases must be published and their pins updated
before release-only launcher builds can resume. Local builds use the explicit
Compose source and SmolVM artifact overrides above. Packaging rejects the old
Compose builder policy and old VM assets rather than silently using them.

See [worker development](workerd/README.md), [DevTools vendoring](devtools/README.md)
and [macOS integration testing](macos/Tests/Integration/README.md).

## Updates

Launcher releases use Sparkle; maintainers should follow the
[updater and release guide](macos/UPDATES.md).

The browser and IWA have independent release versions, pinned in
`macos/Sources/macos/Resources/sources.json`. IWA updates must preserve their
real, monotonically increasing manifest versions: Chromium owns the profile
registry, so updates replace the verified bundle while the browser is stopped
rather than patching that registry.
