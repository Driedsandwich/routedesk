#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p .tmp
export TMPDIR="$PWD/.tmp"

: "${BASE_SEPOLIA_RPC_URL:?Set the Base Sepolia RPC URL}"
: "${LASNA_RPC_URL:?Set the Lasna RPC URL}"
: "${DEPLOYER_PRIVATE_KEY:?Set the deployer private key}"
: "${ROUTER_ADDRESS:?Set the Base router address}"
: "${REACTIVE_TOPUP:?Set the system deposit in lREACT wei}"
: "${CALLBACK_TOPUP:?Set the proxy deposit in Base Sepolia ETH wei}"
LASNA_GAS_PRICE=${LASNA_GAS_PRICE:-100gwei}
manifest=deployments/lasna-omni.json

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

config() {
  jq -er "$1" config/chains.json
}

check_endpoint() {
  local rpc=$1 chain=$2 endpoint=$3 code
  [[ $(cast chain-id --rpc-url "$rpc") == "$chain" ]] || fail "Expected chain $chain"
  code=$(cast code "$endpoint" --rpc-url "$rpc")
  [[ $code != 0x ]] || fail "No deployed code on chain $chain at $endpoint"
}

create() {
  local network=$1 rpc=$2 contract=$3
  shift 3
  local options=(--broadcast --json --rpc-url "$rpc" --private-key "$DEPLOYER_PRIVATE_KEY")
  if [[ $network == lasna ]]; then options+=(--legacy --gas-price "$LASNA_GAS_PRICE"); fi
  if [[ -n ${ROUTEDESK_SOLC:-} ]]; then options+=(--use "$ROUTEDESK_SOLC"); fi
  if [[ $# -gt 0 ]]; then options+=(--constructor-args "$@"); fi
  forge create "$contract" "${options[@]}"
}

send() {
  local network=$1 rpc=$2
  shift 2
  local options=(--json --rpc-url "$rpc" --private-key "$DEPLOYER_PRIVATE_KEY")
  if [[ $network == lasna ]]; then options+=(--legacy --gas-price "$LASNA_GAS_PRICE"); fi
  cast send "${options[@]}" "$@"
}

update_manifest() {
  local next
  next=$(mktemp "$TMPDIR/lasna-omni.XXXXXX")
  if jq "$@" "$manifest" > "$next"; then
    mv "$next" "$manifest"
  else
    rm -f "$next"
    fail "Could not update $manifest"
  fi
}

record_receipt() {
  local name=$1 network=$2 receipt=$3 address_field=${4:-} address=${5:-}
  local hash block status
  hash=$(jq -er '.transactionHash | select(test("^0x[0-9a-fA-F]{64}$"))' <<< "$receipt")
  block=$(cast to-dec "$(jq -er '.blockNumber' <<< "$receipt")")
  status=$(cast to-dec "$(jq -er '.status' <<< "$receipt")")
  update_manifest --arg name "$name" --arg network "$network" --arg hash "$hash" --arg block "$block" \
    --arg status "$status" --arg field "$address_field" --arg address "$address" '
      .transactions[$name] = {chainId: .[$network].chainId, hash: $hash, blockNumber: $block, status: $status}
      | if $status == "1" and $field != "" then
          .[$network][$field] = $address | .[$network].fromBlock //= $block
        else . end
    '
  printf '%s %s\n' "$name" "$hash" >&2
  [[ $status == 1 ]] || fail "$name reverted. See $manifest for the transaction hash."
}

deploy() {
  local name=$1 network=$2 rpc=$3 field=$4 contract=$5
  shift 5
  local output address hash receipt
  output=$(create "$network" "$rpc" "$contract" "$@")
  address=$(jq -er '.deployedTo | select(test("^0x[0-9a-fA-F]{40}$"))' <<< "$output")
  hash=$(jq -er '.transactionHash | select(test("^0x[0-9a-fA-F]{64}$"))' <<< "$output")
  printf '%s deployed at %s in %s\n' "$name" "$address" "$hash" >&2
  receipt=$(cast receipt "$hash" --rpc-url "$rpc" --json)
  record_receipt "$name" "$network" "$receipt" "$field" "$address"
  printf '%s\n' "$address"
}

[[ $REACTIVE_TOPUP =~ ^[1-9][0-9]*$ ]] || fail "REACTIVE_TOPUP must be positive integer wei"
[[ $CALLBACK_TOPUP =~ ^[1-9][0-9]*$ ]] || fail "CALLBACK_TOPUP must be positive integer wei"
[[ ! -e $manifest ]] || fail "$manifest already exists. Check its transactions before starting another deployment."
base_chain=$(config '.destinations.baseSepolia.chainId')
lasna_chain=$(config '.reactive.chainId')
proxy=$(config '.destinations.baseSepolia.callbackProxy')
system=$(config '.reactive.systemContract')
check_endpoint "$BASE_SEPOLIA_RPC_URL" "$base_chain" "$proxy"
check_endpoint "$LASNA_RPC_URL" "$lasna_chain" "$system"

mkdir -p deployments
(
  set -o noclobber
  jq -n --argjson base "$base_chain" --argjson lasna "$lasna_chain" --arg proxy "$proxy" --arg system "$system" '
    {status: "in_progress", baseSepolia: {chainId: $base, callbackProxy: $proxy},
     lasna: {chainId: $lasna, systemContract: $system}, transactions: {}}
  ' > "$manifest"
)

vault=$(deploy saleVault baseSepolia "$BASE_SEPOLIA_RPC_URL" vaultAddress src/SaleVault.sol:SaleVault)
desk=$(deploy requestDesk baseSepolia "$BASE_SEPOLIA_RPC_URL" deskAddress src/RequestDesk.sol:RequestDesk "$vault" "$ROUTER_ADDRESS")
reactive=$(deploy deskReactive lasna "$LASNA_RPC_URL" reactiveAddress src/DeskReactive.sol:DeskReactive "$desk" "$vault")
callback=$(deploy deskCallback baseSepolia "$BASE_SEPOLIA_RPC_URL" callbackAddress src/DeskCallback.sol:DeskCallback "$proxy" "$reactive" "$vault")

receipt=$(send baseSepolia "$BASE_SEPOLIA_RPC_URL" "$vault" 'setDesk(address)' "$desk")
record_receipt setVaultDesk baseSepolia "$receipt"
receipt=$(send baseSepolia "$BASE_SEPOLIA_RPC_URL" "$vault" 'setCallbackRecipient(address)' "$callback")
record_receipt setVaultCallback baseSepolia "$receipt"
receipt=$(send lasna "$LASNA_RPC_URL" "$reactive" 'setCallbackRecipient(address)' "$callback")
record_receipt setReactiveCallback lasna "$receipt"

receipt=$(send lasna "$LASNA_RPC_URL" "$system" 'depositTo(address)' "$reactive" --value "$REACTIVE_TOPUP")
record_receipt depositReactive lasna "$receipt"
receipt=$(send baseSepolia "$BASE_SEPOLIA_RPC_URL" "$proxy" 'depositTo(address)' "$callback" --value "$CALLBACK_TOPUP")
record_receipt depositCallback baseSepolia "$receipt"

update_manifest '.status = "complete"'
printf 'Deployment recorded in %s\n' "$manifest"
