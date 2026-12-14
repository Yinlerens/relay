import { createRelayServer } from "./app.js";
import { loadAgentProfiles, loadConfig } from "./config.js";

async function main(): Promise<void> {
  const config = loadConfig();
  const agents = loadAgentProfiles(config.agentsConfigPath);
  const server = await createRelayServer(config, agents, {
    logger: { level: process.env.RELAY_LOG_LEVEL || "warn" },
  });

  let closing = false;
  const shutdown = async (signal: string) => {
    if (closing) return;
    closing = true;
    const forceTimer = setTimeout(() => {
      console.error(`Relay shutdown timed out after ${signal}; forcing exit`);
      process.exit(1);
    }, 15_000);
    forceTimer.unref();

    try {
      await server.close();
      clearTimeout(forceTimer);
      process.exit(0);
    } catch (err) {
      clearTimeout(forceTimer);
      console.error(`Relay shutdown error after ${signal}:`, err);
      process.exit(1);
    }
  };

  process.on("SIGINT", () => {
    void shutdown("SIGINT");
  });
  process.on("SIGTERM", () => {
    void shutdown("SIGTERM");
  });

  const { host, port } = await server.listen();
  console.log(`Relay listening on http://${host}:${port}`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
