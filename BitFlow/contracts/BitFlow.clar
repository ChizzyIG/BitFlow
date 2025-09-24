;; BitFlow - Bitcoin-Secured Payment Streaming Platform
;; A smart contract for automated recurring payments on Stacks

;; Constants
(define-constant contract-admin tx-sender)
(define-constant err-admin-only (err u300))
(define-constant err-channel-not-exists (err u301))
(define-constant err-balance-insufficient (err u302))
(define-constant err-invalid-input (err u303))
(define-constant err-channel-paused (err u304))
(define-constant err-permission-denied (err u305))

;; Data Variables
(define-data-var protocol-fee-percent uint u200) ;; 2% protocol fee
(define-data-var min-channel-amount uint u1000) ;; Minimum 1000 micro-STX per channel

;; Data Maps
(define-map payment-channels
    { channel-id: uint }
    {
        payer: principal,
        receiver: principal,
        amount-per-block: uint,
        total-allocation: uint,
        block-start: uint,
        block-end: uint,
        amount-withdrawn: uint,
        is-running: bool
    }
)

(define-map wallet-balances
    { wallet: principal }
    { balance: uint }
)

(define-map channel-counter
    { index: bool }
    { count: uint }
)

;; Initialize channel counter
(map-set channel-counter { index: true } { count: u0 })

;; Read-only functions

(define-read-only (get-payment-channel (channel-id uint))
    (map-get? payment-channels { channel-id: channel-id })
)

(define-read-only (get-wallet-balance (wallet principal))
    (default-to u0 (get balance (map-get? wallet-balances { wallet: wallet })))
)

(define-read-only (get-protocol-fee-percent)
    (var-get protocol-fee-percent)
)

(define-read-only (get-min-channel-amount)
    (var-get min-channel-amount)
)

(define-read-only (compute-withdrawable (channel-id uint))
    (match (map-get? payment-channels { channel-id: channel-id })
        channel-info
        (let
            (
                (block-current stacks-block-height)
                (block-start (get block-start channel-info))
                (block-end (get block-end channel-info))
                (amount-per-block (get amount-per-block channel-info))
                (amount-withdrawn (get amount-withdrawn channel-info))
                (is-running (get is-running channel-info))
            )
            (if (and is-running (>= block-current block-start))
                (let
                    (
                        (blocks-processed (if (>= block-current block-end)
                                          (- block-end block-start)
                                          (- block-current block-start)))
                        (amount-earned (* blocks-processed amount-per-block))
                    )
                    (if (>= amount-earned amount-withdrawn)
                        (ok (- amount-earned amount-withdrawn))
                        (ok u0)
                    )
                )
                (ok u0)
            )
        )
        (err err-channel-not-exists)
    )
)

;; Public functions

(define-public (fund-wallet (amount uint))
    (let
        (
            (current-balance (get-wallet-balance tx-sender))
        )
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        (map-set wallet-balances 
            { wallet: tx-sender } 
            { balance: (+ current-balance amount) }
        )
        (ok true)
    )
)

(define-public (drain-wallet (amount uint))
    (let
        (
            (current-balance (get-wallet-balance tx-sender))
        )
        (asserts! (>= current-balance amount) err-balance-insufficient)
        (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
        (map-set wallet-balances 
            { wallet: tx-sender } 
            { balance: (- current-balance amount) }
        )
        (ok true)
    )
)

(define-public (launch-payment-channel (receiver principal) (amount-per-block uint) (block-duration uint))
    (let
        (
            (channel-id (+ (default-to u0 (get count (map-get? channel-counter { index: true }))) u1))
            (total-allocation (* amount-per-block block-duration))
            (payer-balance (get-wallet-balance tx-sender))
        )
        ;; Validate inputs
        (asserts! (>= total-allocation (var-get min-channel-amount)) err-invalid-input)
        (asserts! (> amount-per-block u0) err-invalid-input)
        (asserts! (> block-duration u0) err-invalid-input)
        (asserts! (>= payer-balance total-allocation) err-balance-insufficient)
        
        ;; Deduct from payer balance
        (map-set wallet-balances 
            { wallet: tx-sender } 
            { balance: (- payer-balance total-allocation) }
        )
        
        ;; Create payment channel
        (map-set payment-channels
            { channel-id: channel-id }
            {
                payer: tx-sender,
                receiver: receiver,
                amount-per-block: amount-per-block,
                total-allocation: total-allocation,
                block-start: stacks-block-height,
                block-end: (+ stacks-block-height block-duration),
                amount-withdrawn: u0,
                is-running: true
            }
        )
        
        ;; Update channel counter
        (map-set channel-counter { index: true } { count: channel-id })
        
        (ok channel-id)
    )
)

(define-public (withdraw-from-channel (channel-id uint))
    (match (map-get? payment-channels { channel-id: channel-id })
        channel-info
        (let
            (
                (receiver (get receiver channel-info))
                (withdrawable-result (compute-withdrawable channel-id))
            )
            (asserts! (is-eq tx-sender receiver) err-permission-denied)
            (asserts! (get is-running channel-info) err-channel-paused)
            
            (match withdrawable-result
                withdrawable-amount
                (if (> withdrawable-amount u0)
                    (let
                        (
                            (protocol-fee (/ (* withdrawable-amount (var-get protocol-fee-percent)) u10000))
                            (net-payout (- withdrawable-amount protocol-fee))
                            (current-withdrawn (get amount-withdrawn channel-info))
                        )
                        ;; Transfer to receiver
                        (try! (as-contract (stx-transfer? net-payout tx-sender receiver)))
                        
                        ;; Transfer protocol fee to admin
                        (try! (as-contract (stx-transfer? protocol-fee tx-sender contract-admin)))
                        
                        ;; Update channel withdrawn amount
                        (map-set payment-channels
                            { channel-id: channel-id }
                            (merge channel-info { amount-withdrawn: (+ current-withdrawn withdrawable-amount) })
                        )
                        
                        (ok net-payout)
                    )
                    (ok u0)
                )
                error-code
                error-code
            )
        )
        err-channel-not-exists
    )
)

(define-public (close-payment-channel (channel-id uint))
    (match (map-get? payment-channels { channel-id: channel-id })
        channel-info
        (let
            (
                (payer (get payer channel-info))
                (receiver (get receiver channel-info))
                (total-allocation (get total-allocation channel-info))
                (amount-withdrawn (get amount-withdrawn channel-info))
            )
            (asserts! (or (is-eq tx-sender payer) (is-eq tx-sender receiver)) err-permission-denied)
            (asserts! (get is-running channel-info) err-channel-paused)
            
            ;; First, allow receiver to withdraw any pending amount
            (match (compute-withdrawable channel-id)
                withdrawable-amount
                (if (> withdrawable-amount u0)
                    (let
                        (
                            (protocol-fee (/ (* withdrawable-amount (var-get protocol-fee-percent)) u10000))
                            (net-payout (- withdrawable-amount protocol-fee))
                        )
                        (try! (as-contract (stx-transfer? net-payout tx-sender receiver)))
                        (try! (as-contract (stx-transfer? protocol-fee tx-sender contract-admin)))
                        (map-set payment-channels
                            { channel-id: channel-id }
                            (merge channel-info { amount-withdrawn: (+ amount-withdrawn withdrawable-amount) })
                        )
                        true
                    )
                    true
                )
                error-code
                false
            )
            
            ;; Return remaining allocation to payer
            (let
                (
                    (final-withdrawn (get amount-withdrawn (unwrap-panic (map-get? payment-channels { channel-id: channel-id }))))
                    (remaining-funds (- total-allocation final-withdrawn))
                    (payer-balance (get-wallet-balance payer))
                )
                (if (> remaining-funds u0)
                    (map-set wallet-balances 
                        { wallet: payer } 
                        { balance: (+ payer-balance remaining-funds) }
                    )
                    true
                )
            )
            
            ;; Mark channel as not running
            (map-set payment-channels
                { channel-id: channel-id }
                (merge channel-info { is-running: false })
            )
            
            (ok true)
        )
        err-channel-not-exists
    )
)

;; Admin functions

(define-public (adjust-protocol-fee (new-fee-percent uint))
    (begin
        (asserts! (is-eq tx-sender contract-admin) err-admin-only)
        (asserts! (<= new-fee-percent u2000) err-invalid-input) ;; Max 20% fee
        (var-set protocol-fee-percent new-fee-percent)
        (ok true)
    )
)

(define-public (adjust-min-channel-amount (new-minimum uint))
    (begin
        (asserts! (is-eq tx-sender contract-admin) err-admin-only)
        (var-set min-channel-amount new-minimum)
        (ok true)
    )
)