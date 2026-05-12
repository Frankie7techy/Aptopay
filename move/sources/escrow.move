/// AptoPay Escrow Module
///
/// Smart escrow with milestone-based conditional release.
/// Ideal for freelancers, service providers, and e-commerce.
///
/// Flow:
///   1. Buyer creates escrow, funds are locked
///   2. Seller delivers work / milestones
///   3. Buyer approves milestone → funds auto-released proportionally
///   4. Dispute raises arbitration (handled by DAO or admin)
///   5. Unclaimed funds refundable after deadline
module aptopay::escrow {
    use std::signer;
    use std::string::{Self, String};
    use std::vector;
    use aptos_framework::account;
    use aptos_framework::coin::{Self, Coin};
    use aptos_framework::aptos_coin::AptosCoin;
    use aptos_framework::timestamp;
    use aptos_framework::event::{Self, EventHandle};

    // ========================
    // ERROR CODES
    // ========================
    const E_NOT_INITIALIZED: u64          = 100;
    const E_ESCROW_NOT_FOUND: u64         = 101;
    const E_UNAUTHORIZED: u64             = 102;
    const E_ESCROW_NOT_ACTIVE: u64        = 103;
    const E_MILESTONE_NOT_FOUND: u64      = 104;
    const E_MILESTONE_ALREADY_DONE: u64   = 105;
    const E_INVALID_MILESTONE_SPLIT: u64  = 106;
    const E_DEADLINE_PASSED: u64          = 107;
    const E_DEADLINE_NOT_PASSED: u64      = 108;
    const E_DISPUTE_ALREADY_OPEN: u64     = 109;
    const E_INVALID_AMOUNT: u64           = 110;

    // ========================
    // STATUS CODES
    // ========================
    const STATUS_ACTIVE: u8    = 0;
    const STATUS_COMPLETED: u8 = 1;
    const STATUS_REFUNDED: u8  = 2;
    const STATUS_DISPUTED: u8  = 3;

    const MILESTONE_PENDING: u8   = 0;
    const MILESTONE_APPROVED: u8  = 1;
    const MILESTONE_DISPUTED: u8  = 2;

    // ========================
    // STRUCTS
    // ========================

    struct Milestone has store, copy, drop {
        milestone_id:  u64,
        description:   String,
        percentage:    u64,  // out of 100, e.g. 30 = 30%
        status:        u8,
        completed_at:  u64,
    }

    struct Escrow has store {
        escrow_id:      u64,
        buyer:          address,
        seller:         address,
        total_amount:   u64,
        released_amount: u64,
        description:    String,
        milestones:     vector<Milestone>,
        status:         u8,
        created_at:     u64,
        deadline:       u64,
        locked_funds:   Coin<AptosCoin>,
    }

    struct EscrowStore has key {
        escrows:        vector<Escrow>,
        next_escrow_id: u64,
        created_events: EventHandle<EscrowCreatedEvent>,
        released_events: EventHandle<FundsReleasedEvent>,
        dispute_events:  EventHandle<DisputeRaisedEvent>,
    }

    // ========================
    // EVENTS
    // ========================

    struct EscrowCreatedEvent has store, drop {
        escrow_id:   u64,
        buyer:       address,
        seller:      address,
        amount:      u64,
        created_at:  u64,
    }

    struct FundsReleasedEvent has store, drop {
        escrow_id:    u64,
        milestone_id: u64,
        amount:       u64,
        released_to:  address,
        released_at:  u64,
    }

    struct DisputeRaisedEvent has store, drop {
        escrow_id:  u64,
        raised_by:  address,
        raised_at:  u64,
        reason:     String,
    }

    // ========================
    // INITIALIZATION
    // ========================

    public entry fun initialize(user: &signer) {
        let addr = signer::address_of(user);
        if (!exists<EscrowStore>(addr)) {
            move_to(user, EscrowStore {
                escrows:         vector::empty(),
                next_escrow_id:  1,
                created_events:  account::new_event_handle<EscrowCreatedEvent>(user),
                released_events: account::new_event_handle<FundsReleasedEvent>(user),
                dispute_events:  account::new_event_handle<DisputeRaisedEvent>(user),
            });
        };
    }

    // ========================
    // ESCROW FUNCTIONS
    // ========================

    /// Create a new escrow agreement with milestones
    /// milestone_percentages must sum to 100
    public entry fun create_escrow(
        buyer:                 &signer,
        seller:                address,
        total_amount:          u64,
        description:           String,
        milestone_descriptions: vector<String>,
        milestone_percentages:  vector<u64>,
        deadline_seconds:      u64,  // seconds from now
    ) acquires EscrowStore {
        let buyer_addr = signer::address_of(buyer);

        // Validate milestone percentages sum to 100
        let total_pct = 0u64;
        let n = vector::length(&milestone_percentages);
        assert!(n == vector::length(&milestone_descriptions), E_INVALID_MILESTONE_SPLIT);

        let i = 0u64;
        while (i < n) {
            total_pct = total_pct + *vector::borrow(&milestone_percentages, i);
            i = i + 1;
        };
        assert!(total_pct == 100, E_INVALID_MILESTONE_SPLIT);
        assert!(total_amount > 0, E_INVALID_AMOUNT);

        // Initialize buyer's store if needed
        if (!exists<EscrowStore>(buyer_addr)) {
            // Store created separately — buyer must call initialize first
        };

        let store    = borrow_global_mut<EscrowStore>(buyer_addr);
        let escrow_id = store.next_escrow_id;
        store.next_escrow_id = store.next_escrow_id + 1;

        // Build milestones
        let milestones = vector::empty<Milestone>();
        let j          = 0u64;
        while (j < n) {
            vector::push_back(&mut milestones, Milestone {
                milestone_id: j,
                description:  *vector::borrow(&milestone_descriptions, j),
                percentage:   *vector::borrow(&milestone_percentages, j),
                status:       MILESTONE_PENDING,
                completed_at: 0,
            });
            j = j + 1;
        };

        // Lock funds from buyer
        let locked = coin::withdraw<AptosCoin>(buyer, total_amount);
        let now = timestamp::now_seconds();

        let escrow = Escrow {
            escrow_id,
            buyer: buyer_addr,
            seller,
            total_amount,
            released_amount: 0,
            description,
            milestones,
            status:      STATUS_ACTIVE,
            created_at:  now,
            deadline:    now + deadline_seconds,
            locked_funds: locked,
        };

        event::emit_event(&mut store.created_events, EscrowCreatedEvent {
            escrow_id,
            buyer: buyer_addr,
            seller,
            amount: total_amount,
            created_at: now,
        });

        vector::push_back(&mut store.escrows, escrow);
    }

    /// Buyer approves a milestone, releasing proportional funds to seller
    public entry fun approve_milestone(
        buyer:        &signer,
        escrow_id:    u64,
        milestone_id: u64,
    ) acquires EscrowStore {
        let buyer_addr = signer::address_of(buyer);
        let store      = borrow_global_mut<EscrowStore>(buyer_addr);

        let len = vector::length(&store.escrows);
        let i   = 0u64;
        while (i < len) {
            let escrow = vector::borrow_mut(&mut store.escrows, i);
            if (escrow.escrow_id == escrow_id) {
                assert!(escrow.buyer == buyer_addr, E_UNAUTHORIZED);
                assert!(escrow.status == STATUS_ACTIVE, E_ESCROW_NOT_ACTIVE);

                // Find milestone
                let m_len = vector::length(&escrow.milestones);
                let j     = 0u64;
                while (j < m_len) {
                    let ms = vector::borrow_mut(&mut escrow.milestones, j);
                    if (ms.milestone_id == milestone_id) {
                        assert!(ms.status == MILESTONE_PENDING, E_MILESTONE_ALREADY_DONE);

                        // Calculate release amount
                        let release_amount = (escrow.total_amount * ms.percentage) / 100;

                        ms.status       = MILESTONE_APPROVED;
                        ms.completed_at = timestamp::now_seconds();

                        // Release funds to seller
                        let released = coin::extract(&mut escrow.locked_funds, release_amount);
                        coin::deposit(escrow.seller, released);

                        escrow.released_amount = escrow.released_amount + release_amount;

                        // Check if all milestones done
                        if (escrow.released_amount >= escrow.total_amount) {
                            escrow.status = STATUS_COMPLETED;
                        };

                        event::emit_event(&mut store.released_events, FundsReleasedEvent {
                            escrow_id,
                            milestone_id,
                            amount:      release_amount,
                            released_to: escrow.seller,
                            released_at: timestamp::now_seconds(),
                        });

                        return
                    };
                    j = j + 1;
                };
                assert!(false, E_MILESTONE_NOT_FOUND);
                return
            };
            i = i + 1;
        };
        assert!(false, E_ESCROW_NOT_FOUND);
    }

    /// Raise a dispute (either party can call)
    public entry fun raise_dispute(
        caller:    &signer,
        buyer_addr: address,
        escrow_id: u64,
        reason:    String,
    ) acquires EscrowStore {
        let caller_addr = signer::address_of(caller);
        let store       = borrow_global_mut<EscrowStore>(buyer_addr);

        let len = vector::length(&store.escrows);
        let i   = 0u64;
        while (i < len) {
            let escrow = vector::borrow_mut(&mut store.escrows, i);
            if (escrow.escrow_id == escrow_id) {
                assert!(
                    caller_addr == escrow.buyer || caller_addr == escrow.seller,
                    E_UNAUTHORIZED
                );
                assert!(escrow.status == STATUS_ACTIVE, E_ESCROW_NOT_ACTIVE);
                assert!(escrow.status != STATUS_DISPUTED, E_DISPUTE_ALREADY_OPEN);

                escrow.status = STATUS_DISPUTED;

                event::emit_event(&mut store.dispute_events, DisputeRaisedEvent {
                    escrow_id,
                    raised_by: caller_addr,
                    raised_at: timestamp::now_seconds(),
                    reason,
                });
                return
            };
            i = i + 1;
        };
        assert!(false, E_ESCROW_NOT_FOUND);
    }

    /// Claim refund after deadline passes (buyer only)
    public entry fun claim_refund(
        buyer:     &signer,
        escrow_id: u64,
    ) acquires EscrowStore {
        let buyer_addr = signer::address_of(buyer);
        let store      = borrow_global_mut<EscrowStore>(buyer_addr);
        let now        = timestamp::now_seconds();

        let len = vector::length(&store.escrows);
        let i   = 0u64;
        while (i < len) {
            let escrow = vector::borrow_mut(&mut store.escrows, i);
            if (escrow.escrow_id == escrow_id) {
                assert!(escrow.buyer == buyer_addr, E_UNAUTHORIZED);
                assert!(escrow.status == STATUS_ACTIVE, E_ESCROW_NOT_ACTIVE);
                assert!(now > escrow.deadline, E_DEADLINE_NOT_PASSED);

                let remaining = coin::value(&escrow.locked_funds);
                let refund    = coin::extract(&mut escrow.locked_funds, remaining);
                coin::deposit(buyer_addr, refund);
                escrow.status = STATUS_REFUNDED;
                return
            };
            i = i + 1;
        };
        assert!(false, E_ESCROW_NOT_FOUND);
    }

    // ========================
    // VIEW FUNCTIONS
    // ========================

    #[view]
    public fun get_escrow_count(buyer: address): u64 acquires EscrowStore {
        if (!exists<EscrowStore>(buyer)) return 0;
        let store = borrow_global<EscrowStore>(buyer);
        vector::length(&store.escrows)
    }
}
