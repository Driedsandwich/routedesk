import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { test } from 'node:test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import {
  decodeFunctionData, encodeAbiParameters, encodeEventTopics, encodeFunctionResult, toHex, zeroAddress,
} from 'viem';
import type { AbiEvent, Address, Hex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import {
  callbackRequestedEvent, deskAbi, refundEvent, requestEvent, reviewEvent, routedEvent, saleEvent, vaultAbi,
} from './chain.ts';
import { infer } from './model.ts';

const desk = '0x0000000000000000000000000000000000000123';
const vault = '0x0000000000000000000000000000000000000234';
const buyer = '0x0000000000000000000000000000000000000345';
const reactive = '0x0000000000000000000000000000000000000456';
const callback = '0x0000000000000000000000000000000000000567';
const key = `0x${'01'.repeat(32)}` as const;
const router = privateKeyToAccount(key).address;
const hash = `0x${'02'.repeat(32)}` as const;
const block = {
  number: '0x14', timestamp: '0x6553f100', hash, parentHash: hash, nonce: '0x0000000000000000',
  gasLimit: '0x1000000', gasUsed: '0x0', size: '0x100', transactions: [], uncles: [], miner: buyer,
};
const item = toHex('digital-postcard', { size: 32 });
const samples = [
  { id: 1n, amount: 1_000_000_000_000_000n, text: 'Can I have a refund or can you send another copy?', status: 1, automatic: false },
  { id: 2n, amount: 10_000_000_000_000_001n, text: 'Could you put the purchase money back in my account?', status: 1, automatic: false },
  { id: 3n, amount: 1_000_000_000_000_000n, text: 'Could you share a new link to my purchase?', status: 1, automatic: true },
  { id: 4n, amount: 1_000_000_000_000_000n, text: 'Could you put the purchase money back in my account?', status: 2, automatic: true },
  { id: 5n, amount: 1_000_000_000_000_000n, text: 'Could you share a new link to my purchase?', status: 1, automatic: false },
];
const rpcMethods = new Set<string>();

function syntheticLog<T extends AbiEvent>(event: T, address: Address, orderId: bigint, data: Hex) {
  return {
    address,
    topics: encodeEventTopics({ abi: [event] as readonly AbiEvent[], eventName: event.name, args: { orderId } }),
    data,
    blockHash: hash, blockNumber: '0x10', logIndex: toHex(orderId),
    transactionHash: hash, transactionIndex: '0x0', removed: false,
  };
}

function callbackLog(recipient: Address) {
  const log = syntheticLog(callbackRequestedEvent, reactive, 4n, encodeAbiParameters(
    [{ type: 'uint8' }, { type: 'uint64' }], [1, 1_000_000n],
  ));
  return {
    ...log, topics: encodeEventTopics({
      abi: [callbackRequestedEvent], args: { orderId: 4n, chainId: 84532n, recipient },
    }),
  };
}

function reply(method: string, params: Record<string, unknown>[], path?: string) {
  rpcMethods.add(method);
  const lasna = path !== '/';
  if (method === 'eth_chainId') return toHex(lasna ? 5318007 : 84532);
  if (method === 'eth_blockNumber') return '0x19';
  if (method === 'eth_getBlockByNumber' || method === 'eth_getBlockByHash') return block;
  if (method === 'eth_getTransactionReceipt') {
    return {
      transactionHash: hash, blockHash: hash, blockNumber: block.number, from: buyer, to: vault,
      gasUsed: '0x12345', cumulativeGasUsed: '0x12345', effectiveGasPrice: '0x1', status: '0x1',
      contractAddress: null, logs: lasna ? [callbackLog(path === '/wrong-recipient' ? vault : callback)] : [],
      transactionIndex: '0x0', type: '0x2',
    };
  }
  if (method === 'eth_getLogs') {
    const filter = params[0];
    const [topic, selected] = filter.topics as (Hex | null)[];
    const matches = (event: AbiEvent) => encodeEventTopics({ abi: [event] })[0] === topic;
    const list = samples.filter(({ id }) => !selected || BigInt(selected) === id);
    if (filter.address === desk && matches(requestEvent)) {
      return list.map(({ id, text }) => syntheticLog(
        requestEvent, desk, id, encodeAbiParameters([{ type: 'string' }], [text]),
      ));
    }
    if (filter.address === desk && matches(routedEvent)) {
      return list.map(({ id, text, automatic }) => {
        const { classId, confidenceBps } = infer(text);
        return syntheticLog(routedEvent, desk, id, encodeAbiParameters(
          [{ type: 'uint8' }, { type: 'uint16' }, { type: 'uint64' }, { type: 'bool' }],
          [classId, confidenceBps, 1_700_000_000n, automatic],
        ));
      });
    }
    if (filter.address === vault && matches(saleEvent)) {
      return list.map(({ id, amount }) => {
        const log = syntheticLog(saleEvent, vault, id, encodeAbiParameters(
          [{ type: 'uint128' }, { type: 'uint64' }], [amount, 1_700_003_600n],
        ));
        log.topics[2] = toHex(BigInt(buyer), { size: 32 });
        return log;
      });
    }
    if (filter.address === vault && matches(refundEvent)) {
      return list.filter(({ status }) => status === 2).map(({ id, amount }) => {
        const log = syntheticLog(refundEvent, vault, id, encodeAbiParameters(
          [{ type: 'uint128' }, { type: 'bool' }], [amount, false],
        ));
        log.topics[2] = toHex(BigInt(buyer), { size: 32 });
        return log;
      });
    }
    if (lasna && filter.address === reactive && matches(reviewEvent)) {
      return list.filter(({ id }) => id === 3n).map(({ id, text }) => {
        const { classId, confidenceBps } = infer(text);
        return syntheticLog(reviewEvent, reactive, id, encodeAbiParameters(
          [{ type: 'uint8' }, { type: 'uint8' }, { type: 'uint16' }], [3, classId, confidenceBps],
        ));
      });
    }
    if (lasna && filter.address === reactive && matches(callbackRequestedEvent)) {
      return list.some(({ id }) => id === 4n) ? [callbackLog(callback)] : [];
    }
    return [];
  }
  if (method === 'eth_call') {
    const { to, data } = params[0] as { to: Address; data: Hex };
    if (to === desk) {
      const decoded = decodeFunctionData({ abi: deskAbi, data });
      if (decoded.functionName === 'vault') return encodeFunctionResult({ abi: deskAbi, functionName: 'vault', result: vault });
      if (decoded.functionName === 'router') return encodeFunctionResult({ abi: deskAbi, functionName: 'router', result: router });
      if (decoded.functionName === 'decisions') {
        const row = samples.find(({ id }) => id === decoded.args[0]);
        const prediction = row && infer(row.text);
        return encodeFunctionResult({
          abi: deskAbi, functionName: 'decisions',
          result: prediction ? [true, prediction.classId, prediction.confidenceBps, 1_700_000_000n, row.automatic]
            : [false, 0, 0, 0n, false],
        });
      }
    }
    if (to === vault) {
      const decoded = decodeFunctionData({ abi: vaultAbi, data });
      if (decoded.functionName === 'AUTO_CAP') {
        return encodeFunctionResult({ abi: vaultAbi, functionName: 'AUTO_CAP', result: 10_000_000_000_000_000n });
      }
      if (decoded.functionName === 'callbackRecipient') {
        return encodeFunctionResult({ abi: vaultAbi, functionName: 'callbackRecipient', result: callback });
      }
      if (decoded.functionName === 'orders') {
        const row = samples.find(({ id }) => id === decoded.args[0]);
        return encodeFunctionResult({
          abi: vaultAbi, functionName: 'orders',
          result: row ? [buyer, row.amount, 1_700_003_600n, row.status, 1, item] : [zeroAddress, 0n, 0n, 0, 0, item],
        });
      }
      if (decoded.functionName === 'refundCredit') {
        return encodeFunctionResult({ abi: vaultAbi, functionName: 'refundCredit', result: samples[3].amount });
      }
      if (decoded.functionName === 'supportOpen') {
        const row = samples.find(({ id }) => id === decoded.args[0]);
        return encodeFunctionResult({
          abi: vaultAbi, functionName: 'supportOpen',
          result: row ? [buyer, row.status === 1, row.amount] : [zeroAddress, false, 0n],
        });
      }
    }
  }
  throw new Error(`Unexpected mock request ${method}`);
}

const exec = promisify(execFile);
const cli = fileURLToPath(new URL('./cli.ts', import.meta.url));
const mcp = fileURLToPath(new URL('./mcp.ts', import.meta.url));
const routerApp = fileURLToPath(new URL('./router.ts', import.meta.url));

test('CLI, stdio MCP, and the router checkpoint read simulated Base state without sending transactions', async (t) => {
  const rpc = createServer(async (req, res) => {
    let input = '';
    for await (const chunk of req) input += chunk;
    const { id, method, params = [] } = JSON.parse(input);
    let response;
    try {
      if (req.url === '/unavailable' && method === 'eth_getLogs') throw Error('Lasna logs unavailable');
      response = {
        id, jsonrpc: '2.0',
        result: req.url === '/unavailable' && method === 'eth_getTransactionReceipt' ? null : reply(method, params, req.url),
      };
    } catch (error) {
      response = { id, jsonrpc: '2.0', error: { code: -32603, message: String(error) } };
    }
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify(response));
  });
  await new Promise<void>((resolve) => rpc.listen(0, '127.0.0.1', resolve));
  t.after(() => { rpc.closeAllConnections(); rpc.close(); });
  const address = rpc.address();
  assert.ok(address && typeof address === 'object');
  const url = `http://127.0.0.1:${address.port}`;
  const readEnv = {
    BASE_SEPOLIA_RPC_URL: url, DESK_ADDRESS: desk, VAULT_ADDRESS: vault, DESK_FROM_BLOCK: '10', PATH: process.env.PATH ?? '',
  };
  const queue = JSON.parse((await exec(process.execPath, [cli, 'queue', '0', '1'], { env: readEnv })).stdout);
  assert.equal(queue.items[0].review.reason, 'model_review');
  assert.equal(queue.items[0].explanation.matchesRouted, true);
  assert.equal(queue.items[0].explanation.result.class, 'review');
  assert.equal(queue.nextAfterOrderId, '1');
  const liveEnv = { ...readEnv, LASNA_RPC_URL: url + '/lasna', REACTIVE_ADDRESS: reactive, REACTIVE_FROM_BLOCK: '10' };
  const lasnaUnavailable = { ...liveEnv, LASNA_RPC_URL: url + '/unavailable' };
  const fallbackQueue = JSON.parse((await exec(process.execPath, [cli, 'queue'], {
    env: lasnaUnavailable,
  })).stdout);
  assert.equal(fallbackQueue.reactiveLogsConfigured, true);
  assert.equal(fallbackQueue.reactiveLogsAvailable, false);
  assert.deepEqual(
    fallbackQueue.items.map(({ review }: { review: { reason: string } }) => review.reason),
    ['model_review', 'above_cap', 'buyer_cooldown'],
  );
  const measurement = JSON.parse((await exec(process.execPath, [cli, 'measure', '4'], { env: readEnv })).stdout);
  for (const step of ['sale', 'request', 'route', 'callback']) {
    assert.equal(measurement[step].hash, hash);
    assert.equal(measurement[step].transactionGasUsed, '74565');
  }
  assert.deepEqual(measurement.outcome, { action: 'refund', paidDirectly: false });
  assert.equal(measurement.routedToCallbackSeconds, '0');
  const fallbackMeasurement = JSON.parse((await exec(process.execPath, [cli, 'measure', '4', hash], {
    env: lasnaUnavailable,
  })).stdout);
  assert.equal(fallbackMeasurement.reactionStatus, 'unavailable');
  assert.equal(fallbackMeasurement.reaction, null);
  assert.equal(fallbackMeasurement.callback.hash, measurement.callback.hash);
  assert.equal(measurement.reactionStatus, 'not_requested');
  const observedMeasurement = JSON.parse((await exec(process.execPath, [cli, 'measure', '4'], { env: liveEnv })).stdout);
  assert.equal(observedMeasurement.reactionStatus, 'verified');
  assert.deepEqual(observedMeasurement.reaction, {
    hash, blockNumber: '20', transactionGasUsed: '74565', callbackGasLimit: '1000000', action: 'refund',
  });
  const byHash = JSON.parse((await exec(process.execPath, [cli, 'measure', '4', hash], { env: liveEnv })).stdout);
  assert.deepEqual(byHash.reaction, observedMeasurement.reaction);
  const withoutCallback = JSON.parse((await exec(process.execPath, [cli, 'measure', '3'], { env: liveEnv })).stdout);
  assert.equal(withoutCallback.reactionStatus, 'not_observed');
  await assert.rejects(exec(process.execPath, [cli, 'measure', '4', hash], {
    env: { ...liveEnv, LASNA_RPC_URL: url + '/wrong-recipient' },
  }), /no matching successful CallbackRequested event/);

  const client = new Client({ name: 'routedesk-test', version: '1.0.0' });
  const transport = new StdioClientTransport({
    command: process.execPath, args: [mcp],
    env: liveEnv,
  });
  await client.connect(transport);
  t.after(async () => { await client.close(); });
  const tools = (await client.listTools()).tools;
  assert.deepEqual(tools.map((tool) => tool.name).sort(), ['order_state', 'pending_reviews', 'route_explain']);
  assert.ok(tools.every((tool) => tool.annotations?.readOnlyHint));
  async function call(name: string, args: Record<string, string | number>) {
    const result = await client.callTool({ name, arguments: args });
    assert.equal(result.isError, undefined);
    const content = result.content;
    assert.ok(Array.isArray(content) && content[0]?.type === 'text');
    return JSON.parse(content[0].text);
  }
  const next = await call('pending_reviews', { afterOrderId: '1' });
  assert.deepEqual(
    next.items.map((row: { review: { reason: string } }) => row.review.reason), ['above_cap', 'missing_sale', 'buyer_cooldown'],
  );
  assert.equal(next.items[1].review.source, 'observed_lasna');
  const explanation = await call('route_explain', { orderId: '3' });
  assert.equal(explanation.explanation.matchesRouted, true);
  assert.equal(explanation.explanation.result.class, 'redeliver');
  const order = await call('order_state', { orderId: '4' });
  assert.equal(order.stage, 'callback_executed');
  assert.equal(order.status, 'refunded');
  assert.equal(order.accountRefundCreditWei, samples[3].amount.toString());

  const data = await mkdtemp(join(tmpdir(), 'routedesk-test-'));
  t.after(() => rm(data, { recursive: true, force: true }));
  const daemonEnv = { ...readEnv, ROUTER_PRIVATE_KEY: key, ROUTEDESK_DATA_DIR: data };
  await exec(process.execPath, [routerApp, '--once'], { env: daemonEnv });
  await exec(process.execPath, [routerApp, '--once'], { env: daemonEnv });
  assert.equal(await readFile(join(data, `84532-${desk}`, 'next-block'), 'utf8'), '21\n');
  await exec(process.execPath, [routerApp, '--once'], { env: { ...daemonEnv, ROUTER_CONFIRMATION_DEPTH: '2' } });
  assert.equal(await readFile(join(data, `84532-${desk}-latest-2`, 'next-block'), 'utf8'), '21\n');
  assert.ok(![...rpcMethods].some((method) => method.startsWith('eth_send')));
});
