# RouteDesk

RouteDesk helps a small digital shop sort short buyer requests into refunds, redelivery, and human review. Buyers with a merchant-granted purchase allowance buy a listed digital item using Base Sepolia ETH and submit one request per order. A small local neural network reads the message and publishes its classification and score. A Reactive contract checks that decision against the mirrored sale before it can trigger a refund or record a second delivery. The shop can inspect review cases and the features that influenced the score through the CLI or MCP.

## Testnet run

One run on 2026-11-29 UTC on Base Sepolia and Reactive Lasna with three buyer requests. A separate router key ran the small network locally (no external AI API) and wrote only `Routed`. Lasna checked each decision against the mirrored sale: the first request ended in a refund, the second in a redelivery, and the third was marked `ReviewNeeded` with no callback. For order 1 the record shows `Routed` at Base block 65245178 and the refund callback at block 65245184, 6 blocks apart (about 1.2 s at 200 ms blocks).

| Order | Outcome | Request (Base Sepolia) | Routed (Base Sepolia) | Reaction (Lasna) | Callback (Base Sepolia) |
| --- | --- | --- | --- | --- | --- |
| 1 | Refund | `0xb12f960c…e622` | `0xc3abdf90…cb52` | `0xdd75d661…e29e` | `0xc25b1f66…ab85` |
| 2 | Redelivery | `0x1af7b70c…b9c0` | `0xadcee36c…bfc8` | `0xd5ad2dd3…b37f` | `0x190c02fc…b8e6` |
| 3 | Left for a human (`ReviewNeeded`) | `0x34669640…0eaa` | `0x0b9b3faa…6a56` | `0x8920dd55…a285` | none |

The callback transactions carry `RefundCompleted` for order 1 and a second `Delivery` for order 2. One run each, so no latency distribution is claimed, and the evaluation numbers in this README come from synthetic data.

Records: [`deployments/DEMO_RUN_2026-11-30.md`](deployments/DEMO_RUN_2026-11-30.md) (contract addresses, full hashes, buyer requests) and [`deployments/lasna-omni.json`](deployments/lasna-omni.json) (deployment transactions).

Demo video: https://youtu.be/_xYpENEOr8I

## Why Reactive

The router turns text into a signed `Routed` event. The Lasna system delivers that event and the vault's sale and state events to `DeskReactive`. The contract keeps the order mirror, checks the amount, confidence, and buyer allowance for automation, and either requests a callback through the system or emits a review event. On Base, `DeskCallback` authenticates both the proxy and the Lasna contract before forwarding an action to the vault. A cron job, keeper, or external bot would have to replace that event delivery, stateful policy execution, and callback authorization with an infrastructure and trust model of its own. The only off-chain writer in this design is the router, whose privileged permission is submitting classifications to its desk.

```mermaid
flowchart LR
    Buyer((Buyer))
    Shop((Shop))
    subgraph BaseSepolia[Base Sepolia]
        Desk[RequestDesk]
        Vault[SaleVault]
        Funds[PurchaseEscrow]
        Proxy[Reactive callback proxy]
        Recipient[DeskCallback]
        Desk -- buyer and state check --> Vault
        Vault --- Funds
    end
    subgraph Local[Local processes]
        Router[Router with NumPy-trained MLP weights]
        Reader[Read-only CLI and MCP]
    end
    subgraph Reactive[Reactive Lasna]
        System[Omni system contract]
        RN[DeskReactive order mirror and policy]
        Logs[ReviewNeeded and CallbackRequested events]
        System -->|react| RN
        RN -->|requestCallbackV_1_0| System
        RN --> Logs
    end
    Buyer -->|Buy| Vault
    Buyer -->|Order ID and request text| Desk
    Desk -->|Request| Router
    Router -->|Submit decision| Desk
    Desk -->|Routed| System
    Vault -->|Sale and StateChanged| System
    System -->|Callback request| Proxy
    Proxy -->|Authenticated callback| Recipient
    Recipient -->|refund or redeliver| Vault
    Funds -->|Refund payout or claim| Buyer
    Desk --> Reader
    Vault --> Reader
    Logs -. Lasna RPC .-> Reader
    Reader --> Shop
```

## Contract policy

- The merchant links the vault to its desk and callback recipient once and grants each demo buyer a finite number of purchases. Each sale consumes one purchase, including sales later refunded. The buyer can post one request per order. Text must be 1–240 printable ASCII bytes with at least one letter. Requests, routing, and callbacks are permitted through the purchase's seven-day deadline, inclusive, using Base Sepolia timestamps.
- Only the assigned router can publish a decision for a requested, open order. It signs the request text's hash with the decision and can route at most once every ten seconds per buyer. `Routed` records class, confidence, Base timestamp, and whether the desk reserved the order for automation. The class IDs are `0` review, `1` refund, and `2` redelivery, and the score is in basis points from 0 to 10,000.
- `DeskReactive` uses exact chain, emitter, and event-topic filters. It requires a mirrored open sale of at most 0.01 ETH, an action class, and a score of at least 8,500. The desk reserves at most one automatic action per buyer per UTC day, using the Base route timestamp. `DeskReactive` independently enforces the same daily cap and sends extra otherwise eligible decisions to review. Replaying a route has no effect. The `orders` getter on the Lasna contract exposes the populated mirror.
- The callback payload reserves its first argument for the Lasna contract's address. `DeskCallback` enforces both `onlyServiceProvider` and `onlyCallbackSender`, and the vault accepts callbacks forwarded by its configured recipient. The vault checks the recorded automatic action, amount cap, deadline, and order state. Each callback allows 1,000,000 gas. Refunds go to the buyer. If direct payout fails, the buyer can withdraw the credited amount with `claimRefund(address)`.
- After the seven-day window, anyone can call `recoverAutomaticAction(orderId)` on Base to carry out a reserved refund or redelivery whose order is still open. This uses the recorded decision and the same single-action checks. Merchant settlement is blocked while such an action is pending. After redelivery, the merchant can settle the purchase. Open orders with no automatic reservation can also settle after the window. Purchase funds are isolated from callback service billing.

## Install and verify locally

Use Linux amd64, Foundry (tested with 1.7.1), Node 22.18+ (tested with 26.13.0), and Python with NumPy for training and evaluation (tested with Python 3.14 and NumPy 2.5.5). Run from the repository root.

```sh
mkdir -p .tmp .tools
export TMPDIR="$PWD/.tmp"
curl -fsSL 'https://raw.githubusercontent.com/ethereum/solc-bin/gh-pages/linux-amd64/solc-linux-amd64-v0.8.29+commit.ab55807c' \
  -o .tools/solc-0.8.29
chmod +x .tools/solc-0.8.29
forge install Reactive-Network/reactive-lib-omni@v0.1.0 --no-git
forge test --use "$PWD/.tools/solc-0.8.29" -vv
npm ci --cache "$PWD/.tmp/npm"
npm run check
npm test
```

`foundry.toml` pins Solidity 0.8.29. With a writable compiler cache, `forge test -vv` can resolve that version on its own. The `--use` command above uses the local binary when the home directory is read-only. Forge tests feed contract logs into the Omni library's `LogRecord` and match subscriptions on the mock system at `0x8888888888888888888888888888888888888888`. The mock records callback requests and simulates deposits and debt. The proxy mock injects the requesting Reactive contract's address, subtracts a configurable gas overhead, and calls `pay()` after successful delivery. The mock gas overhead and fee are test inputs. The invariant runs randomized purchases, callbacks, claims, and settlements and checks escrow liabilities, credits, and action caps. The Node tests compare every NumPy prediction and score with the runtime and exercise the CLI, MCP stdio, and router checkpoint against a local JSON-RPC fixture.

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

## Testnet deployment

RouteDesk uses Base Sepolia (84532) for the origin and destination, and Reactive Lasna (5318007) for policy execution. The script checks both chain IDs and verifies code at the Base callback proxy and Lasna Omni system addresses in `config/chains.json`. The config also lists the supplied Ethereum Sepolia and Unichain Sepolia proxy addresses.

1. Export `BASE_SEPOLIA_RPC_URL`, `LASNA_RPC_URL`, `DEPLOYER_PRIVATE_KEY`, and `ROUTER_ADDRESS`. The script uses one deployer across both chains. Fund it with Base Sepolia ETH and Lasna lREACT. Give the separate router account Base Sepolia ETH and expose its key only to the router process. Give each demo buyer Base Sepolia ETH for the purchase and gas. The Base Sepolia lREACT faucet address is in `config/chains.json`. Use fresh testnet-only keys that hold no other funds.

2. Export positive integer wei amounts in `REACTIVE_TOPUP` (Lasna lREACT, for example `100000000000000000` for 0.1 lREACT) and `CALLBACK_TOPUP` (Base Sepolia ETH). The deployment uses Bash (tested with 3.2.39), `jq`, Foundry, and the pinned Omni library. It deploys `SaleVault` and `RequestDesk` on Base, `DeskReactive` on Lasna, then `DeskCallback` on Base. It links the Base contracts, sets the Lasna callback recipient, and funds both providers with `depositTo(address)`. The Lasna transactions use `forge create --broadcast` and `cast send` with a 100 gwei gas price (overridable via `LASNA_GAS_PRICE`).

   ```sh
   # Set this when using the local compiler binary.
   export ROUTEDESK_SOLC="$PWD/.tools/solc-0.8.29"
   # The repository includes the manifest of the run above, and the script stops if that file exists.
   mv -n deployments/lasna-omni.json deployments/lasna-omni.published.json
   ./script/deploy-omni.sh

   deployment=deployments/lasna-omni.json
   export VAULT_ADDRESS="$(jq -r '.baseSepolia.vaultAddress' "$deployment")"
   export DESK_ADDRESS="$(jq -r '.baseSepolia.deskAddress' "$deployment")"
   export DESK_FROM_BLOCK="$(jq -r '.baseSepolia.fromBlock' "$deployment")"
   export CALLBACK_ADDRESS="$(jq -r '.baseSepolia.callbackAddress' "$deployment")"
   export REACTIVE_ADDRESS="$(jq -r '.lasna.reactiveAddress' "$deployment")"
   export REACTIVE_FROM_BLOCK="$(jq -r '.lasna.fromBlock' "$deployment")"
   ```

   The manifest records confirmed receipts after each transaction and sets `status` to `complete` after both deposits. If setup stops, inspect the manifest and any deployment hashes printed by the script before retrying. The script preserves an existing manifest. Finish subscription, linking, and funding before enabling purchases.

3. To top up again, send native currency to each provider with `depositTo(address)`. The deposit pays outstanding debt first and adds the rest to reserves. A direct transfer to `DeskReactive` or `DeskCallback` only increases the contract's own balance. Their authorized operators can use `coverDebt()` to pay debt from that balance.

   ```sh
   system=$(jq -r '.reactive.systemContract' config/chains.json)
   proxy=$(jq -r '.destinations.baseSepolia.callbackProxy' config/chains.json)
   cast send "$system" 'depositTo(address)' "$REACTIVE_ADDRESS" --value "$REACTIVE_TOPUP" \
     --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY" --legacy --gas-price "${LASNA_GAS_PRICE:-100gwei}"
   cast send "$proxy" 'depositTo(address)' "$CALLBACK_ADDRESS" --value "$CALLBACK_TOPUP" \
     --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   cast call "$system" 'debt(address)(uint256)' "$REACTIVE_ADDRESS" --rpc-url "$LASNA_RPC_URL"
   cast call "$proxy" 'debt(address)(uint256)' "$CALLBACK_ADDRESS" --rpc-url "$BASE_SEPOLIA_RPC_URL"
   ```

   Outstanding debt can stop delivery. Automatic replay of events missed during debt is unverified.

4. Export `ROUTER_PRIVATE_KEY` in the router process and run `npm run router`. Run one process per desk. It normally scans the Base RPC's `safe` head for requests and logs order IDs, model digests, scores, and route transaction hashes. For the demo, set `ROUTER_CONFIRMATION_DEPTH=N` to scan through `latest - N`. Set it to `0` to scan through `latest`. Measure the difference between the `latest` and `safe` block numbers and timestamps on deployment day using the commands in the [demo runbook](script/DEMO.md). Fast mode has greater reorganization exposure. Each signed route checks the request text hash, and each per-mode checkpoint under `.routedesk` (or `ROUTEDESK_DATA_DIR`) advances only through safe blocks with resolved requests. Initial scans begin at `DESK_FROM_BLOCK`. The CLI and measuring command continue to read the safe head.

5. Set a nonzero bytes32 `ITEM_ID` (for example `cast format-bytes32-string digital-postcard`) and decimal `ITEM_PRICE_WEI`. Grant the intended buyer a small `BUYER_PURCHASE_ALLOWANCE` at `BUYER_ADDRESS`. Grant each buyer separately. Setting it again replaces the remaining quota. Set `BUYER_PRIVATE_KEY` only for the buyer's sending commands. Take `ORDER_ID` from the `Sale` event.

   Add `--use "$ROUTEDESK_SOLC"` to these commands when using the local compiler.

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

The installed package exposes the same commands as `routedesk queue`, `routedesk explain`, and `routedesk order`. The queue uses order-ID pagination with `nextAfterOrderId`. By default it projects model review, low confidence, amount-cap review, and the buyer cooldown from Base events and state. If an eligible route has no observed callback after ten minutes, or its order expires first, it appears as `callback_unobserved`. An unrouted expired request also appears. These are operational notices, and a delayed callback can still complete before expiry. Set `LASNA_RPC_URL`, `REACTIVE_ADDRESS`, and `REACTIVE_FROM_BLOCK` to also read `ReviewNeeded` logs with Lasna's `eth_getLogs`. The CLI and MCP show the observed reason and transaction hash, including missing or closed shadows, as `observed_lasna`. If the log query fails, both keep reporting the Base projection. The queue includes `reactiveLogsConfigured` and `reactiveLogsAvailable`.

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

Local Forge call measurements are logged by the following command. The test cools the accessed storage slots and measures the call frame. The two `react()` rows include the mock system’s callback-request storage writes. The destination rows include forwarding through `DeskCallback` to `SaleVault`. Transaction overhead, proxy dispatch, and chain-specific fees are outside those figures.

```sh
forge test -vv --match-test testGasReactAndDestinationCalls
```

| Contract call | Local EVM gas |
| --- | ---: |
| `react()` on a refund route | 176,921 |
| `react()` on a redelivery route | 159,831 |
| `refund()` with direct payout | 33,319 |
| `redeliver()` | 22,556 |
| `refund()` with credit after receive gas exhaustion | 105,481 |

On a deployed test order, collect the Base sale, request, route, and callback receipts and their `gasUsed` values. The read-only command reports latency using Base block timestamps in seconds. Use the same order ID throughout.

```sh
npm run --silent measure -- "$ORDER_ID"
npm run --silent measure -- "$ORDER_ID" "$REACT_TRANSACTION_HASH"
```

With Lasna logging configured, the first command finds `CallbackRequested` by order ID using `eth_getLogs`. The second fetches a specific Lasna receipt using `LASNA_RPC_URL` and `REACTIVE_ADDRESS`. The command verifies that the successful receipt contains a request from that Reactive contract for the given order, Base chain, and vault's configured `DeskCallback`. If the Lasna query fails, `reactionStatus` is `unavailable` and the command still reports Base receipts. A successful search with no request reports `not_observed`. `RefundCompleted` and sequence-two `Delivery` provide the destination evidence. The `destinationExecution` field reports `proxy_callback` or `base_recovery`. Wait for the Base events to be visible at the safe head. Latency fields are Base block timestamp differences.

Use the [demo runbook](script/DEMO.md) to capture a submission under three minutes. Publish the deployment addresses, chain IDs, and observed transaction hashes with the video. The addresses and hashes of the 2026-11-29 UTC run are in `deployments/DEMO_RUN_2026-11-30.md` and the video is linked under Testnet run.

## Limits

- The training and evaluation material is synthetic, and the input is intended for short English messages only. An ASCII message can still be another language, ambiguous, or adversarial. The confidence is a softmax score. Its reliability on real customer traffic is unmeasured.
- Only low-value orders are eligible for automation. The router key remains trusted to faithfully run the model and can publish a false score if compromised. Use a dedicated router. The Lasna system supplies origin records, and the Base recipient trusts the configured proxy and the authorized `DeskReactive` contract address.
- Base requests are public and permanent. Keep private order or customer data out of the message. Delivery is an on-chain record for the listed digital SKU; serving, rotating, and revoking download credentials is outside this prototype.
- Repeated buy-and-refund cycles spend operator gas and can cause debt. The vault starts with zero purchase allowance for every address and each approved purchase consumes a slot even after refund. The merchant must size grants to the router and transport budgets. Automatic actions share a daily cap across refund and redelivery per buyer. There is no purchase fee. The finite grants bound all sale-driven traffic, including purchases that never request support.
- The review queue is read-only. The merchant handles review cases through existing support channels. A missing or out-of-order sale event sends the Lasna route to review. An authorized action that remains open after expiry requires a Base recovery transaction, paid by its sender. The testnet run recorded Lasna reactions and the refund and redelivery callbacks for three orders. Billing behavior, Lasna log visibility, and latency beyond one order's Base block gap remain unverified on the testnets.
