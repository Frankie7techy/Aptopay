/// AptoPay Stream Payment Module
///
/// Real-time payment streaming — funds flow continuously per second.
/// Perfect for: salaries, subscriptions, rentals, freelance work.
///
/// Concept: Lock X APT, drip it to recipient at rate R APT/second.
/// Recipient can withdraw any accrued amount at any time.
/// Sender can cancel stream at any time (remaining refunded).
///
/// This is inspired by Sablier (Ethereum) but native to Aptos Move.
module aptopay::stream_payment {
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
    const E_STREAM_NOT_FOUND: u64      = 200;
    const E_UNAUTHORIZED: u64          = 201;
    const E_STREAM_ENDED: u64          = 202;
    const E_STREAM_ACTIVE: u64         = 203;
    const E_INVALID_DURATION: u64      = 204;
    const E_INVALID_RATE: u64          = 205;
    const E_NOTHING_TO_WITHDRAW: u64   = 206;
    const E_NOT_INITIALIZED: u64       = 207;

    // ========================
    // STATUS
    // ========================
    const STREAM_ACTIVE: u8    = 0;
    const STREAM_CANCELLED: u8 = 1;
    const STREAM_COMPLETED: u8 = 2;

    // ========================
    // STRUCTS
    // ========================

    /// A payment stream — funds drip continuously
    struct Stream has store {
        stream_id:         u64,
        sender:            address,
        recipient:         address,
        rate_per_second:   u64,      // Octas per second
        total_deposited:   u64,
        total_withdrawn:   u64,
        start_time:        u64,
        end_time:          u64,      // when the stream runs dry
        last_withdrawn_at: u64,
        status:            u8,
        label:             String,   // e.g. "Monthly Salary - March"
        locked_funds:      Coin<AptosCoin>,
    }

    struct StreamStore has key {
        streams:          vector<Stream>,
        next_stream_id:   u64,
        created_events:   EventHandle<StreamCreatedEvent>,
        withdrawn_events: EventHandle<StreamWithdrawnEvent>,
        cancelled_events: EventHandle<StreamCancelledEvent>,
    }

    // ========================
    // EVENTS
    // ========================

    struct StreamCreatedEvent has store, drop {
        stream_id:       u64,
        sender:          address,
        recipient:       address,
        rate_per_second: u64,
        total_amount:    u64,
        end_time:        u64,
        label:           String,
    }

    struct StreamWithdrawnEvent has store, drop {
        stream_id:  u64,
        recipient:  address,
        amount:     u64,
        withdrawn_at: u64,
    }

    struct StreamCancelledEvent has store, drop {
        stream_id:     u64,
        cancelled_by:  address,
        refunded:      u64,
        streamed:      u64,
        cancelled_at:  u64,
    }

    // ========================
    // INITIALIZATION
    // ========================

    public entry fun initialize(user: &signer) {
        let addr = signer::address_of(user);
        if (!exists<StreamStore>(addr)) {
            move_to(user, StreamStore {
                streams:          vector::empty(),
                next_stream_id:   1,
                created_events:   account::new_event_handle<StreamCreatedEvent>(user),
                withdrawn_events: account::new_event_handle<StreamWithdrawnEvent>(user),
                cancelled_events: account::new_event_handle<StreamCancelledEvent>(user),
            });
        };
    }

    // ========================
    // STREAM FUNCTIONS
    // ========================

    /// Create a new payment stream
    ///
    /// Example: stream 3600 APT over 3600 seconds = 1 APT/second salary
    ///          rate_per_second = 100_000_000 (1 APT in Octas)
    ///          duration = 3600 seconds
    ///          total deposited = rate * duration = 360_000_000_000 Octas
    public entry fun create_stream(
        sender:          &signer,
        recipient:       address,
        rate_per_second: u64,
        duration_seconds: u64,
        label:           String,
    ) acquires StreamStore {
        let sender_addr = signer::address_of(sender);
        assert!(rate_per_second > 0, E_INVALID_RATE);
        assert!(duration_seconds > 0, E_INVALID_DURATION);
        assert!(sender_addr != recipient, E_UNAUTHORIZED);

        if (!exists<StreamStore>(sender_addr)) {
            // Must initialize first
            assert!(false, E_NOT_INITIALIZED);
        };

        let total_amount = rate_per_second * duration_seconds;
        let locked       = coin::withdraw<AptosCoin>(sender, total_amount);

        let now          = timestamp::now_seconds();
        let store        = borrow_global_mut<StreamStore>(sender_addr);
        let stream_id    = store.next_stream_id;
        store.next_stream_id = store.next_stream_id + 1;

        let end_time = now + duration_seconds;

        let stream = Stream {
            stream_id,
            sender: sender_addr,
            recipient,
            rate_per_second,
            total_deposited:   total_amount,
            total_withdrawn:   0,
            start_time:        now,
            end_time,
            last_withdrawn_at: now,
            status:            STREAM_ACTIVE,
            label:             copy label,
            locked_funds:      locked,
        };

        event::emit_event(&mut store.created_events, StreamCreatedEvent {
            stream_id,
            sender: sender_addr,
            recipient,
            rate_per_second,
            total_amount,
            end_time,
            label,
        });

        vector::push_back(&mut store.streams, stream);
    }

    /// Calculate how much has streamed since last withdrawal
    fun calculate_streamed(stream: &Stream): u64 {
        if (stream.status != STREAM_ACTIVE) return 0;
        let now        = timestamp::now_seconds();
        let effective  = if (now > stream.end_time) stream.end_time else now;
        let elapsed    = effective - stream.last_withdrawn_at;
        let accrued    = elapsed * stream.rate_per_second;
        let remaining  = coin::value(&stream.locked_funds);
        if (accrued > remaining) remaining else accrued
    }

    /// Recipient withdraws accrued funds from a stream
    public entry fun withdraw_from_stream(
        recipient:    &signer,
        sender_addr:  address,
        stream_id:    u64,
    ) acquires StreamStore {
        let recipient_addr = signer::address_of(recipient);
        let store          = borrow_global_mut<StreamStore>(sender_addr);
        let now            = timestamp::now_seconds();

        let len = vector::length(&store.streams);
        let i   = 0u64;
        while (i < len) {
            let stream = vector::borrow_mut(&mut store.streams, i);
            if (stream.stream_id == stream_id) {
                assert!(stream.recipient == recipient_addr, E_UNAUTHORIZED);
                assert!(stream.status == STREAM_ACTIVE, E_STREAM_ENDED);

                let amount = calculate_streamed(stream);
                assert!(amount > 0, E_NOTHING_TO_WITHDRAW);

                let withdrawn = coin::extract(&mut stream.locked_funds, amount);
                coin::deposit(recipient_addr, withdrawn);

                stream.total_withdrawn   = stream.total_withdrawn + amount;
                stream.last_withdrawn_at = now;

                // Auto-complete if fully streamed
                if (now >= stream.end_time || coin::value(&stream.locked_funds) == 0) {
                    stream.status = STREAM_COMPLETED;
                };

                event::emit_event(&mut store.withdrawn_events, StreamWithdrawnEvent {
                    stream_id,
                    recipient:    recipient_addr,
                    amount,
                    withdrawn_at: now,
                });

                return
            };
            i = i + 1;
        };
        assert!(false, E_STREAM_NOT_FOUND);
    }

    /// Sender cancels a stream — accrued goes to recipient, rest refunded to sender
    public entry fun cancel_stream(
        sender:    &signer,
        stream_id: u64,
    ) acquires StreamStore {
        let sender_addr = signer::address_of(sender);
        let store       = borrow_global_mut<StreamStore>(sender_addr);
        let now         = timestamp::now_seconds();

        let len = vector::length(&store.streams);
        let i   = 0u64;
        while (i < len) {
            let stream = vector::borrow_mut(&mut store.streams, i);
            if (stream.stream_id == stream_id) {
                assert!(stream.sender == sender_addr, E_UNAUTHORIZED);
                assert!(stream.status == STREAM_ACTIVE, E_STREAM_ENDED);

                // Calculate what recipient has earned
                let accrued  = calculate_streamed(stream);
                let remaining = coin::value(&stream.locked_funds);

                if (accrued > 0) {
                    let to_recipient = coin::extract(&mut stream.locked_funds, accrued);
                    coin::deposit(stream.recipient, to_recipient);
                };

                // Refund remainder to sender
                let to_refund = coin::value(&stream.locked_funds);
                if (to_refund > 0) {
                    let refund = coin::extract(&mut stream.locked_funds, to_refund);
                    coin::deposit(sender_addr, refund);
                };

                stream.status = STREAM_CANCELLED;

                event::emit_event(&mut store.cancelled_events, StreamCancelledEvent {
                    stream_id,
                    cancelled_by: sender_addr,
                    refunded:     remaining - accrued,
                    streamed:     accrued,
                    cancelled_at: now,
                });

                return
            };
            i = i + 1;
        };
        assert!(false, E_STREAM_NOT_FOUND);
    }

    // ========================
    // VIEW FUNCTIONS
    // ========================

    #[view]
    public fun get_withdrawable_amount(
        sender_addr: address,
        stream_id:   u64,
    ): u64 acquires StreamStore {
        if (!exists<StreamStore>(sender_addr)) return 0;
        let store = borrow_global<StreamStore>(sender_addr);
        let len   = vector::length(&store.streams);
        let i     = 0u64;
        while (i < len) {
            let stream = vector::borrow(&store.streams, i);
            if (stream.stream_id == stream_id) {
                return calculate_streamed(stream)
            };
            i = i + 1;
        };
        0
    }

    #[view]
    public fun get_stream_count(sender: address): u64 acquires StreamStore {
        if (!exists<StreamStore>(sender)) return 0;
        let store = borrow_global<StreamStore>(sender);
        vector::length(&store.streams)
    }
}
