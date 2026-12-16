# Shader testnet relayer runbook

TESTNET ONLY. The relayer serves https://relayer.shaderprotocol.xyz/v1/info through the Cloudflare named tunnel "Shader-relay". Chains 46630 (Robinhood testnet) and 99801 (Elysium testnet) accept jobs; 998 and 84532 are disabled.

Never print, paste or commit the relayer key, the tunnel token or the Neon URL.

## Where things are

On the Grok Bot box the live checkout is `/workspace/shader-relayer-run` and the scripts are in `run/`. In the repo the same scripts live in `relayer/run/`; they find the checkout root from their own location, so they work in either place. Commands below use the box paths.

| What | Path |
|---|---|
| Supervisor (restarts relayer + tunnel if they exit) | `run/supervisor.sh` |
| Watchdog loop (checks every 20 s, restarts the supervisor if it died) | `run/watchdog.sh` |
| Cold start, idempotent | `run/start-all.sh` |
| Control | `run/relayerctl.sh {start\|stop\|restart\|status}` |
| Relayer launcher (loads secrets) | `run/launch-relayer.mjs` |
| Note index backfill (read-only on chain) | `run/note-indexer.mjs` |
| Neon schema | `relayer/neon-schema.sql` |
| Logs | `run/supervisor.log`, `run/watchdog.log`, `relayer.log`, `cloudflared.log` |

Secrets, all untracked and gitignored:
- relayer key: `RELAYER_PRIVATE_KEY`, or the box wallet file `/workspace/shader-testnet-wallets/relayer.json` (or `RELAYER_WALLET_FILE`)
- tunnel token: `run/cf/tunnel.env` (`TUNNEL_TOKEN=...`), or `TUNNEL_TOKEN` / `CLOUDFLARE_TUNNEL_TOKEN` in the environment
- Neon: `run/neon.env` (`DATABASE_URL=...`) or `DATABASE_URL`. Optional; without it the relayer just skips database logging.

## Commands

```bash
cd /workspace/shader-relayer-run
bash run/relayerctl.sh status    # processes + local and public /v1/info codes
bash run/start-all.sh            # start whatever is missing; safe to run repeatedly
bash run/relayerctl.sh stop      # intentional stop; watchdog will NOT restart it
bash run/relayerctl.sh restart   # stop, then start
tail -n 50 run/supervisor.log run/watchdog.log relayer.log
```

Check from anywhere: `curl -s -o /dev/null -w '%{http_code}\n' https://relayer.shaderprotocol.xyz/v1/info` should print 200.

## How it stays up

- The supervisor runs three loops: relayer, tunnel, and a 60 s local health check. If the relayer or cloudflared exits, its loop starts it again within about 2 s.
- Only one supervisor can run: a second copy exits. On start, a supervisor adopts a healthy running relayer and tunnel instead of starting duplicates, and removes leftover loops from an earlier supervisor, so two relayers never run at once.
- The watchdog loop checks every 20 s. If the supervisor is gone it runs `start-all.sh`. If local `/v1/info` fails twice it kills the relayer so it gets restarted. If the relayer is fine locally but the public URL fails three times it restarts cloudflared.
- The supervisor checks once a minute that the watchdog is alive and starts it if not.
- There is no cron, systemd or supervisord in this box, so the watchdog is a detached loop with a lock file instead of a cron job.

## After a box restart

Processes do not survive a box restart. `/workspace` files do. Run:

```bash
bash /workspace/shader-relayer-run/run/start-all.sh
```

## After a box replacement

Nothing starts the relayer automatically after the box is replaced or updated. Run the same one command:

```bash
bash /workspace/shader-relayer-run/run/start-all.sh
```

`start-all.sh` reinstalls npm dependencies if missing, rebuilds `dist/` (folders named `dist` are not kept across a replacement), restores the pinned verification key, downloads cloudflared if it is gone, restores `run/cf/tunnel.env` from `CLOUDFLARE_TUNNEL_TOKEN` if that variable is set, then starts the supervisor and watchdog and prints status.

It can only do that if the files survived. If `/workspace/shader-relayer-run` is missing, clone the repo there and copy `relayer/run/*` into `run/`. If the secret files are missing, they must be restored first:
- relayer key: restore `/workspace/shader-testnet-wallets/relayer.json` or export `RELAYER_PRIVATE_KEY`
- tunnel token: restore `run/cf/tunnel.env` (chmod 600) or rely on `CLOUDFLARE_TUNNEL_TOKEN`
- Neon (optional): restore `run/neon.env` or export `DATABASE_URL`

Keep copies of the relayer key and the tunnel token somewhere safe outside the box.

## Database

```bash
# read DATABASE_URL from run/neon.env without printing it, then apply the schema (idempotent)
node run/note-indexer.mjs    # backfill note_index from Robinhood testnet pool events
```
