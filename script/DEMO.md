# RouteDesk demo runbook

## Before recording

1. Install the pinned dependencies and export the testnet RPCs, deployer key, router address, and both provider deposit amounts from the [deployment instructions](../README.md#testnet-deployment).
2. The repository includes the manifest of an earlier run and the script stops if that file exists, so first run `mv -n deployments/lasna-omni.json deployments/lasna-omni.published.json`. Run `./script/deploy-omni.sh` and export the contract addresses and starting blocks from `deployments/lasna-omni.json`. Verify the manifest reports `complete` before granting purchases. If the script stopped, use its saved stage receipts and any printed deployment hashes to locate the last confirmed step.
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

## When Lasna data is unavailable

Run `npm run --silent measure -- "$ORDER_ID"` for the Base sale, request, route, destination receipt, and timestamps. With the Lasna RPC, Reactive address, and deployment block configured, the command also searches for `CallbackRequested`. If you already have the Lasna reaction hash, append it to the command. Use the Base `RefundCompleted` event or sequence-two `Delivery` as destination evidence. For review, use `routedesk queue` and label Base policy projections as such. Report Lasna gas only when the reaction receipt is verified.

If an automatic route stays open beyond its seven-day window, any Base account can send `recoverAutomaticAction(uint256)` to the vault. The measuring command identifies that receipt as Base recovery. Show a proxy callback for the successful cross-chain demo when that receipt is available.
