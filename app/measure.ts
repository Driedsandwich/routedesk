import { getAddress, parseEventLogs } from 'viem';
import type { Hash } from 'viem';
import {
  blockRanges, callbackRequestedEvent, deliveryEvent, openBase, openLasna, recoveryEvent, refundEvent, routedEvent,
  saleEvent, vaultAbi,
} from './chain.ts';
import type { Base } from './chain.ts';

async function measureReaction(base: Base, safeBlock: bigint, orderId: bigint, explicitHash?: Hash) {
  if (!explicitHash && !process.env.REACTIVE_FROM_BLOCK) {
    return { reaction: null, reactionStatus: 'not_requested' };
  }
  if (!process.env.LASNA_RPC_URL) return { reaction: null, reactionStatus: 'unavailable' };

  const lasna = openLasna();
  async function findReceipt() {
    await lasna.verify();
    if (explicitHash) return lasna.client.getTransactionReceipt({ hash: explicitHash });
    if (lasna.fromBlock === undefined) return null;

    const latest = await lasna.client.getBlockNumber();
    for (const range of blockRanges(lasna.fromBlock, latest)) {
      const logs = await lasna.client.getLogs({
        ...range, address: lasna.address, event: callbackRequestedEvent,
        args: { orderId, chainId: 84532n }, strict: true,
      });
      const match = logs.find((log) => !log.removed);
      if (match) return lasna.client.getTransactionReceipt({ hash: match.transactionHash });
    }
    return null;
  }

  const receipt = await findReceipt().catch(() => undefined);
  if (!receipt) return { reaction: null, reactionStatus: receipt === null ? 'not_observed' : 'unavailable' };

  const recipient = await base.client.readContract({
    address: base.vault, abi: vaultAbi, functionName: 'callbackRecipient', blockNumber: safeBlock,
  });
  const match = parseEventLogs({ abi: [callbackRequestedEvent], logs: receipt.logs, strict: true }).find((log) =>
    getAddress(log.address) === lasna.address && log.args.orderId === orderId && log.args.chainId === 84532n
      && getAddress(log.args.recipient) === getAddress(recipient) && (log.args.classId === 1 || log.args.classId === 2),
  );
  if (receipt.status !== 'success' || !match) {
    throw new Error('The Lasna receipt has no matching successful CallbackRequested event.');
  }
  return {
    reaction: {
      hash: receipt.transactionHash, blockNumber: receipt.blockNumber, transactionGasUsed: receipt.gasUsed,
      callbackGasLimit: match.args.gasLimit, action: match.args.classId === 1 ? 'refund' : 'redeliver',
    },
    reactionStatus: 'verified',
  };
}

export async function measure(orderId: bigint, reactTransactionHash?: Hash) {
  const base = openBase();
  await base.verify();
  const safe = await base.client.getBlock({ blockTag: 'safe' });
  let saleHash: Hash | undefined;
  let requestHash: Hash | undefined;
  let routeHash: Hash | undefined;
  let destinationHash: Hash | undefined;
  let outcome: { action: 'refund' | 'redeliver'; paidDirectly?: boolean } | undefined;
  let recoveryHash: Hash | undefined;
  for (const range of blockRanges(base.fromBlock, safe.number)) {
    const [sales, requests, routes, refunds, deliveries, recoveries] = await Promise.all([
      base.client.getLogs({ ...range, address: base.vault, event: saleEvent, args: { orderId }, strict: true }),
      base.requests(range.fromBlock, range.toBlock, orderId),
      base.client.getLogs({ ...range, address: base.desk, event: routedEvent, args: { orderId }, strict: true }),
      base.client.getLogs({ ...range, address: base.vault, event: refundEvent, args: { orderId }, strict: true }),
      base.client.getLogs({ ...range, address: base.vault, event: deliveryEvent, args: { orderId }, strict: true }),
      base.client.getLogs({ ...range, address: base.vault, event: recoveryEvent, args: { orderId }, strict: true }),
    ]);
    saleHash ??= sales.find((log) => !log.removed)?.transactionHash;
    requestHash ??= requests.find((log) => !log.removed)?.transactionHash;
    routeHash ??= routes.find((log) => !log.removed)?.transactionHash;
    recoveryHash ??= recoveries.find((log) => !log.removed)?.transactionHash;
    if (!destinationHash) {
      const refunded = refunds.find((log) => !log.removed);
      const redelivered = deliveries.find((log) => !log.removed && log.args.sequence === 2);
      destinationHash = refunded?.transactionHash ?? redelivered?.transactionHash;
      if (refunded) outcome = { action: 'refund', paidDirectly: refunded.args.paidDirectly };
      else if (redelivered) outcome = { action: 'redeliver' };
    }
    if (saleHash && requestHash && routeHash && destinationHash) break;
  }

  async function baseReceipt(hash?: Hash) {
    if (!hash) return null;
    const receipt = await base.client.getTransactionReceipt({ hash });
    const block = await base.client.getBlock({ blockHash: receipt.blockHash });
    return {
      chainId: 84532, hash, blockNumber: block.number, timestamp: block.timestamp,
      transactionGasUsed: receipt.gasUsed, status: receipt.status,
    };
  }

  const [sale, request, route, callback, reaction] = await Promise.all([
    baseReceipt(saleHash), baseReceipt(requestHash), baseReceipt(routeHash), baseReceipt(destinationHash),
    measureReaction(base, safe.number, orderId, reactTransactionHash),
  ]);
  return {
    orderId, baseSafeBlock: safe.number, sale, request, route, ...reaction,
    callback, outcome, destinationExecution: destinationHash ? (recoveryHash === destinationHash ? 'base_recovery' : 'proxy_callback') : null,
    requestToRoutedSeconds: request && route ? route.timestamp - request.timestamp : null,
    routedToCallbackSeconds: route && callback ? callback.timestamp - route.timestamp : null,
  };
}
