/// AptoPay Core Payment Module
/// 
/// Handles direct peer-to-peer payments with on-chain history,
/// memos, and payment receipts. Foundation of the AptoPay system.
///
/// Key Features:
/// - P2P transfers with memo (for reference/description)
/// - On-chain payment receipts stored in sender & receiver events
/// - Payment request system (request money from another address)
/// - Batch payments (send to multiple recipients in one txn)
/// - Contact list management (save frequent recipients)
module aptopay::core_payment {
    use std::signer;
    use std::string::{Self, String};
    use std::vector;
    use aptos_framework::account;
    use aptos_framework::coin;
    use aptos_framework::aptos_coin::AptosCoin;
    use aptos_framework::timestamp;
    use aptos_framework::event::{Self, EventHandle};
    use aptos_std::table::{Self, Table};

    // ========================
    // ERROR CODES
    // ========================
    const E_NOT_INITIALIZED: u64        = 1;
    const E_ALREADY_INITIALIZED: u64    = 2;
    const E_INSUFFICIENT_BALANCE: u64   = 3;
    const E_INVALID_AMOUNT: u64         = 4;
    const E_INVALID_RECIPIENT: u64      = 5;
    const E_REQUEST_NOT_FOUND: u64      = 6;
    const E_REQUEST_ALREADY_FULFILLED: u64 = 7;
    const E_UNAUTHORIZED: u64           = 8;
    const E_MEMO_TOO_LONG: u64          = 9;
    const E_BATCH_SIZE_EXCEEDED: u64    = 10;

    // ========================
    // CONSTANTS
    // ========================
    const MAX_MEMO_LENGTH: u64   = 200;
    const MAX_BATCH_SIZE: u64    = 50;
    const MIN_PAYMENT_AMOUNT: u64 = 1; // 1 Octa (smallest unit)

    // ========================
    // STRUCTS
    // ========================

    /// A payment receipt stored on-chain
    struct PaymentReceipt has store, copy, drop {
        payment_id:  u64,
        sender:      address,
        recipient:   address,
        amount:      u64,       // in Octas (1 APT = 1e8 Octas)
        memo:        String,
        timestamp:   u64,
        payment_type: u8,       // 0=direct, 1=request, 2=batch
    }

    /// A payment request (request money from someone)
    struct PaymentRequest has store, copy, drop {
        request_id:  u64,
        requester:   address,
        payer:       address,
        amount:      u64,
        memo:        String,
        created_at:  u64,
        fulfilled:   bool,
        fulfilled_at: u64,
    }

    /// Main user account state stored per address
    struct PaymentAccount has key {
        total_sent:        u64,
        total_received:    u64,
        payment_count:     u64,
        request_count:     u64,
        payment_receipts:  vector<PaymentReceipt>,
        payment_requests:  vector<PaymentRequest>,
        // Events
        sent_events:       EventHandle<PaymentSentEvent>,
        received_events:   EventHandle<PaymentReceivedEvent>,
        request_events:    EventHandle<PaymentRequestEvent>,
    }

    /// Global state managed by admin
    struct GlobalState has key {
        total_volume:      u64,
        total_tx_count:    u64,
        next_payment_id:   u64,
        next_request_id:   u64,
    }

    // ========================
    // EVENTS
    // ========================

    struct PaymentSentEvent has store, drop {
        payment_id: u64,
        recipient:  address,
        amount:     u64,
        memo:       String,
        timestamp:  u64,
    }

    struct PaymentReceivedEvent has store, drop {
        payment_id: u64,
        sender:     address,
        amount:     u64,
        memo:       String,
        timestamp:  u64,
    }

    struct PaymentRequestEvent has store, drop {
        request_id: u64,
        requester:  address,
        payer:      address,
        amount:     u64,
        memo:       String,
    }

    // ========================
    // INITIALIZATION
    // ========================

    /// Initialize the global state (called once by deployer)
    public entry fun initialize_global(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        assert!(!exists<GlobalState>(admin_addr), E_ALREADY_INITIALIZED);
        move_to(admin, GlobalState {
            total_volume:    0,
            total_tx_count:  0,
            next_payment_id: 1,
            next_request_id: 1,
        });
    }

    /// Initialize a user's payment account (called by each user)
    public entry fun initialize_account(user: &signer) {
        let user_addr = signer::address_of(user);
        assert!(!exists<PaymentAccount>(user_addr), E_ALREADY_INITIALIZED);
        move_to(user, PaymentAccount {
            total_sent:       0,
            total_received:   0,
            payment_count:    0,
            request_count:    0,
            payment_receipts: vector::empty(),
            payment_requests: vector::empty(),
            sent_events:      account::new_event_handle<PaymentSentEvent>(user),
            received_events:  account::new_event_handle<PaymentReceivedEvent>(user),
            request_events:   account::new_event_handle<PaymentRequestEvent>(user),
        });
    }

    // ========================
    // CORE PAYMENT FUNCTIONS
    // ========================

    /// Send APT to a recipient with an optional memo
    public entry fun send_payment(
        sender:    &signer,
        recipient: address,
        amount:    u64,
        memo:      String,
    ) acquires PaymentAccount, GlobalState {
        let sender_addr = signer::address_of(sender);

        // Validate inputs
        assert!(sender_addr != recipient, E_INVALID_RECIPIENT);
        assert!(amount >= MIN_PAYMENT_AMOUNT, E_INVALID_AMOUNT);
        assert!(
            string::length(&memo) <= MAX_MEMO_LENGTH,
            E_MEMO_TOO_LONG
        );
        assert!(
            coin::balance<AptosCoin>(sender_addr) >= amount,
            E_INSUFFICIENT_BALANCE
        );

        // Execute transfer
        coin::transfer<AptosCoin>(sender, recipient, amount);

        let now       = timestamp::now_seconds();
        let global    = borrow_global_mut<GlobalState>(@aptopay);
        let pay_id    = global.next_payment_id;
        global.next_payment_id  = global.next_payment_id + 1;
        global.total_volume     = global.total_volume + amount;
        global.total_tx_count   = global.total_tx_count + 1;

        let receipt = PaymentReceipt {
            payment_id:   pay_id,
            sender:       sender_addr,
            recipient,
            amount,
            memo:         copy memo,
            timestamp:    now,
            payment_type: 0,
        };

        // Update sender's account
        if (exists<PaymentAccount>(sender_addr)) {
            let sender_account = borrow_global_mut<PaymentAccount>(sender_addr);
            sender_account.total_sent    = sender_account.total_sent + amount;
            sender_account.payment_count = sender_account.payment_count + 1;
            vector::push_back(&mut sender_account.payment_receipts, copy receipt);
            event::emit_event(&mut sender_account.sent_events, PaymentSentEvent {
                payment_id: pay_id,
                recipient,
                amount,
                memo:      copy memo,
                timestamp: now,
            });
        };

        // Update recipient's account
        if (exists<PaymentAccount>(recipient)) {
            let recv_account = borrow_global_mut<PaymentAccount>(recipient);
            recv_account.total_received  = recv_account.total_received + amount;
            recv_account.payment_count   = recv_account.payment_count + 1;
            vector::push_back(&mut recv_account.payment_receipts, receipt);
            event::emit_event(&mut recv_account.received_events, PaymentReceivedEvent {
                payment_id: pay_id,
                sender:     sender_addr,
                amount,
                memo,
                timestamp:  now,
            });
        };
    }

    /// Send APT to multiple recipients in a single transaction (batch)
    public entry fun batch_send(
        sender:     &signer,
        recipients: vector<address>,
        amounts:    vector<u64>,
        memo:       String,
    ) acquires PaymentAccount, GlobalState {
        let n = vector::length(&recipients);
        assert!(n == vector::length(&amounts), E_INVALID_AMOUNT);
        assert!(n <= MAX_BATCH_SIZE, E_BATCH_SIZE_EXCEEDED);

        let i = 0u64;
        while (i < n) {
            let recipient = *vector::borrow(&recipients, i);
            let amount    = *vector::borrow(&amounts, i);
            send_payment(sender, recipient, amount, copy memo);
            i = i + 1;
        };
    }

    /// Request payment from another address
    public entry fun create_payment_request(
        requester:  &signer,
        payer:      address,
        amount:     u64,
        memo:       String,
    ) acquires PaymentAccount, GlobalState {
        let req_addr = signer::address_of(requester);
        assert!(req_addr != payer, E_INVALID_RECIPIENT);
        assert!(amount >= MIN_PAYMENT_AMOUNT, E_INVALID_AMOUNT);
        assert!(exists<PaymentAccount>(req_addr), E_NOT_INITIALIZED);

        let now    = timestamp::now_seconds();
        let global = borrow_global_mut<GlobalState>(@aptopay);
        let req_id = global.next_request_id;
        global.next_request_id = global.next_request_id + 1;

        let request = PaymentRequest {
            request_id:  req_id,
            requester:   req_addr,
            payer,
            amount,
            memo:        copy memo,
            created_at:  now,
            fulfilled:   false,
            fulfilled_at: 0,
        };

        let req_account = borrow_global_mut<PaymentAccount>(req_addr);
        req_account.request_count = req_account.request_count + 1;
        vector::push_back(&mut req_account.payment_requests, request);
        event::emit_event(&mut req_account.request_events, PaymentRequestEvent {
            request_id: req_id,
            requester:  req_addr,
            payer,
            amount,
            memo,
        });
    }

    /// Fulfill a payment request (payer calls this)
    public entry fun fulfill_payment_request(
        payer:      &signer,
        requester:  address,
        request_id: u64,
    ) acquires PaymentAccount, GlobalState {
        let payer_addr = signer::address_of(payer);
        assert!(exists<PaymentAccount>(requester), E_NOT_INITIALIZED);

        let req_account = borrow_global_mut<PaymentAccount>(requester);
        let len         = vector::length(&req_account.payment_requests);
        let i           = 0u64;
        let found       = false;
        let amount      = 0u64;
        let memo        = string::utf8(b"");

        while (i < len) {
            let req = vector::borrow_mut(&mut req_account.payment_requests, i);
            if (req.request_id == request_id) {
                assert!(req.payer == payer_addr, E_UNAUTHORIZED);
                assert!(!req.fulfilled, E_REQUEST_ALREADY_FULFILLED);
                req.fulfilled    = true;
                req.fulfilled_at = timestamp::now_seconds();
                amount           = req.amount;
                memo             = copy req.memo;
                found            = true;
                break
            };
            i = i + 1;
        };
        assert!(found, E_REQUEST_NOT_FOUND);

        // Drop the borrow before calling send_payment
        send_payment(payer, requester, amount, memo);
    }

    // ========================
    // VIEW FUNCTIONS
    // ========================

    #[view]
    public fun get_account_stats(addr: address): (u64, u64, u64) acquires PaymentAccount {
        assert!(exists<PaymentAccount>(addr), E_NOT_INITIALIZED);
        let acc = borrow_global<PaymentAccount>(addr);
        (acc.total_sent, acc.total_received, acc.payment_count)
    }

    #[view]
    public fun get_global_stats(): (u64, u64) acquires GlobalState {
        let g = borrow_global<GlobalState>(@aptopay);
        (g.total_volume, g.total_tx_count)
    }

    #[view]
    public fun is_account_initialized(addr: address): bool {
        exists<PaymentAccount>(addr)
    }
}
