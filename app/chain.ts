import { createPublicClient, getAddress, http, parseAbi, parseAbiItem, zeroAddress } from 'viem';
import type { Address, Hash } from 'viem';
import { baseSepolia } from 'viem/chains';

export const deskAbi = parseAbi([
  'function vault() view returns (address)',
  'function router() view returns (address)',
  'function route(uint256 orderId, uint8 classId, uint16 confidence, bytes32 textDigest)',
  'function decisions(uint256 orderId) view returns (bool routed, uint8 classId, uint16 confidence, uint64 routedAt, bool automatic)',
  'function nextRouteAt(address buyer) view returns (uint64)',
  'function requestDigest(uint256 orderId) view returns (bytes32)',
]);
export const vaultAbi = parseAbi([
  'function AUTO_CAP() view returns (uint128)',
  'function callbackRecipient() view returns (address)',
  'function supportOpen(uint256 orderId) view returns (address buyer, bool open, uint128 amount)',
  'function orders(uint256 orderId) view returns (address buyer, uint128 amount, uint64 supportUntil, uint8 status, uint8 deliveries, bytes32 item)',
  'function refundCredit(address buyer) view returns (uint256)',
]);
export const requestEvent = parseAbiItem('event Request(uint256 indexed orderId, string text)');
export const routedEvent = parseAbiItem('event Routed(uint256 indexed orderId, uint8 classId, uint16 confidence, uint64 routedAt, bool automatic)');
export const saleEvent = parseAbiItem('event Sale(uint256 indexed orderId, address indexed buyer, uint128 amount, uint64 supportUntil)');
export const deliveryEvent = parseAbiItem('event Delivery(uint256 indexed orderId, address indexed buyer, bytes32 indexed item, uint8 sequence, uint64 at)');
export const refundEvent = parseAbiItem('event RefundCompleted(uint256 indexed orderId, address indexed buyer, uint128 amount, bool paidDirectly)');
export const recoveryEvent = parseAbiItem('event AutomaticActionRecovered(uint256 indexed orderId, uint8 classId)');
export const reviewEvent = parseAbiItem('event ReviewNeeded(uint256 indexed orderId, uint8 reason, uint8 classId, uint16 confidence)');
export const callbackRequestedEvent = parseAbiItem('event CallbackRequested(uint256 indexed orderId, uint256 indexed chainId, address indexed recipient, uint8 classId, uint64 gasLimit)');
export const reviewReasons = ['model_review', 'low_confidence', 'above_cap', 'missing_sale', 'not_open', 'buyer_cooldown'] as const;

export function env(name: string) {
  const value = process.env[name];
  if (!value) throw new Error(`Set ${name} in the environment.`);
  return value;
}

export function envAddress(name: string): Address {
  const address = getAddress(env(name));
  if (address === zeroAddress) throw new Error(`Set ${name} to a nonzero address.`);
  return address;
}

export function parseUint(value: string, label: string, minimum = 0n) {
  if (!/^[0-9]{1,78}$/.test(value)) throw new Error(`Use a decimal integer for ${label}.`);
  const result = BigInt(value);
  if (result < minimum || result >= 2n ** 256n) throw new Error(`${label} is out of range.`);
  return result;
}

export function json(value: unknown) {
  return JSON.stringify(value, (_key, entry) => typeof entry === 'bigint' ? entry.toString() : entry, 2);
}

export function* blockRanges(from: bigint, to: bigint) {
  const size = 2_000n;
  for (let cursor = from; cursor <= to; cursor += size) {
    yield { fromBlock: cursor, toBlock: cursor + size - 1n < to ? cursor + size - 1n : to };
  }
}

export function openBase() {
  const url = env('BASE_SEPOLIA_RPC_URL');
  const client = createPublicClient({ chain: baseSepolia, transport: http(url), cacheTime: 0 });
  const desk = envAddress('DESK_ADDRESS');
  const vault = envAddress('VAULT_ADDRESS');
  const fromBlock = parseUint(env('DESK_FROM_BLOCK'), 'DESK_FROM_BLOCK');

  async function verify() {
    if (await client.getChainId() !== baseSepolia.id) throw new Error('Base RPC must serve chain 84532.');
    const actualVault = await client.readContract({ address: desk, abi: deskAbi, functionName: 'vault' });
    if (getAddress(actualVault) !== vault) throw new Error('DESK_ADDRESS points to another vault.');
  }

  function requests(fromBlock: bigint, toBlock: bigint, orderId?: bigint) {
    return client.getLogs({ address: desk, event: requestEvent, args: { orderId }, strict: true, fromBlock, toBlock });
  }

  function decision(orderId: bigint, blockNumber?: bigint) {
    return client.readContract({ address: desk, abi: deskAbi, functionName: 'decisions', args: [orderId], blockNumber });
  }

  function open(orderId: bigint, blockNumber?: bigint) {
    return client.readContract({ address: vault, abi: vaultAbi, functionName: 'supportOpen', args: [orderId], blockNumber });
  }

  return { client, url, desk, vault, fromBlock, verify, requests, decision, open };
}

export type Base = ReturnType<typeof openBase>;
export type RequestLog = Awaited<ReturnType<Base['requests']>>[number];

export type ReactiveReview = {
  reason: typeof reviewReasons[number];
  transactionHash: Hash;
  classId: number;
  confidenceBps: number;
};

export function openLasna() {
  const client = createPublicClient({ transport: http(env('LASNA_RPC_URL')), cacheTime: 0 });
  const address = envAddress('REACTIVE_ADDRESS');
  const fromBlock = process.env.REACTIVE_FROM_BLOCK
    ? parseUint(process.env.REACTIVE_FROM_BLOCK, 'REACTIVE_FROM_BLOCK') : undefined;

  async function verify() {
    if (await client.getChainId() !== 5318007) throw new Error('Lasna RPC must serve chain 5318007.');
  }

  return { client, address, fromBlock, verify };
}

export function openReactiveReviews() {
  if (!process.env.REACTIVE_FROM_BLOCK) return;
  const { client, address, fromBlock, verify } = openLasna();
  if (fromBlock === undefined) return;

  return async function observed(orderId?: bigint) {
    const found = new Map<bigint, ReactiveReview>();
    try {
      await verify();
      const latest = await client.getBlockNumber();
      for (const range of blockRanges(fromBlock, latest)) {
        const logs = await client.getLogs({ ...range, address, event: reviewEvent, args: { orderId }, strict: true });
        for (const log of logs) {
          const reason = reviewReasons[log.args.reason];
          if (reason && !log.removed) {
            found.set(log.args.orderId, {
              reason, transactionHash: log.transactionHash, classId: log.args.classId, confidenceBps: log.args.confidence,
            });
          }
        }
      }
    } catch {
      return undefined;
    }
    return found;
  };
}
