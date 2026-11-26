# RouteDesk

RouteDesk helps a small digital shop sort short buyer requests into refunds, redelivery, and human review. Buyers buy a listed digital item using Base Sepolia ETH and submit one request per order. A small local neural network reads the message and publishes its classification and score. A Reactive contract checks that decision against the mirrored sale before it can trigger a refund or record a second delivery. The shop can inspect review cases and the features that influenced the score through the CLI or MCP.

## Why Reactive

The router turns text into a signed `Routed` event. The Reactive contract subscribes to that event and the vault's sale and state events. Its ReactVM instance keeps the order mirror, checks the amount and confidence, and emits either an authenticated callback instruction or a review event. The Base vault accepts these actions through the configured callback proxy and the deployer's RVM ID. A cron job, keeper, or external bot would have to replace that event delivery, stateful policy execution, and callback authorization with an infrastructure and trust model of its own. The only off-chain writer in this design is the router, whose privileged permission is submitting classifications to its desk.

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

- The buyer can post one request per paid order. Text must be 1–240 printable ASCII bytes with at least one letter. Requests, routing, and callbacks are permitted through the purchase's seven-day deadline, inclusive, using Base Sepolia timestamps.
- `Routed(orderId, class, confidence)` uses class IDs `0` review, `1` refund, and `2` redelivery and a score from 0 to 10,000 basis points. Only the assigned router can publish one decision for a requested, open order.
- ReactVM uses exact chain, emitter, and topic filters, then checks its mirrored order. Automatic actions require an open mirrored sale, a score of at least 8,500, and a payment of at most 0.01 ETH. A missing sale, a closed order, a review class, a low score, or an amount above the cap produces `ReviewNeeded` without a callback. A replayed decision has no effect.
- The proxy rewrites the first callback argument to the RVM ID. Both proxy authentication and `rvmIdOnly` are required. The vault independently checks the cap, deadline, and order state. The callback request allows 150,000 gas. The refund attempts payment to the buyer during the callback. If the wallet refuses payment or consumes its bounded receive gas, the buyer gets a withdrawal credit and can call `claimRefund(address)` with a payable recipient. A refund or redelivery consumes the order's one automatic action.
- The first and second delivery each emit `Delivery` with the order, SKU, sequence, and timestamp. The merchant can settle unrefunded purchase principal after the seven-day window by calling `settle(orderId, recipient)`. Purchase funds are isolated from callback service billing.

## Install and verify locally

Use Linux amd64, Foundry (tested with 1.10.0), Node 22.18+ (tested with 26.13.0), and Python with NumPy for training and evaluation (tested with Python 3.14 and NumPy 2.5.5). Run from the repository root.

```sh
mkdir -p .tmp .tools
export TMPDIR="$PWD/.tmp"
curl -fsSL 'https://raw.githubusercontent.com/ethereum/solc-bin/gh-pages/linux-amd64/solc-linux-amd64-v0.8.28+commit.7893614a' \
  -o .tools/solc-0.8.28
chmod +x .tools/solc-0.8.28
forge install Reactive-Network/reactive-lib@v0.1.1 --no-git
forge test -vv
npm ci --cache "$PWD/.tmp/npm"
npm run check
npm test
```

`foundry.toml` points directly to the downloaded compiler. Forge tests use the official library's `LogRecord`, match mock subscriptions, rewrite the callback address argument, and exercise mocked billing. The invariant runs randomized purchases, callbacks, claims, and settlements and checks escrow liabilities, credits, and action caps. The Node tests compare every NumPy prediction and score with the runtime and exercise the CLI, MCP stdio, and router checkpoint against a local JSON-RPC fixture.

```sh
python3 model/train.py
# With NumPy already installed, regenerate weights and the recorded evaluation:
OPENBLAS_NUM_THREADS=1 python3 model/train.py --train --save-report
python3 model/corpus.py train
python3 model/corpus.py test
```

See `model/requirements.txt` for the NumPy pin. The router uses no Python service, external inference API, or LLM. The model is a binary bag of 805 word unigrams and bigrams, a 24-unit ReLU hidden layer, and three softmax outputs. The 1,008 training rows include paraphrases, unrelated messages, negation, and conflicting requests. The 60 evaluation sentences are distinct from the training rows after tokenization. The same evaluation set was inspected during development, so these are held-out sentence results, with no claim of a blind or real-world evaluation.

| Classifier on the same 60 synthetic examples | Correct | Accuracy |
| --- | ---: | ---: |
| Neural network argmax | 56/60 | 93.3% |
| Neural network with the 8,500-bp review threshold | 52/60 | 86.7% |
| Whole-word keyword baseline | 19/60 | 31.7% |

The threshold sent all 20 labeled review examples and 8 of 40 action examples to review. The benchmark omits purchase amount because it measures the text classifier. The keyword baseline recognizes words for refund/reimbursement and resend/redelivery/reissue, then chooses review if both or neither family matches. Its exact mapping, per-sentence predictions, and confusion matrices are in `model/train.py` and `model/benchmark.json`.

## Deploy on the requested testnets

Use the Base Sepolia and Lasna addresses and chain IDs in `config/chains.json`. Base Sepolia is both origin and destination. The Base callback proxy is read from that config, and the Lasna deployment checks the config's system address and the library's Reactive Network context. The official library keeps its default subscription and debt vendor. Live gas prices and required funding amounts are unverified.

1. Export `BASE_SEPOLIA_RPC_URL`, `LASNA_RPC_URL` (Lasna chain 5318007 at `https://lasna-rpc.rnk.dev/`), `DEPLOYER_PRIVATE_KEY`, and `ROUTER_ADDRESS`. Use a dedicated deployer with Base Sepolia ETH and Lasna lREACT. Use the **same deployer** on both chains so the vault is bound to that RVM ID. Give the separate router account Base Sepolia ETH and provide its key only to the router process. A separate buyer needs Base Sepolia ETH for the purchase and gas. The Base Sepolia lREACT faucet address is in `config/chains.json`.

2. Deploy the vault and request desk on Base Sepolia. Save their addresses and the starting block of the Base deployment. Run these commands without `--broadcast` first if you want to simulate on your supplied RPC.

   ```sh
   forge script script/Deploy.s.sol:DeployBase --rpc-url "$BASE_SEPOLIA_RPC_URL" --broadcast
   # Export VAULT_ADDRESS, DESK_ADDRESS and DESK_FROM_BLOCK from the deployment.
   ```

3. Deploy the Reactive subscription on Lasna **before the first sale**. Confirm its subscription and ReactVM initialization before selling.

   ```sh
   forge script script/Deploy.s.sol:DeployLasna --rpc-url "$LASNA_RPC_URL" --broadcast
   # Export REACTIVE_ADDRESS from the deployment.
   ```

4. Fund the Reactive contract and the callback vault on their respective testnets. In the pinned library `coverDebt()` is nonpayable. It reads the vendor's debt and pays it from the contract's existing native balance. Fund first, then call debt coverage as needed. The values below are operator-supplied amounts.

   ```sh
   cast send "$REACTIVE_ADDRESS" --value "$REACTIVE_TOPUP" \
     --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$VAULT_ADDRESS" --value "$VAULT_TOPUP" \
     --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$REACTIVE_ADDRESS" 'coverDebt()' \
     --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$VAULT_ADDRESS" 'coverDebt()' \
     --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   ```

   Outstanding debt can stop delivery. Inspect the Reactive service and callback proxy when the chain stalls. Whether Lasna automatically replays events missed during debt is unverified.

5. Export `ROUTER_PRIVATE_KEY` in the router process and run `npm run router`. Run one process per desk. It polls the Base RPC's `safe` block for Requests, signs `route` calls, and logs order IDs, model digests, scores, and route transaction hashes. A per-desk checkpoint under `.routedesk` (or `ROUTEDESK_DATA_DIR`) advances only when a decision or closure is visible in the safe view. A restart can revisit requests; the immutable on-chain decision makes replay safe. Initial scans begin at `DESK_FROM_BLOCK`, which should be the Base deployment's earliest block.

6. Set a nonzero bytes32 `ITEM_ID` (for example `cast format-bytes32-string digital-postcard`) and decimal `ITEM_PRICE_WEI`. Set the buyer key only in the buyer's sending environment. List, buy, and submit an English request using the order ID from `Sale`. Buy a new order for each request.

   ```sh
   forge script script/Submit.s.sol:ListItem --rpc-url "$BASE_SEPOLIA_RPC_URL" --broadcast
   forge script script/Submit.s.sol:BuyItem --rpc-url "$BASE_SEPOLIA_RPC_URL" --broadcast
   # Export ORDER_ID from Sale and REQUEST_TEXT for the purchased order.
   forge script script/Submit.s.sol:SubmitRequest --rpc-url "$BASE_SEPOLIA_RPC_URL" --broadcast
   ```

   Try `Could you put the purchase money back in my account?`, `Could you share a new link to my purchase?`, and `Can I have a refund or can you send another copy?`. For an amount-cap case, make a separate purchase costing more than the cap and submit the first request. In the credit fallback case the buyer uses `claimRefund(address)`. The `ClaimRefund` script pays the configured buyer address and is suitable when that address can receive ETH.

## CLI and MCP

Readers use `BASE_SEPOLIA_RPC_URL`, `DESK_ADDRESS`, `VAULT_ADDRESS`, and `DESK_FROM_BLOCK`. Use an RPC that supports `safe` block queries and historical logs and calls for the configured range. Reader commands require no signing keys.

```sh
npm run --silent routedesk -- queue
npm run --silent routedesk -- queue 0 25
npm run --silent routedesk -- explain 1
npm run --silent routedesk -- order 1
```

The installed package exposes the same commands as `routedesk queue`, `routedesk explain`, and `routedesk order`. The queue uses order-ID pagination with `nextAfterOrderId`. By default it projects model review, low confidence, and amount-cap review from Base events and state. If an eligible route has no observed callback after ten minutes, or its order expires first, it appears as `callback_unobserved`. An unrouted expired request also appears. These are operational notices, and a delayed callback can still complete before expiry. With an operator-confirmed ReactVM log source, set `VM_REVIEW_RPC_URL`, `VM_REVIEW_ADDRESS`, and `VM_REVIEW_FROM_BLOCK` to additionally show exact `ReviewNeeded` reasons and hashes, including missing or closed shadows. The optional source is tested with simulated RPC data. A standard public Lasna RPC endpoint exposing ReactVM logs has yet to be verified.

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

On a deployed test order, collect the Base sale, request, route, and callback receipts and their `gasUsed` values. The read-only command reports latency using Base block timestamps in seconds. Use the same order ID throughout.

```sh
npm run --silent measure -- "$ORDER_ID"
npm run --silent measure -- "$ORDER_ID" "$REACT_TRANSACTION_HASH"
```

The second command verifies the receipt's Reactive emitter, Base callback target, and order ID when the endpoint serves that ReactVM receipt. Use an operator-confirmed ReactVM RPC if needed, or save the receipt from the explorer available for the deployment. A missing stage appears as `null`; wait until the corresponding event is visible at the Base RPC's safe head. Run the commands for multiple refund and redelivery orders to collect observed samples. Inspect the review event separately for review cases. The latency fields are chain timestamp differences and are separate from local inference time and wall-clock latency.

For a submission under three minutes, show a buyer request, the model score and features, the matching ReactVM `Callback` and Base receipt, then an ambiguous or above-cap order in the queue. Publish the project repository, all deployed addresses and chain IDs, and the actual request, route, reaction, and callback transaction hashes alongside the video. No live deployment, live receipts, or video are included in this repository.

## Limits

- The training and evaluation material is synthetic, and the input is intended for short English messages only. An ASCII message can still be another language, ambiguous, or adversarial. The confidence is a softmax score. Its reliability on real customer traffic is unmeasured.
- Only low-value orders are eligible for automation. The router key remains trusted to faithfully run the model and can publish a false score if compromised. Use a dedicated router and RVM deployer. The ReactVM must supply authentic origin records, and proxy authentication scopes execution to the deployer's RVM ID.
- Base requests are public and permanent. Keep private order or customer data out of the message. Delivery is an on-chain record for the listed digital SKU; serving, rotating, and revoking download credentials is outside this prototype.
- Each order gets one request and one route. The review queue is read-only. The merchant handles those cases through existing support channels, and orders become eligible for merchant settlement after the support window.
- An out-of-order or missing sale event fails closed. A callback may be delayed past expiry; the vault rejects it then. Lasna subscription delivery, real proxy dispatch, billing behavior, ReactVM log visibility, and cross-network latency remain unverified on the testnets.
