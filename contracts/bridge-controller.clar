;; Bridge Controller Contract
;; Handles business logic for NFT bridge operations, upgrades and permissions

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-authorized (err u101))
(define-constant err-bridge-paused (err u102))
(define-constant err-invalid-amount (err u103))
(define-constant err-bridge-not-found (err u104))
(define-constant err-already-processed (err u105))
(define-constant err-insufficient-fee (err u106))
(define-constant err-invalid-chain (err u107))
(define-constant err-validator-exists (err u108))
(define-constant err-validator-not-found (err u109))
(define-constant err-invalid-nft (err u110))

;; Data Variables
(define-data-var bridge-paused bool false)
(define-data-var bridge-fee uint u1000000)
(define-data-var min-confirmations uint u3)
(define-data-var nonce uint u0)
(define-data-var total-bridges uint u0)
(define-data-var total-volume uint u0)

;; Data Maps
(define-map validators principal bool)
(define-map bridge-operations 
  uint 
  {
    sender: principal,
    nft-contract: principal,
    nft-id: uint,
    destination-chain: (string-ascii 32),
    amount: uint,
    fee-paid: uint,
    timestamp: uint,
    processed: bool,
    confirmations: uint
  }
)

(define-map processed-operations (string-ascii 64) bool)
(define-map user-bridge-count principal uint)
(define-map chain-enabled (string-ascii 32) bool)
(define-map nft-locks 
  {contract: principal, token-id: uint}
  {locked: bool, bridge-id: uint}
)

;; Authorization Functions
(define-read-only (is-contract-owner)
  (is-eq tx-sender contract-owner)
)

(define-read-only (is-validator (address principal))
  (default-to false (map-get? validators address))
)

(define-read-only (is-authorized)
  (or (is-contract-owner) (is-validator tx-sender))
)

;; Admin Functions
(define-public (add-validator (validator principal))
  (begin
    (asserts! (is-contract-owner) err-owner-only)
    (asserts! (not (is-validator validator)) err-validator-exists)
    (ok (map-set validators validator true))
  )
)

(define-public (remove-validator (validator principal))
  (begin
    (asserts! (is-contract-owner) err-owner-only)
    (asserts! (is-validator validator) err-validator-not-found)
    (ok (map-delete validators validator))
  )
)

(define-public (set-bridge-paused (paused bool))
  (begin
    (asserts! (is-contract-owner) err-owner-only)
    (ok (var-set bridge-paused paused))
  )
)

(define-public (set-bridge-fee (fee uint))
  (begin
    (asserts! (is-contract-owner) err-owner-only)
    (ok (var-set bridge-fee fee))
  )
)

(define-public (set-min-confirmations (confirmations uint))
  (begin
    (asserts! (is-contract-owner) err-owner-only)
    (ok (var-set min-confirmations confirmations))
  )
)

(define-public (enable-chain (chain (string-ascii 32)) (enabled bool))
  (begin
    (asserts! (is-contract-owner) err-owner-only)
    (ok (map-set chain-enabled chain enabled))
  )
)

;; Bridge Operation Functions
(define-public (initiate-bridge 
  (nft-contract principal)
  (nft-id uint)
  (destination-chain (string-ascii 32))
  (amount uint))
  (let
    (
      (current-nonce (var-get nonce))
      (fee (var-get bridge-fee))
      (user-count (default-to u0 (map-get? user-bridge-count tx-sender)))
    )
    (asserts! (not (var-get bridge-paused)) err-bridge-paused)
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (is-chain-enabled destination-chain) err-invalid-chain)
    
    ;; Lock the NFT
    (try! (lock-nft nft-contract nft-id current-nonce))
    
    ;; Record bridge operation
    (map-set bridge-operations current-nonce
      {
        sender: tx-sender,
        nft-contract: nft-contract,
        nft-id: nft-id,
        destination-chain: destination-chain,
        amount: amount,
        fee-paid: fee,
        timestamp: stacks-block-height,
        processed: false,
        confirmations: u0
      }
    )
    
    ;; Update counters
    (var-set nonce (+ current-nonce u1))
    (var-set total-bridges (+ (var-get total-bridges) u1))
    (var-set total-volume (+ (var-get total-volume) amount))
    (map-set user-bridge-count tx-sender (+ user-count u1))
    
    (ok current-nonce)
  )
)

(define-private (lock-nft (nft-contract principal) (token-id uint) (bridge-id uint))
  (let
    (
      (existing-lock (map-get? nft-locks {contract: nft-contract, token-id: token-id}))
    )
    (asserts! (is-none existing-lock) err-invalid-nft)
    (ok (map-set nft-locks 
      {contract: nft-contract, token-id: token-id}
      {locked: true, bridge-id: bridge-id}
    ))
  )
)

(define-public (add-confirmation (bridge-id uint))
  (let
    (
      (bridge-op (unwrap! (map-get? bridge-operations bridge-id) err-bridge-not-found))
      (current-confirmations (get confirmations bridge-op))
    )
    (asserts! (is-validator tx-sender) err-not-authorized)
    (asserts! (not (get processed bridge-op)) err-already-processed)
    
    (ok (map-set bridge-operations bridge-id
      (merge bridge-op {confirmations: (+ current-confirmations u1)})
    ))
  )
)

(define-public (complete-bridge (bridge-id uint) (external-tx-id (string-ascii 64)))
  (let
    (
      (bridge-op (unwrap! (map-get? bridge-operations bridge-id) err-bridge-not-found))
      (min-conf (var-get min-confirmations))
    )
    (asserts! (is-authorized) err-not-authorized)
    (asserts! (not (get processed bridge-op)) err-already-processed)
    (asserts! (>= (get confirmations bridge-op) min-conf) err-not-authorized)
    (asserts! (is-none (map-get? processed-operations external-tx-id)) err-already-processed)
    
    ;; Mark as processed
    (map-set bridge-operations bridge-id
      (merge bridge-op {processed: true})
    )
    (map-set processed-operations external-tx-id true)
    
    (ok true)
  )
)

(define-public (unlock-nft (nft-contract principal) (token-id uint))
  (let
    (
      (lock-info (unwrap! (map-get? nft-locks {contract: nft-contract, token-id: token-id}) err-invalid-nft))
      (bridge-op (unwrap! (map-get? bridge-operations (get bridge-id lock-info)) err-bridge-not-found))
    )
    (asserts! (is-authorized) err-not-authorized)
    (asserts! (get processed bridge-op) err-not-authorized)
    
    (ok (map-delete nft-locks {contract: nft-contract, token-id: token-id}))
  )
)

;; Read-only Functions
(define-read-only (get-bridge-operation (bridge-id uint))
  (map-get? bridge-operations bridge-id)
)

(define-read-only (is-operation-processed (external-tx-id (string-ascii 64)))
  (default-to false (map-get? processed-operations external-tx-id))
)

(define-read-only (is-chain-enabled (chain (string-ascii 32)))
  (default-to false (map-get? chain-enabled chain))
)

(define-read-only (get-nft-lock-status (nft-contract principal) (token-id uint))
  (map-get? nft-locks {contract: nft-contract, token-id: token-id})
)

(define-read-only (get-user-bridge-count (user principal))
  (default-to u0 (map-get? user-bridge-count user))
)

(define-read-only (get-bridge-stats)
  {
    total-bridges: (var-get total-bridges),
    total-volume: (var-get total-volume),
    current-nonce: (var-get nonce),
    bridge-fee: (var-get bridge-fee),
    is-paused: (var-get bridge-paused),
    min-confirmations: (var-get min-confirmations)
  }
)

(define-read-only (get-bridge-fee)
  (var-get bridge-fee)
)

(define-read-only (is-bridge-paused)
  (var-get bridge-paused)
)

(define-read-only (get-min-confirmations)
  (var-get min-confirmations)
)

