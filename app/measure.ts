import { createPublicClient, decodeFunctionData, getAddress, http, parseAbi, parseEventLogs } from 'viem';
import type { Hash } from 'viem';
import {
  blockRanges, callbackEvent, deliveryEvent, envAddress, openBase, recoveryEvent, refundEvent, routedEvent, saleEvent,
} from './chain.ts';

const functions = parseAbi([
  'function refund(address rvmId, uint256 orderId)',
  'function redeliver(address rvmId, uint256 orderId)',
]);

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

  let reaction = null;
  const vmRpc = process.env.VM_REVIEW_RPC_URL || process.env.LASNA_RPC_URL;
  const receipt = reactTransactionHash && vmRpc
    ? await createPublicClient({ transport: http(vmRpc) }).getTransactionReceipt({ hash: reactTransactionHash })
        .catch(() => undefined)
    : undefined;
  if (receipt) {
    const emitter = process.env.VM_REVIEW_ADDRESS ? envAddress('VM_REVIEW_ADDRESS') : envAddress('REACTIVE_ADDRESS');
    const logs = parseEventLogs({ abi: [callbackEvent], logs: receipt.logs, strict: true });
    const match = logs.find((log) => {
      if (getAddress(log.address) !== emitter || log.args.chainId !== 84532n
          || getAddress(log.args.target) !== base.vault) return false;
      try {
        return decodeFunctionData({ abi: functions, data: log.args.payload }).args[1] === orderId;
      } catch {
        return false;
      }
    });
    if (!match) throw new Error('The supplied reaction receipt has no matching Callback event.');
    reaction = {
      hash: receipt.transactionHash, blockNumber: receipt.blockNumber, transactionGasUsed: receipt.gasUsed,
      callbackGasLimit: match.args.gasLimit, action: decodeFunctionData({ abi: functions, data: match.args.payload }).functionName,
    };
  }

  const [sale, request, route, callback] = await Promise.all(
    [saleHash, requestHash, routeHash, destinationHash].map(baseReceipt),
  );
  return {
    orderId, baseSafeBlock: safe.number, sale, request, route, reaction,
    reactionStatus: reaction ? 'verified' : reactTransactionHash ? 'unavailable' : 'not_requested',
    callback, outcome, destinationExecution: destinationHash ? (recoveryHash === destinationHash ? 'base_recovery' : 'proxy_callback') : null,
    requestToRoutedSeconds: request && route ? route.timestamp - request.timestamp : null,
    routedToCallbackSeconds: route && callback ? callback.timestamp - route.timestamp : null,
  };
}
