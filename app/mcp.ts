import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { z } from 'zod';
import { json, parseUint } from './chain.ts';
import { createReader } from './reader.ts';

const server = new McpServer({ name: 'routedesk', version: '0.1.0' });
const id = z.string().regex(/^[0-9]{1,78}$/).describe('Decimal order ID');
const readOnly = { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true };

async function result(call: () => Promise<unknown>) {
  try {
    return { content: [{ type: 'text' as const, text: json(await call()) }] };
  } catch (error) {
    return { isError: true, content: [{
      type: 'text' as const,
      text: error instanceof Error && error.constructor === Error ? error.message : 'Could not read RouteDesk state.',
    }] };
  }
}

server.registerTool('pending_reviews', {
  description: 'List requests that need a human review, with the reason and features that influenced the model.',
  inputSchema: z.object({ afterOrderId: id.optional(), limit: z.number().int().min(1).max(100).optional() }).strict(),
  annotations: readOnly,
}, ({ afterOrderId, limit }) => result(() => createReader().pendingReviews(
  parseUint(afterOrderId ?? '0', 'afterOrderId'), limit ?? 25,
)));

server.registerTool('route_explain', {
  description: 'Read the recorded route and recompute which request features changed the model score.',
  inputSchema: z.object({ orderId: id }).strict(),
  annotations: readOnly,
}, ({ orderId }) => result(() => createReader().routeExplain(parseUint(orderId, 'orderId', 1n))));

server.registerTool('order_state', {
  description: 'Read order, route, delivery count, and refund-credit state from Base Sepolia.',
  inputSchema: z.object({ orderId: id }).strict(),
  annotations: readOnly,
}, ({ orderId }) => result(() => createReader().orderState(parseUint(orderId, 'orderId', 1n))));

await server.connect(new StdioServerTransport());
