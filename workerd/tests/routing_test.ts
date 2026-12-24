// Unit tests only: Compose, Compose gateway, and upstream sockets are mocked.
import assert from 'node:assert/strict';
import gateway from '../gateway.js';
import appGatewayWorker from '../app-gateway.js';
import management from '../management.js';
import { surfaceRuntimeFailure } from '../runtime-status.js';

const appGateway = {
  fetch: (request: Request, env: object, ctx = { waitUntil(_promise: Promise<unknown>) {} }) =>
    appGatewayWorker.fetch(request, env, ctx),
};

Deno.test('app hostnames forward to COMPOSE_GATEWAY with sanitized forwarding headers', async () => {
  const url = 'https://t3-code_harness-t3-code.app.localhost/deep?x=1';
  let mode = 'ready';
  const seen: Request[] = [];
  const env = {
    RUNTIME_STATUS: {
      fetch: (input: string) => Promise.resolve(Response.json(input.endsWith('app-ports.json')
        ? { http: 80, https: 443, publicHttpReady: true }
        : { phase: 'healthy', message: 'Ready' })),
    },
    COMPOSE_GATEWAY: {
      fetch: (request: Request) => {
        seen.push(request);
        if (mode === 'gateway-failed') throw new Error('Compose gateway unavailable');
        if (mode === 'starting') {
          return Promise.resolve(new Response('starting', {
            status: 503,
            headers: { 'X-Compose-Gateway': 'starting', 'Retry-After': '2' },
          }));
        }
        return Promise.resolve(new Response('app response', { status: mode === 'app-failed' ? 500 : 200 }));
      },
    },
  };
  const request = (address = url) => appGateway.fetch(new Request(address, {
    headers: {
      Accept: 'text/html',
      Forwarded: 'for=evil',
      'X-Forwarded-For': '1.2.3.4',
      'X-Forwarded-Host': 'evil.test',
      'X-Forwarded-Proto': 'http',
    },
  }), env);

  assert.equal(await (await request()).text(), 'app response');
  assert.equal(seen[0].url, 'http://t3-code_harness-t3-code.app.localhost/deep?x=1');
  assert.equal(seen[0].headers.get('forwarded'), null);
  assert.equal(seen[0].headers.get('x-forwarded-for'), null);
  assert.equal(seen[0].headers.get('x-forwarded-host'), 't3-code_harness-t3-code.app.localhost');
  assert.equal(seen[0].headers.get('x-forwarded-proto'), 'https');

  const unrecognized = await request('http://unrecognized.test/');
  assert.equal(unrecognized.status, 403);
  assert.match(unrecognized.headers.get('content-type')!, /text\/html/);
  assert.match(await unrecognized.text(), /Xe Launcher/);

  for (mode of ['gateway-failed', 'app-failed', 'starting']) {
    const response = await request();
    if (mode === 'app-failed') {
      assert.equal(response.status, 500);
      assert.equal(await response.text(), 'app response');
      assert.equal(response.headers.get('x-xe-error-source'), null);
    } else if (mode === 'starting') {
      assert.equal(response.status, 503);
      assert.equal(response.headers.get('x-compose-gateway'), 'starting');
      assert.equal(await response.text(), 'starting');
    } else {
      assert.equal(response.status, 503);
      assert.match(await response.text(), /Compose gateway unavailable/);
    }
  }
});

Deno.test('app hostnames allow underscores in named port labels matching Compose', async () => {
  const seen: string[] = [];
  const env = {
    RUNTIME_STATUS: {
      fetch: (input: string) => Promise.resolve(Response.json(input.endsWith('app-ports.json')
        ? { http: 80, https: 443, publicHttpReady: true }
        : { phase: 'healthy', message: 'Ready' })),
    },
    COMPOSE_GATEWAY: {
      fetch: (request: Request) => {
        seen.push(new URL(request.url).hostname);
        return Promise.resolve(new Response('ok'));
      },
    },
  };
  for (const host of ['web.http_api.localhost', 'web_demo.my_port.localhost', 'web--nhttp_api.app.localhost']) {
    const response = await appGateway.fetch(new Request(`http://${host}/`), env);
    assert.equal(response.status, 200, host);
  }
  assert.deepEqual(seen, ['web.http_api.localhost', 'web_demo.my_port.localhost', 'web--nhttp_api.app.localhost']);

  for (const host of ['api.moby.localhost', '_bad.localhost', 'web._bad.localhost', 'a.b.c.localhost']) {
    const response = await appGateway.fetch(new Request(`http://${host}/`), env);
    assert.equal(response.status, 403, host);
  }
});

Deno.test('management UI does not require a launcher session token', async () => {
  let ports = { http: 5196, https: 5194, publicHttpReady: true };
  const env = {
    MANAGEMENT: { fetch: () => Promise.resolve(new Response('compose-ui')) },
    RUNTIME_STATUS: { fetch: () => Promise.resolve(Response.json(ports)) },
  };
  const response = await gateway.fetch(new Request('http://127.0.0.1:8094/'), env);
  assert.equal(response.status, 200);
  assert.equal(await response.text(), 'compose-ui');
  assert.equal(response.headers.get('set-cookie'), null);
  const navigation = () => gateway.fetch(new Request('http://127.0.0.1:8094/', {
    headers: { 'Sec-Fetch-Mode': 'navigate' },
  }), env);
  const fallback = await navigation();
  assert.equal(fallback.status, 307);
  assert.equal(fallback.headers.get('location'), 'http://compose-ui.localhost:5196/');
  assert.equal(fallback.headers.get('cache-control'), 'no-store');
  ports = { http: 80, https: 443, publicHttpReady: true };
  assert.equal((await navigation()).headers.get('location'), 'http://compose-ui.localhost/');
  ports = { http: 80, https: 443, publicHttpReady: false };
  const unavailable = await navigation();
  assert.equal(unavailable.status, 503);
  assert.match(await unavailable.text(), /selected HTTP port 80/);
  const missingStatus = { ...env, RUNTIME_STATUS: { fetch: () => Promise.resolve(new Response(null, { status: 404 })) } };
  const missingNavigation = await gateway.fetch(new Request('http://127.0.0.1:8094/', {
    headers: { 'Sec-Fetch-Mode': 'navigate' },
  }), missingStatus);
  assert.equal(missingNavigation.status, 503);
  assert.equal((await appGateway.fetch(new Request('http://compose-ui.localhost:5196/'), missingStatus)).status, 503);
  assert.equal((await appGateway.fetch(new Request('http://evil.test:5196/'), missingStatus)).status, 403);
  assert.equal((await gateway.fetch(new Request('http://web.localhost:8094/'), env)).status, 403);
});

Deno.test('management proxies embedded Compose UI under /webui and rewrites redirects', async () => {
  const seen: Request[] = [];
  const env = {
    COMPOSE: {
      fetch: (request: Request) => {
        seen.push(request);
        const path = new URL(request.url).pathname;
        if (path === '/webui/shell') {
          return Promise.resolve(new Response(null, { status: 301, headers: { Location: '/webui/shell/' } }));
        }
        return Promise.resolve(new Response(`served:${path}`, {
          headers: { 'Content-Type': 'text/html; charset=utf-8', 'Set-Cookie': 'leak=1' },
        }));
      },
    },
  };

  const root = await management.fetch(new Request('http://compose-ui.localhost/', {
    headers: { Cookie: 'secret=1', Authorization: 'Bearer nope' },
  }), env);
  assert.equal(root.status, 200);
  assert.equal(await root.text(), 'served:/webui/');
  assert.equal(root.headers.get('set-cookie'), null);
  assert.equal(new URL(seen[0].url).pathname, '/webui/');
  assert.equal(seen[0].headers.get('cookie'), null);
  assert.equal(seen[0].headers.get('authorization'), null);

  const asset = await management.fetch(new Request('http://compose-ui.localhost/_app/immutable/app.js'), env);
  assert.equal(asset.status, 200);
  assert.equal(await asset.text(), 'served:/webui/_app/immutable/app.js');

  const redirect = await management.fetch(new Request('http://compose-ui.localhost/shell'), env);
  assert.equal(redirect.status, 301);
  assert.equal(redirect.headers.get('location'), '/shell/');

  assert.equal((await management.fetch(new Request('http://compose-ui.localhost/.env'), env)).status, 404);
  assert.equal((await management.fetch(new Request('http://compose-ui.localhost/', { method: 'POST' }), env)).status, 405);
});

Deno.test('Compose UI uses the shared HTTP and HTTPS application host', async () => {
  const env = {
    MANAGEMENT: { fetch: () => Promise.resolve(new Response('compose-ui')) },
    RUNTIME_STATUS: { fetch: () => Promise.resolve(Response.json({ http: 5196, https: 5194, publicHttpReady: true })) },
  };
  for (const protocol of ['http', 'https']) {
    const url = `${protocol}://compose-ui.localhost:${protocol === 'http' ? 5196 : 5194}/`;
    const response = await appGateway.fetch(new Request(url), env);
    assert.equal(response.status, 200);
    assert.equal(await response.text(), 'compose-ui');
    assert.equal(response.headers.get('x-frame-options'), 'DENY');
    assert.equal((await appGateway.fetch(new Request(url, {
      headers: { Origin: 'https://evil.test' },
    }), env)).status, 403);
  }
});

Deno.test('signed Xe Computer origin can use only the allow-listed Compose API routes', async () => {
  const origin = 'isolated-app://cjmvvyipbvzrcsssdqwerai5ohqiwkuyf6jf4jonrwdzucmc3d2aaaic';
  const env = { MANAGEMENT: { fetch: () => Promise.resolve(Response.json([])) } };

  for (const path of ['/v1.24/ls?all=true', '/v1.24/config/demo?format=json', '/v1.24/ps/demo?all=true']) {
    const response = await gateway.fetch(new Request(`http://127.0.0.1:8094${path}`, {
      headers: { Origin: origin, 'Sec-Fetch-Site': 'cross-site' },
    }), env);
    assert.equal(response.status, 200, path);
    assert.equal(response.headers.get('access-control-allow-origin'), origin);
  }

  const readPreflight = await gateway.fetch(new Request('http://127.0.0.1:8094/v1.24/ls', {
    method: 'OPTIONS',
    headers: {
      Origin: origin,
      'Sec-Fetch-Site': 'cross-site',
      'Access-Control-Request-Method': 'GET',
      'Access-Control-Request-Private-Network': 'true',
    },
  }), env);
  assert.equal(readPreflight.status, 204);
  assert.equal(readPreflight.headers.get('access-control-allow-methods'), 'GET');
  assert.equal(readPreflight.headers.get('access-control-allow-private-network'), 'true');

  for (const path of ['/v1.24/system', '/v1.24/repos/checkout']) {
    const denied = await gateway.fetch(new Request(`http://127.0.0.1:8094${path}`, {
      method: path.includes('checkout') ? 'POST' : 'GET',
      headers: { Origin: origin, 'Sec-Fetch-Site': 'cross-site' },
    }), env);
    assert.equal(denied.status, 403, path);
  }
});

Deno.test('signed Xe Computer origin uses Compose API on the HTTPS UI domain', async () => {
  const origin = 'isolated-app://cjmvvyipbvzrcsssdqwerai5ohqiwkuyf6jf4jonrwdzucmc3d2aaaic';
  const url = 'https://compose-ui.localhost:5194';
  const env = {
    RUNTIME_STATUS: {
      fetch: (input: string) => Promise.resolve(Response.json(input.endsWith('status.json')
        ? { phase: 'healthy', message: 'Container runtime ready' }
        : { http: 5196, https: 5194, publicHttpReady: true })),
    },
    COMPOSE: { fetch: () => Promise.resolve(Response.json([])) },
    MANAGEMENT: { fetch: (request: Request) => management.fetch(request, env) },
  };
  const headers = { Origin: origin, 'Sec-Fetch-Site': 'cross-site' };
  const ports = await appGateway.fetch(new Request(`${url}/v1.24/app-ports`, { headers }), env);
  assert.equal(ports.status, 200);
  assert.equal(ports.headers.get('access-control-allow-origin'), origin);
  assert.deepEqual(await ports.json(), { http: 5196, https: 5194, publicHttpReady: true });
  for (const path of ['/v1.24/ls?all=true', '/v1.24/config/demo?format=json', '/v1.24/ps/demo?all=true']) {
    const response = await appGateway.fetch(new Request(`${url}${path}`, { headers }), env);
    assert.equal(response.status, 200, path);
    assert.equal(response.headers.get('access-control-allow-origin'), origin);
  }
  assert.equal((await appGateway.fetch(new Request(`${url}/v1.24/system`, { headers }), env)).status, 403);
  assert.equal((await appGateway.fetch(new Request(`${url}/v1.24/ls`, {
    headers: { Origin: 'https://evil.test', 'Sec-Fetch-Site': 'cross-site' },
  }), env)).status, 403);
  assert.equal((await appGateway.fetch(new Request('http://compose-ui.localhost:5196/v1.24/ls', { headers }), env)).status, 403);
});

Deno.test('runtime failures are enriched only while the supervisor reports an outage', async () => {
  let phase = 'healthy';
  const env = {
    RUNTIME_STATUS: {
      fetch: () => Promise.resolve(Response.json({
        phase,
        message: phase === 'healthy' ? 'Container runtime ready' : 'Container VM ran out of memory; restarting…',
        reason: phase === 'healthy' ? null : 'oom',
        lastIncident: { id: 'past-oom', reason: 'oom', message: 'VM ran out of memory', occurredAt: '2026-10-22T00:00:00Z' },
      })),
    },
  };
  const applicationFailure = Response.json({ error: 'build_failed' }, { status: 500 });
  const healthyFailure = await surfaceRuntimeFailure(applicationFailure, env);
  assert.equal((await healthyFailure.json()).error, 'build_failed');
  const navigation = new Request('https://service.app.localhost/', { headers: { Accept: 'text/html' } });
  const upstreamFailure = new Response('application error', { status: 503 });
  assert.equal(await surfaceRuntimeFailure(upstreamFailure, env, navigation), upstreamFailure);
  phase = 'restarting';
  const runtimeFailure = await surfaceRuntimeFailure(Response.json({ error: 'backend EOF' }, { status: 500 }), env);
  assert.equal(runtimeFailure.status, 503);
  const payload = await runtimeFailure.json();
  assert.equal(payload.error, 'container_runtime_oom');
  assert.equal(payload.runtime.lastIncident.id, 'past-oom');
  const browserFailure = await surfaceRuntimeFailure(new Response('backend EOF', { status: 500 }), env, navigation);
  assert.match(browserFailure.headers.get('content-type')!, /text\/html/);
  assert.match(await browserFailure.text(), /Container VM ran out of memory; restarting…/);
});

Deno.test('Compose management answers during boot without contacting a stalled Docker backend', async () => {
  let runtime: { phase: string; message: string; reason?: string | null } = { phase: 'starting', message: 'Starting container runtime…' };
  let forwarded = 0;
  const env = {
    RUNTIME_STATUS: { fetch: () => Promise.resolve(Response.json(runtime)) },
    COMPOSE: {
      fetch: (request: Request) => {
        if (new URL(request.url).pathname.startsWith('/webui')) {
          return Promise.resolve(new Response('compose-ui'));
        }
        forwarded++;
        return new Promise<Response>(() => {});
      },
    },
  };
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    await Promise.race([
      (async () => {
        for (const phase of ['starting', 'restarting', 'degraded', 'failed', 'stopped']) {
          runtime = { ...runtime, phase };
          for (const path of ['ls', 'system', 'ps/demo', 'start/demo/container']) {
            const response = await management.fetch(new Request(`http://compose-ui.localhost/v1.24/${path}`), env);
            assert.equal(response.status, 503);
            assert.equal(response.headers.get('retry-after'), '2');
            assert.equal((await response.json()).runtime.phase, phase);
          }
        }
      })(),
      new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(new Error('API waited for Docker during startup')), 1000);
      }),
    ]);
  } finally { clearTimeout(timer); }
  assert.equal(forwarded, 0);
  assert.equal(await (await management.fetch(new Request('http://compose-ui.localhost/'), env)).text(), 'compose-ui');
  assert.equal((await (await management.fetch(new Request('http://compose-ui.localhost/v1.24/runtime-status'), env)).json()).phase, 'stopped');

  const available = { ...env, COMPOSE: { fetch: () => { forwarded++; return Promise.resolve(Response.json({ ok: true })); } } };
  for (const path of ['', '_ping', 'builds', 'builds/stream', 'builds/1/stream', 'watch/demo']) {
    assert.equal((await management.fetch(new Request(`http://compose-ui.localhost/v1.24/${path}`), available)).status, 200, path);
  }
  runtime = { phase: 'degraded', message: 'Docker is not responding; waiting…', reason: 'docker_unavailable' };
  for (const path of ['builds', 'builds/stream', 'builds/2/stream', 'watch/demo']) {
    assert.equal((await management.fetch(new Request(`http://compose-ui.localhost/v1.24/${path}`), available)).status, 200, path);
  }
  assert.equal((await management.fetch(new Request('http://compose-ui.localhost/v1.24/ls'), available)).status, 503);
  runtime = { phase: 'degraded', message: 'Application routing is unavailable; Docker is responding.', reason: 'relay_unavailable' };
  assert.equal((await management.fetch(new Request('http://compose-ui.localhost/v1.24/ls'), available)).status, 200);
  runtime = { phase: 'healthy', message: 'Container runtime ready' };
  assert.equal((await management.fetch(new Request('http://compose-ui.localhost/v1.24/ls'), available)).status, 200);
  assert.equal(forwarded, 12);
});

Deno.test('browser app requests show the runtime loader until the VM recovers', async () => {
  let runtime = { phase: 'starting', message: 'Starting container runtime…', reason: null as string | null };
  let gatewayCalls = 0;
  const env = {
    RUNTIME_STATUS: {
      fetch: (input: string) => Promise.resolve(Response.json(input.endsWith('app-ports.json')
        ? { http: 80, https: 443, publicHttpReady: true }
        : runtime)),
    },
    COMPOSE_GATEWAY: {
      fetch: () => {
        gatewayCalls++;
        return Promise.resolve(new Response('application response', { status: 200 }));
      },
    },
  };
  const booting = await appGateway.fetch(new Request('https://web--p8080.app.localhost/', { headers: { Accept: 'text/html' } }), env);
  assert.equal(booting.status, 503);
  assert.match(await booting.text(), /Starting container runtime/);
  assert.equal(gatewayCalls, 0);

  runtime = { phase: 'healthy', message: 'Container runtime ready', reason: null };
  const ready = await appGateway.fetch(new Request('https://web--p8080.app.localhost/', { headers: { Accept: 'text/html' } }), env);
  assert.equal(ready.status, 200);
  assert.equal(await ready.text(), 'application response');
  assert.equal(gatewayCalls, 1);
});

Deno.test('Xe Connect admin UI and control API reach the agent socket through the Compose UI host', async () => {
  const seen: Request[] = [];
  let available = true;
  const env = {
    MANAGEMENT: { fetch: (request: Request) => management.fetch(request, env) },
    RUNTIME_STATUS: { fetch: () => Promise.resolve(Response.json({ http: 5196, https: 5194, publicHttpReady: true })) },
    XE_CONNECT: {
      fetch: async (request: Request) => {
        if (!available) throw new Error('connect ENOENT agent.sock');
        seen.push(request);
        const body = request.method === 'POST' ? await request.text() : '';
        return new Response(JSON.stringify({ path: new URL(request.url).pathname, body }), {
          headers: { 'Content-Type': 'application/json', 'Set-Cookie': 'leak=1' },
        });
      },
    },
  };

  const ui = await appGateway.fetch(new Request('http://compose-ui.localhost:5196/_xe/ui/?x=1', {
    headers: { Cookie: 'compose=1', 'X-Forwarded-Host': 'evil.test' },
  }), env);
  assert.equal(ui.status, 200);
  assert.equal(ui.headers.get('set-cookie'), null);
  assert.equal(ui.headers.get('cache-control'), 'no-store');
  assert.match(ui.headers.get('content-security-policy')!, /frame-ancestors 'none'/);
  assert.equal((await ui.json()).path, '/_xe/ui/');
  assert.equal(seen[0].url, 'http://localhost/_xe/ui/?x=1');
  assert.equal(seen[0].headers.get('cookie'), null);
  assert.equal(seen[0].headers.get('x-forwarded-host'), null);

  const pair = await appGateway.fetch(new Request('https://compose-ui.localhost:5194/_xe/pair', {
    method: 'POST', body: '"xe1:ticket"',
    headers: {
      Authorization: 'Bearer agent-token', 'Content-Type': 'application/json',
      Origin: 'https://compose-ui.localhost:5194',
    },
  }), env);
  assert.equal(pair.status, 200);
  assert.deepEqual(await pair.json(), { path: '/_xe/pair', body: '"xe1:ticket"' });
  assert.equal(seen[1].headers.get('authorization'), 'Bearer agent-token');
  assert.equal(seen[1].headers.get('origin'), null);

  const direct = await gateway.fetch(new Request('http://127.0.0.1:8094/_xe/diagnostics'), env);
  assert.equal(direct.status, 200);
  assert.equal(seen.length, 3);

  for (const headers of [{ Origin: 'https://evil.test' }, { 'Sec-Fetch-Site': 'cross-site' }] as Record<string, string>[]) {
    const forbidden = await management.fetch(new Request('http://compose-ui.localhost/_xe/pair', {
      method: 'POST', body: '"xe1:ticket"', headers,
    }), env);
    assert.equal(forbidden.status, 403);
  }
  assert.equal(seen.length, 3);

  available = false;
  const stopped = await management.fetch(new Request('http://compose-ui.localhost/_xe/ui/'), env);
  assert.equal(stopped.status, 503);
  assert.match(await stopped.text(), /Xe Connect is not running/);
  const missing = await management.fetch(new Request('http://compose-ui.localhost/_xe/ui/'), { ...env, XE_CONNECT: undefined });
  assert.equal(missing.status, 404);
});
