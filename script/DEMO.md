# RouteDesk demo runbook

## Before recording

1. Install the pinned dependencies and export the testnet RPCs, deployer key, router address, and constructor funding amounts from the [deployment instructions](../README.md#deploy-on-the-requested-testnets). Use the same deployer on Base and Lasna.
2. Run `forge script script/Deploy.s.sol:DeployBase` and `forge script script/Deploy.s.sol:DeployLasna` with their respective RPC URLs and `--broadcast`. Export the Base addresses and starting block before running the Lasna stage. If a script fails during simulation, check its receipts. For a stage without mined deployments, use `./script/DeployCreate.sh base` or `./script/DeployCreate.sh lasna`. These commands use `forge create --broadcast` with constructor funding. Export the addresses they print. Verify that the vault points to the desk and that the Lasna subscription is active before allowing purchases.
3. List a digital SKU costing at most 0.01 ETH. Give each of two controlled buyer addresses one purchase for the automatic paths. Grant one additional purchase for the review path if needed. Check contract funding and clear any debt.
4. On deployment day, record the number and timestamp of the latest and safe Base blocks. Run the sample twice if the heads advance between calls.

   ```sh
   latest_number=$(cast block latest --field number --rpc-url "$BASE_SEPOLIA_RPC_URL")
   safe_number=$(cast block safe --field number --rpc-url "$BASE_SEPOLIA_RPC_URL")
   latest_time=$(cast block "$latest_number" --field timestamp --rpc-url "$BASE_SEPOLIA_RPC_URL")
   safe_time=$(cast block "$safe_number" --field timestamp --rpc-url "$BASE_SEPOLIA_RPC_URL")
   printf 'latest=%s safe=%s gap=%s blocks, %s seconds\n' \
     "$latest_number" "$safe_number" "$((latest_number - safe_number))" "$((latest_time - safe_time))"
   ```

5. Start `npm run router` with `ROUTER_CONFIRMATION_DEPTH` unset for safe mode. To demonstrate faster request scanning, set it to a block depth or to `0` for latest mode. The CLI and measurement may still lag until the safe head advances. Capture receipts in advance if that lag would fill the recording.

## Recording outline

| Time | Show |
| --- | --- |
| 0:00–0:40 | Use the first buyer to purchase and request `Can you reimburse the duplicate postcard charge?`. Show the request hash, the router's refund score, and `routedesk explain`. |
| 0:40–1:30 | Show the matching Reactive callback when visible. Show Base `RefundCompleted`, the payout or credit, and `npm run --silent measure -- "$ORDER_ID"`. |
| 1:30–2:20 | Use the second buyer on the same UTC day for `My attachment vanished; could you resend the digital postcard?`. Show the sequence-two `Delivery` and its Base receipt. |
| 2:20–2:55 | Use another purchase for `Can you tell me which drawing software opens this postcard?`. Show the review queue and the request/route hashes. |

These three example sentences were checked against the local model and are absent from the training and evaluation sets after tokenization. Put deployment addresses, chain IDs, and observed transaction hashes in the submission.

## When ReactVM data is unavailable

Run `npm run --silent measure -- "$ORDER_ID"` for the Base sale, request, route, destination receipt, and timestamps. If the ReactVM receipt is available, append its transaction hash and set the Reactive address. If the receipt is unavailable, use the Base `RefundCompleted` event or sequence-two `Delivery` as destination evidence. For review, use `routedesk queue` to show the Base policy projection and label it as such. Leave the ReactVM receipt and gas absent when they cannot be verified.

If an automatic route stays open beyond its seven-day window, any Base account can send `recoverAutomaticAction(uint256)` to the vault. The measuring command identifies that receipt as Base recovery. Show a proxy callback for the successful cross-chain demo when that receipt is available.
