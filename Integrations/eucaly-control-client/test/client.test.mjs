import assert from 'node:assert/strict';
import test from 'node:test';
import { EucalyControlClient } from '../dist/index.js';

class MockWebSocket {
  readyState = 1;
  sent = [];
  listeners = new Map();
  closed = null;

  send(data) {
    this.sent.push(JSON.parse(data));
  }

  close(code, reason) {
    this.closed = { code, reason };
    this.readyState = 3;
    this.emit('close', { code: code ?? 1000, reason: reason ?? '' });
  }

  addEventListener(type, listener) {
    const arr = this.listeners.get(type) ?? [];
    arr.push(listener);
    this.listeners.set(type, arr);
  }

  emit(type, payload) {
    for (const fn of this.listeners.get(type) ?? []) {
      fn(payload);
    }
  }

  receiveServerFrame(frame) {
    this.emit('message', { data: JSON.stringify(frame) });
  }
}

function makeSnapshot(serverInstanceId, revision) {
  return {
    apiVersion: 1,
    serverInstanceId,
    revision,
    isInRecoveryMode: false,
    recoveryNotice: null,
    globalBackgroundAudioDestinationId: null,
    isAnyOutputRunning: false,
    capabilities: { canStopAllOutputs: false },
    workspaces: [],
  };
}

test('WebSocket auth handshake, commandResult, and serverInstanceId revision watermark reset', async () => {
  let socket;
  const states = [];
  const snapshots = [];

  const client = new EucalyControlClient({
    host: '127.0.0.1',
    port: 49417,
    token: 'secret-tok',
    autoReconnect: false,
    webSocketFactory: () => {
      socket = new MockWebSocket();
      return socket;
    },
  });

  client.on('stateChange', (s) => states.push(s.status));
  client.on('snapshot', (snap) => snapshots.push({ id: snap.serverInstanceId, rev: snap.revision }));

  client.connect();
  socket.emit('open');
  socket.receiveServerFrame({
    type: 'hello',
    apiVersion: 1,
    appVersion: '1.0',
    serverInstanceId: 'srv-A',
    authenticated: false,
  });

  assert.deepEqual(socket.sent[0], { type: 'auth', token: 'secret-tok' });

  socket.receiveServerFrame({
    type: 'hello',
    apiVersion: 1,
    appVersion: '1.0',
    serverInstanceId: 'srv-A',
    authenticated: true,
  });

  socket.receiveServerFrame({ type: 'snapshot', snapshot: makeSnapshot('srv-A', 5) });
  // Stale revision within same serverInstanceId is ignored
  socket.receiveServerFrame({ type: 'snapshot', snapshot: makeSnapshot('srv-A', 3) });
  // New serverInstanceId resets watermark so rev 1 is accepted
  socket.receiveServerFrame({ type: 'snapshot', snapshot: makeSnapshot('srv-B', 1) });

  assert.deepEqual(snapshots, [
    { id: 'srv-A', rev: 5 },
    { id: 'srv-B', rev: 1 },
  ]);

  // Send WS command and resolve commandResult
  const cmdPromise = client.sendCommandWS({ action: 'show', workspace: 'primary' }, { idempotencyKey: 'k1' });
  const sentCmd = socket.sent.at(-1);
  assert.equal(sentCmd.type, 'command');
  assert.equal(sentCmd.idempotencyKey, 'k1');
  socket.receiveServerFrame({
    type: 'commandResult',
    requestId: sentCmd.requestId,
    ok: false,
    rejection: { code: 'empty_current' },
  });
  const res = await cmdPromise;
  assert.deepEqual(res, { ok: false, rejection: { code: 'empty_current' } });

  assert.ok(states.includes('connecting'));
  assert.ok(states.includes('authenticating'));
  assert.ok(states.includes('ready'));

  client.disconnect();
});

test('4001 close transitions to auth_failed without reconnecting', () => {
  let socket;
  const client = new EucalyControlClient({
    host: '127.0.0.1',
    token: 'bad-token',
    autoReconnect: true,
    webSocketFactory: () => {
      socket = new MockWebSocket();
      return socket;
    },
  });

  client.connect();
  socket.emit('close', { code: 4001, reason: 'Unauthorized' });
  assert.equal(client.clientState.status, 'auth_failed');
});

test('HTTP sendCommand throws on 401 transport error and passes AbortSignal timeout', async () => {
  let capturedInit;
  const client = new EucalyControlClient({
    host: '127.0.0.1',
    token: 'bad-token',
    requestTimeoutMs: 2500,
    fetchImpl: async (_url, init) => {
      capturedInit = init;
      return {
        ok: false,
        status: 401,
        async json() {
          return {
            ok: false,
            error: {
              code: 'unauthorized',
              message: 'Missing or invalid Authorization: Bearer token.',
            },
          };
        },
      };
    },
  });

  await assert.rejects(
    () => client.sendCommand({ action: 'show', workspace: 'primary' }),
    /HTTP 401 on POST \/api\/v1\/commands \(unauthorized: Missing or invalid Authorization: Bearer token\.\)/
  );
  assert.ok(capturedInit?.signal instanceof AbortSignal);
});

test('HTTP sendCommand still returns structured domain rejections when ok is false', async () => {
  const client = new EucalyControlClient({
    host: '127.0.0.1',
    fetchImpl: async () => ({
      ok: false,
      status: 409,
      async json() {
        return { ok: false, rejection: { code: 'empty_current' } };
      },
    }),
  });

  const res = await client.sendCommand({ action: 'show', workspace: 'primary' });
  assert.deepEqual(res, { ok: false, rejection: { code: 'empty_current' } });
});
