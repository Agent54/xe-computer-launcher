# Host gateway and guest relay

## Architecture

Workerd is the macOS front door for Compose UI, browser automation (CDP), Xe
Connect, maintenance, and public HTTP/HTTPS listeners. Application routing and
autostart live in `compose serve`, and container connections inside SmolVM cross
a stateless Go `CONNECT` relay (`compose-relay`).

- The **management gateway** (`127.0.0.1:8094`) is separate from the
  **application gateway** (ports 80/443 or 5196/5194) so a forged `Host` header
  on the management socket cannot enter app routing.
- **Compose UI** is embedded inside the `docker-compose` binary (`/webui/`).
  Workerd proxies `compose-ui.localhost` UI requests to `compose.sock` under
  `/webui/` and gates Docker-dependent `/v1.24/` API routes while the VM is
  unavailable.
- **Application traffic** (`*.localhost`, `*.app.localhost`) is forwarded by
  Workerd to `compose serve`'s dedicated gateway socket
  (`compose-gateway.sock`), which resolves routes, wakes stopped containers on
  demand (without creating uncreated services), serves starting/error pages,
  and reverse-proxies HTTP and WebSockets.
- **Guest relay (`compose-relay`)** runs inside the VM image on
  `/run/xe/compose-relay.sock` (exposed to macOS by SmolVM). It answers
  `GET /health` and tunnels `CONNECT <ip>:<port>` bytes straight to
  container IPs without talking to Docker.

The host Workerd uses text configuration so the launcher can supply local
certificates and backend sockets without compiling at runtime.

## Port routes

Compose UI and apps share the selected public HTTP/HTTPS ports. Port 8094 is
private management and must not be used for application URLs.

A port needs no host binding to be routed: the first entry of `ports`, or of
`expose` when there are none, is enough. Copies of a project can therefore run
side by side without competing for a host port. Numeric selectors still mean
published host ports.

For a service named `app`, these hostnames select its TCP ports:

| Hostname | Selection |
| --- | --- |
| `app.localhost` | First TCP entry in Compose YAML order, `ports` before `expose` |
| `app.8080.localhost` | Published port 8080, not the container's target port |
| `app.web.localhost` | Port named `web` using Compose's [long port syntax](https://docs.docker.com/reference/compose-file/services/#ports) |
| `app--p8080.app.localhost` | Published port 8080 through the shared HTTPS listener |
| `app--nweb.app.localhost` | Named port `web` through the shared HTTPS listener |

Use `app_<project>` when projects share a service name. Include the selected
listener port when it is not 80 or 443. Port names must be hostname labels;
numeric selectors always mean published port numbers.

Default and named routes remain stable with Docker-assigned host ports; numeric
routes can change after recreation. Opening an app starts its existing stopped
container on demand without starting dependencies or other replicas. Uncreated
services require `up`, `watch`, or **Start** in the Web UI. The CLI `start`
command only starts existing containers.

### TLS ownership

Workerd terminates HTTPS for `compose-ui.localhost` and `.app.localhost`
aliases using the launcher's local CA. Private keys belong in per-user launcher
state, outside the signed bundle. Native container HTTPS passthrough is not
supported; containers speak HTTP behind the gateway.

## Xe Connect admin UI

The Compose UI host (and the private management listener) proxies `/_xe/` to
the xe-connect preview agent at `~/.xe/run/xe-connect/agent.sock`, the same way
`/v1.24/` reaches Compose over its Unix socket. The agent has no TCP listener.
Requests arrive with `Host: localhost`; only `Authorization`, `Content-Type` and
`Accept` are forwarded, cookies and forwarded headers are dropped, and
cross-site requests are refused. The agent's own bearer token, which the
launcher puts in the URL fragment of `/_xe/ui/#token=…`, authorizes every API
call. While the agent is stopped the route answers 503. Application hosts never
reach the agent, and this preview never routes app traffic to or from peers.

## Browser automation

CDP is available at the Compose UI's HTTPS origin under `/devtools-api/`,
independently of the VM. `/json/list` supplies page targets and
`/json/version` the browser WebSocket URL. Discover the selected origin through
Compose rather than assuming the Vite development proxy or a fixed port.

The launcher owns Helium's debug pipe; Workerd owns the HTTP/WebSocket API and
per-client browser sessions. Both share the private
`~/.xe/run/sockets/cdp.sock`. Native CDP clients currently have full browser
access: IWA/controlled-frame rewriting, agent permissions and audit logging
are not implemented.

The `Xe` CDP domain reserves future launcher APIs. Its handlers are stubs,
not permission grants or browser filesystem handles. Future implementations
must derive the requesting tab, origin and partition from the validated
session before enforcing permissions.

DevTools is packaged locally to avoid a runtime dependency on Chromium's
hosted frontend. See [vendoring and theme maintenance](../devtools/README.md).

## Build

From this directory, with Deno 2 and Python 3:

```sh
deno install --frozen
deno task build
```

For host development, set `COMPOSE_SOCKET`, `COMPOSE_GATEWAY_SOCKET`, and
`DOCKER_SOCKET`, then run `deno task dev`.

## Verification

`deno task test:unit` needs no VM or Docker daemon. The integration suite uses
a real host Workerd process and a Compose binary (`curl` and `openssl` are also
required):

```sh
deno task test:integration node_modules/workerd/bin/workerd /path/to/docker-compose
deno task test:integration --packaged node_modules/workerd/bin/workerd dist/host-worker /path/to/docker-compose
```

## Script execution locations

`Build/mac/` contains host-worker packaging scripts for the build Mac.
Tests remain under `tests/`.
