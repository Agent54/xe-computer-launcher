import assert from 'node:assert/strict';
import { runInNewContext } from 'node:vm';
import { routingErrorResponse, startupResponse } from '../startup-response.js';

const navigation = () => new Request('https://web.app.localhost/', { headers: { Accept: 'text/html' } });
const restartingOptions = {
  name: 'web',
  message: 'Restarting…',
  payload: { app: 'web', state: 'restarting', message: 'Restarting…' },
};

Deno.test('restart-loop placeholders expose the current state in HTML and existing JSON responses', async () => {
  const response = startupResponse(navigation(), restartingOptions);
  const html = await response.text();
  assert.match(html, /<title>web · Restarting<\/title>/);
  assert.match(html, /role="status">Restarting…<\/p>/);
  assert.match(html, /type="button">Cancel<\/button>/);
  assert.doesNotMatch(html, /http-equiv="refresh"/);
  const [, nonce] = html.match(/<script nonce="([^"]+)">/) ?? [];
  assert(nonce);
  assert.match(response.headers.get('content-security-policy')!, new RegExp(`script-src 'nonce-${nonce}'`));
  const json = await startupResponse(new Request('https://web.app.localhost/', {
    headers: { Accept: 'application/json' },
  }), restartingOptions).json();
  assert.deepEqual(json, { app: 'web', state: 'restarting', message: 'Restarting…' });
});

Deno.test('Cancel stops the reload timer and all later retry requests without calling an API', async () => {
  const html = await startupResponse(navigation(), restartingOptions).text();
  const [, script] = html.match(/<script nonce="[^"]+">([\s\S]*?)<\/script>/) ?? [];
  assert(script);
  const elements = new Map<string, { hidden: boolean; disabled: boolean; textContent: string;
    attributes: Map<string, string>; setAttribute(name: string, value: string): void;
    addEventListener(name: string, listener: () => void): void }>();
  let cancel: (() => void) | undefined;
  let retry: (() => void) | undefined;
  let cleared = false;
  let reloads = 0;
  for (const id of ['startup-main', 'startup-spinner', 'startup-status', 'startup-cancel']) {
    elements.set(id, { hidden: false, disabled: false, textContent: '', attributes: new Map(),
      setAttribute(name, value) { this.attributes.set(name, value); },
      addEventListener(name, listener) { assert.equal(name, 'click'); cancel = listener; } });
  }
  // Only the page's DOM and reload timer are available: any fetch/API call fails.
  runInNewContext(script, {
    document: { getElementById: (id: string) => elements.get(id) },
    window: { location: { reload: () => { reloads++; } } },
    setTimeout(callback: () => void, delay: number) { assert.equal(delay, 2000); retry = callback; return 1; },
    clearTimeout(timer: number) { assert.equal(timer, 1); cleared = true; },
  });
  assert(retry && cancel);
  retry();
  assert.equal(reloads, 1, 'the pending page normally retries after two seconds');
  cancel();
  assert(cleared);
  retry();
  assert.equal(reloads, 1, 'even an already queued timer cannot reload after Cancel');
  assert.equal(elements.get('startup-main')!.attributes.get('aria-busy'), 'false');
  assert.equal(elements.get('startup-spinner')!.hidden, true);
  assert.equal(elements.get('startup-cancel')!.disabled, true);
  assert.equal(elements.get('startup-cancel')!.textContent, 'Cancelled');
  assert.match(elements.get('startup-status')!.textContent, /Automatic retry cancelled/);
});

Deno.test('failed placeholders have no retry script or Cancel and keep errors escaped', async () => {
  const html = await startupResponse(navigation(), {
    name: 'web',
    message: '<script>alert(1)</script>',
    failed: true,
    payload: { app: 'web', state: 'failed', message: '<script>alert(1)</script>' },
  }).text();
  assert.doesNotMatch(html, /<script|startup-cancel|http-equiv="refresh"/);
  assert.match(html, /&lt;script&gt;alert\(1\)&lt;\/script&gt;/);
  assert.match(html, /Try again/);
});

Deno.test('runtime recovery placeholders also show Restarting and HEAD responses remain empty', async () => {
  const body = { name: 'Container runtime', message: 'Recovering…', payload: { runtime: { phase: 'restarting' } } };
  assert.match(await startupResponse(navigation(), body).text(), /Container runtime · Restarting/);
  const head = startupResponse(new Request(navigation(), { method: 'HEAD' }), body);
  assert.equal(await head.text(), '');
});

Deno.test('routing errors share the startup design and identify their source without replaying requests', async () => {
  const request = new Request('https://t3-code_harness-t3-code.app.localhost/', { headers: { Accept: 'text/html' } });
  const options = { source: 'Application gateway', code: 'app_route_unavailable', status: 503 };
  const response = routingErrorResponse(request, 'App <offline> & unavailable', options);
  const html = await response.text();
  assert.match(html, /--background: #000000/);
  assert.match(html, /Unable to open app · Xe Launcher/);
  assert.match(html, /Xe Launcher · Application gateway/);
  assert.match(html, /t3-code_harness-t3-code.app.localhost/);
  assert.match(html, /503 · app_route_unavailable/);
  assert.match(html, /App &lt;offline&gt; &amp; unavailable/);
  assert.doesNotMatch(html, /<script|http-equiv="refresh"|Unable to start/);
  assert.equal(response.headers.get('cache-control'), 'no-store');
  assert.equal(response.headers.get('retry-after'), null);
  assert.equal(response.headers.get('x-xe-error-source'), 'Application gateway');
  assert.equal(await routingErrorResponse(new Request(request, { method: 'HEAD' }), 'Offline', options).text(), '');
  const requests: RequestInit[] = [{ method: 'POST', body: 'do not replay' }, { headers: { Upgrade: 'websocket' } },
    { headers: { Accept: 'application/json' } }];
  for (const init of requests) {
    const api = routingErrorResponse(new Request(request, init), 'Offline', options);
    assert.equal(api.headers.get('content-type'), 'application/json');
    assert.deepEqual(await api.json(), { ok: false, error: options.code, source: 'Xe Launcher · Application gateway',
      host: 't3-code_harness-t3-code.app.localhost', message: 'Offline' });
  }
});
