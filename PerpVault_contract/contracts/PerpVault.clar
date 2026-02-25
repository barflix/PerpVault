;; PerpVault - Cross-chain AMM for Synthetic Bitcoin Perpetual Futures
;; Deep liquidity layer for leveraged BTC exposure and perpetual derivative markets on Stacks
;; Version: 1.0.0

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED         (err u1000))
(define-constant ERR-INVALID-AMOUNT         (err u1001))
(define-constant ERR-INSUFFICIENT-BALANCE   (err u1002))
(define-constant ERR-POSITION-NOT-FOUND     (err u1003))
(define-constant ERR-VAULT-PAUSED           (err u1004))
(define-constant ERR-LEVERAGE-TOO-HIGH      (err u1005))
(define-constant ERR-LEVERAGE-TOO-LOW       (err u1006))
(define-constant ERR-BELOW-MIN-MARGIN       (err u1007))
(define-constant ERR-POOL-INSUFFICIENT-LIQ  (err u1008))
(define-constant ERR-PRICE-STALE            (err u1009))
(define-constant ERR-ALREADY-LIQUIDATABLE   (err u1010))
(define-constant ERR-NOT-LIQUIDATABLE       (err u1011))
(define-constant ERR-POSITION-OPEN          (err u1012))
(define-constant ERR-ZERO-SHARES            (err u1013))
(define-constant ERR-SLIPPAGE-EXCEEDED      (err u1014))
(define-constant ERR-INVALID-SIDE           (err u1015))
(define-constant ERR-FUNDING-COOLDOWN       (err u1016))
(define-constant ERR-ORACLE-NOT-SET         (err u1017))
(define-constant ERR-MAX-OI-EXCEEDED        (err u1018))

;; Precision and scaling
(define-constant PRECISION u1000000)           ;; 6 decimal places
(define-constant PERCENT-BASE u10000)          ;; 100.00% = 10000
(define-constant MAX-LEVERAGE u100)            ;; 100x max leverage
(define-constant MIN-LEVERAGE u1)              ;; 1x min leverage
(define-constant MIN-MARGIN u1000000)          ;; 1 STX minimum margin (in microstacks)
(define-constant LIQUIDATION-THRESHOLD u500)   ;; 5.00% of PERCENT-BASE
(define-constant LIQUIDATION-FEE u200)         ;; 2.00% liquidation penalty
(define-constant TAKER-FEE u10)                ;; 0.10% taker fee
(define-constant MAKER-FEE u5)                 ;; 0.05% maker fee
(define-constant FUNDING-PERIOD u480)          ;; ~8 hours in blocks (~480 blocks)
(define-constant MAX-FUNDING-RATE u100)        ;; 1.00% max funding rate per period
(define-constant INSURANCE-FUND-SHARE u1000)   ;; 10.00% of fees go to insurance fund
(define-constant LP-FEE-SHARE u6000)           ;; 60.00% of fees go to LPs
(define-constant PROTOCOL-FEE-SHARE u3000)     ;; 30.00% of fees go to protocol
(define-constant MAX-OI-RATIO u8000)           ;; 80.00% of pool can be used as OI
(define-constant PRICE-STALENESS-LIMIT u20)    ;; Price valid for 20 blocks

;; Position sides
(define-constant SIDE-LONG  u1)
(define-constant SIDE-SHORT u2)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var vault-paused bool false)
(define-data-var next-position-id uint u1)
(define-data-var total-lp-shares uint u0)
(define-data-var pool-collateral uint u0)        ;; Total STX in pool (microstacks)
(define-data-var insurance-fund uint u0)         ;; Insurance fund balance (microstacks)
(define-data-var protocol-fees-collected uint u0)
(define-data-var total-long-oi uint u0)          ;; Total long open interest (synthetic BTC, scaled by PRECISION)
(define-data-var total-short-oi uint u0)         ;; Total short open interest (synthetic BTC, scaled by PRECISION)
(define-data-var last-funding-block uint u0)     ;; Block of last funding settlement
(define-data-var cumulative-funding-long int 0)  ;; Cumulative funding paid by longs (scaled)
(define-data-var cumulative-funding-short int 0) ;; Cumulative funding paid by shorts (scaled)
(define-data-var oracle-price uint u0)           ;; Latest BTC price in microstacks per BTC
(define-data-var oracle-block uint u0)           ;; Block when oracle was last updated
(define-data-var oracle-address principal CONTRACT-OWNER)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; LP provider shares
(define-map lp-shares
  { provider: principal }
  { shares: uint, deposited-at-block: uint }
)

;; Perp positions
(define-map positions
  { position-id: uint }
  {
    owner: principal,
    side: uint,                   ;; SIDE-LONG or SIDE-SHORT
    collateral: uint,             ;; Margin in microstacks
    leverage: uint,               ;; e.g. 10 = 10x
    size-in-btc: uint,            ;; Position size in synthetic BTC (scaled by PRECISION)
    entry-price: uint,            ;; Entry price in microstacks per BTC
    funding-index-at-open: int,   ;; Cumulative funding index at position open
    opened-at-block: uint,
    is-open: bool
  }
)

;; Index of open positions per user
(define-map user-positions
  { owner: principal, index: uint }
  { position-id: uint }
)

(define-map user-position-count
  { owner: principal }
  { count: uint }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (is-contract-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (assert-not-paused)
  (if (var-get vault-paused)
    ERR-VAULT-PAUSED
    (ok true)
  )
)

(define-private (get-oracle-price-checked)
  (let (
    (price (var-get oracle-price))
    (last-block (var-get oracle-block))
  )
    (asserts! (> price u0) ERR-ORACLE-NOT-SET)
    (asserts! (<= (- stacks-block-height last-block) PRICE-STALENESS-LIMIT) ERR-PRICE-STALE)
    (ok price)
  )
)

;; Divide a by b, both PRECISION-scaled, return PRECISION-scaled result
(define-private (div-precision (a uint) (b uint))
  (/ (* a PRECISION) b)
)

;; Calculate fee amount: value * fee-bps / PERCENT-BASE
(define-private (calc-fee (value uint) (fee-bps uint))
  (/ (* value fee-bps) PERCENT-BASE)
)

;; Absolute value of int
(define-private (abs-int (v int))
  (if (< v 0) (* v -1) v)
)

;; ============================================================
;; ORACLE
;; ============================================================

(define-public (set-oracle-address (new-oracle principal))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (var-set oracle-address new-oracle)
    (ok true)
  )
)

;; Called by the trusted oracle to push the BTC price (microstacks per BTC)
(define-public (update-price (price uint))
  (begin
    (asserts! (is-eq tx-sender (var-get oracle-address)) ERR-NOT-AUTHORIZED)
    (asserts! (> price u0) ERR-INVALID-AMOUNT)
    (var-set oracle-price price)
    (var-set oracle-block stacks-block-height)
    (ok price)
  )
)

(define-read-only (get-oracle-price)
  (ok { price: (var-get oracle-price), updated-at: (var-get oracle-block) })
)

;; ============================================================
;; FUNDING RATE
;; ============================================================

;; Funding rate: positive -> longs pay shorts, negative -> shorts pay longs.
;; Rate is proportional to OI imbalance, capped at MAX-FUNDING-RATE per period.
(define-private (calc-funding-rate)
  (let (
    (long-oi  (var-get total-long-oi))
    (short-oi (var-get total-short-oi))
    (total-oi (+ long-oi short-oi))
  )
    (if (is-eq total-oi u0)
      0
      (if (> long-oi short-oi)
        (to-int (/ (* (- long-oi short-oi) MAX-FUNDING-RATE) total-oi))
        (* -1 (to-int (/ (* (- short-oi long-oi) MAX-FUNDING-RATE) total-oi)))
      )
    )
  )
)

;; Settle funding: update cumulative indices for longs and shorts.
;; Anyone can call this once per FUNDING-PERIOD blocks.
(define-public (settle-funding)
  (begin
    (asserts! (>= (- stacks-block-height (var-get last-funding-block)) FUNDING-PERIOD) ERR-FUNDING-COOLDOWN)
    (let (
      (rate (calc-funding-rate))
      (blocks-elapsed (- stacks-block-height (var-get last-funding-block)))
      (periods (/ blocks-elapsed FUNDING-PERIOD))
      (delta (* rate (to-int periods)))
    )
      (var-set cumulative-funding-long  (+ (var-get cumulative-funding-long)  delta))
      (var-set cumulative-funding-short (+ (var-get cumulative-funding-short) (* delta -1)))
      (var-set last-funding-block stacks-block-height)
      (ok { rate: rate, periods: periods, delta: delta })
    )
  )
)

(define-read-only (get-funding-state)
  (ok {
    cumulative-long:  (var-get cumulative-funding-long),
    cumulative-short: (var-get cumulative-funding-short),
    last-block:       (var-get last-funding-block),
    current-rate:     (calc-funding-rate)
  })
)

;; ============================================================
;; LIQUIDITY POOL (LP)
;; ============================================================

;; Deposit STX into the liquidity pool and receive pro-rata LP shares
(define-public (add-liquidity (amount uint))
  (begin
    (try! (assert-not-paused))
    (asserts! (>= amount MIN-MARGIN) ERR-INVALID-AMOUNT)
    (let (
      (pool-bal (var-get pool-collateral))
      (total-shares (var-get total-lp-shares))
      (shares-to-mint
        (if (or (is-eq total-shares u0) (is-eq pool-bal u0))
          amount
          (/ (* amount total-shares) pool-bal)
        )
      )
    )
      (asserts! (> shares-to-mint u0) ERR-ZERO-SHARES)
      (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
      (let (
        (existing (default-to { shares: u0, deposited-at-block: u0 }
                    (map-get? lp-shares { provider: tx-sender })))
      )
        (map-set lp-shares { provider: tx-sender }
          {
            shares: (+ (get shares existing) shares-to-mint),
            deposited-at-block: stacks-block-height
          }
        )
      )
      (var-set pool-collateral (+ pool-bal amount))
      (var-set total-lp-shares (+ total-shares shares-to-mint))
      (ok { shares-minted: shares-to-mint, pool-total: (var-get pool-collateral) })
    )
  )
)

;; Withdraw STX from the liquidity pool by burning LP shares
(define-public (remove-liquidity (shares uint))
  (begin
    (try! (assert-not-paused))
    (asserts! (> shares u0) ERR-INVALID-AMOUNT)
    (let (
      (provider-data (unwrap! (map-get? lp-shares { provider: tx-sender }) ERR-INSUFFICIENT-BALANCE))
      (provider-shares (get shares provider-data))
    )
      (asserts! (>= provider-shares shares) ERR-INSUFFICIENT-BALANCE)
      (let (
        (pool-bal (var-get pool-collateral))
        (total-shares (var-get total-lp-shares))
        (stx-out (/ (* shares pool-bal) total-shares))
        ;; Ensure remaining pool can still cover all open interest
        (total-oi-stx (/ (* (+ (var-get total-long-oi) (var-get total-short-oi))
                             (var-get oracle-price)) PRECISION))
      )
        (asserts! (>= stx-out u1) ERR-INVALID-AMOUNT)
        (asserts! (<= total-oi-stx (- pool-bal stx-out)) ERR-POOL-INSUFFICIENT-LIQ)
        (map-set lp-shares { provider: tx-sender }
          {
            shares: (- provider-shares shares),
            deposited-at-block: (get deposited-at-block provider-data)
          }
        )
        (var-set pool-collateral (- pool-bal stx-out))
        (var-set total-lp-shares (- total-shares shares))
        (try! (as-contract (stx-transfer? stx-out tx-sender tx-sender)))
        (ok { stx-withdrawn: stx-out, shares-burned: shares })
      )
    )
  )
)

(define-read-only (get-lp-info (provider principal))
  (let (
    (data (default-to { shares: u0, deposited-at-block: u0 }
            (map-get? lp-shares { provider: provider })))
    (total-shares (var-get total-lp-shares))
    (pool-bal (var-get pool-collateral))
    (shares (get shares data))
  )
    (ok {
      shares: shares,
      pool-value-stx: (if (is-eq total-shares u0) u0 (/ (* shares pool-bal) total-shares)),
      deposited-at-block: (get deposited-at-block data)
    })
  )
)

(define-read-only (get-pool-state)
  (ok {
    pool-collateral: (var-get pool-collateral),
    total-lp-shares: (var-get total-lp-shares),
    insurance-fund:  (var-get insurance-fund),
    total-long-oi:   (var-get total-long-oi),
    total-short-oi:  (var-get total-short-oi),
    protocol-fees:   (var-get protocol-fees-collected)
  })
)

;; ============================================================
;; FEE DISTRIBUTION
;; ============================================================

;; Split fees: 10% insurance, 60% LPs, 30% protocol
(define-private (distribute-fees (total-fee uint))
  (let (
    (insurance-cut (calc-fee total-fee INSURANCE-FUND-SHARE))
    (lp-cut        (calc-fee total-fee LP-FEE-SHARE))
    (protocol-cut  (- total-fee insurance-cut lp-cut))
  )
    (var-set insurance-fund (+ (var-get insurance-fund) insurance-cut))
    (var-set pool-collateral (+ (var-get pool-collateral) lp-cut))
    (var-set protocol-fees-collected (+ (var-get protocol-fees-collected) protocol-cut))
    { insurance: insurance-cut, lp: lp-cut, protocol: protocol-cut }
  )
)

;; ============================================================
;; OPEN POSITION
;; ============================================================

;; Open a leveraged long or short BTC perpetual position.
;; - side: SIDE-LONG (u1) or SIDE-SHORT (u2)
;; - collateral: STX margin in microstacks
;; - leverage: integer multiplier (1-100)
;; - min-size: slippage guard - minimum synthetic BTC size to accept
(define-public (open-position
  (side uint)
  (collateral uint)
  (leverage uint)
  (min-size uint)
)
  (begin
    (try! (assert-not-paused))
    (asserts! (or (is-eq side SIDE-LONG) (is-eq side SIDE-SHORT)) ERR-INVALID-SIDE)
    (asserts! (>= collateral MIN-MARGIN) ERR-BELOW-MIN-MARGIN)
    (asserts! (>= leverage MIN-LEVERAGE) ERR-LEVERAGE-TOO-LOW)
    (asserts! (<= leverage MAX-LEVERAGE) ERR-LEVERAGE-TOO-HIGH)
    (let (
      (price (try! (get-oracle-price-checked)))
      (notional (* collateral leverage))
      (fee (calc-fee notional TAKER-FEE))
      (net-collateral (- collateral fee))
      (net-notional (* net-collateral leverage))
      ;; BTC size = net notional / price, result scaled by PRECISION
      (btc-size (div-precision net-notional price))
      (pool-bal (var-get pool-collateral))
      (max-oi (/ (* pool-bal MAX-OI-RATIO) PERCENT-BASE))
      (new-oi (if (is-eq side SIDE-LONG)
                (+ (var-get total-long-oi) btc-size)
                (+ (var-get total-short-oi) btc-size)))
      (new-oi-stx (/ (* new-oi price) PRECISION))
    )
      (asserts! (> btc-size u0) ERR-INVALID-AMOUNT)
      (asserts! (>= btc-size min-size) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (<= new-oi-stx max-oi) ERR-MAX-OI-EXCEEDED)
      ;; Pull collateral from trader
      (try! (stx-transfer? collateral tx-sender (as-contract tx-sender)))
      ;; Distribute the entry fee
      (distribute-fees fee)
      (let (
        (funding-idx (if (is-eq side SIDE-LONG)
                       (var-get cumulative-funding-long)
                       (var-get cumulative-funding-short)))
        (pos-id (var-get next-position-id))
      )
        (map-set positions { position-id: pos-id }
          {
            owner: tx-sender,
            side: side,
            collateral: net-collateral,
            leverage: leverage,
            size-in-btc: btc-size,
            entry-price: price,
            funding-index-at-open: funding-idx,
            opened-at-block: stacks-block-height,
            is-open: true
          }
        )
        ;; Register position under the user's index
        (let (
          (user-count (default-to { count: u0 } (map-get? user-position-count { owner: tx-sender })))
          (idx (get count user-count))
        )
          (map-set user-positions { owner: tx-sender, index: idx } { position-id: pos-id })
          (map-set user-position-count { owner: tx-sender } { count: (+ idx u1) })
        )
        ;; Update open interest
        (if (is-eq side SIDE-LONG)
          (var-set total-long-oi new-oi)
          (var-set total-short-oi new-oi)
        )
        (var-set next-position-id (+ pos-id u1))
        (ok {
          position-id: pos-id,
          side: side,
          btc-size: btc-size,
          entry-price: price,
          collateral: net-collateral,
          fee-paid: fee
        })
      )
    )
  )
)

;; ============================================================
;; PNL CALCULATION
;; ============================================================

;; Calculate net PnL for a position, accounting for price move and funding.
;; Returns a signed int (positive = profit, negative = loss) in microstacks.
(define-private (calc-pnl
  (side uint)
  (size-in-btc uint)
  (entry-price uint)
  (exit-price uint)
  (collateral uint)
  (funding-index-at-open int)
  (current-funding-index int)
)
  (let (
    (price-delta
      (if (is-eq side SIDE-LONG)
        (to-int (- exit-price entry-price))
        (to-int (- entry-price exit-price))
      )
    )
    ;; PnL = size_btc * price_delta / PRECISION
    (pnl-stx (/ (* (to-int size-in-btc) price-delta) (to-int PRECISION)))
    ;; Funding: positive index delta means the position owes funding
    (funding-delta (- current-funding-index funding-index-at-open))
    (funding-payment (/ (* funding-delta (to-int size-in-btc)) (to-int PRECISION)))
    (net-pnl (- pnl-stx funding-payment))
  )
    net-pnl
  )
)

(define-read-only (get-position-pnl (position-id uint))
  (let (
    (pos (unwrap! (map-get? positions { position-id: position-id }) ERR-POSITION-NOT-FOUND))
    (price (var-get oracle-price))
  )
    (asserts! (get is-open pos) ERR-POSITION-NOT-FOUND)
    (let (
      (funding-idx (if (is-eq (get side pos) SIDE-LONG)
                     (var-get cumulative-funding-long)
                     (var-get cumulative-funding-short)))
      (pnl (calc-pnl
              (get side pos)
              (get size-in-btc pos)
              (get entry-price pos)
              price
              (get collateral pos)
              (get funding-index-at-open pos)
              funding-idx))
      (equity (+ (to-int (get collateral pos)) pnl))
    )
      (ok {
        position-id: position-id,
        pnl: pnl,
        equity: equity,
        current-price: price,
        entry-price: (get entry-price pos),
        collateral: (get collateral pos)
      })
    )
  )
)

;; ============================================================
;; CLOSE POSITION
;; ============================================================

;; Close an open position. Slippage guard: payout must be >= min-collateral-out.
(define-public (close-position (position-id uint) (min-collateral-out uint))
  (begin
    (try! (assert-not-paused))
    (let (
      (pos (unwrap! (map-get? positions { position-id: position-id }) ERR-POSITION-NOT-FOUND))
    )
      (asserts! (is-eq (get owner pos) tx-sender) ERR-NOT-AUTHORIZED)
      (asserts! (get is-open pos) ERR-POSITION-NOT-FOUND)
      (let (
        (price (try! (get-oracle-price-checked)))
        (funding-idx (if (is-eq (get side pos) SIDE-LONG)
                       (var-get cumulative-funding-long)
                       (var-get cumulative-funding-short)))
        (pnl (calc-pnl
                (get side pos)
                (get size-in-btc pos)
                (get entry-price pos)
                price
                (get collateral pos)
                (get funding-index-at-open pos)
                funding-idx))
        (collateral (get collateral pos))
        (gross-equity (+ (to-int collateral) pnl))
        (exit-fee (calc-fee (if (> gross-equity 0) (to-uint gross-equity) u0) TAKER-FEE))
        (payout-int (- gross-equity (to-int exit-fee)))
        (payout (if (> payout-int 0) (to-uint payout-int) u0))
      )
        (asserts! (>= payout min-collateral-out) ERR-SLIPPAGE-EXCEEDED)
        ;; Mark position closed
        (map-set positions { position-id: position-id }
          (merge pos { is-open: false })
        )
        ;; Reduce open interest
        (if (is-eq (get side pos) SIDE-LONG)
          (var-set total-long-oi
            (if (>= (var-get total-long-oi) (get size-in-btc pos))
              (- (var-get total-long-oi) (get size-in-btc pos))
              u0))
          (var-set total-short-oi
            (if (>= (var-get total-short-oi) (get size-in-btc pos))
              (- (var-get total-short-oi) (get size-in-btc pos))
              u0))
        )
        ;; Collect and distribute exit fee
        (distribute-fees exit-fee)
        ;; If trader lost money, the loss stays in the pool as profit
        (if (< pnl 0)
          (var-set pool-collateral (+ (var-get pool-collateral) (to-uint (abs-int pnl))))
          true
        )
        ;; Pay out trader proceeds
        (if (> payout u0)
          (try! (as-contract (stx-transfer? payout tx-sender (get owner pos))))
          true
        )
        (ok {
          position-id: position-id,
          pnl: pnl,
          payout: payout,
          exit-price: price,
          fee-paid: exit-fee
        })
      )
    )
  )
)

;; ============================================================
;; LIQUIDATION
;; ============================================================

;; Returns true if a position's equity is below the liquidation threshold (5% of collateral).
(define-read-only (is-liquidatable (position-id uint))
  (let (
    (pos (unwrap! (map-get? positions { position-id: position-id }) ERR-POSITION-NOT-FOUND))
  )
    (asserts! (get is-open pos) ERR-POSITION-NOT-FOUND)
    (let (
      (price (var-get oracle-price))
      (funding-idx (if (is-eq (get side pos) SIDE-LONG)
                     (var-get cumulative-funding-long)
                     (var-get cumulative-funding-short)))
      (pnl (calc-pnl
              (get side pos)
              (get size-in-btc pos)
              (get entry-price pos)
              price
              (get collateral pos)
              (get funding-index-at-open pos)
              funding-idx))
      (collateral (get collateral pos))
      (equity (+ (to-int collateral) pnl))
      (liq-threshold-stx (to-int (calc-fee collateral LIQUIDATION-THRESHOLD)))
    )
      (ok (< equity liq-threshold-stx))
    )
  )
)

;; Liquidate an undercollateralized position.
;; Liquidator earns half the 2% liquidation fee; the other half seeds the insurance fund.
;; Any loss beyond collateral is covered first by the insurance fund, then socialized to LPs.
(define-public (liquidate (position-id uint))
  (begin
    (try! (assert-not-paused))
    (let (
      (pos (unwrap! (map-get? positions { position-id: position-id }) ERR-POSITION-NOT-FOUND))
    )
      (asserts! (get is-open pos) ERR-POSITION-NOT-FOUND)
      (let (
        (price (try! (get-oracle-price-checked)))
        (funding-idx (if (is-eq (get side pos) SIDE-LONG)
                       (var-get cumulative-funding-long)
                       (var-get cumulative-funding-short)))
        (pnl (calc-pnl
                (get side pos)
                (get size-in-btc pos)
                (get entry-price pos)
                price
                (get collateral pos)
                (get funding-index-at-open pos)
                funding-idx))
        (collateral (get collateral pos))
        (equity (+ (to-int collateral) pnl))
        (liq-threshold-stx (to-int (calc-fee collateral LIQUIDATION-THRESHOLD)))
      )
        (asserts! (< equity liq-threshold-stx) ERR-NOT-LIQUIDATABLE)
        ;; Mark position closed
        (map-set positions { position-id: position-id }
          (merge pos { is-open: false })
        )
        ;; Reduce open interest
        (if (is-eq (get side pos) SIDE-LONG)
          (var-set total-long-oi
            (if (>= (var-get total-long-oi) (get size-in-btc pos))
              (- (var-get total-long-oi) (get size-in-btc pos))
              u0))
          (var-set total-short-oi
            (if (>= (var-get total-short-oi) (get size-in-btc pos))
              (- (var-get total-short-oi) (get size-in-btc pos))
              u0))
        )
        (let (
          (liq-fee (calc-fee collateral LIQUIDATION-FEE))
          (liquidator-reward (/ liq-fee u2))
          (insurance-cut (- liq-fee liquidator-reward))
        )
          (var-set insurance-fund (+ (var-get insurance-fund) insurance-cut))
          ;; Cover any loss: draw from insurance fund first, then socialize to pool
          (if (< pnl 0)
            (let (
              (loss (to-uint (abs-int pnl)))
              (ins-bal (var-get insurance-fund))
            )
              (if (>= ins-bal loss)
                (var-set insurance-fund (- ins-bal loss))
                (begin
                  (var-set insurance-fund u0)
                  (var-set pool-collateral
                    (if (>= (var-get pool-collateral) (- loss ins-bal))
                      (- (var-get pool-collateral) (- loss ins-bal))
                      u0))
                )
              )
            )
            true
          )
          ;; Transfer liquidator reward
          (if (> liquidator-reward u0)
            (try! (as-contract (stx-transfer? liquidator-reward tx-sender tx-sender)))
            true
          )
          (ok {
            position-id: position-id,
            liquidator: tx-sender,
            reward: liquidator-reward,
            pnl: pnl,
            exit-price: price
          })
        )
      )
    )
  )
)

;; ============================================================
;; ADD MARGIN (top up an existing open position)
;; ============================================================

(define-public (add-margin (position-id uint) (amount uint))
  (begin
    (try! (assert-not-paused))
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (let (
      (pos (unwrap! (map-get? positions { position-id: position-id }) ERR-POSITION-NOT-FOUND))
    )
      (asserts! (is-eq (get owner pos) tx-sender) ERR-NOT-AUTHORIZED)
      (asserts! (get is-open pos) ERR-POSITION-NOT-FOUND)
      (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
      (map-set positions { position-id: position-id }
        (merge pos { collateral: (+ (get collateral pos) amount) })
      )
      (var-set pool-collateral (+ (var-get pool-collateral) amount))
      (ok { position-id: position-id, new-collateral: (+ (get collateral pos) amount) })
    )
  )
)

;; ============================================================
;; POSITION VIEWS
;; ============================================================

(define-read-only (get-position (position-id uint))
  (ok (unwrap! (map-get? positions { position-id: position-id }) ERR-POSITION-NOT-FOUND))
)

(define-read-only (get-user-position-count (owner principal))
  (let (
    (data (default-to { count: u0 } (map-get? user-position-count { owner: owner })))
  )
    (ok (get count data))
  )
)

(define-read-only (get-user-position-by-index (owner principal) (index uint))
  (let (
    (entry (unwrap! (map-get? user-positions { owner: owner, index: index }) ERR-POSITION-NOT-FOUND))
  )
    (ok (get position-id entry))
  )
)

;; ============================================================
;; ADMIN FUNCTIONS
;; ============================================================

(define-public (pause-vault)
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (var-set vault-paused true)
    (ok true)
  )
)

(define-public (unpause-vault)
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (var-set vault-paused false)
    (ok true)
  )
)

;; Withdraw accumulated protocol fees to a designated recipient
(define-public (withdraw-protocol-fees (recipient principal))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (let (
      (fees (var-get protocol-fees-collected))
    )
      (asserts! (> fees u0) ERR-INVALID-AMOUNT)
      (var-set protocol-fees-collected u0)
      (try! (as-contract (stx-transfer? fees tx-sender recipient)))
      (ok { withdrawn: fees, recipient: recipient })
    )
  )
)

;; Seed the insurance fund (admin only)
(define-public (seed-insurance-fund (amount uint))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    (var-set insurance-fund (+ (var-get insurance-fund) amount))
    (ok { insurance-fund: (var-get insurance-fund) })
  )
)

;; ============================================================
;; VAULT SUMMARY
;; ============================================================

(define-read-only (get-vault-summary)
  (ok {
    paused:                (var-get vault-paused),
    pool-collateral:       (var-get pool-collateral),
    total-lp-shares:       (var-get total-lp-shares),
    insurance-fund:        (var-get insurance-fund),
    protocol-fees:         (var-get protocol-fees-collected),
    total-long-oi:         (var-get total-long-oi),
    total-short-oi:        (var-get total-short-oi),
    oracle-price:          (var-get oracle-price),
    oracle-block:          (var-get oracle-block),
    last-funding-block:    (var-get last-funding-block),
    cumulative-long-fund:  (var-get cumulative-funding-long),
    cumulative-short-fund: (var-get cumulative-funding-short),
    next-position-id:      (var-get next-position-id)
  })
)
