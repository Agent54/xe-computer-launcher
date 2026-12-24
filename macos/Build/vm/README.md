# Launcher VM image

`make bundle` derives this image from SmolVM's verified generic Docker Compose
artifact. `SMOLVM_COMPOSE_ARTIFACT` selects that base for local builds; it is
never a launcher-specific prebuilt image. The recipe lives here because the
relay and daemon policy belong to the launcher, while SmolVM owns the generic
Docker/BuildKit image and VM machinery.
Assembly requires virtualization on the Apple Silicon build Mac; unchanged
inputs reuse the cached image without booting a build VM.

`../mac/build-launcher-image.sh` orchestrates assembly on the build Mac.
`install-launcher-files.sh` runs once inside the temporary assembly VM.
`launcher.smolfile` declares the resulting machine's startup configuration.
The startup scripts and daemon configuration live in `../../Runtime/vm/`.
`make guest-relay` stages the Linux ARM64 `compose-relay` binary and
`start-relay.sh` with their checksums.
The assembly VM mounts these inputs separately at `/opt/image-recipe`,
`/opt/image-runtime`, and `/opt/image-relay`. Those build mounts are not part
of the installed machine.

The build installs the guest relay under `/opt/xe/guest-relay` and the fixed
Docker daemon configuration under `/etc/docker`. It replaces DinD's
recursive PID cleanup with cleanup of `/run/docker.pid`. Docker's upstream
networking setup stays intact; its bundled Tini becomes the init for both
services. No host PATH shim or `/etc/docker`
mount is needed, and arbitrary host `daemon.json` overrides are not supported.

The image entrypoint starts Docker and the relay concurrently. If either exits,
it stops the other and fails the workload, allowing the launcher's existing VM
recovery to observe the failure. Signals stop both processes. Relay output goes
to the workload console and the existing host log collector. BuildKit still
starts only for a build request.

The host boundary remains:

- Docker API: guest `/var/run/docker.sock`, exposed to the host Docker socket.
- The guest listens on `/run/xe/compose-relay.sock`. SmolVM exposes it on macOS
  at `~/.xe/run/smol/sockets/compose-relay.sock`. The host Compose gateway selects
  a container address and opens a CONNECT tunnel through the relay.
- Project files: the configured host stacks directory, mounted at `/stacks`.
- Host workerd, UI assets, TLS certificates, Compose server, and maintenance
  controls remain on the Mac.

Image assembly uses only local inputs. Its cache key includes the verified base
metadata, relay checksums and recipe, so unchanged inputs reuse the packed
image. Changes to the host derivation script also invalidate the build cache,
but leave the guest input identity unchanged. The VM's labels record the guest
input identity; a changed recipe, base or
relay cannot silently reuse an old persistent VM. Build state remains under
`.build/launcher-vm`; only a temporary short
socket-path symlink uses `/tmp`. The build does not boot Docker or import
BuildKit into the image. On a VM-format mismatch the launcher asks the user to
archive or replace the old VM; it does not modify or migrate its contents.
