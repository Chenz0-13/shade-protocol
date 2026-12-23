# Shielded Crypto Options (`BTC`, `ETH`, `SOL`, `AVAX`)

Testnet only, unaudited. No token is offered and there is no token sale.

This document is Job 1 of the Experimental R&D track. It specifies fully collateralized, cash-settled European capped call and put spreads on `BTC`, `ETH`, `SOL`, and `AVAX`. The product goal is financial privacy with user-controlled disclosure. Core `ShadePoolV2` remains the Tier 1 audit target. Nothing in this spec changes `ShadePoolV2.sol`, the Plonky3 AIR, `PoolRecordHasher`, or `PoolStarkVerifier`.

## 1. Scope

In scope:

- Cash-settled European capped spreads on `BTC`, `ETH`, `SOL`, and `AVAX`.
- Settlement in shielded `USDC` notes that live in `ShadePoolV2`.
- Shared LP collateral through an ERC-4626 vault.
- Optional stealth funding and exits.
- Relayer batching so a user does not need a public gas EOA.
- Viewing-key encrypted option receipts for user-controlled disclosure.

Out of scope:

- Uncapped vanilla calls or puts.
- Margin, liquidations, or under-collateralized writing.
- Any asset other than `BTC`, `ETH`, `SOL`, and `AVAX`.
- Core `ShadePoolV2` circuit or verifier changes.
- Mainnet deployment.

## 2. Core architecture

Each listed market is a European capped spread:

- Call spread: long the lower strike, short the higher strike.
- Put spread: long the higher strike, short the lower strike.
- `maxPayout = (strikeHigh - strikeLow) * size`.
- The writer posts `maxPayout` in `USDC` before the option note exists.
- There are zero margin calls and zero public liquidations. Loss is bounded by the posted collateral for the writer and by the premium for the buyer.

At expiry the registry locks one settlement price per market. The pool then pays:

- Buyer: `payout` as a shielded `USDC` note.
- Writer / vault: `maxPayout - payout` as residual collateral.

All four underlyings settle in the same shielded `USDC` pool. That keeps one anonymity set across `BTC`, `ETH`, `SOL`, and `AVAX` option flow. The underlying never needs to enter the options contracts.

Cash settlement is European: exercise happens only at expiry, against the locked settlement price.

### 2.1 Settlement price

`OptionMarketRegistry.recordSettlementPrice(marketId)` may run only when `block.timestamp >= expiry`. It reads a primary aggregator and a secondary aggregator. Both feeds must be fresh inside the configured staleness window. The absolute deviation must be inside `maxDeviationBps`. The locked price is the integer median of the two answers, which for two feeds is their average. If the feeds diverge, the market pauses and settlement reverts.

### 2.2 Payout math

Prices and strikes use 8 decimal USD units. `size` is chosen so that `maxPayout` lands on a fixed `USDC` bucket after converting 8 decimal USD into 6 decimal `USDC`:

```text
width      = strikeHigh - strikeLow
maxPayout  = width * size / 10^(priceDecimals - usdcDecimals)
```

Call spread payout, in the same `USDC` units:

- `settlementPrice <= strikeLow`: `0`
- `settlementPrice >= strikeHigh`: `maxPayout`
- otherwise: `(settlementPrice - strikeLow) * size / 10^(priceDecimals - usdcDecimals)`

Put spread payout:

- `settlementPrice >= strikeHigh`: `0`
- `settlementPrice <= strikeLow`: `maxPayout`
- otherwise: `(strikeHigh - settlementPrice) * size / 10^(priceDecimals - usdcDecimals)`

The helper uses integer arithmetic, checks overflow before multiply, and never returns more than `maxPayout`.

Job 2 implements this helper on `OptionMarketRegistry` as `computeSpreadPayout`.

## 3. ERC standards and infrastructure alignment

### 3.1 ERC-4626 (`ShadeOptionsVault`)

`ShadeOptionsVault` is an ERC-4626 vault whose asset is testnet `USDC`. LPs deposit `USDC` and receive vault shares. The vault posts `maxPayout` collateral when it writes a spread, then receives residual collateral after expiry. Share price accounts for locked collateral, collected premium, and paid settlement. The vault is experimental custody. It is not `ShadePoolV2`. Job 3 rules are in section 11.

### 3.2 ERC-5564, ERC-6538, and ERC-8441

Optional stealth funding and exits use:

- ERC-5564 stealth addresses for one-time funding and payout destinations.
- ERC-6538 registry so a recipient can publish a stealth meta-address.
- ERC-8441 Phase 2 hybrid post-quantum stealth, so a later note path can bind a PQ viewing key without changing the Core pool circuit in this track.

Stealth is optional. A user who wants a public funding trail can skip it. Disclosure remains user-controlled: a viewing key can open that user's option receipts, and it cannot spend notes.

### 3.3 Gasless relayer batching and EIP-7702

Users submit signed intents to the existing Shader relayer. The relayer pays gas. EIP-7702 account abstraction is the planned path for EOAs that still need a delegated executor. The design goal is that a buyer or claimant never has to broadcast from a long-lived public gas wallet, because that wallet would link option flow to an EOA.

## 4. Shielded note spending strategies

### 4.1 Join-Split premium spend

Buying a spread is a Join-Split:

```text
1 shielded USDC note  ->  1 OptionNote commitment  +  1 shielded USDC change note
```

The spent `USDC` note is nullified in the options pool (Job 4). The premium moves into vault collateral accounting. Change returns as a shielded `USDC` note. Public observers see a batch, not a named buyer, a named premium, or a named strike, beyond the anonymity limits in section 6.

### 4.2 `OptionNote` Poseidon2 schema

```text
OptionNote = Poseidon2(
  assetId,
  isCall,
  strikeLow,
  strikeHigh,
  expiry,
  sizeBucket,
  ownerPubKey,
  blinding
)
```

`assetId` is one of `BTC`, `ETH`, `SOL`, `AVAX`. `sizeBucket` is one of the four allowed max-payout buckets. `ownerPubKey` is the shielded spending public key. `blinding` is a fresh field element. The nullifier is derived from the spending key and a unique `rho`, matching the Core note pattern without modifying the Core circuit in this job.

### 4.3 Denomination, expiry, and strike grid

Fixed max-payout buckets:

- `$100`
- `$500`
- `$2,500`
- `$10,000`

Expiries are standardized Friday 08:00 UTC, weekly or monthly. Each asset lists 3 to 5 strikes. The registry rejects any other expiry, any spread that is not `0 < strikeLow < strikeHigh`, and any size that does not land on an allowed bucket.

### 4.4 Batching, jitter, dummy claims, and receipts

- Orders enter a batched epoch. The relayer submits the epoch as one batch.
- Relayer delay jitter spreads inclusion times so a single order is harder to match to a public funding event.
- After expiry, a holder may submit a zero-payout dummy claim so claim traffic does not reveal that a note finished in the money.
- Option receipts are encrypted to the holder's viewing key. Sharing a viewing key is user-controlled disclosure. The spending key stays with the holder.

## 5. Contract layout (Jobs 2 to 6)

Isolated tree: `experimental/options/`.

| Job | Artifact | Role |
| --- | --- | --- |
| Job 1 | `docs/experimental/shielded-options-spec.md` | This spec and threat model. |
| Job 2 | `OptionMarketRegistry.sol` | Market listing, dual-oracle settlement, payout helper. |
| Job 3 | `ShadeOptionsVault.sol` | ERC-4626 shared LP collateral. Implemented in this tree. |
| Job 4 | `ShadeOptionsPool.sol` and ZK circuit | Shielded premium spend, `OptionNote` tree, claims. |
| Job 5 | Relayer batching | Epoch submission, jitter, dummy claims, gasless relay. |
| Job 6 | dApp options console | Desktop and mobile UI. |

Job 2 ships the registry, the three interfaces, and Foundry tests. Job 3 ships `ShadeOptionsVault` and Foundry tests. Later jobs fill in the pool, circuit, relayer, and console.

## 6. Pre-planned issues and workarounds

| Risk | Why it matters | Workaround |
| --- | --- | --- |
| Uncapped call liability | A naked call can lose more than posted collateral. | List only capped spreads. `maxPayout` is locked in the vault before the `OptionNote` is minted. No margin. No liquidation path. |
| Public premium leakage | A public premium or public buyer address deanonymizes the trade. | Join-Split from a shielded `USDC` note. Relayer pays gas. Receipt encrypted to the viewing key. |
| Thin strike anonymity set | A unique strike, size, or expiry can fingerprint a note. | Fixed buckets, Friday 08:00 UTC expiries, 3 to 5 strikes per asset, unified `USDC` settlement set across the four assets. |
| Expiry claim timing leak | Claiming only when in the money leaks the payoff. | Batch claims in an expiry epoch. Allow zero-payout dummy claims. Relayer jitter. |
| Oracle flash wicks and staleness | A wick or a stale feed can mis-settle a spread. | Dual aggregators, max staleness window, max deviation circuit breaker, median lock, emergency pause. |
| LP toxic flow and adverse selection | Informed buyers can pick off stale quotes. | Fully collateralized vault, bucketed sizes, standardized expiries, and later quote windows that LPs can pause. Testnet only. |
| Mobile ZK proving overhead | Phone proving can be slow or leak timing. | Desktop prover first. Mobile can delegate proving to a user-chosen prover or wait for a later mobile prover. Relayer still hides the gas EOA. |
| Core audit scope creep | Mixing options into `ShadePoolV2` would enlarge the Core audit. | Keep options in `experimental/options/`. Do not edit Core `ShadePoolV2`, the AIR, or the verifier in this track. Settlement consumes shielded `USDC` notes through a later adapter, after Core review. |

## 7. Desktop and mobile UI design spec

Visual language matches the Shader console: lime on obsidian, square panels, condensed headings.

### 7.1 Desktop: three-zone console

1. Asset and expiry ribbon. Chips for `BTC`, `ETH`, `SOL`, `AVAX`. Friday 08:00 UTC weekly and monthly expiries.
2. Strike board. 3 to 5 strike cards per asset. Selecting a card draws the capped payoff curve in lime on obsidian, including `maxPayout`.
3. Sticky shielded order ticket, plus a `My Shielded Options` drawer. The ticket spends a shielded `USDC` note, shows the Join-Split change note, and never asks for a public gas wallet. The drawer lists option receipts that the local viewing key can open.

### 7.2 Mobile: thumb-first

- Swipeable asset and expiry chips.
- Strike cards in a vertical stack.
- Bottom-sheet order ticket with the same Join-Split fields as desktop.
- `My Shielded Options` as a second bottom sheet.
- No hover-only actions. Primary actions sit in the thumb zone.

Copy on both surfaces: Testnet only, unaudited. Financial privacy. User-controlled disclosure.

## 8. Threat model notes

Adversaries:

- A chain observer who sees batches, oracle updates, and vault TVL.
- A malicious relayer who sees intent metadata needed to build a batch.
- A stale or manipulated oracle.
- An LP who wants to infer buyer identity from timing.

Trust assumptions:

- At least one of the two oracle feeds is honest, and divergence pauses the market.
- The relayer can delay or censor, but cannot spend a note without a valid proof (Job 4).
- Viewing keys disclose only what the holder chooses to share.

Residual leaks that this design reduces and does not erase:

- Vault TVL and locked collateral are public.
- Epoch batch size is public.
- A unique funding transaction that is not stealthed can still correlate with later shielded flow.
- Dummy claims cost a proof and a batch slot.

## 9. Six-job build roadmap

1. Job 1: Spec. This document.
2. Job 2: Registry. `OptionMarketRegistry` plus Foundry tests.
3. Job 3: ERC-4626 vault. `ShadeOptionsVault` is implemented in `experimental/options`.
4. Job 4: Shielded pool and ZK circuit. Join-Split, `OptionNote`, claims.
5. Job 5: Relayer batching. Epochs, jitter, dummy claims, gasless relay.
6. Job 6: dApp options console. Desktop three-zone layout and mobile bottom sheets.

Each job stays on testnet. Each job stays unaudited until a later independent review that is separate from the Core `ShadePoolV2` audit.

## 10. Job 2 registry rules

`OptionMarketRegistry` enforces:

- Assets: `BTC`, `ETH`, `SOL`, `AVAX` only.
- Dual-oracle config per asset: primary, secondary, max staleness, max deviation bps.
- Friday 08:00 UTC expiries.
- `0 < strikeLow < strikeHigh`.
- Max payout in `{100, 500, 2500, 10000}` `USDC` (6 decimal units).
- At most 5 markets per asset and expiry.
- Owner or `ShaderPQGuard` governance, including emergency pause.
- `recordSettlementPrice` locks the median once, after expiry, only if both feeds are fresh and inside deviation.
- `computeSpreadPayout` is pure, overflow-safe, and capped at `maxPayout`.

## 11. Job 3 vault rules

`ShadeOptionsVault` is implemented in `experimental/options/src/ShadeOptionsVault.sol`. Testnet only, unaudited. It is experimental custody. It is not `ShadePoolV2`. Financial privacy with user-controlled disclosure stays in the later shielded pool.

The vault is an ERC-4626 share token over 6 decimal testnet `USDC`. Share price includes idle `USDC`, reserved collateral, collected premium, and settlement payouts.

Inflation protection uses the OpenZeppelin virtual shares and virtual assets offset: `shares = assets * (supply + 10^decimalsOffset) / (assets + 1)` with `decimalsOffset = 6`. A deposit that would mint zero shares reverts, so the depositor keeps the `USDC`.

Collateral rules:

- `reservedCollateral` is `USDC` locked to back open capped spreads. `lockedCollateral()` returns the same value.
- `availableLiquidity() = totalAssets() - reservedCollateral`.
- `maxUtilizationBps` defaults to 8000 and cannot be set above 9500.
- `lockCollateral` and `reserveCollateral` revert unless `reservedCollateral + amount <= totalAssets * maxUtilizationBps / 10_000` and `amount <= availableLiquidity()`.
- `paySettlement` reverts unless `payout <= reservedToRelease`. It releases `reservedToRelease` and transfers `payout` to the settlement receiver. Residual collateral stays in the vault for LPs.
- `maxWithdraw` and `maxRedeem` are capped by `availableLiquidity()`, so an LP cannot withdraw collateral that backs an open spread.
- The owner configures the vault and the options pool. Only the options pool can reserve, release, collect premium, and settle.
- Deposit and withdrawal pauses stop LP entry and exit. Settlement accounting still runs, so reserved collateral is not trapped.
- Market locks from `lockCollateral` stay separate from unattributed reserves from `reserveCollateral`. A release must name the same bucket.
