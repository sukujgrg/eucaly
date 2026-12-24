import { EventEmitter } from 'node:events';
import type {
  CommandResponse,
  ControlPlaneCommandRequest,
  ControlPlaneWireSnapshot,
  ControlWSServerFrame,
  EucalyClientState,
  HealthWire,
  PreflightResponse,
  WorkspacePlaybackProgressWire,
  WorkspaceSlidesWire,
  WorkspaceTarget,
  WorkspaceWireSnapshot,
} from './types.js';

export interface WebSocketLike {
  readonly readyState: number;
  send(data: string): void;
  close(code?: number, reason?: string): void;
  addEventListener(type: 'open', listener: () => void): void;
  addEventListener(type: 'message', listener: (ev: { data: unknown }) => void): void;
  addEventListener(type: 'close', listener: (ev: { code: number; reason?: string }) => void): void;
  addEventListener(type: 'error', listener: (ev: unknown) => void): void;
}

export interface EucalyControlClientOptions {
  host: string;
  port?: number;
  token?: string;
  autoReconnect?: boolean;
  reconnectBaseDelayMs?: number;
  reconnectMaxDelayMs?: number;
  requestTimeoutMs?: number;
  fetchImpl?: typeof fetch;
  webSocketFactory?: (url: string) => WebSocketLike;
}

interface PendingRequest<T> {
  resolve: (value: T) => void;
  reject: (err: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

export class EucalyControlClient extends EventEmitter {
  private readonly host: string;
  private readonly port: number;
  private token: string | undefined;
  private readonly autoReconnect: boolean;
  private readonly reconnectBaseDelayMs: number;
  private readonly reconnectMaxDelayMs: number;
  private readonly requestTimeoutMs: number;
  private readonly fetchImpl: typeof fetch;
  private readonly webSocketFactory: (url: string) => WebSocketLike;

  private ws: WebSocketLike | null = null;
  private state: EucalyClientState = { status: 'disconnected' };
  private manuallyDisconnected = false;
  private reconnectAttempt = 0;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;

  private lastServerInstanceId: string | null = null;
  private lastRevision = 0;
  private latestSnapshot: ControlPlaneWireSnapshot | null = null;
  private serverAppVersion = '';

  private requestSeq = 0;
  private pendingCommands = new Map<string, PendingRequest<CommandResponse>>();
  private pendingPreflights = new Map<string, PendingRequest<PreflightResponse>>();

  constructor(options: EucalyControlClientOptions) {
    super();
    this.host = options.host;
    this.port = options.port ?? 49417;
    this.token = options.token;
    this.autoReconnect = options.autoReconnect ?? true;
    this.reconnectBaseDelayMs = options.reconnectBaseDelayMs ?? 1000;
    this.reconnectMaxDelayMs = options.reconnectMaxDelayMs ?? 15000;
    this.requestTimeoutMs = options.requestTimeoutMs ?? 10000;
    this.fetchImpl = options.fetchImpl ?? globalThis.fetch.bind(globalThis);
    this.webSocketFactory =
      options.webSocketFactory ?? ((url: string) => new WebSocket(url) as unknown as WebSocketLike);
  }

  get clientState(): EucalyClientState {
    return this.state;
  }

  get snapshot(): ControlPlaneWireSnapshot | null {
    return this.latestSnapshot;
  }

  get baseHttpUrl(): string {
    const hostPart = this.host.includes(':') && !this.host.startsWith('[') ? `[${this.host}]` : this.host;
    return `http://${hostPart}:${this.port}`;
  }

  get wsUrl(): string {
    const hostPart = this.host.includes(':') && !this.host.startsWith('[') ? `[${this.host}]` : this.host;
    return `ws://${hostPart}:${this.port}/api/v1/ws`;
  }

  setToken(token: string | undefined): void {
    this.token = token;
  }

  // MARK: - HTTP REST API

  async getHealth(): Promise<HealthWire> {
    return this.httpJson<HealthWire>('GET', '/api/v1/health', { auth: false });
  }

  async getSnapshot(): Promise<ControlPlaneWireSnapshot> {
    const snap = await this.httpJson<ControlPlaneWireSnapshot>('GET', '/api/v1/snapshot');
    this.applyIncomingSnapshot(snap);
    return snap;
  }

  async getWorkspace(target: WorkspaceTarget): Promise<WorkspaceWireSnapshot> {
    return this.httpJson<WorkspaceWireSnapshot>('GET', `/api/v1/workspaces/${encodeURIComponent(target)}`);
  }

  async getWorkspaceSlides(target: WorkspaceTarget): Promise<WorkspaceSlidesWire> {
    return this.httpJson<WorkspaceSlidesWire>(
      'GET',
      `/api/v1/workspaces/${encodeURIComponent(target)}/slides`
    );
  }

  async getWorkspaceProgress(target: WorkspaceTarget): Promise<WorkspacePlaybackProgressWire> {
    return this.httpJson<WorkspacePlaybackProgressWire>(
      'GET',
      `/api/v1/workspaces/${encodeURIComponent(target)}/progress`
    );
  }

  async preflight(command: ControlPlaneCommandRequest): Promise<PreflightResponse> {
    return this.httpJson<PreflightResponse>('POST', '/api/v1/preflight', { body: command, acceptErrorStatus: true });
  }

  async sendCommand(
    command: ControlPlaneCommandRequest,
    opts?: { idempotencyKey?: string }
  ): Promise<CommandResponse> {
    const headers: Record<string, string> = {};
    if (opts?.idempotencyKey) {
      headers['Idempotency-Key'] = opts.idempotencyKey;
    }
    const res = await this.httpJson<CommandResponse>('POST', '/api/v1/commands', {
      body: command,
      headers,
      acceptErrorStatus: true,
    });
    if (res.ok) {
      this.applyIncomingSnapshot(res.snapshot);
    }
    return res;
  }

  private async httpJson<T>(
    method: 'GET' | 'POST',
    path: string,
    opts?: {
      body?: unknown;
      headers?: Record<string, string>;
      auth?: boolean;
      acceptErrorStatus?: boolean;
    }
  ): Promise<T> {
    const headers: Record<string, string> = { ...(opts?.headers ?? {}) };
    if (opts?.auth !== false && this.token) {
      headers['Authorization'] = `Bearer ${this.token}`;
    }
    let bodyStr: string | undefined;
    if (opts?.body !== undefined) {
      headers['Content-Type'] = 'application/json';
      bodyStr = JSON.stringify(opts.body);
    }
    const response = await this.fetchImpl(`${this.baseHttpUrl}${path}`, {
      method,
      headers,
      body: bodyStr,
      signal: AbortSignal.timeout(this.requestTimeoutMs),
    });
    let data: unknown;
    try {
      data = await response.json();
    } catch {
      throw new Error(`HTTP ${response.status} on ${method} ${path}: non-JSON response`);
    }
    if (!response.ok) {
      const obj = typeof data === 'object' && data !== null ? (data as Record<string, unknown>) : null;
      const isDomainRejection = obj !== null && obj.ok === false && obj.rejection !== undefined;
      if (opts?.acceptErrorStatus && isDomainRejection) {
        return data as T;
      }
      const nestedErr =
        obj && typeof obj.error === 'object' && obj.error !== null
          ? (obj.error as Record<string, unknown>)
          : obj;
      const detail =
        nestedErr && typeof nestedErr.code === 'string' && typeof nestedErr.message === 'string'
          ? ` (${nestedErr.code}: ${nestedErr.message})`
          : '';
      throw new Error(`HTTP ${response.status} on ${method} ${path}${detail}`);
    }
    return data as T;
  }

  // MARK: - WebSocket Lifecycle

  connect(): void {
    this.manuallyDisconnected = false;
    this.clearReconnectTimer();
    this.openSocket();
  }

  disconnect(): void {
    this.manuallyDisconnected = true;
    this.clearReconnectTimer();
    this.rejectAllPending(new Error('Client disconnected'));
    if (this.ws) {
      try {
        this.ws.close(1000, 'Client disconnect');
      } catch {
        // ignore
      }
      this.ws = null;
    }
    this.setState({ status: 'disconnected' });
  }

  subscribeProgress(workspaces?: WorkspaceTarget[]): void {
    this.sendRawWS(
      workspaces && workspaces.length > 0
        ? { type: 'subscribeProgress', workspaces }
        : { type: 'subscribeProgress' }
    );
  }

  unsubscribeProgress(): void {
    this.sendRawWS({ type: 'unsubscribeProgress' });
  }

  sendCommandWS(
    command: ControlPlaneCommandRequest,
    opts?: { idempotencyKey?: string }
  ): Promise<CommandResponse> {
    if (this.state.status !== 'ready' || !this.ws) {
      return Promise.reject(new Error('WebSocket client is not ready'));
    }
    const requestId = `req-${++this.requestSeq}`;
    return new Promise<CommandResponse>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pendingCommands.delete(requestId);
        reject(new Error(`Command ${requestId} timed out`));
      }, this.requestTimeoutMs);
      this.pendingCommands.set(requestId, { resolve, reject, timer });
      const frame: Record<string, unknown> = { type: 'command', requestId, command };
      if (opts?.idempotencyKey) frame.idempotencyKey = opts.idempotencyKey;
      this.sendRawWS(frame);
    });
  }

  preflightWS(command: ControlPlaneCommandRequest): Promise<PreflightResponse> {
    if (this.state.status !== 'ready' || !this.ws) {
      return Promise.reject(new Error('WebSocket client is not ready'));
    }
    const requestId = `pre-${++this.requestSeq}`;
    return new Promise<PreflightResponse>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pendingPreflights.delete(requestId);
        reject(new Error(`Preflight ${requestId} timed out`));
      }, this.requestTimeoutMs);
      this.pendingPreflights.set(requestId, { resolve, reject, timer });
      this.sendRawWS({ type: 'preflight', requestId, command });
    });
  }

  private openSocket(): void {
    if (this.ws) {
      try {
        this.ws.close(1000);
      } catch {
        // ignore
      }
      this.ws = null;
    }
    this.setState({ status: 'connecting' });
    const socket = this.webSocketFactory(this.wsUrl);
    this.ws = socket;

    socket.addEventListener('open', () => {
      // Wait for server hello frame
    });

    socket.addEventListener('message', (event) => {
      if (socket !== this.ws) return;
      const raw = typeof event.data === 'string' ? event.data : String(event.data);
      let frame: ControlWSServerFrame;
      try {
        frame = JSON.parse(raw) as ControlWSServerFrame;
      } catch {
        return;
      }
      this.handleServerFrame(frame);
    });

    socket.addEventListener('close', (event) => {
      if (socket !== this.ws) return;
      this.ws = null;
      this.rejectAllPending(new Error(`WebSocket closed (${event.code})`));
      if (this.manuallyDisconnected) {
        this.setState({ status: 'disconnected' });
        return;
      }
      if (event.code === 4001) {
        this.setState({ status: 'auth_failed', message: event.reason || 'Unauthorized' });
        return;
      }
      if (this.autoReconnect) {
        this.scheduleReconnect(event.reason || `Closed (${event.code})`);
      } else {
        this.setState({ status: 'disconnected' });
      }
    });

    socket.addEventListener('error', () => {
      // Close handler manages reconnect / state transitions.
    });
  }

  private handleServerFrame(frame: ControlWSServerFrame): void {
    switch (frame.type) {
      case 'hello':
        this.serverAppVersion = frame.appVersion;
        if (this.lastServerInstanceId !== frame.serverInstanceId) {
          this.lastServerInstanceId = frame.serverInstanceId;
          this.lastRevision = 0;
        }
        if (frame.authenticated) {
          this.reconnectAttempt = 0;
          this.setState({
            status: 'ready',
            serverInstanceId: frame.serverInstanceId,
            appVersion: frame.appVersion,
            snapshot: this.latestSnapshot,
          });
        } else {
          this.setState({ status: 'authenticating' });
          if (this.token) {
            this.sendRawWS({ type: 'auth', token: this.token });
          } else {
            this.setState({ status: 'auth_failed', message: 'API token required by server.' });
            this.ws?.close(4001, 'Missing token');
          }
        }
        break;

      case 'snapshot':
        this.applyIncomingSnapshot(frame.snapshot);
        break;

      case 'progress':
        this.emit('progress', frame.progress);
        break;

      case 'commandResult': {
        const pending = this.pendingCommands.get(frame.requestId);
        if (pending) {
          clearTimeout(pending.timer);
          this.pendingCommands.delete(frame.requestId);
          if (frame.ok) {
            this.applyIncomingSnapshot(frame.snapshot);
            pending.resolve({
              ok: true,
              revision: frame.revision,
              resolvedCommand: frame.resolvedCommand,
              snapshot: frame.snapshot,
            });
          } else {
            pending.resolve({ ok: false, rejection: frame.rejection });
          }
        }
        break;
      }

      case 'preflightResult': {
        const pending = this.pendingPreflights.get(frame.requestId);
        if (pending) {
          clearTimeout(pending.timer);
          this.pendingPreflights.delete(frame.requestId);
          if (frame.ok) {
            pending.resolve({ ok: true, resolvedCommand: frame.resolvedCommand });
          } else {
            pending.resolve({ ok: false, rejection: frame.rejection });
          }
        }
        break;
      }

      case 'error':
        this.emit('serverError', frame);
        if (frame.code === 'unauthorized') {
          this.setState({ status: 'auth_failed', message: frame.message });
        }
        break;
    }
  }

  private applyIncomingSnapshot(snapshot: ControlPlaneWireSnapshot): void {
    if (this.lastServerInstanceId !== snapshot.serverInstanceId) {
      this.lastServerInstanceId = snapshot.serverInstanceId;
      this.lastRevision = 0;
    }
    if (snapshot.revision < this.lastRevision) {
      return;
    }
    this.lastRevision = snapshot.revision;
    this.latestSnapshot = snapshot;
    if (this.state.status === 'ready') {
      this.setState({
        status: 'ready',
        serverInstanceId: snapshot.serverInstanceId,
        appVersion: this.serverAppVersion,
        snapshot,
      });
    }
    this.emit('snapshot', snapshot);
  }

  private sendRawWS(payload: unknown): void {
    if (!this.ws) return;
    this.ws.send(JSON.stringify(payload));
  }

  private scheduleReconnect(lastError?: string): void {
    this.reconnectAttempt += 1;
    this.setState({ status: 'reconnecting', attempt: this.reconnectAttempt, lastError });
    const delay = Math.min(
      this.reconnectMaxDelayMs,
      this.reconnectBaseDelayMs * Math.pow(2, this.reconnectAttempt - 1)
    );
    this.clearReconnectTimer();
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      if (!this.manuallyDisconnected) {
        this.openSocket();
      }
    }, delay);
  }

  private clearReconnectTimer(): void {
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
  }

  private rejectAllPending(err: Error): void {
    for (const pending of this.pendingCommands.values()) {
      clearTimeout(pending.timer);
      pending.reject(err);
    }
    this.pendingCommands.clear();
    for (const pending of this.pendingPreflights.values()) {
      clearTimeout(pending.timer);
      pending.reject(err);
    }
    this.pendingPreflights.clear();
  }

  private setState(next: EucalyClientState): void {
    this.state = next;
    this.emit('stateChange', next);
  }
}
