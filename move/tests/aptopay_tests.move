/// AptoPay Comprehensive Test Suite
/// Run with: aptos move test --named-addresses aptopay=0x1
#[test_only]
module aptopay::tests {
    use std::signer;
    use std::string;
    use aptos_framework::account;
    use aptos_framework::coin;
    use aptos_framework::aptos_coin::{Self, AptosCoin};
    use aptos_framework::timestamp;
    use aptopay::core_payment;
    use aptopay::escrow;
    use aptopay::stream_payment;
    use aptopay::split_payment;

    // ─── TEST HELPERS ─────────────────────────────────────────────────

    fun setup_aptos(framework: &signer): signer {
        timestamp::set_time_has_started_for_testing(framework);
        let (burn_cap, mint_cap) = aptos_coin::initialize_for_test(framework);
        coin::destroy_burn_cap(burn_cap);
        coin::destroy_mint_cap(mint_cap);
        // Return a dummy signer (framework is @0x1)
        account::create_account_for_test(@0x1)
    }

    fun create_funded_account(framework: &signer, addr: address, amount: u64): signer {
        let acc = account::create_account_for_test(addr);
        coin::register<AptosCoin>(&acc);
        aptos_coin::mint(framework, addr, amount);
        acc
    }

    fun apt(amount: u64): u64 { amount * 100_000_000 }

    // ─── CORE PAYMENT TESTS ───────────────────────────────────────────

    #[test(framework = @0x1, admin = @aptopay, alice = @0xAA, bob = @0xBB)]
    fun test_send_payment_success(
        framework: signer,
        admin: signer,
        alice: signer,
        bob: signer,
    ) {
        setup_aptos(&framework);
        let alice_addr = signer::address_of(&alice);
        let bob_addr   = signer::address_of(&bob);

        let alice_acc = create_funded_account(&framework, alice_addr, apt(100));
        let bob_acc   = create_funded_account(&framework, bob_addr, 0);

        core_payment::initialize_global(&admin);
        core_payment::initialize_account(&alice_acc);
        core_payment::initialize_account(&bob_acc);

        // Alice sends 10 APT to Bob
        core_payment::send_payment(
            &alice_acc,
            bob_addr,
            apt(10),
            string::utf8(b"Test payment"),
        );

        assert!(coin::balance<AptosCoin>(alice_addr) == apt(90), 1);
        assert!(coin::balance<AptosCoin>(bob_addr)   == apt(10), 2);

        let (sent, recv, count) = core_payment::get_account_stats(alice_addr);
        assert!(sent  == apt(10), 3);
        assert!(recv  == 0,       4);
        assert!(count == 1,       5);
    }

    #[test(framework = @0x1, admin = @aptopay, alice = @0xAA, bob = @0xBB)]
    #[expected_failure(abort_code = 3)] // E_INSUFFICIENT_BALANCE
    fun test_send_payment_insufficient_balance(
        framework: signer,
        admin: signer,
        alice: signer,
        bob: signer,
    ) {
        setup_aptos(&framework);
        let alice_addr = signer::address_of(&alice);
        let bob_addr   = signer::address_of(&bob);

        let alice_acc = create_funded_account(&framework, alice_addr, apt(5));
        let bob_acc   = create_funded_account(&framework, bob_addr, 0);

        core_payment::initialize_global(&admin);
        core_payment::initialize_account(&alice_acc);
        core_payment::initialize_account(&bob_acc);

        // Should fail — Alice only has 5, tries to send 10
        core_payment::send_payment(&alice_acc, bob_addr, apt(10), string::utf8(b"Fail"));
    }

    #[test(framework = @0x1, admin = @aptopay, alice = @0xAA, bob = @0xBB, carol = @0xCC)]
    fun test_batch_send(
        framework: signer,
        admin: signer,
        alice: signer,
        bob: signer,
        carol: signer,
    ) {
        setup_aptos(&framework);
        let alice_addr = signer::address_of(&alice);
        let bob_addr   = signer::address_of(&bob);
        let carol_addr = signer::address_of(&carol);

        let alice_acc = create_funded_account(&framework, alice_addr, apt(100));
        let _bob      = create_funded_account(&framework, bob_addr, 0);
        let _carol    = create_funded_account(&framework, carol_addr, 0);

        core_payment::initialize_global(&admin);
        core_payment::initialize_account(&alice_acc);

        let recipients = vector[bob_addr, carol_addr];
        let amounts    = vector[apt(15), apt(20)];

        core_payment::batch_send(&alice_acc, recipients, amounts, string::utf8(b"Payroll"));

        assert!(coin::balance<AptosCoin>(bob_addr)   == apt(15), 1);
        assert!(coin::balance<AptosCoin>(carol_addr) == apt(20), 2);
        assert!(coin::balance<AptosCoin>(alice_addr) == apt(65), 3);
    }

    // ─── ESCROW TESTS ─────────────────────────────────────────────────

    #[test(framework = @0x1, buyer = @0xBU, seller = @0xSE)]
    fun test_escrow_full_lifecycle(
        framework: signer,
        buyer: signer,
        seller: signer,
    ) {
        setup_aptos(&framework);
        let buyer_addr  = signer::address_of(&buyer);
        let seller_addr = signer::address_of(&seller);

        let buyer_acc  = create_funded_account(&framework, buyer_addr,  apt(100));
        let _seller    = create_funded_account(&framework, seller_addr, 0);

        escrow::initialize(&buyer_acc);

        let milestone_descs = vector[
            string::utf8(b"Design"),
            string::utf8(b"Development"),
            string::utf8(b"Delivery"),
        ];
        let milestone_pcts = vector[30u64, 50u64, 20u64];

        // Create escrow: 50 APT locked, 3 milestones
        escrow::create_escrow(
            &buyer_acc,
            seller_addr,
            apt(50),
            string::utf8(b"Website project"),
            milestone_descs,
            milestone_pcts,
            30 * 86400,  // 30 day deadline
        );

        // Funds are locked from buyer
        assert!(coin::balance<AptosCoin>(buyer_addr) == apt(50), 1);

        // Approve milestone 0 (30%) → seller gets 15 APT
        escrow::approve_milestone(&buyer_acc, 1, 0);
        assert!(coin::balance<AptosCoin>(seller_addr) == apt(15), 2);

        // Approve milestone 1 (50%) → seller gets 25 APT
        escrow::approve_milestone(&buyer_acc, 1, 1);
        assert!(coin::balance<AptosCoin>(seller_addr) == apt(40), 3);

        // Approve final milestone (20%) → seller gets 10 APT
        escrow::approve_milestone(&buyer_acc, 1, 2);
        assert!(coin::balance<AptosCoin>(seller_addr) == apt(50), 4);
    }

    #[test(framework = @0x1, buyer = @0xBU, seller = @0xSE)]
    fun test_escrow_refund_after_deadline(
        framework: signer,
        buyer: signer,
        seller: signer,
    ) {
        setup_aptos(&framework);
        let buyer_addr  = signer::address_of(&buyer);
        let seller_addr = signer::address_of(&seller);

        let buyer_acc = create_funded_account(&framework, buyer_addr,  apt(100));
        let _seller   = create_funded_account(&framework, seller_addr, 0);

        escrow::initialize(&buyer_acc);

        escrow::create_escrow(
            &buyer_acc,
            seller_addr,
            apt(50),
            string::utf8(b"Project"),
            vector[string::utf8(b"All")],
            vector[100u64],
            60,  // 60 second deadline
        );

        // Fast-forward past deadline
        timestamp::fast_forward_seconds(61);

        escrow::claim_refund(&buyer_acc, 1);
        assert!(coin::balance<AptosCoin>(buyer_addr) == apt(100), 1);
    }

    // ─── STREAM TESTS ─────────────────────────────────────────────────

    #[test(framework = @0x1, alice = @0xAA, bob = @0xBB)]
    fun test_stream_create_and_withdraw(
        framework: signer,
        alice: signer,
        bob: signer,
    ) {
        setup_aptos(&framework);
        let alice_addr = signer::address_of(&alice);
        let bob_addr   = signer::address_of(&bob);

        let alice_acc = create_funded_account(&framework, alice_addr, apt(100));
        let bob_acc   = create_funded_account(&framework, bob_addr,   0);

        stream_payment::initialize(&alice_acc);

        // Stream 3600 APT over 3600 seconds = 1 APT/second
        stream_payment::create_stream(
            &alice_acc,
            bob_addr,
            apt(1),       // 1 APT per second
            3600,         // 3600 seconds
            string::utf8(b"Test stream"),
        );

        // Alice locked 3600 APT
        assert!(coin::balance<AptosCoin>(alice_addr) == apt(100) - apt(3600), 1);

        // Fast-forward 100 seconds
        timestamp::fast_forward_seconds(100);

        // Bob should be able to withdraw ~100 APT
        stream_payment::withdraw_from_stream(&bob_acc, alice_addr, 1);

        let bob_balance = coin::balance<AptosCoin>(bob_addr);
        assert!(bob_balance >= apt(99) && bob_balance <= apt(101), 2);
    }

    #[test(framework = @0x1, alice = @0xAA, bob = @0xBB)]
    fun test_stream_cancel_mid_stream(
        framework: signer,
        alice: signer,
        bob: signer,
    ) {
        setup_aptos(&framework);
        let alice_addr = signer::address_of(&alice);
        let bob_addr   = signer::address_of(&bob);

        let alice_acc = create_funded_account(&framework, alice_addr, apt(1000));
        let _bob      = create_funded_account(&framework, bob_addr,   0);

        stream_payment::initialize(&alice_acc);

        stream_payment::create_stream(
            &alice_acc,
            bob_addr,
            apt(1),
            1000,    // 1000 seconds
            string::utf8(b"Cancel test"),
        );

        // Fast-forward 500 seconds (halfway)
        timestamp::fast_forward_seconds(500);

        // Alice cancels — Bob gets 500 APT, Alice refunded 500 APT
        stream_payment::cancel_stream(&alice_acc, 1);

        let bob_balance   = coin::balance<AptosCoin>(bob_addr);
        let alice_balance = coin::balance<AptosCoin>(alice_addr);
        // Bob got ~500, Alice refunded ~500, rest of her original 1000 APT untouched
        assert!(bob_balance   >= apt(499), 1);
        assert!(alice_balance >= apt(999) - apt(1000) + apt(499), 2);
    }

    // ─── SPLIT TESTS ──────────────────────────────────────────────────

    #[test(framework = @0x1, creator = @0xCR, alice = @0xAA, bob = @0xBB, recipient = @0xRE)]
    fun test_split_full_payment(
        framework: signer,
        creator: signer,
        alice: signer,
        bob: signer,
        recipient: signer,
    ) {
        setup_aptos(&framework);
        let creator_addr   = signer::address_of(&creator);
        let alice_addr     = signer::address_of(&alice);
        let bob_addr       = signer::address_of(&bob);
        let recipient_addr = signer::address_of(&recipient);

        let creator_acc = create_funded_account(&framework, creator_addr, 0);
        let alice_acc   = create_funded_account(&framework, alice_addr,   apt(10));
        let bob_acc     = create_funded_account(&framework, bob_addr,     apt(10));
        let _recipient  = create_funded_account(&framework, recipient_addr, 0);

        split_payment::initialize(&creator_acc);

        split_payment::create_split(
            &creator_acc,
            recipient_addr,
            string::utf8(b"Team dinner"),
            vector[alice_addr, bob_addr],
            vector[apt(3), apt(3)],
            86400,
        );

        split_payment::pay_share(&alice_acc, creator_addr, 1);
        assert!(coin::balance<AptosCoin>(recipient_addr) == 0, 1); // Not yet settled

        split_payment::pay_share(&bob_acc, creator_addr, 1);
        // Auto-settled after last payment
        assert!(coin::balance<AptosCoin>(recipient_addr) == apt(6), 2);
    }

    #[test(framework = @0x1, creator = @0xCR, alice = @0xAA, bob = @0xBB, recipient = @0xRE)]
    #[expected_failure(abort_code = 301)] // E_ALREADY_PAID
    fun test_split_double_payment_fails(
        framework: signer,
        creator: signer,
        alice: signer,
        bob: signer,
        recipient: signer,
    ) {
        setup_aptos(&framework);
        let creator_addr   = signer::address_of(&creator);
        let alice_addr     = signer::address_of(&alice);
        let bob_addr       = signer::address_of(&bob);
        let recipient_addr = signer::address_of(&recipient);

        let creator_acc = create_funded_account(&framework, creator_addr, 0);
        let alice_acc   = create_funded_account(&framework, alice_addr,   apt(10));
        let _bob        = create_funded_account(&framework, bob_addr,     0);
        let _recipient  = create_funded_account(&framework, recipient_addr, 0);

        split_payment::initialize(&creator_acc);
        split_payment::create_split(
            &creator_acc, recipient_addr, string::utf8(b"Test"),
            vector[alice_addr, bob_addr],
            vector[apt(3), apt(3)],
            86400,
        );

        split_payment::pay_share(&alice_acc, creator_addr, 1);
        // Second payment by same person should fail
        split_payment::pay_share(&alice_acc, creator_addr, 1);
    }

    // ─── GLOBAL STATS TESTS ────────────────────────────────────────────

    #[test(framework = @0x1, admin = @aptopay, alice = @0xAA, bob = @0xBB)]
    fun test_global_volume_tracking(
        framework: signer,
        admin: signer,
        alice: signer,
        bob: signer,
    ) {
        setup_aptos(&framework);
        let alice_addr = signer::address_of(&alice);
        let bob_addr   = signer::address_of(&bob);

        let alice_acc = create_funded_account(&framework, alice_addr, apt(100));
        let bob_acc   = create_funded_account(&framework, bob_addr, apt(100));

        core_payment::initialize_global(&admin);
        core_payment::initialize_account(&alice_acc);
        core_payment::initialize_account(&bob_acc);

        core_payment::send_payment(&alice_acc, bob_addr, apt(10), string::utf8(b"A"));
        core_payment::send_payment(&bob_acc, alice_addr, apt(5),  string::utf8(b"B"));

        let (total_vol, total_tx) = core_payment::get_global_stats();
        assert!(total_vol == apt(15), 1);
        assert!(total_tx  == 2,       2);
    }
}
