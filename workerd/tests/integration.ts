// Run against real workerd and Compose binary, using disposable backends.
// Arguments: workerd [worker-directory] compose-binary.
// Or: --packaged workerd host-source-directory compose-binary.
import assert from 'node:assert/strict';
import { Buffer } from 'node:buffer';
import { request as httpRequest, type IncomingMessage } from 'node:http';
import { createConnection } from 'node:net';
import { connect as connectTLS } from 'node:tls';
import { once } from 'node:events';
import { resolve, dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const packaged = Deno.args[0] === '--packaged';
const args = packaged ? Deno.args.slice(1) : Deno.args;
assert(packaged ? args.length === 3 : args.length === 2 || args.length === 3,
  'Pass workerd [worker-directory] compose-binary, or --packaged workerd host-source-directory compose-binary');
const [binary, workerDir, composeBinary] = (args.length === 3 ? args :
  [args[0], dirname(dirname(fileURLToPath(import.meta.url))), args[1]]).map(p => resolve(p));
const devtoolsAssets = packaged ? join(workerDir, 'devtools') : join(workerDir, 'dist/host-worker/devtools');
const macosDir = resolve(dirname(fileURLToPath(import.meta.url)), '../../macos');
assert(await Deno.stat(join(macosDir, 'Package.swift')).then(() => true, () => false),
  `Verified macos package directory not found at ${macosDir}`);
// macOS Unix socket paths are limited to 103 UTF-8 bytes; use a dedicated
// temp parent with explicit prefix, suffix, and sentinel checks before cleanup.
const tempParent = '/tmp/xe-test-tmp';
await Deno.mkdir(tempParent, { recursive: true });
const root = await Deno.makeTempDir({ dir: tempParent, prefix: 'xe-test-w-', suffix: '.xe-test-tmp' });
await Deno.writeTextFile(join(root, '.xe-test-temp-dir'), 'workerd-integration\n');
const composePath = join(root, 'compose.sock');
const composeGatewayPath = join(root, 'compose-gateway.sock');
const dockerPath = join(root, 'docker.sock');
const cdpPath = join(root, 'cdp.sock');
const statusPath = join(root, 'status');
const sleep = (ms: number) => new Promise(r => setTimeout(r, ms));
const processes: Deno.ChildProcess[] = [];
const outputs: Promise<Deno.CommandOutput>[] = [];
const servers = new Set<Deno.HttpServer<Deno.UnixAddr>>();
let releaseSSE: (() => void) | undefined;
const seen: { path: string; method: string; headers: IncomingMessage['headers']; body: string }[] = [];
const xeComputerOrigin = 'isolated-app://cjmvvyipbvzrcsssdqwerai5ohqiwkuyf6jf4jonrwdzucmc3d2aaaic';
const browserCommands: Record<string, any>[] = [];
const cdpClients = new Set<Deno.UnixConn>();
let cdpListener: Deno.UnixListener | undefined;

async function mockBrowser(connection: Deno.UnixConn) {
  cdpClients.add(connection);
  const sessionId = crypto.randomUUID();
  let buffered = '';
  const decoder = new TextDecoder();
  const buffer = new Uint8Array(65536);
  try {
    while (true) {
      const count = await connection.read(buffer);
      if (count === null) return;
      buffered += decoder.decode(buffer.subarray(0, count), { stream: true });
      let delimiter;
      while ((delimiter = buffered.indexOf('\0')) !== -1) {
        const message = JSON.parse(buffered.slice(0, delimiter));
        buffered = buffered.slice(delimiter + 1);
        browserCommands.push(message);
        let result;
        switch (message.method) {
          case 'Target.attachToBrowserTarget': result = { sessionId }; break;
          case 'Browser.getVersion': result = { product: 'Helium/153', protocolVersion: '1.3', revision: '@abcdef' }; break;
          case 'Target.getTargets': result = { targetInfos: [{ targetId: 'controlled-frame', type: 'webview',
            title: 'Controlled frame', url: 'https://example.test', parentId: 'iwa' }] }; break;
          case 'Target.attachToTarget': result = { sessionId: `${sessionId}-page` }; break;
          case 'Runtime.evaluate': result = { result: { type: 'number', value: 2 } }; break;
          default: result = {};
        }
        const reply = new TextEncoder().encode(`${JSON.stringify({ id: message.id, result,
          ...(message.sessionId ? { sessionId: message.sessionId } : {}),
        })}\0`);
        let sent = 0;
        while (sent < reply.length) sent += await connection.write(reply.subarray(sent));
      }
    }
  } catch (error) {
    if (!(error instanceof Deno.errors.BadResource || error instanceof Deno.errors.BrokenPipe ||
          error instanceof Deno.errors.ConnectionReset)) throw error;
  } finally { cdpClients.delete(connection); try { connection.close(); } catch { /* closed */ } }
}

function startProcess(command: string, args: string[], env?: Record<string, string>) {
  const process = new Deno.Command(command, { args, env, stdout: 'piped', stderr: 'piped' }).spawn();
  processes.push(process);
  outputs.push(process.output());
  return process;
}
async function stopProcess(process: Deno.ChildProcess) {
  try { process.kill('SIGTERM'); } catch { /* already exited */ }
  const timer = setTimeout(() => { try { process.kill('SIGKILL'); } catch { /* exited */ } }, 5000);
  await process.status;
  clearTimeout(timer);
}
function freePort() {
  const listener = Deno.listen({ hostname: '127.0.0.1', port: 0 });
  const port = (listener.addr as Deno.NetAddr).port;
  listener.close();
  return port;
}
const managementPort = freePort();
let routingPort = freePort();
while (routingPort === managementPort) routingPort = freePort();
let tlsPort = freePort();
while (tlsPort === managementPort || tlsPort === routingPort) tlsPort = freePort();

interface Options { method?: string; body?: string; headers?: Record<string, string>; host?: string; app?: boolean; timeoutMs?: number }
function response(path = '/', options: Options = {}): Promise<IncomingMessage> {
  return new Promise((resolve, reject) => {
    let host = options.host || '127.0.0.1:8094';
    if (options.app && !host.includes(':')) host += `:${routingPort}`;
    const req = httpRequest({ hostname: '127.0.0.1', port: options.app ? routingPort : managementPort,
      path, method: options.method || 'GET', agent: false,
      headers: { Host: host, ...options.headers },
    }, resolve);
    req.on('error', reject);
    req.setTimeout(options.timeoutMs ?? 3000, () => req.destroy(new Error(`Request timed out: ${path}`)));
    req.end(options.body);
  });
}
async function request(path = '/', options: Options = {}) {
  try {
    const res = await response(path, options);
    const chunks: Uint8Array[] = [];
    for await (const chunk of res) chunks.push(chunk);
    return { status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) };
  } catch (cause) {
    throw new Error(`Request failed: ${options.method || 'GET'} ${options.host || 'management'}${path}`, { cause });
  }
}
async function startUnix(path: string, handler: (req: Request) => Promise<Response> | Response) {
  try { await Deno.remove(path); } catch (e) { if (!(e instanceof Deno.errors.NotFound)) throw e; }
  const server = Deno.serve({ path, onListen() {} }, handler);
  servers.add(server);
  return server;
}
async function stopUnix(server: Deno.HttpServer<Deno.UnixAddr>, path: string) {
  await server.shutdown();
  servers.delete(server);
  try { await Deno.remove(path); } catch (e) { if (!(e instanceof Deno.errors.NotFound)) throw e; }
}

async function mockComposeAPI(req: Request): Promise<Response> {
  const body = await req.text();
  const url = new URL(req.url);
  const requestPath = url.pathname + url.search;
  seen.push({ path: requestPath, method: req.method, headers: Object.fromEntries(req.headers), body });
  const headers = { 'Connection': 'close', 'Content-Type': 'application/json' };
  if (url.pathname === '/webui/' || url.pathname === '/webui/index.html') {
    return new Response('<html>compose-ui</html>', { headers: { 'Content-Type': 'text/html; charset=utf-8' } });
  }
  if (url.pathname === '/webui/shell') {
    return new Response(null, { status: 301, headers: { Location: '/webui/shell/' } });
  }
  if (url.pathname.startsWith('/webui/')) {
    return new Response('not found', { status: 404 });
  }
  if (requestPath === '/v1.24/ls?all=true' || url.pathname === '/v1.24/ls') {
    return Response.json([{ Name: 'demo', ConfigFiles: '/stacks/demo/compose.yaml' }]);
  }
  if (requestPath === '/v1.24/failure') {
    return Response.json({ error: 'backend EOF' }, { status: 500 });
  }
  if (requestPath === '/v1.24/events') {
    const stream = new ReadableStream({ start(controller) {
      controller.enqueue(new TextEncoder().encode('data: first\n\n'));
      releaseSSE = () => { controller.close(); releaseSSE = undefined; };
    }, cancel() { releaseSSE = undefined; } });
    return new Response(stream, { headers: { ...headers, 'Content-Type': 'text/event-stream' } });
  }
  return new Response(body || 'upstream-ok', { headers });
}

async function mockDockerAPI(req: Request): Promise<Response> {
  const url = new URL(req.url);
  const requestPath = url.pathname + url.search;
  seen.push({ path: requestPath, method: req.method, headers: Object.fromEntries(req.headers), body: '' });
  if (requestPath === '/images/json?all=true') return Response.json([{ Id: 'image', Size: 4096 }]);
  if (requestPath === '/volumes') return Response.json({ Volumes: [{ Name: 'old-db', Driver: 'local' }] });
  if (requestPath === '/system/df') {
    return Response.json({ LayersSize: 4096, Images: [{ Id: 'image', Size: 4096, SharedSize: 0, Containers: 0 }] });
  }
  if (requestPath.startsWith('/containers/json')) return Response.json([]);
  return Response.json({});
}

function mockComposeGateway(req: Request): Response {
  const url = new URL(req.url);
  if (req.headers.get('upgrade') === 'websocket') {
    if (![req.headers.get('host'), req.headers.get('x-forwarded-host')]
      .includes(new URL(req.headers.get('origin')!).host)) {
      return new Response('WebSocket origin does not match Host', { status: 403 });
    }
    const { socket, response } = Deno.upgradeWebSocket(req);
    socket.onmessage = event => socket.send(event.data);
    return response;
  }
  seen.push({ path: url.pathname + url.search, method: req.method, headers: Object.fromEntries(req.headers), body: '' });
  if (url.pathname === '/echo') return new Response(req.body);
  if (url.pathname === '/application-error') return new Response('app error', { status: 502 });
  if (url.pathname === '/starting') {
    return new Response('Starting…', { status: 503, headers: { 'X-Compose-Gateway': 'starting', 'Retry-After': '2' } });
  }
  if (url.pathname === '/redirect') {
    return new Response(null, { status: 302, headers: { Location: 'http://127.0.0.1:8094/v1.24/private' } });
  }
  return new Response('upstream-ok');
}

async function tlsRequest(hostname: string, publicPort = false, path = '/', origin?: string) {
  const { status, body } = await tlsResponse(hostname, publicPort, path, origin);
  return { status, body };
}

async function tlsResponse(hostname: string, publicPort = false, path = '/', origin?: string): Promise<{ status: number; body: string; headers: Headers }> {
  const result = await new Deno.Command('curl', { args: [
    '--disable', '--noproxy', '*', '--silent', '--show-error', '--insecure', '--max-time', '5', '--include',
    '--resolve', `${hostname}:${tlsPort}:127.0.0.1`,
    '--header', `Host: ${publicPort ? `${hostname}:${tlsPort}` : hostname}`,
    ...(origin ? ['--header', `Origin: ${origin}`] : []),
    '--write-out', '\n%{http_code}', `https://${hostname}:${tlsPort}${path}`,
  ], stdout: 'piped', stderr: 'piped' }).output();
  assert.equal(result.code, 0, new TextDecoder().decode(result.stderr));
  const output = new TextDecoder().decode(result.stdout);
  const separator = output.lastIndexOf('\n');
  const headerEnd = output.indexOf('\r\n\r\n');
  assert(headerEnd >= 0, 'HTTPS response headers are missing');
  const headers = new Headers();
  for (const line of output.slice(0, headerEnd).split('\r\n').slice(1)) {
    const colon = line.indexOf(':');
    headers.append(line.slice(0, colon), line.slice(colon + 1).trim());
  }
  return { status: Number(output.slice(separator + 1)), body: output.slice(headerEnd + 4, separator), headers };
}

async function verifyCDPWebSocket(path: string) {
  const socket = connectTLS({ host: '127.0.0.1', port: tlsPort,
    servername: 'compose-ui.localhost', rejectUnauthorized: false });
  try {
    await once(socket, 'secureConnect');
    socket.setTimeout(5000, () => socket.destroy(new Error('CDP connection timed out')));
    socket.write(`GET ${path} HTTP/1.1\r\nHost: compose-ui.localhost:${tlsPort}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nOrigin: ${xeComputerOrigin}\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n`);
    let buffered = Buffer.alloc(0);
    let upgraded = false;
    for await (const chunk of socket) {
      buffered = Buffer.concat([buffered, chunk]);
      if (!upgraded) {
        const end = buffered.indexOf('\r\n\r\n');
        if (end < 0) continue;
        assert.match(buffered.subarray(0, end).toString(), /^HTTP\/1\.1 101 /);
        buffered = buffered.subarray(end + 4);
        upgraded = true;
        const payload = Buffer.from(JSON.stringify({ id: 7, method: 'Runtime.evaluate', params: { expression: '1+1' } }));
        const mask = Buffer.from([1, 2, 3, 4]);
        const frame = Buffer.concat([Buffer.from([0x81, 0x80 | payload.length]), mask,
          Buffer.from(payload.map((value, index) => value ^ mask[index % 4]))]);
        socket.write(frame);
      }
      if (buffered.length < 2) continue;
      const length = buffered[1] & 0x7f;
      assert(length < 126, 'Small fixture response expected');
      if (buffered.length < length + 2) continue;
      assert.equal(buffered[0], 0x81);
      const message = JSON.parse(buffered.subarray(2, length + 2).toString());
      assert.equal(message.id, 7);
      assert.equal(message.result.result.value, 2);
      assert.equal(message.sessionId, undefined, 'The synthetic root session stays private');
      return;
    }
    assert.fail('CDP connection closed without a response');
  } finally { socket.destroy(); }
}

async function verifyWebSocket(secure = false) {
  const hostname = secure ? 'web.app.localhost' : 'web.localhost';
  const port = secure ? tlsPort : routingPort;
  const socket = secure
    ? connectTLS({ host: '127.0.0.1', port, servername: hostname, rejectUnauthorized: false })
    : createConnection({ host: '127.0.0.1', port });
  try {
    await once(socket, secure ? 'secureConnect' : 'connect');
    socket.setTimeout(3000, () => socket.destroy(new Error('WebSocket echo timed out')));
    socket.write(`GET /ws HTTP/1.1\r\nHost: ${hostname}:${port}\r\nOrigin: ${secure ? 'https' : 'http'}://${hostname}:${port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n`);
    let buffered = Buffer.alloc(0);
    let upgraded = false;
    for await (const chunk of socket) {
      buffered = Buffer.concat([buffered, chunk]);
      if (!upgraded) {
        const end = buffered.indexOf('\r\n\r\n');
        if (end < 0) continue;
        const headers = buffered.subarray(0, end).toString();
        assert.match(headers, /^HTTP\/1\.1 101 /);
        assert.match(headers, /s3pPLMBiTxaQ9kYGzzhZRbK\+xOo=/);
        buffered = buffered.subarray(end + 4);
        upgraded = true;
        socket.write(Buffer.from([0x81, 0x84, 1, 2, 3, 4, 0x70 ^ 1, 0x69 ^ 2, 0x6e ^ 3, 0x67 ^ 4]));
      }
      if (buffered.length >= 6) {
        assert.equal(buffered[0], 0x81);
        assert.equal(buffered[1], 4);
        assert.equal(buffered.subarray(2, 6).toString(), 'ping');
        return;
      }
    }
    assert.fail('WebSocket closed before echo');
  } finally { socket.destroy(); }
}

try {
  cdpListener = Deno.listen({ transport: 'unix', path: cdpPath });
  const listener = cdpListener;
  (async () => {
    try { for await (const connection of listener) await mockBrowser(connection); }
    catch (error) { if (!(error instanceof Deno.errors.BadResource)) throw error; }
  })();

  const uiCertificate = join(root, 'ui.crt');
  const uiPrivateKey = join(root, 'ui.key');
  const uiGenerated = await new Deno.Command('openssl', { args: [
    'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
    '-keyout', uiPrivateKey, '-out', uiCertificate, '-subj', '/CN=compose-ui.localhost',
    '-addext', 'subjectAltName=DNS:compose-ui.localhost,DNS:*.app.localhost',
  ], stdout: 'null', stderr: 'piped' }).output();
  assert.equal(uiGenerated.code, 0, new TextDecoder().decode(uiGenerated.stderr));

  await Deno.mkdir(statusPath);
  await Deno.writeTextFile(join(statusPath, 'status.json'), JSON.stringify({
    phase: 'healthy', bootId: 'integration-boot', message: 'Container runtime ready', reason: null,
  }));
  await Deno.writeTextFile(join(statusPath, 'app-ports.json'), JSON.stringify({
    http: routingPort, https: tlsPort, publicHttpReady: true,
  }));
  for await (const entry of Deno.readDir(workerDir)) {
    if (entry.isFile && (entry.name.endsWith('.js') || entry.name === 'config.capnp')) {
      await Deno.copyFile(join(workerDir, entry.name), join(root, entry.name));
    }
  }
  const configPath = join(root, 'config.capnp');
  startProcess(binary, ['serve', '--experimental', configPath,
    '--socket-addr', `management=127.0.0.1:${managementPort}`,
    '--socket-addr', `ingest=127.0.0.1:${routingPort}`,
    '--socket-addr', `tls=127.0.0.1:${tlsPort}`,
    '--directory-path', `devtools-frontend=${devtoolsAssets}`,
    '--directory-path', `status=${statusPath}`,
    '--external-addr', `compose=unix:${composePath}`,
    '--external-addr', `compose-gateway=unix:${composeGatewayPath}`,
    '--external-addr', `docker=unix:${dockerPath}`,
    '--external-addr', `maintenance=unix:${join(root, 'maintenance.sock')}`,
    '--external-addr', `xe-connect=unix:${join(root, 'xe-connect.sock')}`,
    '--external-addr', `cdp=unix:${cdpPath}`]);

  let ready = false;
  for (let i = 0; i < 80; i++) {
    try { if ((await request('/v1.24/runtime-status')).status === 200) { ready = true; break; } } catch { /* starting */ }
    await sleep(100);
  }
  assert(ready, 'workerd failed to become ready');

  const cdpList = await tlsRequest('compose-ui.localhost', true, '/devtools-api/json/list', xeComputerOrigin);
  assert.equal(cdpList.status, 200, cdpList.body);
  const [cdpTarget] = JSON.parse(cdpList.body);
  assert.equal(cdpTarget.type, 'webview');
  assert.equal(cdpTarget.parentId, 'iwa');
  assert.equal(cdpTarget.webSocketDebuggerUrl,
    `wss://compose-ui.localhost:${tlsPort}/devtools-api/devtools/page/controlled-frame`);
  const inspector = new URL(cdpTarget.devtoolsFrontendUrl);
  assert.equal(inspector.origin, `https://compose-ui.localhost:${tlsPort}`);
  const frontend = await tlsResponse('compose-ui.localhost', true, inspector.pathname + inspector.search);
  assert.equal(frontend.status, 200, frontend.body);
  assert(frontend.headers.get('content-security-policy')?.includes(`wss://compose-ui.localhost:${tlsPort}`));
  await verifyCDPWebSocket('/devtools-api/devtools/page/controlled-frame');
  await verifyCDPWebSocket('/devtools-api/devtools/browser');
  console.log('PASS: DevTools and CDP WebSockets on HTTPS listener');

  let compose = await startUnix(composePath, mockComposeAPI);
  let composeGateway = await startUnix(composeGatewayPath, mockComposeGateway);
  let docker = await startUnix(dockerPath, mockDockerAPI);

  const html = await request('/');
  assert.equal(html.status, 200);
  assert.equal(html.body.toString(), '<html>compose-ui</html>');
  assert.equal(html.headers['x-frame-options'], 'DENY');
  const shellRedirect = await request('/shell');
  assert.equal(shellRedirect.status, 301);
  assert.equal(shellRedirect.headers.location, '/shell/');

  const browserNavigation = await request('/', { headers: { 'Sec-Fetch-Mode': 'navigate' } });
  assert.equal(browserNavigation.status, 307);
  assert.equal(browserNavigation.headers.location, `http://compose-ui.localhost:${routingPort}/`);
  assert.equal((await request('/', { app: true, host: 'compose-ui.localhost' })).body.toString(), '<html>compose-ui</html>');
  assert.equal((await request('/', { app: true, host: 'compose-ui.localhost', headers: { Origin: 'https://evil.test' } })).status, 403);
  assert.equal((await request('/v1.24/ls', { app: true, host: 'api.moby.localhost' })).status, 403);
  assert.equal((await request('/', { method: 'POST', body: '' })).status, 405);

  const inventory = await request('/v1.24/disk-usage');
  assert.equal(inventory.status, 200);
  assert.equal(JSON.parse(inventory.body.toString()).inventory.volumes[0].references, 0);
  const scanned = await request('/v1.24/disk-usage/scan', { method: 'POST' });
  assert.equal(scanned.status, 200);
  assert.equal(JSON.parse(scanned.body.toString()).report.categories[0].totalBytes, 4096);

  const sse = await response('/v1.24/events');
  assert.equal(sse.headers['content-type'], 'text/event-stream');
  const [first] = await once(sse, 'data');
  assert.equal(first.toString(), 'data: first\n\n');
  const sseEnded = once(sse, 'end');
  releaseSSE!();
  sse.resume();
  await sseEnded;

  const appOptions = { app: true, host: 'web.localhost' };
  assert.equal((await request('/hello?q=1', appOptions)).body.toString(), 'upstream-ok');
  const upload = 'streamed upload'.repeat(10000);
  assert.equal((await request('/echo', { ...appOptions, method: 'POST', body: upload })).body.toString(), upload);
  assert.equal((await request('/application-error', appOptions)).status, 502);
  assert.equal((await request('/starting', appOptions)).status, 503);
  assert.equal((await request('/redirect', appOptions)).status, 302);
  assert.deepEqual(await tlsRequest('web.app.localhost', true), { status: 200, body: 'upstream-ok' });
  await verifyWebSocket();
  await verifyWebSocket(true);
  console.log('PASS: UI proxy, disk usage, SSE, app gateway forwarding, and HTTP/HTTPS WebSockets');

  await stopUnix(compose, composePath);
  await stopUnix(composeGateway, composeGatewayPath);
  await stopUnix(docker, dockerPath);

  const realCompose = startProcess(composeBinary, [
    'serve', '--socket', composePath, '--gateway-socket', composeGatewayPath, root,
  ], { DOCKER_HOST: `unix:${root}/absent.sock`, DOCKER_CONTEXT: '' });
  let composeReady = false;
  for (let i = 0; i < 60; i++) {
    if ((await request('/v1.24/_ping')).status === 200) { composeReady = true; break; }
    await sleep(100);
  }
  assert(composeReady, 'Real Compose API did not start without Docker');
  assert.equal((await request('/')).status, 200, 'Real Compose serves embedded UI');
  await stopProcess(realCompose);
  console.log('PASS: real Compose serves API, gateway socket, and embedded UI without Docker');
} catch (error) {
  console.error('Recent backend requests:', seen.slice(-12).map(({ path, method }) => ({ path, method })));
  for (const process of processes) await stopProcess(process);
  for (const output of outputs) console.error(new TextDecoder().decode((await output).stderr));
  throw error;
} finally {
  cdpListener?.close();
  for (const connection of cdpClients) { try { connection.close(); } catch { /* closed */ } }
  releaseSSE?.();
  for (const process of processes) await stopProcess(process);
  for (const server of servers) await server.shutdown();
  if (root.startsWith(`${tempParent}/xe-test-w-`) && root.endsWith('.xe-test-tmp') &&
      await Deno.readTextFile(join(root, '.xe-test-temp-dir')).catch(() => '') === 'workerd-integration\n') {
    await Deno.remove(root, { recursive: true });
  }
}
