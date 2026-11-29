#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

config() {
  node -e '
    const config = require("./config/chains.json");
    console.log(process.argv[1].split(".").reduce((value, key) => value[key], config));
  ' "$1"
}

check_chain() {
  if [[ $(cast chain-id --rpc-url "$rpc") != "$1" ]]; then
    printf 'Expected chain %s\n' "$1" >&2
    exit 1
  fi
}

check_code() {
  local code
  code=$(cast code "$1" --rpc-url "$rpc")
  if [[ $code == 0x ]]; then
    printf 'No deployed code at %s\n' "$1" >&2
    exit 1
  fi
}

create() {
  local contract=$1 value=$2
  shift 2
  local options=()
  if [[ -n ${ROUTEDESK_SOLC:-} ]]; then options=(--use "$ROUTEDESK_SOLC"); fi
  forge create "$contract" "${options[@]}" --json --rpc-url "$rpc" --private-key "$DEPLOYER_PRIVATE_KEY" \
    --value "$value" --broadcast --constructor-args "$@"
}

field() {
  node -e '
    const input = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
    if (typeof input[process.argv[1]] !== "string") throw Error("Missing " + process.argv[1]);
    console.log(input[process.argv[1]]);
  ' "$1"
}

case ${1:-} in
  base)
    rpc=${BASE_SEPOLIA_RPC_URL:?}
    check_chain "$(config destinations.baseSepolia.chainId)"
    proxy=$(config destinations.baseSepolia.callbackProxy)
    check_code "$proxy"
    : "${ROUTER_ADDRESS:?}"
    vault_tx=$(create src/SaleVault.sol:SaleVault "${VAULT_TOPUP:-0}" "$proxy")
    vault=$(field deployedTo <<< "$vault_tx")
    vault_hash=$(field transactionHash <<< "$vault_tx")
    printf 'VAULT_ADDRESS=%s\nVault transaction %s\n' "$vault" "$vault_hash"
    block=$(cast receipt "$vault_hash" --rpc-url "$rpc" --json | field blockNumber)
    printf 'DESK_FROM_BLOCK=%s\n' "$(cast to-dec "$block")"
    desk_tx=$(create src/RequestDesk.sol:RequestDesk 0 "$vault" "$ROUTER_ADDRESS")
    desk=$(field deployedTo <<< "$desk_tx")
    printf 'DESK_ADDRESS=%s\nDesk transaction %s\n' "$desk" "$(field transactionHash <<< "$desk_tx")"
    cast send "$vault" 'setDesk(address)' "$desk" --rpc-url "$rpc" --private-key "$DEPLOYER_PRIVATE_KEY"
    if [[ ${desk,,} != "$(cast call "$vault" 'desk()(address)' --rpc-url "$rpc" | tr '[:upper:]' '[:lower:]')" ]]; then
      printf 'Vault desk configuration did not land\n' >&2
      exit 1
    fi
    ;;
  lasna)
    rpc=${LASNA_RPC_URL:?}
    check_chain "$(config reactive.chainId)"
    check_code "$(config reactive.reactiveLibSystemContract)"
    reactive_tx=$(create src/DeskReactive.sol:DeskReactive "${REACTIVE_TOPUP:-0}" "${DESK_ADDRESS:?}" "${VAULT_ADDRESS:?}")
    reactive=$(field deployedTo <<< "$reactive_tx")
    printf 'REACTIVE_ADDRESS=%s\nReactive transaction %s\n' "$reactive" "$(field transactionHash <<< "$reactive_tx")"
    if [[ $(cast call "$reactive" 'isReactVm()(bool)' --rpc-url "$rpc") != false ]]; then
      printf 'Expected the Lasna subscription instance\n' >&2
      exit 1
    fi
    ;;
  *)
    printf 'Usage: %s base|lasna\n' "$0" >&2
    exit 2
    ;;
esac
