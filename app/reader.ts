import { zeroAddress } from 'viem';
import { blockRanges, openBase, openReactiveReviews, vaultAbi } from './chain.ts';
import type { RequestLog, ReactiveReview } from './chain.ts';
import { classes, explain, minimumConfidenceBps } from './model.ts';

const callbackObservationWindow = 600n;
const orderStatuses = ['missing', 'open', 'refunded', 'redelivered', 'settled'] as const;

export function createReader() {
  const base = openBase();
  const reactiveReviews = openReactiveReviews();

  function snapshot() {
    return base.client.getBlock({ blockTag: 'safe', includeTransactions: false });
  }
  type Snapshot = Awaited<ReturnType<typeof snapshot>>;

  async function findRequest(orderId: bigint, at: Snapshot) {
    for (const { fromBlock, toBlock } of blockRanges(base.fromBlock, at.number)) {
      const request = (await base.requests(fromBlock, toBlock, orderId)).find((entry) => !entry.removed);
      if (request) return request;
    }
  }

  function order(orderId: bigint, at: Snapshot) {
    return base.client.readContract({
      address: base.vault, abi: vaultAbi, functionName: 'orders', args: [orderId], blockNumber: at.number,
    });
  }

  async function inspect(orderId: bigint, at: Snapshot, request?: RequestLog, observed?: ReactiveReview, cap?: bigint) {
    const [record, route, amountCap] = await Promise.all([
      order(orderId, at),
      base.decision(orderId, at.number),
      cap ?? base.client.readContract({
        address: base.vault, abi: vaultAbi, functionName: 'AUTO_CAP', blockNumber: at.number,
      }),
    ]);
    const [buyer, amountWei, supportUntil, statusId, deliveries, item] = record;
    const [routed, classId, confidenceBps, routedAt, automatic] = route;
    if (buyer === zeroAddress) return undefined;

    const closedByCallback = statusId === 2 || deliveries === 2;
    const expired = at.timestamp > supportUntil;
    let review: { reason: string; source: string; transactionHash?: string } | undefined;
    if (!closedByCallback && request) {
      if (observed && routed && observed.classId === classId && observed.confidenceBps === confidenceBps) {
        review = { reason: observed.reason, source: 'observed_lasna', transactionHash: observed.transactionHash };
      } else if (routed && classId === 0) {
        review = { reason: 'model_review', source: 'base_policy_projection' };
      } else if (routed && confidenceBps < minimumConfidenceBps) {
        review = { reason: 'low_confidence', source: 'base_policy_projection' };
      } else if (routed && amountWei > amountCap) {
        review = { reason: 'above_cap', source: 'base_policy_projection' };
      } else if (routed && !automatic) {
        review = { reason: 'buyer_cooldown', source: 'base_policy_projection' };
      } else if (routed && (expired || at.timestamp >= routedAt + callbackObservationWindow)) {
        review = { reason: 'callback_unobserved', source: 'base_order_state' };
      } else if (expired && !routed) {
        review = { reason: 'unrouted_at_expiry', source: 'base_order_state' };
      }
    }
    const stage = closedByCallback ? 'callback_executed' : review ? 'pending_review'
      : routed ? 'awaiting_callback' : request ? 'awaiting_route' : 'no_request';
    return {
      orderId, buyer, amountWei, supportUntil, expired, status: orderStatuses[statusId], deliveries, item, stage,
      route: routed ? { classId, class: classes[classId], confidenceBps, routedAt, automatic } : undefined,
      review,
      request: request ? { text: request.args.text, transactionHash: request.transactionHash } : undefined,
    };
  }

  function attribution(state: NonNullable<Awaited<ReturnType<typeof inspect>>>) {
    if (!state.request) return undefined;
    const explanation = explain(state.request.text);
    const matchesRouted = state.route
      ? explanation.classId === state.route.classId && explanation.confidenceBps === state.route.confidenceBps
      : null;
    return {
      source: 'recomputed_from_public_request', matchesRouted,
      // Suppress the feature ranking if the currently loaded weights disagree with the recorded decision.
      result: matchesRouted === false ? undefined : explanation,
    };
  }

  return {
    async pendingReviews(afterOrderId: bigint, limit: number) {
      await base.verify();
      const at = await snapshot();
      const [observed, cap] = await Promise.all([
        reactiveReviews?.(),
        base.client.readContract({ address: base.vault, abi: vaultAbi, functionName: 'AUTO_CAP', blockNumber: at.number }),
      ]);
      const requests: RequestLog[] = [];
      for (const { fromBlock, toBlock } of blockRanges(base.fromBlock, at.number)) {
        for (const log of await base.requests(fromBlock, toBlock)) {
          if (!log.removed && log.args.orderId > afterOrderId) requests.push(log);
        }
      }
      requests.sort((a, b) => a.args.orderId < b.args.orderId ? -1 : a.args.orderId > b.args.orderId ? 1 : 0);
      const reviews = [];
      for (const request of requests) {
        const id = request.args.orderId;
        const state = await inspect(id, at, request, observed?.get(id), cap);
        if (state?.review) reviews.push({ ...state, explanation: attribution(state) });
        if (reviews.length > limit) break;
      }
      const items = reviews.slice(0, limit);
      return {
        baseSafeBlock: at.number, reactiveLogsConfigured: Boolean(reactiveReviews), reactiveLogsAvailable: Boolean(observed), items,
        nextAfterOrderId: reviews.length > limit ? items.at(-1)?.orderId : null,
      };
    },
    async routeExplain(orderId: bigint) {
      const state = await this.orderState(orderId);
      return state && { orderId, route: state.route, review: state.review, explanation: attribution(state) };
    },
    async orderState(orderId: bigint) {
      await base.verify();
      const at = await snapshot();
      const [request, observed] = await Promise.all([findRequest(orderId, at), reactiveReviews?.(orderId)]);
      const state = await inspect(orderId, at, request, observed?.get(orderId));
      if (!state) return null;
      const accountRefundCreditWei = await base.client.readContract({
        address: base.vault, abi: vaultAbi, functionName: 'refundCredit', args: [state.buyer], blockNumber: at.number,
      });
      return { ...state, accountRefundCreditWei, baseSafeBlock: at.number };
    },
  };
}
