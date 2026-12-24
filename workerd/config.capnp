using Workerd = import "/workerd/workerd.capnp";

const config :Workerd.Config = (
  services = [
    (name = "management-gateway", worker = (
      compatibilityDate = "2026-04-05",
      modules = [
        (name = "gateway.js", esModule = embed "gateway.js"),
        (name = "runtime-status.js", esModule = embed "runtime-status.js"),
        (name = "startup-response.js", esModule = embed "startup-response.js"),
        (name = "app-ports.js", esModule = embed "app-ports.js"),
        (name = "darc-api.js", esModule = embed "darc-api.js"),
      ],
      globalOutbound = "deny",
      bindings = [
        (name = "MANAGEMENT", service = "management"),
        (name = "RUNTIME_STATUS", service = "status"),
      ],
    )),
    (name = "app-gateway", worker = (
      compatibilityDate = "2026-04-05",
      compatibilityFlags = ["experimental"],
      modules = [
        (name = "app-gateway.js", esModule = embed "app-gateway.js"),
        (name = "cdp.js", esModule = embed "cdp.js"),
        (name = "cdp-launcher-api.js", esModule = embed "cdp-launcher-api.js"),
        (name = "cdp-payload.js", esModule = embed "cdp-payload.js"),
        (name = "cdp-frontend.js", esModule = embed "cdp-frontend.js"),
        (name = "startup-response.js", esModule = embed "startup-response.js"),
        (name = "runtime-status.js", esModule = embed "runtime-status.js"),
        (name = "app-ports.js", esModule = embed "app-ports.js"),
        (name = "darc-api.js", esModule = embed "darc-api.js"),
      ],
      globalOutbound = "deny",
      bindings = [
        (name = "MANAGEMENT", service = "management"),
        (name = "COMPOSE_GATEWAY", service = "compose-gateway"),
        (name = "RUNTIME_STATUS", service = "status"),
        (name = "CDP", service = "cdp"),
        (name = "DEVTOOLS_FRONTEND", service = "devtools-frontend"),
      ],
    )),
    (name = "management", worker = (
      compatibilityDate = "2026-04-05",
      modules = [
        (name = "management.js", esModule = embed "management.js"),
        (name = "disk-usage.js", esModule = embed "disk-usage.js"),
        (name = "startup-response.js", esModule = embed "startup-response.js"),
        (name = "runtime-status.js", esModule = embed "runtime-status.js"),
        (name = "app-ports.js", esModule = embed "app-ports.js"),
      ],
      globalOutbound = "deny",
      bindings = [
        (name = "DOCKER", service = "docker"),
        (name = "MAINTENANCE", service = "maintenance"),
        (name = "COMPOSE", service = "compose"),
        (name = "RUNTIME_STATUS", service = "status"),
        (name = "XE_CONNECT", service = "xe-connect"),
      ],
    )),
    (name = "status", disk = (writable = false)),
    (name = "compose", external = (http = ())),
    (name = "compose-gateway", external = (http = ())),
    (name = "docker", external = (http = ())),
    (name = "maintenance", external = (http = ())),
    # Local control API and admin UI of the xe-connect preview (Unix socket only).
    (name = "xe-connect", external = (http = ())),
    (name = "cdp", external = (tcp = ())),
    (name = "devtools-frontend", disk = (writable = false)),
    (name = "deny", network = (allow = [])),
  ],
  sockets = [
    (name = "management", address = "127.0.0.1:8094", http = (), service = "management-gateway"),
    (name = "ingest", address = "127.0.0.1:5196", http = (), service = "app-gateway"),
    # Public HTTPS listener for the UI and local HTTP application aliases.
    (name = "tls", address = "127.0.0.1:5194", https = (
      options = (),
      tlsOptions = (keypair = (
        privateKey = embed "ui.key",
        certificateChain = embed "ui.crt",
      )),
    ), service = "app-gateway"),
  ],
);
