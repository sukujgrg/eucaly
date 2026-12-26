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
  const defaultPort = config.port ?? 49417;
  const raw = config.bonjour_host?.trim();
  if (raw) {
    if (raw.startsWith('[')) {
      const closeIdx = raw.indexOf(']');
      if (closeIdx > 1) {
        const host = raw.slice(1, closeIdx);
        const rest = raw.slice(closeIdx + 1);
        if (rest.startsWith(':')) {
          const parsedPort = Number(rest.slice(1));
          if (Number.isInteger(parsedPort) && parsedPort >= 1 && parsedPort <= 65535) {
            return { host, port: parsedPort };
          }
        }
        return { host, port: defaultPort };
      }
    }
    const firstColon = raw.indexOf(':');
    const lastColon = raw.lastIndexOf(':');
    if (firstColon > 0 && firstColon === lastColon) {
      const host = raw.slice(0, lastColon);
      const parsedPort = Number(raw.slice(lastColon + 1));
      if (host && Number.isInteger(parsedPort) && parsedPort >= 1 && parsedPort <= 65535) {
        return { host, port: parsedPort };
      }
    }
    return { host: raw, port: defaultPort };
  }
  return {
    host: config.host?.trim() || '127.0.0.1',
    port: defaultPort,
  };
}
