# DSC — Decentralized Stable Coin (Foundry)

A learning-grade, overcollateralized stablecoin built with **Foundry + Solidity**, designed both as a readable reference implementation and as a **template you can fork to build your own stablecoin**.

> ⚠️ **Status:** educational project. Unaudited, intentionally minimal (no governance, fees, pause, or upgradeability). Do not use with real funds on mainnet. The point is clear, tested mechanics you can extend — see [Known limitations](#known-limitations--extension-points).

**What it does, in one sentence:** lock up volatile crypto collateral (WETH/WBTC), mint a dollar-pegged token (DSC, $1.00) against it at **200%+ collateralization**, spend the DSC freely, and burn it later to unlock your collateral — with permissionless liquidation (10% bonus) protecting the peg when positions go underwater.

---

## Table of Contents

- [How it works](#how-it-works)
- [Key design choices](#key-design-choices)
- [Core concepts (read this first)](#core-concepts-read-this-first)
- [Main functions](#main-functions)
- [Project structure](#project-structure)
- [Quick start](#quick-start)
- [Configuration (.env)](#configuration-env)
- [Build, test, deploy](#build-test-deploy)
- [Testing](#testing)
- [Using this as a template for your own stablecoin](#using-this-as-a-template-for-your-own-stablecoin)
- [Known limitations & extension points](#known-limitations--extension-points)
- [Security notes](#security-notes)
- [License](#license)

## How it works

```
   deposit WETH/WBTC          mint DSC                spend DSC
  ─────────────────►  DSCEngine  ─────────►  your wallet ─────────► goods/services,
        ▲                    │                                  merchant, savings…
        │                    │  debt recorded in engine              │
        │                    ▼                                       ▼
  collateral back ◄── burn DSC ◄── reacquire DSC if you spent it ────┘

  Price crash → health factor < 1 → anyone can liquidate:
  liquidator burns their DSC to cover your debt, seizes collateral + 10% bonus.
```

**Lifecycle of a position**

1. **Deposit** collateral (WETH or WBTC) — the engine records it under your address.
2. **Mint** DSC — allowed only while your health factor stays ≥ 1 (i.e. collateral ≥ 200% of debt).
3. **Spend/transfer DSC** freely — it's a normal ERC20. _Spending does not reduce what you owe_ (see below).
4. **Exit:** burn DSC to repay debt and redeem collateral — all of it, or proportionally. To withdraw everything you must repay the full recorded debt, buying DSC back if you spent some.
5. **Liquidation:** if collateral value falls so health factor < 1, anyone can repay part/all of your debt with their own DSC and seize proportional collateral plus a 10% bonus.

## Key design choices

| Choice                               | This project                                                                                 | Why                                                                                                           |
| ------------------------------------ | -------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| Relative stability                   | Pegged to USD ($1.00 DSC)                                                                    | The goal of the token                                                                                         |
| Collateral                           | Exogenous crypto — WETH & WBTC (ERC20 wrappers of ETH/BTC)                                   | Backing exists outside the token itself (unlike algorithmic/endogenous designs)                               |
| Mint mechanism                       | Algorithmic/decentralized: mint only against locked collateral                               | No trusted minter; solvency enforced on-chain                                                                 |
| Minimum collateralization            | **200%** (`LIQUIDATION_THRESHOLD = 50/100` counts only half of collateral value)             | Buffer against volatility + oracle latency                                                                    |
| Liquidation                          | Permissionless, partial allowed, **10% bonus**, must strictly improve target's health factor | Incentivizes keepers; prevents making bad positions worse (see Limitations)                                   |
| Price feeds                          | Chainlink `AggregatorV3Interface` (USD pairs), read through `src/libraries/OracleLib.sol`    | Decentralized oracle; decimals read dynamically per feed; stale/invalid data reverts instead of being trusted |
| Governance / fees / pause / upgrades | **None — immutable & minimal by design**                                                     | Simplicity for learning; add your own (see Limitations)                                                       |

## Core concepts (read this first)

### Debt ledger ≠ wallet balance — the most important idea

The engine tracks two separate things:

- `s_userDscMinted[user]` — the user's **recorded debt** inside the engine. Only engine burn paths change this.
- `dsc.balanceOf(user)` — DSC tokens in the user's wallet. Plain ERC20 transfers update this.

Spending DSC moves wallet balance to the buyer/merchant; the debt record stays at the original amount. That's why you must reacquire DSC before fully redeeming: the system always settles the _ledger_, not your wallet. This separation is what prevents "spend your DSC, burn the leftovers, withdraw everything, leave unbacked coins circulating" attacks.

### Health factor

```
adjustedCollateral = collateralValueUsd × 50 / 100
healthFactor       = adjustedCollateral × 1e18 / totalDscMinted
```

- `healthFactor ≥ 1e18 (1.0)` → healthy; minting/redeeming allowed
- `healthFactor < 1e18` → liquidatable
- Zero debt → `type(uint256).max` (nothing to liquidate)

Example: deposit 10 ETH at $2,000 (= $20,000 collateral). Adjusted value = $10,000. You can mint up to 10,000 DSC (HF exactly 1.0); minting 5,000 DSC gives HF 2.0.

### Decimal handling (no hardcoded assumptions)

Token amounts, feed answers, and USD values all have different decimals (e.g. WBTC = 8, WETH = 18, Chainlink USD feeds = 8). The engine reads each token's and feed's `decimals()` **once at construction**, bounds-checks them (≤ 18), and stores them — conversions (`getRealTimeUsdValueOfCollateral`, `getTokenAmountFromUsd`) derive their scaling from those stored values using `Math.mulDiv`. This is what makes 18-, 8-, and 6-decimal tokens all value correctly.

### Oracle safety

All price reads go through `OracleLib.staleCheckLatestRoundData()` in `src/libraries/OracleLib.sol`. Before the engine uses any Chainlink answer, the library rejects data that is incomplete (`answeredInRound < roundId`), never updated (`updatedAt == 0`), timestamped in the future (`block.timestamp < updatedAt`), or stale (older than the library's `TIMEOUT` of 3 hours). The engine separately rejects non-positive answers.

**If the oracle stops working, the engine freezes — by design.** When a feed goes down or its data becomes stale/invalid, price-dependent transactions (minting, redeeming, liquidating, and health-factor-dependent operations) start reverting with `OracleLib__StalePriceFeed`. This fail-closed behavior is a protective feature, not a bug: the protocol refuses to mint DSC, release collateral, or liquidate positions using prices it cannot trust, which prevents unbacked minting and unfair liquidations during an oracle outage. The trade-off is that users cannot perform those price-dependent actions until the feed recovers and publishes a fresh, valid round — funds tied to those actions remain effectively locked in the meantime, rather than being exposed to a wrong price. (The single global 3-hour `TIMEOUT` in `OracleLib` is a documented simplification; production feeds have per-feed heartbeats.)

## Main functions

**Entry points (users)**

| Function                                              | What it does                                                  |
| ----------------------------------------------------- | ------------------------------------------------------------- |
| `depositCollateral(token, amount)`                    | Lock collateral only                                          |
| `mintDsc(amount)`                                     | Mint DSC against already-deposited collateral (HF-checked)    |
| `depositCollateralAndMintDsc(token, collateral, dsc)` | Both of the above in one transaction                          |
| `burnDsc(amount)`                                     | Repay debt by burning your DSC (approval required)            |
| `redeemCollateral(token, amount)`                     | Withdraw collateral only (HF re-checked afterwards)           |
| `redeemCollateralForDsc(token, collateral, dsc)`      | Burn DSC + withdraw collateral in one transaction             |
| `liquidate(collateral, user, debtToCover)`            | Cover an underwater user's debt, seize collateral + 10% bonus |

**Internal helpers** (policy-free mechanics — entrypoints add events/health checks): `_burnDsc(amount, onBehalfOf, dscFrom)`, `_redeemCollateral(token, amount, from, to)`, `_healthFactor(user)`, `_getAccountInformation(user)`, `_revertIfHealthFactorIsBelowThreshold(user)`.

**Views:** `getRealTimeUsdValueOfCollateral`, `getTokenAmountFromUsd`, `getHealthFactor`, `getAccountCollateralValueInUsd`, `getAccountInformation`, plus getters for feeds, decimals, collateral tokens, per-user balances/debt, and the DSC token address. Full NatSpec with worked examples lives in `src/DSCEngine.sol`.

## Project structure

```
src/
  DSCEngine.sol              # core logic: deposits, mint/burn, health factor, liquidation, oracle pricing
  DecentralizedStableCoin.sol# the DSC ERC20 token (engine-owned minter/burner)
  libraries/
    OracleLib.sol            # Chainlink stale/invalid-data checks; stale feeds freeze price-dependent operations
script/
  DeployDSC.s.sol            # deploys DSC + engine, transfers token ownership to the engine
  HelperConfig.s.sol         # per-network config: real Sepolia addresses/feeds, or local mocks on Anvil
test/
  unit/DSCEngineTest.t.sol   # 105 deterministic unit tests, sectioned by function
  invariant/Handler.t.sol    # stateful-fuzz handler (deposit/mint/redeem with per-call guards)
  invariant/InvariantsTest.t.sol # invariant: total collateral value >= DSC total supply
  mocks/MockV3Aggregator.sol # Chainlink feed mock (configurable decimals/price)
```

Deployment wiring detail: the DSC token's `mint`/`burn` are `onlyOwner`, and the deploy script transfers ownership to the engine — the engine is the only minter, ever.

## Quick start

### Prerequisites

- [Foundry](https://book.getfoundry.sh/getting-started/installation) (`forge`, `cast`, `anvil`)
- Git

### Option A — clone this repo (recommended)

```bash
git clone https://github.com/nits1991/foundry-defi-stablecoin.git
cd foundry-defi-stablecoin

forge install foundry-rs/forge-std@v1.17.0 --no-commit
forge install openzeppelin/openzeppelin-contracts@v5.7.0 --no-commit
forge install smartcontractkit/chainlink-evm@contracts-v2.0.0 --no-commit

forge build && forge test
```

Dependencies are **not** vendored in this repo (`lib/` is gitignored and is not committed) — the pinned `forge install` commands above populate `lib/` locally (forge-std v1.17.0, OpenZeppelin Contracts v5.7.0, Chainlink EVM contracts v2.0.0), wired via remappings in `foundry.toml`. The committed `foundry.lock` records these exact versions/revisions so installs are reproducible. (`forge install` also writes local `.gitmodules` entries on your machine; you don't need to commit them.)

### Option B — fresh project with the same dependencies

```bash
forge init foundry-defi-stablecoin && cd foundry-defi-stablecoin
forge install foundry-rs/forge-std@v1.17.0 --no-commit
forge install openzeppelin/openzeppelin-contracts@v5.7.0 --no-commit
forge install smartcontractkit/chainlink-evm@contracts-v2.0.0 --no-commit
```

(`forge init` already scaffolds its own `lib/forge-std` at the template's bundled version; run the forge-std install line anyway to pin v1.17.0 exactly as above — if forge complains `lib/forge-std` already exists, delete that folder first and re-run.)

Then copy `src/`, `script/`, `test/` from this repo and ensure `foundry.toml` contains:

```toml
remappings = [
    "@openzeppelin/=lib/openzeppelin-contracts/",
    "@chainlink/=lib/chainlink-evm/",
]
```

## Configuration (.env)

Create a local `.env` (never committed) with variable **names** like:

```bash
SEPOLIA_RPC_URL=        # your Sepolia RPC endpoint (fork tests + deployment)
PRIVATE_KEY=            # throwaway/burner key only — never a main wallet
ETHERSCAN_API_KEY=      # optional, for contract verification
```

Rules: check presence without printing values (`test -n "$SEPOLIA_RPC_URL"`); for `forge test` any valid throwaway key works (nothing is broadcast to a real network); real deployments should use an encrypted keystore/hardware wallet instead of a plaintext key.

## Build, test, deploy

```bash
forge build
forge test                                   # local tests: 105 unit + invariant (Anvil mocks)
forge test --fork-url "$SEPOLIA_RPC_URL"     # fork mode (same suite, deterministic mocks on fork state)
forge test -vvvv                             # verbose traces when debugging
```

Deploy locally (Anvil):

```bash
anvil                                        # terminal 1
forge script script/DeployDSC.s.sol:DeployDSC \
  --rpc-url http://127.0.0.1:8545 \
  --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae78247b75c09c5fb55acc7b594e35f6a6a0ec1  \
  --broadcast
```

Deploy to Sepolia (dry-run first!): omit `--broadcast` to simulate and review every address/argument, then add `--broadcast` (and `--verify` if you have an explorer key). Before any real deployment, verify the configured token/feed addresses actually have code on that chain — `HelperConfig` addresses must be checked per network.

## Testing

`test/unit/DSCEngineTest.t.sol` — 105 deterministic tests mirroring the engine's sections: constructor config, price-feed conversions (both directions, stale via `OracleLib` / zero / negative prices), deposit (storage/balances/events/reverts), mint limits and boundaries, health factor & account valuation, combined deposit+mint, redeem, burn, redeem-for-DSC, and an exhaustive liquidation section (full/partial/sequential, 110%-improvement boundary, insufficient Dsc/collateral, liquidator funding/approval, second-token seizure — each with rollback assertions). Fork mode runs the identical suite deterministically.

`test/invariant/` adds a handler-based stateful-fuzz suite (16,384 calls per run): the `Handler` randomly deposits, mints, and redeems as fuzzed senders with per-call guards (funding/approvals mocked, amounts bounded by balance and health-factor headroom), asserting the core solvency invariant that total collateral value always covers DSC total supply. Stateless fuzz suites are a natural next addition (see Limitations).

Run everything with the commands above; after any change, re-run local **and** fork suites.

## Using this as a template for your own stablecoin

1. **Rename & rebrand:** token `name/symbol` in `src/DecentralizedStableCoin.sol`; contract/error names if you wish.
2. **Choose collateral:** add/remove pairs in `script/HelperConfig.s.sol` (real addresses + feeds per chain). Only list tokens you've vetted (fee-on-transfer, rebasing, pausable, or upgradeable tokens each change the accounting assumptions — see `src/DSCEngine.sol` notes).
3. **Set risk parameters:** `LIQUIDATION_THRESHOLD` (collateralization floor), `LIQUIDATION_BONUS`, `OracleLib.TIMEOUT` in `src/libraries/OracleLib.sol` (oracle staleness limit — per-feed in production), `MAX_SUPPORTED_DECIMALS`.
4. **Decide your additions:** stability fee, debt ceilings, pause/governance, per-feed timeouts + L2 sequencer checks, auctions/bad-debt backstop, `SafeERC20` hardening for exotic tokens.
5. **Keep the tests:** rename/re-point them as you change parameters; add invariant tests (solvency: `totalSupply == Σ debts`; collateral conservation) before adding features.
6. **Deploy via the scripts**, verify ownership transfer to your engine, and read back on-chain config with `cast call`.

## Known limitations & extension points

This is a learning implementation — deliberate gaps you may want to close for production:

- **No stability fee, governance, pause, or upgradeability** — parameters are immutable constants.
- **Single global oracle timeout** (`OracleLib.TIMEOUT`, 3h) instead of per-feed heartbeat-based limits; no L2 sequencer-uptime check. When a feed is stale or invalid, `OracleLib` makes price-dependent operations revert and freezes those flows until a fresh price arrives — protective against bad prices, but it also means no emergency override exists while the oracle is down.
- **Liquidation dead zone:** with a 10% bonus, positions at ≤110% collateralization cannot be partially liquidated (seizure would worsen or not improve their health factor) and become stuck bad debt. Production designs add auctions, backstops (insurance/stability pools), or recapitalization.
- **Standard-token assumption:** deposits credit the requested amount; fee-on-transfer/rebasing tokens would desync internal records from actual holdings.
- **No liquidation-event metadata beyond events**, no interest accrual, no debt ceilings, unbounded collateral-type loop in account valuation (fine at 2 tokens, revisit at scale).
- **Not audited.** Treat any mainnet use as unsafe without a professional audit, monitoring, and incident runbook.

Ideas contributors often add next: stateless fuzz suites and more invariants (e.g. evergreen getter invariants), per-feed timeouts stored at construction, sequencer guard, `SafeERC20`, balance-delta deposits, stability fee, Dutch-auction liquidation, and a stability-pool backstop.

## Security notes

- Checks-effects-interactions ordering, `nonReentrant` on value-moving entrypoints, custom errors everywhere, `Math.mulDiv` for mul-div math, dynamic oracle decimals, and staleness/positivity checks on every price read via `OracleLib` — a stale or broken feed deliberately freezes price-dependent operations rather than letting the protocol act on an untrusted price.
- The DSC token is owned by the engine (`onlyOwner` mint/burn); deployment scripts transfer and tests assert this.
- Never commit `.env` or private keys. Test keys are throwaway; deployment keys belong in encrypted keystores/hardware wallets.

## License

MIT — see [LICENSE](LICENSE). Fork it, learn from it, build your own stablecoin on top of it.
