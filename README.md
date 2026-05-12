# AptoPay — Decentralized Payment System on Aptos
> Final Year Project | Computer Science | Aptos Move Smart Contracts + React Frontend

---

## Overview

AptoPay is a full-stack decentralized payment infrastructure built natively on the Aptos blockchain using the Move programming language. It provides four distinct payment primitives that cover the vast majority of real-world financial use cases, all secured by on-chain logic with no intermediary.

## Architecture

```
┌─────────────────────────────────────────────────────────┐
│                    AptoPay Frontend                      │
│              React + TypeScript + Aptos SDK              │
└───────────────────────┬─────────────────────────────────┘
                        │ Petra Wallet / AptosConnect
┌───────────────────────▼─────────────────────────────────┐
│                   Aptos Blockchain                        │
│                                                          │
│  ┌──────────────┐  ┌──────────┐  ┌────────┐  ┌───────┐  │
│  │core_payment  │  │ escrow   │  │ stream │  │ split │  │
│  │              │  │          │  │        │  │       │  │
│  │ · send()     │  │ create() │  │create()│  │create │  │
│  │ · request()  │  │ approve()│  │withdraw│  │pay()  │  │
│  │ · batch()    │  │ dispute()│  │cancel()│  │settle │  │
│  │ · fulfill()  │  │ refund() │  │        │  │cancel │  │
│  └──────────────┘  └──────────┘  └────────┘  └───────┘  │
│                                                          │
│               AptosCoin (APT) · Move VM                  │
└─────────────────────────────────────────────────────────┘
```

---

## Smart Contract Modules

### 1. `core_payment.move` — Direct Payments
The foundation layer. Handles all peer-to-peer transfers on Aptos.

| Function | Description |
|---|---|
| `initialize_account` | Set up a user's on-chain payment account |
| `send_payment` | Transfer APT with a memo to any address |
| `batch_send` | Pay up to 50 recipients in a single transaction |
| `create_payment_request` | Request funds from another address |
| `fulfill_payment_request` | Fulfill an incoming payment request |

Key design decisions:
- Payment receipts stored on-chain as Move resources (not just events)
- Both sender AND receiver get an on-chain record — no off-chain indexer needed
- Memos up to 200 chars for payment references (invoices, order IDs)

---

### 2. `escrow.move` — Milestone-Based Escrow
Trustless escrow for freelancers, contractors, and e-commerce.

| Function | Description |
|---|---|
| `create_escrow` | Lock funds, define milestones with percentage splits |
| `approve_milestone` | Buyer confirms delivery, releases proportional funds |
| `raise_dispute` | Either party can escalate to arbitration |
| `claim_refund` | Buyer reclaims funds if deadline passes |

The `Escrow` struct holds a `Coin<AptosCoin>` directly — funds are **not** tracked as numbers in a table. They are real coins locked inside the struct. This means:
- No reentrancy risk — Move's resource model prevents double-spending
- Funds are mathematically provable to be locked
- No admin key can steal them

---

### 3. `stream_payment.move` — Real-Time Payment Streaming
Pay continuously by the second. Inspired by Sablier (Ethereum) but native to Move.

| Function | Description |
|---|---|
| `create_stream` | Lock total, set APT/second rate |
| `withdraw_from_stream` | Recipient withdraws accrued amount anytime |
| `cancel_stream` | Sender cancels; accrued → recipient, rest → refund |
| `get_withdrawable_amount` | View: how much has streamed |

**Use cases:**
- Employee salaries (stream monthly pay per second)
- Subscription billing (stream per day/week)
- Rental payments (stream by hour)
- Freelance time billing (stream while working)

The rate calculation:
```
rate_per_second = total_amount / duration_in_seconds
accrued = (now - last_withdraw_time) × rate_per_second
```

---

### 4. `split_payment.move` — Group Bill Splitting
Fully on-chain split bills — no Venmo, no manual tracking.

| Function | Description |
|---|---|
| `create_split` | Define participants and their individual shares |
| `pay_share` | Each participant pays their portion |
| `cancel_split` | Creator cancels; all paid participants refunded |

Auto-settlement: when the last participant pays, funds are **automatically** sent to the recipient in the same transaction. No manual trigger needed.

---

## Frontend

Built with React + TypeScript + Vite.

### Key Files
```
frontend/src/
  hooks/useAptoPay.ts     ← All contract interactions via Aptos SDK
  pages/Dashboard.tsx     ← Main payment dashboard
  components/
    SendPayment.tsx
    EscrowPanel.tsx
    StreamPanel.tsx
    SplitPanel.tsx
    TxHistory.tsx
```

### Wallet Integration
Uses [Petra Wallet](https://petra.app/) via `window.aptos` API:
```typescript
const pendingTxn = await window.aptos.signAndSubmitTransaction(payload);
await client.waitForTransaction(pendingTxn.hash);
```

Compatible with: Petra, Martian, Pontem, Rise wallet

---

## Setup & Deployment

### Prerequisites
- Aptos CLI: `curl -fsSL "https://aptos.dev/scripts/install_cli.py" | python3`
- Node.js 18+
- A funded Aptos testnet account

### 1. Deploy Smart Contracts
```bash
cd move/

# Initialize your Aptos account
aptos init --network testnet

# Fund your account from faucet
aptos account fund-with-faucet --account default

# Compile & verify
aptos move compile

# Run tests
aptos move test

# Deploy
aptos move publish --named-addresses aptopay=default
```

### 2. Update Module Address
After deployment, copy your account address and update:
```typescript
// frontend/src/hooks/useAptoPay.ts
const MODULE_ADDRESS = "0xYOUR_DEPLOYED_ADDRESS";
```

### 3. Run Frontend
```bash
cd frontend/
npm install
npm run dev
```
Open http://localhost:5173 and connect Petra Wallet.

---

## Testing

### Move Unit Tests
```bash
aptos move test --named-addresses aptopay=0x1
```

### Test Scenarios
```
test_send_payment         - Basic P2P transfer
test_batch_send           - 5-recipient batch
test_escrow_lifecycle     - Create → milestone → complete
test_escrow_dispute       - Dispute and refund
test_stream_create        - Create and accrue
test_stream_cancel        - Partial stream then cancel
test_split_complete       - All participants pay, auto-settle
test_split_cancel         - Partial payment then cancel refund
```

---

## Security Properties

| Property | How it's achieved |
|---|---|
| **No custodian** | Funds stored as `Coin<AptosCoin>` in user-owned resources |
| **No reentrancy** | Move's type system prevents re-entry by design |
| **Overflow safe** | Move integers abort on overflow — no unchecked math |
| **Access control** | Every write checks `signer::address_of(caller)` against stored buyer/seller/creator |
| **Deadline enforcement** | `timestamp::now_seconds()` on-chain — cannot be spoofed |
| **Event audit trail** | Every state change emits an indexed event |

---

## Innovation Points (for Examiner)

1. **Streaming payments** — First-class on Aptos. Unlike EVM chains where this requires complex protocol logic, Move's resource model makes streaming funds safe and natural.

2. **Coin-in-struct escrow** — Funds live inside the `Escrow` struct as real `Coin<T>`, not as a ledger balance. This eliminates an entire class of bugs common in Solidity (balance manipulation, integer underflow).

3. **Auto-settlement in split** — The final `pay_share` call atomically settles the bill in the same transaction — no second transaction, no gas waste, no race condition.

4. **Composable modules** — Each module is independent but share the same `AptosCoin` type. They can call each other; e.g., an escrow can fund a stream.

5. **On-chain receipts** — Unlike EVM logs (which are not readable by contracts), Move events + stored resources mean any contract can read payment history.

---

## Project Structure
```
aptopay/
├── move/
│   ├── Move.toml
│   └── sources/
│       ├── core_payment.move      ← P2P + batch + requests
│       ├── escrow.move            ← Milestone escrow
│       ├── stream_payment.move    ← Real-time streaming
│       └── split_payment.move     ← Group bill splitting
├── frontend/
│   ├── package.json
│   ├── vite.config.ts
│   └── src/
│       ├── hooks/useAptoPay.ts    ← SDK integration
│       ├── pages/Dashboard.tsx
│       └── components/
└── README.md
```

---

## References
- [Aptos Move Book](https://move-language.github.io/move/)
- [Aptos Developer Docs](https://aptos.dev/)
- [Move Security Guidelines](https://aptos.dev/guides/move-security-guidelines)
- [Petra Wallet SDK](https://github.com/aptos-labs/aptos-wallet-adapter)
- Sablier Protocol (Ethereum) — streaming payment inspiration
