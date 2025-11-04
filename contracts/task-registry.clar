;; Task Registry Contract
;; A decentralized micro-task marketplace with escrow, assignment, and reputation

;; Errors
(define-constant err-owner-only (err u100))
(define-constant err-unauthorized (err u101))
(define-constant err-invalid-amount (err u102))
(define-constant err-task-not-found (err u103))
(define-constant err-task-closed (err u104))
(define-constant err-not-assigned (err u105))
(define-constant err-already-assigned (err u106))
(define-constant err-deadline-passed (err u107))
(define-constant err-not-requester (err u108))
(define-constant err-not-worker (err u109))
(define-constant err-already-submitted (err u110))
(define-constant err-not-submitted (err u111))

;; Data Vars
(define-data-var task-counter uint u0)
(define-data-var platform-fee-bps uint u200) ;; 2%
(define-data-var platform-treasury principal tx-sender)

;; Maps
(define-map tasks
  { task-id: uint }
  {
    title: (string-ascii 80),
    description: (string-utf8 400),
    payment: uint,
    deadline: uint,
    requester: principal,
    worker: (optional principal),
    status: uint, ;; 0=open, 1=assigned, 2=submitted, 3=approved, 4=cancelled
    created-at: uint,
    skills: (list 10 (string-ascii 32))
  }
)

(define-map escrow
  { task-id: uint }
  { amount: uint, payer: principal }
)

(define-map submissions
  { task-id: uint }
  { submitted-at: uint, notes: (string-utf8 400) }
)

(define-map reputations
  { user: principal }
  {
    completed: uint,
    approvals: uint,
    rejections: uint,
    rating-sum: uint,
    rating-count: uint
  }
)

;; Helpers
(define-read-only (now)
  (ok stacks-block-height)
)

(define-read-only (is-open (status uint)) (is-eq status u0))
(define-read-only (is-assigned (status uint)) (is-eq status u1))
(define-read-only (is-submitted (status uint)) (is-eq status u2))

(define-private (inc-task-counter)
  (let ((n (+ (var-get task-counter) u1)))
    (var-set task-counter n)
    n
  )
)

(define-private (fee-of (amount uint))
  (/ (* amount (var-get platform-fee-bps)) u10000)
)

(define-private (payout-of (amount uint))
  (- amount (fee-of amount))
)

(define-private (ensure-deadline (deadline uint))
  (ok (asserts! (> deadline stacks-block-height) err-deadline-passed))
)

(define-private (ensure-requester (req principal))
  (ok (asserts! (is-eq req tx-sender) err-not-requester))
)

(define-private (ensure-worker (w principal))
  (ok (asserts! (is-eq w tx-sender) err-not-worker))
)

(define-private (bump-rep (user principal) (completed uint) (approved bool) (rating uint))
  (let
    (
      (prev (default-to { completed: u0, approvals: u0, rejections: u0, rating-sum: u0, rating-count: u0 }
                        (map-get? reputations { user: user })))
      (appr (if approved u1 u0))
      (rej (if approved u0 u1))
    )
    (map-set reputations { user: user }
      {
        completed: (+ (get completed prev) completed),
        approvals: (+ (get approvals prev) appr),
        rejections: (+ (get rejections prev) rej),
        rating-sum: (+ (get rating-sum prev) rating),
        rating-count: (+ (get rating-count prev) (if (> rating u0) u1 u0))
      }
    )
  )
)

;; Public entrypoints

(define-public (post-task
    (title (string-ascii 80))
    (description (string-utf8 400))
    (payment uint)
    (deadline uint)
    (skills (list 10 (string-ascii 32)))
  )
  (let
    (
      (id (inc-task-counter))
      (nowh stacks-block-height)
    )
    (asserts! (> payment u0) err-invalid-amount)
    (try! (ensure-deadline deadline))
    (map-set tasks { task-id: id }
      {
        title: title,
        description: description,
        payment: payment,
        deadline: deadline,
        requester: tx-sender,
        worker: none,
        status: u0,
        created-at: nowh,
        skills: skills
      }
    )
    (map-set escrow { task-id: id } { amount: payment, payer: tx-sender })
    (ok id)
  )
)

(define-public (assign-worker (task-id uint) (worker principal))
  (let
    (
      (task (map-get? tasks { task-id: task-id }))
    )
    (match task t
      (begin
        (try! (ensure-requester (get requester t)))
        (asserts! (is-open (get status t)) err-already-assigned)
        (map-set tasks { task-id: task-id } (merge t { worker: (some worker), status: u1 }))
        (ok true)
      )
      err-task-not-found
    )
  )
)

(define-public (claim-task (task-id uint))
  (let ((task (map-get? tasks { task-id: task-id })))
    (match task t
      (begin
        (asserts! (is-open (get status t)) err-already-assigned)
        (map-set tasks { task-id: task-id } (merge t { worker: (some tx-sender), status: u1 }))
        (ok true)
      )
      err-task-not-found
    )
  )
)

(define-public (submit-work (task-id uint) (notes (string-utf8 400)))
  (let
    (
      (task (map-get? tasks { task-id: task-id }))
      (nowh stacks-block-height)
    )
    (match task t
      (begin
        (asserts! (is-assigned (get status t)) err-not-assigned)
        (try! (ensure-worker (unwrap! (get worker t) err-not-assigned)))
        (asserts! (<= nowh (get deadline t)) err-deadline-passed)
        (asserts! (is-none (map-get? submissions { task-id: task-id })) err-already-submitted)
        (map-set submissions { task-id: task-id } { submitted-at: nowh, notes: notes })
        (map-set tasks { task-id: task-id } (merge t { status: u2 }))
        (ok true)
      )
      err-task-not-found
    )
  )
)

(define-public (approve-work (task-id uint) (rating uint))
  (let
    (
      (task (map-get? tasks { task-id: task-id }))
      (esc (map-get? escrow { task-id: task-id }))
    )
    (match task t
      (begin
        (try! (ensure-requester (get requester t)))
        (asserts! (is-submitted (get status t)) err-not-submitted)
        (match esc e
          (let ((amount (get amount e)))
            (map-set tasks { task-id: task-id } (merge t { status: u3 }))
            (map-delete escrow { task-id: task-id })
            (bump-rep (get requester t) u1 true rating)
            (match (get worker t) wopt
              (begin
                (bump-rep wopt u1 true rating)
                (ok true)
              )
              err-not-worker
            )
          )
          err-task-not-found
        )
      )
      err-task-not-found
    )
  )
)

(define-public (reject-work (task-id uint) (reason (string-utf8 200)))
  (let ((task (map-get? tasks { task-id: task-id })))
    (match task t
      (begin
        (try! (ensure-requester (get requester t)))
        (asserts! (is-submitted (get status t)) err-not-submitted)
        (map-set tasks { task-id: task-id } (merge t { status: u1 }))
        (bump-rep (get requester t) u0 false u0)
        (match (get worker t) wopt
          (let ((r reason))
            (bump-rep wopt u0 false u0)
            (ok true)
          )
          err-not-worker
        )
      )
      err-task-not-found
    )
  )
)

(define-public (cancel-task (task-id uint))
  (let ((task (map-get? tasks { task-id: task-id })))
    (match task t
      (begin
        (try! (ensure-requester (get requester t)))
        (asserts! (is-open (get status t)) err-task-closed)
        (map-set tasks { task-id: task-id } (merge t { status: u4 }))
        (map-delete escrow { task-id: task-id })
        (ok true)
      )
      err-task-not-found
    )
  )
)

;; Read-only Views
(define-read-only (get-task (task-id uint))
  (map-get? tasks { task-id: task-id })
)

(define-read-only (get-escrow (task-id uint))
  (map-get? escrow { task-id: task-id })
)

(define-read-only (get-reputation (user principal))
  (default-to { completed: u0, approvals: u0, rejections: u0, rating-sum: u0, rating-count: u0 }
              (map-get? reputations { user: user }))
)

;; title: task-registry
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

