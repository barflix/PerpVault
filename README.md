# PerpVault

Cross-chain AMM for synthetic Bitcoin perpetual futures on Stacks. PerpVault provides a deep liquidity layer for leveraged BTC exposure and perpetual derivative markets, enabling traders to open long or short positions against a shared liquidity pool backed by STX collateral.

---

## Features

- **Leveraged perpetual positions** — Open long or short synthetic BTC positions with 1x to 100x leverage
- **AMM liquidity pool** — LPs deposit STX to earn a pro-rata share of trading fees
- **Funding rate mechanism** — Periodic funding payments balance long and short open interest
- **Liquidation engine** — Undercollateralized positions are liquidated with configurable rewards and insurance fund backstop
- **Insurance fund** — Absorbs bad debt before losses are socialized to LPs
- **Oracle-gated pricing** — A trusted oracle pushes BTC prices; stale prices are rejected
- **Slippage guards** — Min-size and min-payout parameters protect traders from adverse fills
- **Fee distribution** — Trading fees are split: 60% to LPs, 30% to protocol, 10% to the insurance fund
- **Admin controls** — Pause/unpause, protocol fee withdrawal, and insurance fund seeding

---

## Contract Architecture

### Constants

| Constant | Value | Description |
|---|---|---|
| `MAX-LEVERAGE` | 100 | Maximum allowed leverage multiplier |
| `MIN-LEVERAGE` | 1 | Minimum allowed leverage multiplier |
| `MIN-MARGIN` | 1,000,000 | Minimum margin in microstacks (1 STX) |
| `LIQUIDATION-THRESHOLD` | 5.00% | Equity ratio below which a position is liquidatable |
| `LIQUIDATION-FEE` | 2.00% | Penalty charged on liquidation |
| `TAKER-FEE` | 0.10% | Fee charged on position open and close |
| `MAKER-FEE` | 0.05% | Reserved maker fee rate |
| `FUNDING-PERIOD` | 480 blocks | Approximately 8 hours between funding settlements |
| `MAX-FUNDING-RATE` | 1.00% | Maximum funding rate per period |
| `MAX-OI-RATIO` | 80.00% | Maximum fraction of the pool that can be used as open interest |
| `PRICE-STALENESS-LIMIT` | 20 blocks | Maximum age of an accepted oracle price |
| `LP-FEE-SHARE` | 60.00% | Portion of fees distributed to LPs |
| `PROTOCOL-FEE-SHARE` | 30.00% | Portion of fees sent to protocol |
| `INSURANCE-FUND-SHARE` | 10.00% | Portion of fees sent to the insurance fund |

---

## Contract Functions

### Oracle

#### `update-price`
```
(update-price (price uint))
```
Called by the trusted oracle address to push the current BTC price in microstacks per BTC. Updates the price and the block timestamp used for staleness checks.

#### `set-oracle-address`
```
(set-oracle-address (new-oracle principal))
```
Owner-only. Sets the principal authorized to call `update-price`.

#### `get-oracle-price`
```
(get-oracle-price) -> { price: uint, updated-at: uint }
```
Returns the latest oracle price and the block it was recorded at.

---

### Funding Rate

#### `settle-funding`
```
(settle-funding)
```
Permissionless. Settles the funding rate and advances the cumulative funding indices for longs and shorts. Can only be called once per `FUNDING-PERIOD` blocks. The rate is proportional to the OI imbalance and capped at `MAX-FUNDING-RATE`.

#### `get-funding-state`
```
(get-funding-state) -> { cumulative-long, cumulative-short, last-block, current-rate }
```
Returns the current funding indices and the live funding rate.

---

### Liquidity Pool

#### `add-liquidity`
```
(add-liquidity (amount uint))
```
Deposits STX into the liquidity pool. Mints LP shares proportional to the depositor's contribution relative to the current pool balance. Minimum deposit is `MIN-MARGIN`.

#### `remove-liquidity`
```
(remove-liquidity (shares uint))
```
Burns LP shares and withdraws the pro-rata STX value. Reverts if withdrawing would leave the pool unable to cover existing open interest.

#### `get-lp-info`
```
(get-lp-info (provider principal)) -> { shares, pool-value-stx, deposited-at-block }
```
Returns the LP share balance and current STX value for a given provider.

#### `get-pool-state`
```
(get-pool-state) -> { pool-collateral, total-lp-shares, insurance-fund, total-long-oi, total-short-oi, protocol-fees }
```
Returns current pool metrics.

---

### Positions

#### `open-position`
```
(open-position (side uint) (collateral uint) (leverage uint) (min-size uint))
```
Opens a leveraged perpetual position.

| Parameter | Description |
|---|---|
| `side` | `u1` for long, `u2` for short |
| `collateral` | Margin in microstacks |
| `leverage` | Integer multiplier between 1 and 100 |
| `min-size` | Minimum synthetic BTC size to accept (slippage guard) |

Transfers collateral from the trader, deducts the taker fee, calculates the BTC position size at the current oracle price, and records the position with the funding index at open. Reverts if the resulting open interest would exceed `MAX-OI-RATIO` of the pool.

#### `close-position`
```
(close-position (position-id uint) (min-collateral-out uint))
```
Closes an open position at the current oracle price. Calculates PnL including accrued funding payments, deducts the exit fee, and transfers the net payout to the owner. `min-collateral-out` is a slippage guard on the payout. Losses remain in the pool as LP profit.

#### `add-margin`
```
(add-margin (position-id uint) (amount uint))
```
Tops up the collateral of an existing open position to reduce liquidation risk.

#### `get-position`
```
(get-position (position-id uint))
```
Returns full position data for a given position ID.

#### `get-position-pnl`
```
(get-position-pnl (position-id uint)) -> { position-id, pnl, equity, current-price, entry-price, collateral }
```
Calculates the current unrealized PnL and equity for an open position using the latest oracle price and cumulative funding index.

#### `get-user-position-count`
```
(get-user-position-count (owner principal)) -> uint
```
Returns the total number of positions (open and closed) recorded for a user.

#### `get-user-position-by-index`
```
(get-user-position-by-index (owner principal) (index uint)) -> uint
```
Returns the position ID at the given index in a user's position list.

---

### Liquidation

#### `is-liquidatable`
```
(is-liquidatable (position-id uint)) -> bool
```
Returns `true` if a position's equity has fallen below 5% of its initial collateral.

#### `liquidate`
```
(liquidate (position-id uint))
```
Liquidates an undercollateralized position. The caller receives half of the 2% liquidation fee as a reward. The remaining half seeds the insurance fund. Any bad debt (loss exceeding collateral) is covered first by the insurance fund, then socialized to the LP pool.

---

### Admin

#### `pause-vault`
```
(pause-vault)
```
Owner-only. Halts all state-modifying operations.

#### `unpause-vault`
```
(unpause-vault)
```
Owner-only. Resumes normal operation.

#### `withdraw-protocol-fees`
```
(withdraw-protocol-fees (recipient principal))
```
Owner-only. Transfers all accumulated protocol fees to the specified recipient.

#### `seed-insurance-fund`
```
(seed-insurance-fund (amount uint))
```
Owner-only. Deposits STX directly into the insurance fund.

---

### Vault Summary

#### `get-vault-summary`
```
(get-vault-summary)
```
Returns a complete snapshot of vault state including pool balances, open interest, oracle data, funding indices, and operational status.

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| u1000 | `ERR-NOT-AUTHORIZED` | Caller is not permitted to perform this action |
| u1001 | `ERR-INVALID-AMOUNT` | Amount is zero or otherwise invalid |
| u1002 | `ERR-INSUFFICIENT-BALANCE` | Caller has insufficient balance or shares |
| u1003 | `ERR-POSITION-NOT-FOUND` | Position does not exist or is already closed |
| u1004 | `ERR-VAULT-PAUSED` | Vault is paused |
| u1005 | `ERR-LEVERAGE-TOO-HIGH` | Requested leverage exceeds 100x |
| u1006 | `ERR-LEVERAGE-TOO-LOW` | Requested leverage is below 1x |
| u1007 | `ERR-BELOW-MIN-MARGIN` | Collateral is below the minimum margin |
| u1008 | `ERR-POOL-INSUFFICIENT-LIQ` | Pool lacks liquidity to cover the operation |
| u1009 | `ERR-PRICE-STALE` | Oracle price is older than 20 blocks |
| u1010 | `ERR-ALREADY-LIQUIDATABLE` | Position is already eligible for liquidation |
| u1011 | `ERR-NOT-LIQUIDATABLE` | Position is not eligible for liquidation |
| u1012 | `ERR-POSITION-OPEN` | Operation requires position to be closed |
| u1013 | `ERR-ZERO-SHARES` | LP share calculation produced zero shares |
| u1014 | `ERR-SLIPPAGE-EXCEEDED` | Output fell below the caller's slippage tolerance |
| u1015 | `ERR-INVALID-SIDE` | Side must be `u1` (long) or `u2` (short) |
| u1016 | `ERR-FUNDING-COOLDOWN` | Funding was settled too recently |
| u1017 | `ERR-ORACLE-NOT-SET` | No oracle price has been set |
| u1018 | `ERR-MAX-OI-EXCEEDED` | Open interest would exceed 80% of pool collateral |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2 or later
- [Node.js](https://nodejs.org) 18 or later (for testing)

### Setup

```bash
git clone <repository-url>
cd perpvault
clarinet install
```

### Project structure

```
perpvault/
├── contracts/
│   └── perp-vault.clar
├── tests/
│   └── perp-vault.test.ts
├── settings/
│   └── Devnet.toml
└── Clarinet.toml
```

---

## Running Tests

```bash
clarinet test
```

To run tests with verbose output:

```bash
clarinet test --reporter verbose
```

To check the contract for syntax and type errors without running tests:

```bash
clarinet check
```

---

## Local Development

Start a local Clarinet console to interact with the contract manually:

```bash
clarinet console
```

Example session — seed liquidity, open a long, then close it:

```clarity
;; Push an initial BTC price (as the oracle address, which defaults to tx-sender in devnet)
(contract-call? .perp-vault update-price u6500000000000)

;; Deposit liquidity
(contract-call? .perp-vault add-liquidity u100000000)

;; Open a 10x long with 10 STX margin, minimum 0 BTC size
(contract-call? .perp-vault open-position u1 u10000000 u10 u0)

;; View the position
(contract-call? .perp-vault get-position u1)

;; Close the position
(contract-call? .perp-vault close-position u1 u0)
```

---

## Deployment

### Devnet

```bash
clarinet deployments apply --devnet
```

### Testnet

Generate a deployment plan targeting testnet:

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

You will be prompted to sign the transaction with your testnet key. Ensure your deployer address has sufficient STX for transaction fees.

### Mainnet

```bash
clarinet deployments generate --mainnet
clarinet deployments apply --mainnet
```

Review the generated deployment plan in `deployments/` before applying to mainnet.

### Post-deployment configuration

After deployment, perform the following steps in order:

1. **Set the oracle address** — call `set-oracle-address` with the principal of your trusted price feed.
2. **Seed the insurance fund** — call `seed-insurance-fund` with an initial STX amount to backstop bad debt.
3. **Seed initial liquidity** — call `add-liquidity` to establish a non-zero pool balance before opening trading.
4. **Push an initial price** — have the oracle call `update-price` before any positions can be opened.
5. **Verify vault state** — call `get-vault-summary` to confirm all values are as expected before making the pool public.

---

## Security Considerations

- The contract owner key controls pause, fee withdrawal, oracle address, and insurance seeding. Use a multisig principal in production.
- Oracle integrity is critical. A compromised oracle can manipulate prices to drain the pool. Use a time-weighted or multi-source price feed where possible.
- The `MAX-OI-RATIO` cap limits directional exposure of the LP pool but does not eliminate it. LPs bear the net PnL of all traders.
- Funding settlement is permissionless but rate-limited to one call per `FUNDING-PERIOD`. Monitor for settlement delays that could allow funding to go unpaid.
- All amounts are denominated in microstacks (1 STX = 1,000,000 microstacks) and synthetic BTC units scaled by `PRECISION` (1,000,000).

---

## License

MIT