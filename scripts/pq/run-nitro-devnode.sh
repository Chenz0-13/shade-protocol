#!/usr/bin/env bash
# Local Nitro dev node with Stylus (chain 412346) for the pool-verifier gas comparison. Needs Docker.
# Larger code size for the 33 KB Stylus program; max tx data 95,000 B (the dev sequencer inbox limit) so a
# 32-item proof (85 KB calldata) can be sent.
set -euo pipefail
IMAGE="${IMAGE:-offchainlabs/nitro-node:v3.13.0-b72783f}"
docker rm -f nitro-dev >/dev/null 2>&1 || true
docker run -d --name nitro-dev -p 127.0.0.1:8547:8547 "$IMAGE" --dev --http.addr 0.0.0.0 \
  --http.api=net,web3,eth,debug,arb --init.dev-max-code-size 131072 \
  --node.batch-poster.max-calldata-batch-size 250000 --execution.sequencer.max-tx-data-size 95000
until curl -s -X POST -H 'Content-Type: application/json' --data '{"jsonrpc":"2.0","method":"eth_chainId","params":[],"id":1}' http://127.0.0.1:8547 | grep -q result; do sleep 1; done
echo "nitro dev node up on http://127.0.0.1:8547"
