// CLI entrypoint for rex-bridge (rex-bridge.v1).

import { formatHelp, parseConfig } from './config.ts';
import { startBridgeServer } from './server.ts';
import { BRIDGE_VERSION, PROTOCOL_VERSION, redactSecrets } from './types.ts';

async function main(): Promise<void> {
  const config = parseConfig(process.argv.slice(2), process.env);

  if (config.help) {
    console.log(formatHelp());
    process.exit(0);
  }

  const running = await startBridgeServer(config);
  const modeLabel = config.demo
    ? config.demoTick
      ? 'demo (tick enabled)'
      : 'demo'
    : config.rexUrl
      ? 'live (ws url)'
      : 'live (unix socket)';

  console.log(
    `[rex-bridge] v${BRIDGE_VERSION} (${PROTOCOL_VERSION}) mode=${modeLabel} listening=${running.url}`
  );

  if (config.allowedHosts.length === 0) {
    console.log(
      '[rex-bridge] no --allowed-hosts (or REX_BRIDGE_TAILNET_HOST) set: only loopback clients ' +
        'can connect. Pass your tailnet host to reach the bridge from a phone.'
    );
  }

  let shuttingDown = false;

  const shutdown = (signal: string) => {
    if (shuttingDown) {
      return;
    }

    shuttingDown = true;
    console.log(`[rex-bridge] received ${signal}, shutting down…`);
    void running
      .stop()
      .then(() => process.exit(0))
      .catch(() => process.exit(1));
  };

  process.on('SIGINT', () => shutdown('SIGINT'));
  process.on('SIGTERM', () => shutdown('SIGTERM'));
}

main().catch((error) => {
  const message = error instanceof Error ? redactSecrets(error.message) : 'startup error';

  console.error(`[rex-bridge] fatal: ${message}`);
  process.exit(1);
});
