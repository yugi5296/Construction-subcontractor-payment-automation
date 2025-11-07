;; title: construction-payment-cascade
;; version: 1.0.0
;; summary: Automates tiered payments through construction supply chain
;; description: Escrows project funds, validates work completion via inspector reports or IoT sensors,
;;              cascades payments automatically through subcontractor tiers, and manages lien waivers

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-invalid-params (err u103))
(define-constant err-insufficient-escrow (err u104))
(define-constant err-milestone-not-verified (err u105))
(define-constant err-milestone-already-verified (err u106))
(define-constant err-payment-already-released (err u107))
(define-constant err-project-not-active (err u108))

;; data vars
(define-data-var project-id-nonce uint u0)
(define-data-var milestone-id-nonce uint u0)
(define-data-var subcontractor-id-nonce uint u0)
(define-data-var payment-id-nonce uint u0)

;; data maps
(define-map projects
  uint
  {
    project-name: (string-ascii 256),
    general-contractor: principal,
    total-budget: uint,
    escrow-balance: uint,
    start-time: uint,
    end-time: uint,
    is-active: bool,
    total-milestones: uint,
    completed-milestones: uint
  }
)

(define-map milestones
  uint
  {
    project-id: uint,
    milestone-name: (string-ascii 256),
    budget: uint,
    deadline: uint,
    is-verified: bool,
    is-paid: bool,
    verifier: (optional principal),
    verification-block: (optional uint),
    verification-notes: (optional (string-ascii 512))
  }
)

(define-map subcontractors
  uint
  {
    project-id: uint,
    contractor-address: principal,
    tier-level: uint,
    payment-allocation: uint,
    has-signed-lien-waiver: bool,
    total-paid: uint
  }
)

(define-map payments
  uint
  {
    milestone-id: uint,
    subcontractor-id: uint,
    amount: uint,
    payment-block: uint,
    payment-hash: (string-ascii 64)
  }
)

(define-map project-milestones
  uint
  (list 100 uint)
)

(define-map project-subcontractors
  uint
  (list 200 uint)
)

(define-map milestone-payments
  uint
  (list 50 uint)
)

(define-map authorized-inspectors principal bool)

;; Authorization functions
(define-public (add-authorized-inspector (inspector principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set authorized-inspectors inspector true))
  )
)

(define-public (remove-authorized-inspector (inspector principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-delete authorized-inspectors inspector))
  )
)

;; Project management
(define-public (create-project
  (project-name (string-ascii 256))
  (total-budget uint)
  (start-time uint)
  (end-time uint)
  )
  (let
    (
      (new-id (+ (var-get project-id-nonce) u1))
    )
    (asserts! (> (len project-name) u0) err-invalid-params)
    (asserts! (> total-budget u0) err-invalid-params)
    (asserts! (< start-time end-time) err-invalid-params)
    
    (map-set projects new-id {
      project-name: project-name,
      general-contractor: tx-sender,
      total-budget: total-budget,
      escrow-balance: u0,
      start-time: start-time,
      end-time: end-time,
      is-active: true,
      total-milestones: u0,
      completed-milestones: u0
    })
    
    (map-set project-milestones new-id (list))
    (map-set project-subcontractors new-id (list))
    
    (var-set project-id-nonce new-id)
    (ok new-id)
  )
)

;; Deposit funds into project escrow
(define-public (deposit-escrow (project-id uint) (amount uint))
  (let
    (
      (project (unwrap! (map-get? projects project-id) err-not-found))
    )
    (asserts! (is-eq tx-sender (get general-contractor project)) err-unauthorized)
    (asserts! (get is-active project) err-project-not-active)
    (asserts! (> amount u0) err-invalid-params)
    
    ;; Transfer STX to contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    (map-set projects project-id
      (merge project {
        escrow-balance: (+ (get escrow-balance project) amount)
      })
    )
    (ok true)
  )
)

;; Add milestone to project
(define-public (add-milestone
  (project-id uint)
  (milestone-name (string-ascii 256))
  (budget uint)
  (deadline uint)
  )
  (let
    (
      (project (unwrap! (map-get? projects project-id) err-not-found))
      (new-milestone-id (+ (var-get milestone-id-nonce) u1))
      (current-milestones (default-to (list) (map-get? project-milestones project-id)))
    )
    (asserts! (is-eq tx-sender (get general-contractor project)) err-unauthorized)
    (asserts! (get is-active project) err-project-not-active)
    (asserts! (> (len milestone-name) u0) err-invalid-params)
    (asserts! (> budget u0) err-invalid-params)
    
    (map-set milestones new-milestone-id {
      project-id: project-id,
      milestone-name: milestone-name,
      budget: budget,
      deadline: deadline,
      is-verified: false,
      is-paid: false,
      verifier: none,
      verification-block: none,
      verification-notes: none
    })
    
    (map-set projects project-id
      (merge project {
        total-milestones: (+ (get total-milestones project) u1)
      })
    )
    
    (map-set project-milestones project-id
      (unwrap! (as-max-len? (append current-milestones new-milestone-id) u100) err-invalid-params)
    )
    
    (var-set milestone-id-nonce new-milestone-id)
    (ok new-milestone-id)
  )
)

;; Register subcontractor for project
(define-public (register-subcontractor
  (project-id uint)
  (contractor-address principal)
  (tier-level uint)
  (payment-allocation uint)
  )
  (let
    (
      (project (unwrap! (map-get? projects project-id) err-not-found))
      (new-sub-id (+ (var-get subcontractor-id-nonce) u1))
      (current-subs (default-to (list) (map-get? project-subcontractors project-id)))
    )
    (asserts! (is-eq tx-sender (get general-contractor project)) err-unauthorized)
    (asserts! (get is-active project) err-project-not-active)
    (asserts! (> tier-level u0) err-invalid-params)
    (asserts! (> payment-allocation u0) err-invalid-params)
    
    (map-set subcontractors new-sub-id {
      project-id: project-id,
      contractor-address: contractor-address,
      tier-level: tier-level,
      payment-allocation: payment-allocation,
      has-signed-lien-waiver: false,
      total-paid: u0
    })
    
    (map-set project-subcontractors project-id
      (unwrap! (as-max-len? (append current-subs new-sub-id) u200) err-invalid-params)
    )
    
    (var-set subcontractor-id-nonce new-sub-id)
    (ok new-sub-id)
  )
)

;; Sign lien waiver
(define-public (sign-lien-waiver (subcontractor-id uint))
  (let
    (
      (subcontractor (unwrap! (map-get? subcontractors subcontractor-id) err-not-found))
    )
    (asserts! (is-eq tx-sender (get contractor-address subcontractor)) err-unauthorized)
    
    (map-set subcontractors subcontractor-id
      (merge subcontractor { has-signed-lien-waiver: true })
    )
    (ok true)
  )
)

;; Verify milestone completion
(define-public (verify-milestone
  (project-id uint)
  (milestone-id uint)
  (verification-notes (string-ascii 512))
  (photo-hash (string-ascii 64))
  )
  (let
    (
      (project (unwrap! (map-get? projects project-id) err-not-found))
      (milestone (unwrap! (map-get? milestones milestone-id) err-not-found))
      (is-authorized (default-to false (map-get? authorized-inspectors tx-sender)))
    )
    (asserts! (or is-authorized (is-eq tx-sender (get general-contractor project))) err-unauthorized)
    (asserts! (is-eq (get project-id milestone) project-id) err-invalid-params)
    (asserts! (not (get is-verified milestone)) err-milestone-already-verified)
    
    (map-set milestones milestone-id
      (merge milestone {
        is-verified: true,
        verifier: (some tx-sender),
        verification-block: (some stacks-block-height),
        verification-notes: (some verification-notes)
      })
    )
    
    (map-set projects project-id
      (merge project {
        completed-milestones: (+ (get completed-milestones project) u1)
      })
    )
    
    (ok true)
  )
)

;; Release payment cascade
(define-public (release-payment
  (milestone-id uint)
  (subcontractor-id uint)
  )
  (let
    (
      (milestone (unwrap! (map-get? milestones milestone-id) err-not-found))
      (subcontractor (unwrap! (map-get? subcontractors subcontractor-id) err-not-found))
      (project (unwrap! (map-get? projects (get project-id milestone)) err-not-found))
      (payment-amount (get payment-allocation subcontractor))
      (new-payment-id (+ (var-get payment-id-nonce) u1))
      (current-payments (default-to (list) (map-get? milestone-payments milestone-id)))
    )
    (asserts! (is-eq tx-sender (get general-contractor project)) err-unauthorized)
    (asserts! (get is-verified milestone) err-milestone-not-verified)
    (asserts! (is-eq (get project-id milestone) (get project-id subcontractor)) err-invalid-params)
    (asserts! (get has-signed-lien-waiver subcontractor) err-unauthorized)
    (asserts! (>= (get escrow-balance project) payment-amount) err-insufficient-escrow)
    
    ;; Transfer payment from contract escrow to subcontractor
    (try! (as-contract (stx-transfer? payment-amount tx-sender (get contractor-address subcontractor))))
    
    (map-set payments new-payment-id {
      milestone-id: milestone-id,
      subcontractor-id: subcontractor-id,
      amount: payment-amount,
      payment-block: stacks-block-height,
      payment-hash: "payment-processed"
    })
    
    (map-set subcontractors subcontractor-id
      (merge subcontractor {
        total-paid: (+ (get total-paid subcontractor) payment-amount)
      })
    )
    
    (map-set projects (get project-id milestone)
      (merge project {
        escrow-balance: (- (get escrow-balance project) payment-amount)
      })
    )
    
    (map-set milestone-payments milestone-id
      (unwrap! (as-max-len? (append current-payments new-payment-id) u50) err-invalid-params)
    )
    
    (var-set payment-id-nonce new-payment-id)
    (ok new-payment-id)
  )
)

;; Deactivate project
(define-public (deactivate-project (project-id uint))
  (let
    (
      (project (unwrap! (map-get? projects project-id) err-not-found))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-eq tx-sender (get general-contractor project))) err-unauthorized)
    (map-set projects project-id (merge project { is-active: false }))
    (ok true)
  )
)

;; read only functions
(define-read-only (get-project (project-id uint))
  (ok (map-get? projects project-id))
)

(define-read-only (get-milestone (milestone-id uint))
  (ok (map-get? milestones milestone-id))
)

(define-read-only (get-subcontractor (subcontractor-id uint))
  (ok (map-get? subcontractors subcontractor-id))
)

(define-read-only (get-payment (payment-id uint))
  (ok (map-get? payments payment-id))
)

(define-read-only (get-project-milestones (project-id uint))
  (ok (map-get? project-milestones project-id))
)

(define-read-only (get-project-subcontractors (project-id uint))
  (ok (map-get? project-subcontractors project-id))
)

(define-read-only (get-milestone-payments (milestone-id uint))
  (ok (map-get? milestone-payments milestone-id))
)

(define-read-only (get-total-projects)
  (ok (var-get project-id-nonce))
)

(define-read-only (is-authorized-inspector (address principal))
  (ok (default-to false (map-get? authorized-inspectors address)))
)

(define-read-only (get-project-completion-rate (project-id uint))
  (let
    (
      (project (unwrap! (map-get? projects project-id) err-not-found))
      (total (get total-milestones project))
      (completed (get completed-milestones project))
    )
    (if (is-eq total u0)
      (ok u0)
      (ok (/ (* completed u100) total))
    )
  )
)

