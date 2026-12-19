import type { FastifyInstance } from "fastify";
import type { SwarmStatus, SwarmWorkspaceMode } from "../acp/types.js";
import type { SwarmManager } from "../swarm/manager.js";

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function isOptionalString(value: unknown): value is string | undefined {
  return value === undefined || typeof value === "string";
}

function isOptionalNullableString(value: unknown): value is string | null | undefined {
  return value === undefined || value === null || typeof value === "string";
}

export function registerSwarmRoutes(
  app: FastifyInstance,
  swarmManager: SwarmManager
): void {
  app.get("/api/swarms", async () => ({
    swarms: swarmManager.listSwarms(),
  }));

  app.post<{
    Body: {
      title?: string;
      cwd?: string;
      coordinatorAgentId?: string;
      coordinatorModelId?: string | null;
      defaultWorkerAgentId?: string;
      defaultWorkerModelId?: string | null;
    };
  }>("/api/swarms", async (req, reply) => {
    if (req.body !== undefined && req.body !== null && !isPlainObject(req.body)) {
      return reply.code(400).send({ error: "Invalid request body" });
    }
    const body = isPlainObject(req.body) ? (req.body as Record<string, unknown>) : {};
    if (
      !isOptionalString(body.title) ||
      !isOptionalString(body.cwd) ||
      !isOptionalString(body.coordinatorAgentId) ||
      !isOptionalNullableString(body.coordinatorModelId) ||
      !isOptionalString(body.defaultWorkerAgentId) ||
      !isOptionalNullableString(body.defaultWorkerModelId)
    ) {
      return reply.code(400).send({ error: "Invalid swarm field type" });
    }
    const result = await swarmManager.createSwarm({
      title: body.title,
      cwd: body.cwd,
      coordinatorAgentId: body.coordinatorAgentId,
      coordinatorModelId: body.coordinatorModelId,
      defaultWorkerAgentId: body.defaultWorkerAgentId,
      defaultWorkerModelId: body.defaultWorkerModelId,
    });
    return reply.code(201).send(result);
  });

  app.get<{ Params: { id: string } }>("/api/swarms/:id", async (req, reply) => {
    const detail = swarmManager.getSwarm(req.params.id);
    if (!detail) {
      return reply.code(404).send({ error: "Swarm not found" });
    }
    return detail;
  });

  app.patch<{
    Params: { id: string };
    Body: {
      title?: string;
      status?: SwarmStatus;
      defaultWorkerAgentId?: string;
      defaultWorkerModelId?: string | null;
    };
  }>("/api/swarms/:id", async (req, reply) => {
    if (!isPlainObject(req.body)) {
      return reply.code(400).send({ error: "Invalid request body" });
    }
    const body = req.body as Record<string, unknown>;
    if (
      !isOptionalString(body.title) ||
      !isOptionalString(body.status) ||
      !isOptionalString(body.defaultWorkerAgentId) ||
      !isOptionalNullableString(body.defaultWorkerModelId)
    ) {
      return reply.code(400).send({ error: "Invalid swarm patch field type" });
    }
    const swarm = swarmManager.updateSwarm(req.params.id, {
      title: body.title,
      status: body.status as SwarmStatus | undefined,
      defaultWorkerAgentId: body.defaultWorkerAgentId,
      defaultWorkerModelId: body.defaultWorkerModelId,
    });
    return { swarm };
  });

  app.post<{
    Params: { id: string };
    Body: {
      name?: string;
      brief?: string;
      agentId?: string;
      modelId?: string | null;
      workspace?: SwarmWorkspaceMode;
    };
  }>("/api/swarms/:id/workers", async (req, reply) => {
    if (!isPlainObject(req.body)) {
      return reply.code(400).send({ error: "Invalid request body" });
    }
    const body = req.body as Record<string, unknown>;
    if (
      !isOptionalString(body.name) ||
      !isOptionalString(body.brief) ||
      !isOptionalString(body.agentId) ||
      !isOptionalNullableString(body.modelId) ||
      !isOptionalString(body.workspace)
    ) {
      return reply.code(400).send({ error: "Invalid worker field type" });
    }
    const result = await swarmManager.addWorker(req.params.id, {
      name: body.name ?? "",
      brief: body.brief ?? "",
      agentId: body.agentId,
      modelId: body.modelId,
      workspace: body.workspace as SwarmWorkspaceMode | undefined,
      sender: "coordinator",
    });
    return reply.code(201).send(result);
  });

  app.post<{
    Params: { id: string };
    Body: { text?: string };
  }>("/api/swarms/:id/board", async (req, reply) => {
    if (!isPlainObject(req.body)) {
      return reply.code(400).send({ error: "Invalid request body" });
    }
    const body = req.body as Record<string, unknown>;
    if (!isOptionalString(body.text)) {
      return reply.code(400).send({ error: "text must be a string" });
    }
    const result = await swarmManager.postBoard(req.params.id, {
      sender: "user",
      text: body.text ?? "",
    });
    return reply.code(201).send(result);
  });

  app.post<{
    Params: { id: string; name: string };
    Body: { removeWorktree?: boolean };
  }>("/api/swarms/:id/workers/:name/kill", async (req, reply) => {
    if (req.body !== undefined && req.body !== null && !isPlainObject(req.body)) {
      return reply.code(400).send({ error: "Invalid request body" });
    }
    const body = isPlainObject(req.body) ? (req.body as Record<string, unknown>) : {};
    if (body.removeWorktree !== undefined && typeof body.removeWorktree !== "boolean") {
      return reply.code(400).send({ error: "removeWorktree must be a boolean" });
    }
    const removeWorktree = body.removeWorktree !== undefined ? body.removeWorktree : true;
    return swarmManager.killWorker(req.params.id, req.params.name, { removeWorktree });
  });

  app.delete<{ Params: { id: string } }>("/api/swarms/:id", async (req, reply) => {
    const ok = await swarmManager.deleteSwarm(req.params.id);
    if (!ok) {
      return reply.code(404).send({ error: "Swarm not found" });
    }
    return { ok: true };
  });
}
