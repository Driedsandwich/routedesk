#!/usr/bin/env node
import { isHash } from 'viem';
import { json, parseUint } from './chain.ts';
import { createReader } from './reader.ts';
import { measure } from './measure.ts';

const usage = `routedesk queue [afterOrderId] [limit]
routedesk explain <orderId>
routedesk order <orderId>
routedesk measure <orderId> [reactTransactionHash]`;

async function main() {
  const [command, ...args] = process.argv.slice(2);
  if (!command || command === '--help' || command === '-h') {
    console.log(usage);
    return;
  }
  if (command === 'queue' && args.length <= 2) {
    const after = parseUint(args[0] ?? '0', 'afterOrderId');
    const limit = parseUint(args[1] ?? '25', 'limit', 1n);
    if (limit > 100n) throw new Error('limit must be at most 100.');
    console.log(json(await createReader().pendingReviews(after, Number(limit))));
    return;
  }
  if (args.length === 1 && (command === 'explain' || command === 'order')) {
    const id = parseUint(args[0], 'orderId', 1n);
    const reader = createReader();
    console.log(json(await (command === 'explain' ? reader.routeExplain(id) : reader.orderState(id))));
    return;
  }
  if (command === 'measure' && args.length >= 1 && args.length <= 2) {
    const id = parseUint(args[0], 'orderId', 1n);
    if (args[1] && !isHash(args[1])) throw new Error('Use a 32-byte reaction transaction hash.');
    console.log(json(await measure(id, args[1] as `0x${string}` | undefined)));
    return;
  }
  throw new Error(usage);
}

main().catch((error: unknown) => {
  console.error(error instanceof Error && error.constructor === Error ? error.message : 'Could not read RouteDesk state.');
  process.exitCode = 1;
});
