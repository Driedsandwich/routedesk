import { mkdir, readFile, rename, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { parseArgs } from 'node:util';
import { setTimeout as sleep } from 'node:timers/promises';
import { createWalletClient, getAddress, http } from 'viem';
import type { Hex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { baseSepolia } from 'viem/chains';
import { blockRanges, deskAbi, env, json, openBase, parseUint } from './chain.ts';
import { infer, modelSha256 } from './model.ts';

async function run() {
  const { values } = parseArgs({ options: { once: { type: 'boolean' } } });
  const base = openBase();
  await base.verify();
  const key = env('ROUTER_PRIVATE_KEY');
  if (!/^0x[\da-fA-F]{64}$/.test(key)) throw new Error('ROUTER_PRIVATE_KEY must be a 0x-prefixed private key.');
  const account = privateKeyToAccount(key as Hex);
  const router = await base.client.readContract({ address: base.desk, abi: deskAbi, functionName: 'router' });
  if (getAddress(router) !== account.address) throw new Error('The key must match the assigned desk router.');
  const wallet = createWalletClient({ chain: baseSepolia, account, transport: http(base.url) });
  const directory = join(process.env.ROUTEDESK_DATA_DIR || '.routedesk', `84532-${base.desk.toLowerCase()}`);
  const cursorPath = join(directory, 'next-block');
  await mkdir(directory, { recursive: true, mode: 0o700 });
  let cursor = base.fromBlock;
  try {
    const saved = parseUint((await readFile(cursorPath, 'utf8')).trim(), 'saved block cursor');
    if (saved > cursor) cursor = saved;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== 'ENOENT') throw error;
  }

  async function saveCursor(next: bigint) {
    const temporary = cursorPath + `.${process.pid}.tmp`;
    await writeFile(temporary, next.toString() + '\n', { mode: 0o600 });
    await rename(temporary, cursorPath);
  }

  async function poll() {
    const safe = await base.client.getBlock({ blockTag: 'safe' });
    for (const { fromBlock, toBlock } of blockRanges(cursor, safe.number)) {
      const logs = await base.requests(fromBlock, toBlock);
      let rangeDone = true;
      for (const log of logs) {
        if (log.removed) continue;
        const { orderId, text } = log.args;
        const [[safeRouted], [, safeOpen]] = await Promise.all([
          base.decision(orderId, safe.number), base.open(orderId, safe.number),
        ]);
        if (safeRouted || !safeOpen) continue;
        rangeDone = false;

        const [[routed], [, open]] = await Promise.all([base.decision(orderId), base.open(orderId)]);
        if (routed || !open) continue;

        const { classId, confidenceBps } = infer(text);
        try {
          const { request } = await base.client.simulateContract({
            account, address: base.desk, abi: deskAbi, functionName: 'route',
            args: [orderId, classId, confidenceBps],
          });
          const hash = await wallet.writeContract(request);
          const receipt = await base.client.waitForTransactionReceipt({ hash, timeout: 60_000 });
          if (receipt.status !== 'success') throw new Error('Routing transaction reverted.');
          console.log(json({ orderId, classId, confidenceBps, modelSha256, routeTransactionHash: hash }));
        } catch (error) {
          // A window may close or another worker may finish the order during submission.
          const [[alreadyRouted], [, stillOpen]] = await Promise.all([base.decision(orderId), base.open(orderId)]);
          if (!alreadyRouted && stillOpen) throw error;
        }
      }
      // Keep requests replayable until their decisions (or expiry) are in the safe view.
      if (rangeDone && fromBlock === cursor) {
        const next = toBlock + 1n;
        await saveCursor(next);
        cursor = next;
      }
    }
  }

  for (;;) {
    try {
      await poll();
    } catch (error) {
      if (values.once) throw error;
      console.error(`Routing cycle failed (${error instanceof Error ? error.name : 'unknown error'}), retrying.`);
    }
    if (values.once) break;
    await sleep(2_000);
  }
}

run().catch((error: unknown) => {
  // RPC errors may include endpoint credentials.
  console.error(error instanceof Error && error.constructor === Error ? error.message : 'Router startup or one-shot run failed.');
  process.exitCode = 1;
});
