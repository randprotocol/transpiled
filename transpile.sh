#!/usr/bin/env bash
# Transpile a Solana SPL Token program and an Ethereum ERC-20 contract to RandProtocol's RISC-V
# ISA (RV32IM), build deployable images, and check each one against its interpreter.
#
#   ./transpile.sh            # both
#   ./transpile.sh erc20      # Ethereum only
#   ./transpile.sh spl        # Solana only
#
# Needs: the circuits checkout next to this folder (or CIRCUITS=<path>), Rust 1.98.1
# (`rustup toolchain install 1.98.1`), Homebrew clang 23.1.1 (`brew install llvm`), and about
# 2 GB of disk. Outputs land in ethereum/out/ and solana/out/.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
CIRCUITS=${CIRCUITS:-$(cd "$HERE/../circuits" && pwd)}
CHAIN_ID=${CHAIN_ID:-13}          # CHAINID's value, baked into the translated EVM code
WHAT=${1:-all}

RG=$CIRCUITS/rand-guest/target/release/rand-guest
EVM2RV=$CIRCUITS/evm2rv/target/release/evm2rv
SBPF2RV=$CIRCUITS/sbpf2rv/target/release/sbpf2rv

step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
outputs() { grep '^out\[' ; }            # the eight public output words rand-guest run prints

step "building the toolchain (rand-guest, evm2rv, sbpf2rv) at circuits $(git -C "$CIRCUITS" rev-parse --short HEAD)"
(cd "$CIRCUITS/rand-guest" && cargo +1.98.1 build --release -q)
(cd "$CIRCUITS/evm2rv"     && cargo +1.98.1 build --release -q)
(cd "$CIRCUITS/sbpf2rv"    && cargo +1.98.1 build --release -q)

# ── Ethereum: ERC-20 ──────────────────────────────────────────────────────────────────────
erc20() {
  local work=$CIRCUITS/evm2rv/target/transpiled-erc20 out=$HERE/ethereum/out
  mkdir -p "$out"; rm -rf "$work"

  step "1. Solidity -> EVM runtime bytecode"
  echo "ethereum/ERC20.sol was compiled with solc 0.8.37 (see ethereum/SOLC.md):"
  echo "  solc --bin-runtime --optimize ERC20.sol  ->  ethereum/erc20.runtime.hex ($(( $(tr -d '\n ' < "$HERE/ethereum/erc20.runtime.hex" | wc -c) / 2 )) bytes)"

  step "2. EVM bytecode -> C over Rand's RISC-V runtime (evm2rv, stage 2)"
  "$EVM2RV" "$HERE/ethereum/erc20.runtime.hex" --out "$work" --chain-id "$CHAIN_ID"

  step "3. C -> RV32IM image (rand-guest build)"
  "$RG" build "$work" --max-words 65535 | tail -1
  cp "$work/contract.c" "$work/image.bin" "$work/image.bin.sha256" "$out/"
  "$RG" info "$out/image.bin" > "$out/info.txt" 2>&1 || true

  step "4. input vectors (the interpreter's own ERC-20 test vectors)"
  for v in transfer approve transferFrom; do
    (cd "$CIRCUITS/evm2rv" && cargo +1.98.1 run -q --release --example erc20_vector -- "$v") > "$HERE/vectors/erc20-$v.words"
    echo "  vectors/erc20-$v.words: $(wc -w < "$HERE/vectors/erc20-$v.words") words"
  done

  step "5. run the translated image and the EVM interpreter (evm.bin) on the same inputs"
  printf '%-14s %12s %12s  %s\n' vector translated interpreter "outputs equal?"
  for v in transfer approve transferFrom; do
    local w; w=$(cat "$HERE/vectors/erc20-$v.words")
    # shellcheck disable=SC2086
    "$RG" run "$out/image.bin" --input $w > "$out/run-$v.txt"
    # shellcheck disable=SC2086
    "$RG" run "$CIRCUITS/guests-compiled/bin/evm.bin" --input $w > "$out/run-$v.interpreter.txt"
    local eq=no; diff <(outputs < "$out/run-$v.txt") <(outputs < "$out/run-$v.interpreter.txt") >/dev/null && eq=yes
    printf '%-14s %12s %12s  %s\n' "$v" \
      "$(awk '/^cycles/{print $2}' "$out/run-$v.txt")" \
      "$(awk '/^cycles/{print $2}' "$out/run-$v.interpreter.txt")" "$eq"
    [ "$eq" = yes ] || { echo "MISMATCH on $v" >&2; exit 1; }
  done
}

# ── Solana: SPL Token ─────────────────────────────────────────────────────────────────────
spl() {
  local work=$CIRCUITS/sbpf2rv/target/transpiled-spl out=$HERE/solana/out
  mkdir -p "$out"; rm -rf "$work"

  step "1. the SPL Token program (sBPF ELF)"
  echo "solana/spl_token.so: $(wc -c < "$HERE/solana/spl_token.so") bytes, sha256 $(shasum -a 256 "$HERE/solana/spl_token.so" | cut -c1-16)… (see solana/SPL_TOKEN.md)"

  step "2. sBPF -> C over Rand's RISC-V runtime (sbpf2rv)"
  "$SBPF2RV" "$HERE/solana/spl_token.so" --out "$work" --name spl-token

  step "3. C -> RV32IM image (rand-guest build)"
  "$RG" build "$work" --max-words 65535 | tail -1
  cp "$work/program.c" "$work/image.bin" "$work/image.bin.sha256" "$out/"
  "$RG" info "$out/image.bin" > "$out/info.txt" 2>&1 || true

  step "4. input vector (the interpreter's own SPL Token Transfer(250) test vector)"
  (cd "$HERE/tools/spl-vector" && cargo +1.98.1 run -q --release -- "$HERE/vectors")

  step "5. run the translated image and the sBPF interpreter (sbpf.bin) on the same inputs"
  local pub inp; pub=$(cat "$HERE/vectors/spl-transfer.public"); inp=$(cat "$HERE/vectors/spl-transfer.input")
  # shellcheck disable=SC2086
  "$RG" run "$out/image.bin" --public $pub --input $inp > "$out/run-transfer.txt"
  # shellcheck disable=SC2086
  "$RG" run "$CIRCUITS/guests-compiled/bin/sbpf.bin" --public $pub --input $inp > "$out/run-transfer.interpreter.txt"
  local eq=no; diff <(outputs < "$out/run-transfer.txt") <(outputs < "$out/run-transfer.interpreter.txt") >/dev/null && eq=yes
  printf '%-14s %12s %12s  %s\n' vector translated interpreter "outputs equal?"
  printf '%-14s %12s %12s  %s\n' transfer \
    "$(awk '/^cycles/{print $2}' "$out/run-transfer.txt")" \
    "$(awk '/^cycles/{print $2}' "$out/run-transfer.interpreter.txt")" "$eq"
  [ "$eq" = yes ] || { echo "MISMATCH on the SPL transfer" >&2; exit 1; }
}

case "$WHAT" in
  erc20) erc20 ;;
  spl)   spl ;;
  all)   erc20; spl ;;
  *) echo "usage: $0 [all|erc20|spl]" >&2; exit 2 ;;
esac

step "done. To deploy on RandProtocol (chain 13, whose genesis allows 65 535-word programs):"
cat <<EOF
  rand --key <wallet.key.json> program deploy $HERE/ethereum/out/image.bin
  rand --key <wallet.key.json> program deploy $HERE/solana/out/image.bin --public $HERE/solana/spl_token.so
  rand --key <wallet.key.json> call <program-id> \$(for w in \$(cat $HERE/vectors/erc20-approve.words); do printf -- '--input %s ' \$w; done)
EOF
