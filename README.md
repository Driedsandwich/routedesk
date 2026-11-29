# RouteDesk

RouteDesk helps a small digital shop sort short buyer requests into refunds, redelivery, and human review. Buyers with a merchant-granted purchase allowance buy a listed digital item using Base Sepolia ETH and submit one request per order. A small local neural network reads the message and publishes its classification and score. A Reactive contract checks that decision against the mirrored sale before it can trigger a refund or record a second delivery. The shop can inspect review cases and the features that influenced the score through the CLI or MCP.

## Why Reactive

The router turns text into a signed `Routed` event. The Reactive contract subscribes to that event and the vault's sale and state events. Its ReactVM instance keeps the order mirror, checks the amount, confidence, and buyer allowance for automation, and emits either an authenticated callback instruction or a review event. The Base vault accepts these actions through the configured callback proxy and the deployer's RVM ID. A cron job, keeper, or external bot would have to replace that event delivery, stateful policy execution, and callback authorization with an infrastructure and trust model of its own. The only off-chain writer in this design is the router, whose privileged permission is submitting classifications to its desk.

```mermaid
flowchart LR
    Buyer((Buyer))
    Shop((Shop))
    subgraph BaseSepolia[Base Sepolia]
        Desk[RequestDesk]
        Vault[SaleVault]
        Funds[PurchaseEscrow]
        Proxy[Reactive callback proxy]
        Desk -- buyer and state check --> Vault
        Vault --- Funds
    end
    subgraph Local[Local processes]
        Router[Router with NumPy-trained MLP weights]
        Reader[Read-only CLI and MCP]
    end
    subgraph Reactive[Lasna and ReactVM]
        RN[Lasna subscription instance]
        VM[ReactVM order mirror and policy]
        Review[ReviewNeeded event]
        RN --> VM
        VM --> Review
    end
    Buyer -->|Buy| Vault
    Buyer -->|Order ID and request text| Desk
    Desk -->|Request| Router
    Router -->|Submit decision| Desk
    Desk -->|Routed| RN
    Vault -->|Sale and StateChanged| RN
    VM -->|Callback instruction| Proxy
    Proxy -->|refund or redeliver| Vault
    Funds -->|Refund payout or claim| Buyer
    Desk --> Reader
    Vault --> Reader
    Review -. Optional ReactVM log feed .-> Reader
    Reader --> Shop
```

## Contract policy

- The merchant links the vault to its desk once and grants each demo buyer a finite number of purchases. Each sale consumes one purchase, including sales later refunded. The buyer can post one request per order. Text must be 1–240 printable ASCII bytes with at least one letter. Requests, routing, and callbacks are permitted through the purchase's seven-day deadline, inclusive, using Base Sepolia timestamps.
- Only the assigned router can publish a decision for a requested, open order. It signs the request text's hash with the decision and can route at most once every ten seconds per buyer. `Routed` records class, confidence, Base timestamp, and whether the desk reserved the order for automation. The class IDs are `0` review, `1` refund, and `2` redelivery, and the score is in basis points from 0 to 10,000.
- ReactVM uses exact chain, emitter, and topic filters. It requires a mirrored open sale of at most 0.01 ETH, an action class, and a score of at least 8,500. The desk reserves at most one automatic action per buyer per UTC day, using the Base route timestamp. ReactVM independently enforces the same daily cap and sends extra otherwise eligible decisions to review. Replaying a route has no effect. The `orders` getter on the Lasna network instance reads zero-valued entries. The order mirror is populated by events in ReactVM.
- The proxy rewrites the first callback argument to the RVM ID. Both proxy authentication and `rvmIdOnly` are required. The vault checks the recorded automatic action, amount cap, deadline, and order state. Each callback allows 1,000,000 gas. Refunds go to the buyer. If direct payout fails, the buyer can withdraw the credited amount with `claimRefund(address)`.
- After the seven-day window, anyone can call `recoverAutomaticAction(orderId)` on Base to carry out a reserved refund or redelivery whose order is still open. This uses the recorded decision and the same single-action checks. Merchant settlement is blocked while such an action is pending. After redelivery, the merchant can settle the purchase. Open orders with no automatic reservation can also settle after the window. Purchase funds are isolated from callback service billing.

## Install and verify locally

Use Linux amd64, Foundry (tested with 1.10.0), Node 22.18+ (tested with 26.13.0), and Python with NumPy for training and evaluation (tested with Python 3.14 and NumPy 2.5.5). Run from the repository root.

```sh
mkdir -p .tmp .tools
export TMPDIR="$PWD/.tmp"
curl -fsSL 'https://raw.githubusercontent.com/ethereum/solc-bin/gh-pages/linux-amd64/solc-linux-amd64-v0.8.28+commit.7893614a' \
  -o .tools/solc-0.8.28
chmod +x .tools/solc-0.8.28
forge install Reactive-Network/reactive-lib@v0.1.1 --no-git
forge test --use "$PWD/.tools/solc-0.8.28" -vv
npm ci --cache "$PWD/.tmp/npm"
npm run check
npm test
```

`foundry.toml` pins Solidity 0.8.28. With a writable compiler cache, `forge test -vv` can resolve that version on its own. The `--use` command above uses the local binary when the home directory is read-only. Forge tests feed contract logs into the official library's `LogRecord` and match mock subscriptions. The proxy mock rewrites the callback address argument, subtracts a configurable gas overhead, and calls `pay()` after successful delivery. The mock gas overhead and fee are test inputs. The invariant runs randomized purchases, callbacks, claims, and settlements and checks escrow liabilities, credits, and action caps. The Node tests compare every NumPy prediction and score with the runtime and exercise the CLI, MCP stdio, and router checkpoint against a local JSON-RPC fixture.

```sh
python3 model/train.py
# With NumPy already installed, regenerate weights and the recorded evaluation:
OPENBLAS_NUM_THREADS=1 python3 model/train.py --train --save-report
python3 model/corpus.py train
python3 model/corpus.py test
```

See `model/requirements.txt` for the NumPy pin. The router uses no Python service, external inference API, or LLM. The model is a binary bag of 805 word unigrams and bigrams, a 24-unit ReLU hidden layer, and three softmax outputs. The 1,008 training rows (168 base sentences × 6 surface variants) yield 672 distinct token sequences. The corpus includes paraphrases, unrelated messages, negation, and conflicting requests. The 60 evaluation sentences are distinct from the training rows after tokenization. The same evaluation set was inspected during development, so these are held-out sentence results, with no claim of a blind or real-world evaluation.

| Classifier on the same 60 synthetic examples | Correct | Accuracy |
| --- | ---: | ---: |
| Neural network argmax | 56/60 | 93.3% |
| Neural network with the 8,500-bp review threshold | 52/60 | 86.7% |
| Whole-word keyword baseline | 19/60 | 31.7% |

The threshold sent all 20 labeled review examples and 8 of 40 action examples to review. The benchmark omits purchase amount because it measures the text classifier. The keyword baseline recognizes eight whole words for refund/reimbursement and resend/redelivery/reissue, then chooses review if both or neither family matches. Many evaluation action paraphrases were written to avoid those trigger words. The baseline correctly classified 6 of the 40 action examples. Its exact mapping, per-sentence predictions, and confusion matrices are in `model/train.py` and `model/benchmark.json`.

## Deploy on the requested testnets

Use the chain IDs and addresses in `config/chains.json`. The supplied network check lists Base Sepolia (84532), Ethereum Sepolia (11155111), Unichain Sepolia (1301), and Lasna (5318007) as supported origins and destinations. RouteDesk uses Base Sepolia as both origin and destination, with subscriptions on Lasna. The supplied check reports Lasna code at both `0x0000000000000000000000000000000000fffFfF` and `0x8888888888888888888888888888888888888888`. Deployment checks the first address, which is the pinned library's system contract. The library's own `detectVm` determines the execution context. Current code on public RPCs, live gas prices, and funding requirements are unverified.

1. Export `BASE_SEPOLIA_RPC_URL`, `LASNA_RPC_URL`, `DEPLOYER_PRIVATE_KEY`, and `ROUTER_ADDRESS`. Use the **same deployer** on both chains so the vault is bound to that RVM ID. Fund the deployer with Base Sepolia ETH and Lasna lREACT. Give the separate router account Base Sepolia ETH and expose its key only to the router process. Give each demo buyer Base Sepolia ETH for the purchase and gas. The Base Sepolia lREACT faucet address is in `config/chains.json`.

2. Export `VAULT_TOPUP` and `REACTIVE_TOPUP` as integer wei amounts for constructor funding. They default to zero. Deploy the Base vault and desk, link them, and record `VAULT_ADDRESS`, `DESK_ADDRESS`, and `DESK_FROM_BLOCK` from the Base broadcast. Use the earliest block in that broadcast. Deploy the Lasna subscription **before the first sale** and record `REACTIVE_ADDRESS` after checking the subscription and ReactVM initialization.

   Add `--use "$PWD/.tools/solc-0.8.28"` to the Forge commands in this section when using the local compiler.

   ```sh
   forge script script/Deploy.s.sol:DeployBase --rpc-url "$BASE_SEPOLIA_RPC_URL" --broadcast
   # Export VAULT_ADDRESS, DESK_ADDRESS, and DESK_FROM_BLOCK.
   forge script script/Deploy.s.sol:DeployLasna --rpc-url "$LASNA_RPC_URL" --broadcast
   # Export REACTIVE_ADDRESS.
   ```

   If `forge script` fails during simulation, check the sender's receipts before retrying. For a stage with no mined deployments, use the corresponding fallback below. It runs `forge create --broadcast` for each contract, passes the constructor value and arguments, and links the Base vault to the desk with `cast send`. It prints the addresses, deployment hashes, and Base starting block. Set `ROUTEDESK_SOLC="$PWD/.tools/solc-0.8.28"` if using the local compiler. If any transactions already landed, use their printed addresses and complete only the missing steps. For a vault and desk already deployed, link them once with `cast send "$VAULT_ADDRESS" 'setDesk(address)' "$DESK_ADDRESS" --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"`.

   ```sh
   ./script/DeployCreate.sh base
   # Export VAULT_ADDRESS, DESK_ADDRESS, and DESK_FROM_BLOCK.
   ./script/DeployCreate.sh lasna
   # Export REACTIVE_ADDRESS.
   ```

3. Check both contract balances. Add funds as needed with `cast send "$REACTIVE_ADDRESS" --value "$REACTIVE_TOPUP" --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"` and the equivalent command for `VAULT_ADDRESS`, `VAULT_TOPUP`, and `BASE_SEPOLIA_RPC_URL`. In the pinned library, `coverDebt()` is nonpayable and pays the vendor from the existing contract balance. Fund first, then call `coverDebt()` on each affected contract. Outstanding debt can stop delivery. Check the subscription and proxy if the chain stalls. Automatic replay of events missed during debt is unverified.

4. Export `ROUTER_PRIVATE_KEY` in the router process and run `npm run router`. Run one process per desk. It normally scans the Base RPC's `safe` head for requests and logs order IDs, model digests, scores, and route transaction hashes. For the demo, set `ROUTER_CONFIRMATION_DEPTH=N` to scan through `latest - N`. Set it to `0` to scan through `latest`. Measure the difference between the `latest` and `safe` block numbers and timestamps on deployment day using the commands in the [demo runbook](script/DEMO.md). Fast mode has greater reorganization exposure. Each signed route checks the request text hash, and each per-mode checkpoint under `.routedesk` (or `ROUTEDESK_DATA_DIR`) advances only through safe blocks with resolved requests. Initial scans begin at `DESK_FROM_BLOCK`. The CLI and measuring command continue to read the safe head.

5. Set a nonzero bytes32 `ITEM_ID` (for example `cast format-bytes32-string digital-postcard`) and decimal `ITEM_PRICE_WEI`. Grant the intended buyer a small `BUYER_PURCHASE_ALLOWANCE` at `BUYER_ADDRESS`. Grant each buyer separately. Setting it again replaces the remaining quota. Set `BUYER_PRIVATE_KEY` only for the buyer's sending commands. Take `ORDER_ID` from the `Sale` event.

   ```sh
   forge script script/Submit.s.sol:SetPurchaseAllowance --rpc-url "$BASE_SEPOLIA_RPC_URL" --broadcast
   forge script script/Submit.s.sol:ListItem --rpc-url "$BASE_SEPOLIA_RPC_URL" --broadcast
   forge script script/Submit.s.sol:BuyItem --rpc-url "$BASE_SEPOLIA_RPC_URL" --broadcast
   # Export ORDER_ID and REQUEST_TEXT for the purchased order.
   forge script script/Submit.s.sol:SubmitRequest --rpc-url "$BASE_SEPOLIA_RPC_URL" --broadcast
   ```

   Try `Can you reimburse the duplicate postcard charge?`, `My attachment vanished; could you resend the digital postcard?`, and `Can you tell me which drawing software opens this postcard?`. None of these requests matches a corpus sentence after tokenization. Use different buyers for the refund and redelivery on the same UTC day. Buy a new order for each request. For an amount-cap case, list a price above 0.01 ETH and use the refund request. If direct payout fails, the buyer uses `claimRefund(address)` or the `ClaimRefund` script when their address can receive ETH.

## CLI and MCP

Readers use `BASE_SEPOLIA_RPC_URL`, `DESK_ADDRESS`, `VAULT_ADDRESS`, and `DESK_FROM_BLOCK`. Use an RPC that supports `safe` block queries and historical logs and calls for the configured range. Reader commands require no signing keys.

```sh
npm run --silent routedesk -- queue
npm run --silent routedesk -- queue 0 25
npm run --silent routedesk -- explain 1
npm run --silent routedesk -- order 1
```

The installed package exposes the same commands as `routedesk queue`, `routedesk explain`, and `routedesk order`. The queue uses order-ID pagination with `nextAfterOrderId`. By default it projects model review, low confidence, amount-cap review, and the buyer cooldown from Base events and state. If an eligible route has no observed callback after ten minutes, or its order expires first, it appears as `callback_unobserved`. An unrouted expired request also appears. These are operational notices, and a delayed callback can still complete before expiry. With an operator-confirmed ReactVM log source, set `VM_REVIEW_RPC_URL`, `VM_REVIEW_ADDRESS`, and `VM_REVIEW_FROM_BLOCK` to additionally show exact `ReviewNeeded` reasons and hashes, including missing or closed shadows. If the optional log query fails, the CLI and MCP keep reporting the Base projection. The queue includes `reactVmLogsConfigured` and `reactVmLogsAvailable`. The optional source is tested with simulated RPC data. Public ReactVM log availability through standard `eth_getLogs` or WebSocket is unverified.

The feature list measures how much the model's selected class score changes if each present feature is removed individually. The reader recomputes it from the immutable public request and bundled weights. It reports whether class and score match the on-chain decision and suppresses attributions on a mismatch. The model digest identifies the local weights and is not part of `Routed`.

Start the MCP server by configuring a stdio client to invoke:

```json
{
  "mcpServers": {
    "routedesk": {
      "command": "node",
      "args": ["/absolute/path/to/RouteDesk/app/mcp.ts"],
      "env": {
        "BASE_SEPOLIA_RPC_URL": "<Base Sepolia RPC URL>",
        "DESK_ADDRESS": "<RequestDesk address>",
        "VAULT_ADDRESS": "<SaleVault address>",
        "DESK_FROM_BLOCK": "<Base deployment block>"
      }
    }
  }
}
```

| Read-only tool | Input | Result |
| --- | --- | --- |
| `pending_reviews` | Optional decimal-string `afterOrderId` and integer `limit` | Review cases, reasons, and feature scores |
| `route_explain` | Decimal-string `orderId` | Recorded route and reproducible feature attribution |
| `order_state` | Decimal-string `orderId` | Buyer, price, deadline, delivery count, status, and the buyer's aggregate refund credit |

## Measure and capture a submission

Local Forge call measurements are logged by the following command. The test cools the accessed Solidity storage slots and reports the contract-call frame. Transaction overhead, proxy transport, and chain-specific fees are outside those figures.

```sh
forge test -vv --match-test testGasReactAndDestinationCalls
```

| Contract call | Local EVM gas |
| --- | ---: |
| `react()` on a refund route | 62,225 |
| `react()` on a redelivery route | 62,235 |
| `refund()` with direct payout | 63,955 |
| `redeliver()` | 48,237 |
| `refund()` with credit after receive gas exhaustion | 136,117 |

On a deployed test order, collect the Base sale, request, route, and callback receipts and their `gasUsed` values. The read-only command reports latency using Base block timestamps in seconds. Use the same order ID throughout.

```sh
npm run --silent measure -- "$ORDER_ID"
npm run --silent measure -- "$ORDER_ID" "$REACT_TRANSACTION_HASH"
```

The second command verifies the receipt's Reactive emitter, Base callback target, and order ID when the endpoint serves that ReactVM receipt. Set `REACTIVE_ADDRESS` (or `VM_REVIEW_ADDRESS` for an operator-confirmed source). If the receipt cannot be fetched, `reactionStatus` is `unavailable` and the command still reports the Base receipts. A fetched receipt must contain the matching callback. `RefundCompleted` and sequence-two `Delivery` provide the destination evidence. `destinationExecution` distinguishes `proxy_callback` from `base_recovery`. Wait for the corresponding events to be visible at the safe head. Latency fields are Base block timestamp differences.

Use the [demo runbook](script/DEMO.md) to capture a submission under three minutes. Publish the deployment addresses, chain IDs, and observed transaction hashes with the video. Live deployment, receipts, and video remain unverified.

## Limits

- The training and evaluation material is synthetic, and the input is intended for short English messages only. An ASCII message can still be another language, ambiguous, or adversarial. The confidence is a softmax score. Its reliability on real customer traffic is unmeasured.
- Only low-value orders are eligible for automation. The router key remains trusted to faithfully run the model and can publish a false score if compromised. Use a dedicated router and RVM deployer. The ReactVM must supply authentic origin records, and proxy authentication scopes execution to the deployer's RVM ID.
- Base requests are public and permanent. Keep private order or customer data out of the message. Delivery is an on-chain record for the listed digital SKU; serving, rotating, and revoking download credentials is outside this prototype.
- Repeated buy-and-refund cycles spend operator gas and can cause debt. The vault starts with zero purchase allowance for every address and each approved purchase consumes a slot even after refund. The merchant must size grants to the router and transport budgets. Automatic actions share a daily cap across refund and redelivery per buyer. There is no purchase fee. The finite grants bound all sale-driven traffic, including purchases that never request support.
- The review queue is read-only. The merchant handles review cases through existing support channels. A missing or out-of-order sale event sends the ReactVM route to review. An authorized action that remains open after expiry requires a Base recovery transaction, paid by its sender. Lasna subscription delivery, real proxy dispatch, billing behavior, ReactVM log visibility, and cross-network latency remain unverified on the testnets.
