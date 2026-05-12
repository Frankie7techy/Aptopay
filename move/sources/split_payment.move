/// AptoPay Split Payment Module
///
/// On-chain bill splitting — create a group payment pool,
/// everyone contributes their share, recipient gets total automatically.
///
/// Use cases: Dinner splits, group gifts, team subscriptions,
///            shared rent, travel expenses.
module aptopay::split_payment {
    use std::signer;
    use std::string::String;
    use std::vector;
    use aptos_framework::account;
    use aptos_framework::coin::{Self, Coin};
    use aptos_framework::aptos_coin::AptosCoin;
    use aptos_framework::timestamp;
    use aptos_framework::event::{Self, EventHandle};

    // ========================
    // ERROR CODES
    // ========================
    const E_SPLIT_NOT_FOUND: u64         = 300;
    const E_ALREADY_PAID: u64            = 301;
    const E_NOT_A_PARTICIPANT: u64       = 302;
    const E_SPLIT_CLOSED: u64            = 303;
    const E_WRONG_AMOUNT: u64            = 304;
    const E_NOT_CREATOR: u64             = 305;
    const E_SPLIT_INCOMPLETE: u64        = 306;
    const E_NOT_INITIALIZED: u64         = 307;

    // ========================
    // STATUS
    // ========================
    const SPLIT_OPEN: u8      = 0;  // waiting for all to pay
    const SPLIT_COMPLETE: u8  = 1;  // all paid, funds released
    const SPLIT_CANCELLED: u8 = 2;  // cancelled, refunds issued

    // ========================
    // STRUCTS
    // ========================

    struct Participant has store, copy, drop {
        addr:      address,
        share:     u64,    // their required contribution in Octas
        has_paid:  bool,
        paid_at:   u64,
    }

    struct SplitBill has store {
        split_id:      u64,
        creator:       address,
        recipient:     address,       // who receives the pooled funds
        title:         String,
        total_amount:  u64,
        collected:     u64,
        participants:  vector<Participant>,
        status:        u8,
        created_at:    u64,
        expires_at:    u64,
        pool:          Coin<AptosCoin>,
    }

    struct SplitStore has key {
        splits:         vector<SplitBill>,
        next_split_id:  u64,
        created_events: EventHandle<SplitCreatedEvent>,
        paid_events:    EventHandle<ParticipantPaidEvent>,
        settled_events: EventHandle<SplitSettledEvent>,
    }

    // ========================
    // EVENTS
    // ========================

    struct SplitCreatedEvent has store, drop {
        split_id:      u64,
        creator:       address,
        recipient:     address,
        total_amount:  u64,
        title:         String,
        participants:  u64,
    }

    struct ParticipantPaidEvent has store, drop {
        split_id:  u64,
        payer:     address,
        amount:    u64,
        paid_at:   u64,
    }

    struct SplitSettledEvent has store, drop {
        split_id:     u64,
        recipient:    address,
        total_amount: u64,
        settled_at:   u64,
    }

    // ========================
    // INITIALIZATION
    // ========================

    public entry fun initialize(user: &signer) {
        let addr = signer::address_of(user);
        if (!exists<SplitStore>(addr)) {
            move_to(user, SplitStore {
                splits:         vector::empty(),
                next_split_id:  1,
                created_events: account::new_event_handle<SplitCreatedEvent>(user),
                paid_events:    account::new_event_handle<ParticipantPaidEvent>(user),
                settled_events: account::new_event_handle<SplitSettledEvent>(user),
            });
        };
    }

    // ========================
    // SPLIT FUNCTIONS
    // ========================

    /// Create a new bill split
    ///
    /// participant_shares[i] is how much participant_addrs[i] owes
    /// They must all sum to total_amount
    public entry fun create_split(
        creator:           &signer,
        recipient:         address,
        title:             String,
        participant_addrs: vector<address>,
        participant_shares: vector<u64>,
        expires_in_seconds: u64,
    ) acquires SplitStore {
        let creator_addr = signer::address_of(creator);
        let n = vector::length(&participant_addrs);
        assert!(n == vector::length(&participant_shares), E_WRONG_AMOUNT);

        // Verify total sums correctly
        let total = 0u64;
        let i = 0u64;
        while (i < n) {
            total = total + *vector::borrow(&participant_shares, i);
            i = i + 1;
        };

        assert!(exists<SplitStore>(creator_addr), E_NOT_INITIALIZED);
        let store    = borrow_global_mut<SplitStore>(creator_addr);
        let split_id = store.next_split_id;
        store.next_split_id = store.next_split_id + 1;

        let now = timestamp::now_seconds();

        // Build participants list
        let participants = vector::empty<Participant>();
        let j = 0u64;
        while (j < n) {
            vector::push_back(&mut participants, Participant {
                addr:     *vector::borrow(&participant_addrs, j),
                share:    *vector::borrow(&participant_shares, j),
                has_paid: false,
                paid_at:  0,
            });
            j = j + 1;
        };

        let split = SplitBill {
            split_id,
            creator: creator_addr,
            recipient,
            title:   copy title,
            total_amount: total,
            collected: 0,
            participants,
            status:     SPLIT_OPEN,
            created_at: now,
            expires_at: now + expires_in_seconds,
            pool:       coin::zero<AptosCoin>(),
        };

        event::emit_event(&mut store.created_events, SplitCreatedEvent {
            split_id,
            creator: creator_addr,
            recipient,
            total_amount: total,
            title,
            participants: n,
        });

        vector::push_back(&mut store.splits, split);
    }

    /// A participant pays their share
    public entry fun pay_share(
        payer:        &signer,
        creator_addr: address,
        split_id:     u64,
    ) acquires SplitStore {
        let payer_addr = signer::address_of(payer);
        let store      = borrow_global_mut<SplitStore>(creator_addr);
        let now        = timestamp::now_seconds();

        let len = vector::length(&store.splits);
        let i   = 0u64;
        while (i < len) {
            let split = vector::borrow_mut(&mut store.splits, i);
            if (split.split_id == split_id) {
                assert!(split.status == SPLIT_OPEN, E_SPLIT_CLOSED);
                assert!(now <= split.expires_at, E_SPLIT_CLOSED);

                // Find participant
                let p_len     = vector::length(&split.participants);
                let j         = 0u64;
                let found     = false;
                let share_amt = 0u64;

                while (j < p_len) {
                    let participant = vector::borrow_mut(&mut split.participants, j);
                    if (participant.addr == payer_addr) {
                        assert!(!participant.has_paid, E_ALREADY_PAID);
                        share_amt             = participant.share;
                        participant.has_paid  = true;
                        participant.paid_at   = now;
                        found = true;
                        break
                    };
                    j = j + 1;
                };
                assert!(found, E_NOT_A_PARTICIPANT);

                // Collect funds
                let payment = coin::withdraw<AptosCoin>(payer, share_amt);
                coin::merge(&mut split.pool, payment);
                split.collected = split.collected + share_amt;

                event::emit_event(&mut store.paid_events, ParticipantPaidEvent {
                    split_id,
                    payer: payer_addr,
                    amount: share_amt,
                    paid_at: now,
                });

                // Check if all paid → auto-settle
                if (split.collected >= split.total_amount) {
                    let total = coin::value(&split.pool);
                    let payout = coin::extract(&mut split.pool, total);
                    coin::deposit(split.recipient, payout);
                    split.status = SPLIT_COMPLETE;

                    event::emit_event(&mut store.settled_events, SplitSettledEvent {
                        split_id,
                        recipient:    split.recipient,
                        total_amount: total,
                        settled_at:   now,
                    });
                };

                return
            };
            i = i + 1;
        };
        assert!(false, E_SPLIT_NOT_FOUND);
    }

    /// Creator cancels split and everyone gets refunded
    public entry fun cancel_split(
        creator:   &signer,
        split_id:  u64,
    ) acquires SplitStore {
        let creator_addr = signer::address_of(creator);
        let store        = borrow_global_mut<SplitStore>(creator_addr);

        let len = vector::length(&store.splits);
        let i   = 0u64;
        while (i < len) {
            let split = vector::borrow_mut(&mut store.splits, i);
            if (split.split_id == split_id) {
                assert!(split.creator == creator_addr, E_NOT_CREATOR);
                assert!(split.status == SPLIT_OPEN, E_SPLIT_CLOSED);

                // Refund all who have paid
                let p_len = vector::length(&split.participants);
                let j     = 0u64;
                while (j < p_len) {
                    let p = vector::borrow(&split.participants, j);
                    if (p.has_paid) {
                        let refund = coin::extract(&mut split.pool, p.share);
                        coin::deposit(p.addr, refund);
                    };
                    j = j + 1;
                };

                split.status = SPLIT_CANCELLED;
                return
            };
            i = i + 1;
        };
        assert!(false, E_SPLIT_NOT_FOUND);
    }

    // ========================
    // VIEW FUNCTIONS
    // ========================

    #[view]
    public fun get_split_count(creator: address): u64 acquires SplitStore {
        if (!exists<SplitStore>(creator)) return 0;
        let store = borrow_global<SplitStore>(creator);
        vector::length(&store.splits)
    }
}
