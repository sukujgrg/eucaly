import type { SomeCompanionConfigField } from '@companion-module/base';

export interface EucalyConfig {
  bonjour_host?: string;
  host?: string;
  port?: number;
  token?: string;
}

export function getConfigFields(): SomeCompanionConfigField[] {
  return [
    {
      type: 'bonjour-device',
      id: 'bonjour_host',
      label: 'Discovered eucaly Instance',
      width: 12,
    },
    {
      type: 'textinput',
      id: 'host',
      label: 'Host / IP Address (when not using Bonjour)',
      width: 8,
      default: '127.0.0.1',
      isVisibleExpression: '!$(options:bonjour_host)',
    },
    {
      type: 'number',
      id: 'port',
      label: 'Port',
      width: 4,
      min: 1,
      max: 65535,
      default: 49417,
      isVisibleExpression: '!$(options:bonjour_host)',
    },
    {
      type: 'textinput',
      id: 'token',
      label: 'API Bearer Token',
      width: 12,
      default: '',
    },
  ];
}

export function resolveConnectionTarget(config: EucalyConfig): { host: string; port: number } {
  if (config.bonjour_host) {
    const idx = config.bonjour_host.lastIndexOf(':');
    if (idx > 0) {
      const host = config.bonjour_host.slice(0, idx);
      const parsedPort = Number(config.bonjour_host.slice(idx + 1));
      if (host && Number.isInteger(parsedPort) && parsedPort >= 1 && parsedPort <= 65535) {
        return { host, port: parsedPort };
      }
    }
    return { host: config.bonjour_host, port: config.port ?? 49417 };
  }
  return {
    host: config.host?.trim() || '127.0.0.1',
    port: config.port ?? 49417,
  };
}
