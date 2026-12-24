import {
  InstanceBase,
  InstanceStatus,
  type CompanionStaticUpgradeScript,
  type InstanceTypes,
  type JsonObject,
  type SomeCompanionConfigField,
} from '@companion-module/base';
import {
  EucalyControlClient,
  type ControlPlaneCommandRequest,
  type ControlPlaneWireSnapshot,
  type EucalyClientState,
  type WorkspacePlaybackProgressWire,
} from '@eucaly/control-client';
import { getConfigFields, resolveConnectionTarget, type EucalyConfig } from './config.js';
import {
  buildActions,
  buildFeedbacks,
  buildVariableDefinitions,
  snapshotToVariables,
  type EucalyCommandDispatcher,
  type EucalyVariables,
} from './definitions.js';
import { buildPresets } from './presets.js';

export interface EucalyInstanceTypes extends InstanceTypes {
  config: JsonObject;
  secrets: undefined;
  actions: InstanceTypes['actions'];
  feedbacks: InstanceTypes['feedbacks'];
  variables: EucalyVariables;
}

export class EucalyModuleInstance extends InstanceBase<EucalyInstanceTypes> implements EucalyCommandDispatcher {
  private config: EucalyConfig = {};
  private client: EucalyControlClient | null = null;
  private progressByWorkspace = new Map<string, WorkspacePlaybackProgressWire>();
  private lastDefinitionsSignature = '';

  async init(config: EucalyInstanceTypes['config']): Promise<void> {
    this.config = config as unknown as EucalyConfig;
    this.refreshDefinitions(null);
    this.setVariableValues(snapshotToVariables(null, this.progressByWorkspace));
    this.connectClient();
  }

  async destroy(): Promise<void> {
    this.client?.disconnect();
    this.client = null;
    this.progressByWorkspace.clear();
  }

  async configUpdated(config: EucalyInstanceTypes['config']): Promise<void> {
    this.config = config as unknown as EucalyConfig;
    this.refreshDefinitions(this.client?.snapshot ?? null);
    this.connectClient();
  }

  getConfigFields(): SomeCompanionConfigField[] {
    return getConfigFields();
  }

  getSnapshot(): ControlPlaneWireSnapshot | null {
    return this.client?.clientState.status === 'ready' ? this.client.snapshot : null;
  }

  async sendCommand(command: ControlPlaneCommandRequest): Promise<void> {
    if (!this.client) return;
    if (this.client.clientState.status !== 'ready') {
      const reason =
        this.client.clientState.status === 'auth_failed'
          ? `authentication failed (${this.client.clientState.message})`
          : `client is ${this.client.clientState.status}`;
      this.log('warn', `Ignoring ${command.action}: ${reason}`);
      return;
    }
    try {
      const result = await this.client.sendCommandWS(command);
      if (!result.ok) {
        this.log('warn', `eucaly rejected ${command.action}: ${JSON.stringify(result.rejection)}`);
      }
    } catch (err) {
      this.log('error', `Failed to send ${command.action}: ${String(err)}`);
    }
  }

  private definitionsSignature(snapshot: ControlPlaneWireSnapshot | null): string {
    const label = this.label || 'eucaly';
    if (!snapshot) return `${label}|empty`;
    const wsSig = snapshot.workspaces
      .map((w) => {
        const outs = w.outputs.map((o) => `${o.id}:${o.name}:${o.transport.kind}`).join(',');
        const items = w.playlist.items.map((i) => `${i.entryId}:${i.title}`).join(',');
        return `${w.workspaceId}:${w.name}:${w.badge}[${outs}]{${items}}`;
      })
      .join('|');
    return `${label}|${wsSig}`;
  }

  private refreshDefinitions(snapshot: ControlPlaneWireSnapshot | null): void {
    this.lastDefinitionsSignature = this.definitionsSignature(snapshot);
    this.setActionDefinitions(buildActions(this, snapshot));
    this.setFeedbackDefinitions(buildFeedbacks(this, snapshot));
    this.setVariableDefinitions(buildVariableDefinitions(snapshot));
    const { structure, presets } = buildPresets(snapshot, this.label || 'eucaly');
    this.setPresetDefinitions(structure, presets);
  }

  private connectClient(): void {
    this.client?.disconnect();
    this.progressByWorkspace.clear();
    const { host, port } = resolveConnectionTarget(this.config);
    const client = new EucalyControlClient({
      host,
      port,
      token: this.config.token?.trim() || undefined,
      autoReconnect: true,
    });

    client.on('stateChange', (state: EucalyClientState) => {
      switch (state.status) {
        case 'disconnected':
          this.updateStatus(InstanceStatus.Disconnected);
          break;
        case 'connecting':
        case 'authenticating':
        case 'reconnecting':
          this.updateStatus(InstanceStatus.Connecting);
          break;
        case 'ready':
          this.updateStatus(InstanceStatus.Ok);
          client.subscribeProgress();
          break;
        case 'auth_failed':
          this.updateStatus(InstanceStatus.AuthenticationFailure, state.message);
          break;
      }
      if (state.status !== 'ready') {
        this.progressByWorkspace.clear();
        this.setVariableValues(snapshotToVariables(null, this.progressByWorkspace));
        this.checkAllFeedbacks();
      }
    });

    client.on('snapshot', (snapshot: ControlPlaneWireSnapshot) => {
      const sig = this.definitionsSignature(snapshot);
      if (sig !== this.lastDefinitionsSignature) {
        this.refreshDefinitions(snapshot);
      }
      this.setVariableValues(snapshotToVariables(snapshot, this.progressByWorkspace));
      this.checkAllFeedbacks();
    });

    client.on('progress', (progress: WorkspacePlaybackProgressWire) => {
      this.progressByWorkspace.set(progress.workspaceId, progress);
      this.setVariableValues(snapshotToVariables(client.snapshot, this.progressByWorkspace));
    });

    this.client = client;
    client.connect();
  }
}

export const UpgradeScripts: CompanionStaticUpgradeScript<EucalyInstanceTypes['config'], undefined>[] = [];

export default EucalyModuleInstance;
