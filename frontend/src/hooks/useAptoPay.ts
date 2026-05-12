// hooks/useAptoPay.ts
// Core React hook for interacting with AptoPay smart contracts
// Wraps Aptos SDK and wallet adapter

import { useState, useCallback, useEffect } from "react";
import {
  AptosClient,
  AptosAccount,
  Types,
  HexString,
  BCS,
  TxnBuilderTypes,
} from "aptos";

// ──────────────────────────────────────────────
// CONFIGURATION
// ──────────────────────────────────────────────
const NODE_URL       = "https://fullnode.testnet.aptoslabs.com/v1";
const MODULE_ADDRESS = "0xCAFE"; // Replace with your deployed address
const MODULE_CORE    = `${MODULE_ADDRESS}::core_payment`;
const MODULE_ESCROW  = `${MODULE_ADDRESS}::escrow`;
const MODULE_STREAM  = `${MODULE_ADDRESS}::stream_payment`;
const MODULE_SPLIT   = `${MODULE_ADDRESS}::split_payment`;

export const client = new AptosClient(NODE_URL);

// ──────────────────────────────────────────────
// TYPES
// ──────────────────────────────────────────────
export interface PaymentReceipt {
  paymentId: string;
  sender:    string;
  recipient: string;
  amount:    string;   // in Octas
  memo:      string;
  timestamp: number;
  type:      "direct" | "request" | "batch";
}

export interface StreamInfo {
  streamId:        string;
  sender:          string;
  recipient:       string;
  ratePerSecond:   string;
  totalDeposited:  string;
  totalWithdrawn:  string;
  startTime:       number;
  endTime:         number;
  status:          "active" | "cancelled" | "completed";
  label:           string;
  withdrawable?:   string;
}

export interface EscrowInfo {
  escrowId:        string;
  buyer:           string;
  seller:          string;
  totalAmount:     string;
  releasedAmount:  string;
  description:     string;
  status:          "active" | "completed" | "refunded" | "disputed";
  deadline:        number;
  milestones:      MilestoneInfo[];
}

export interface MilestoneInfo {
  milestoneId:  string;
  description:  string;
  percentage:   number;
  status:       "pending" | "approved" | "disputed";
  completedAt:  number;
}

export interface SplitBillInfo {
  splitId:       string;
  creator:       string;
  recipient:     string;
  title:         string;
  totalAmount:   string;
  collected:     string;
  participants:  ParticipantInfo[];
  status:        "open" | "complete" | "cancelled";
  expiresAt:     number;
}

export interface ParticipantInfo {
  address:  string;
  share:    string;
  hasPaid:  boolean;
  paidAt:   number;
}

export type TxStatus = "idle" | "pending" | "success" | "error";

// ──────────────────────────────────────────────
// UTILITY HELPERS
// ──────────────────────────────────────────────

/** Convert APT to Octas (1 APT = 1e8 Octas) */
export const aptToOctas = (apt: number): string =>
  Math.floor(apt * 100_000_000).toString();

/** Convert Octas to APT */
export const octasToApt = (octas: string | number): string =>
  (Number(octas) / 100_000_000).toFixed(8);

/** Format APT for display */
export const formatApt = (octas: string | number): string => {
  const apt = Number(octas) / 100_000_000;
  return apt >= 1 ? `${apt.toFixed(4)} APT` : `${Number(octas)} Octas`;
};

/** Shorten an Aptos address */
export const shortAddr = (addr: string) =>
  `${addr.slice(0, 6)}...${addr.slice(-4)}`;

// ──────────────────────────────────────────────
// MAIN HOOK
// ──────────────────────────────────────────────
export function useAptoPay(walletAddress?: string) {
  const [txStatus, setTxStatus]   = useState<TxStatus>("idle");
  const [txHash,   setTxHash]     = useState<string>("");
  const [error,    setError]      = useState<string>("");
  const [balance,  setBalance]    = useState<string>("0");

  // ── ACCOUNT BALANCE ────────────────────────
  const fetchBalance = useCallback(async () => {
    if (!walletAddress) return;
    try {
      const resources = await client.getAccountResources(walletAddress);
      const coinStore = resources.find(
        (r) => r.type === "0x1::coin::CoinStore<0x1::aptos_coin::AptosCoin>"
      );
      if (coinStore) {
        const coin = (coinStore.data as any).coin;
        setBalance(coin.value);
      }
    } catch {
      setBalance("0");
    }
  }, [walletAddress]);

  useEffect(() => {
    fetchBalance();
    const interval = setInterval(fetchBalance, 5000);
    return () => clearInterval(interval);
  }, [fetchBalance]);

  // ── TRANSACTION BUILDER ─────────────────────
  const submitTransaction = useCallback(
    async (
      payload: Types.TransactionPayload
    ): Promise<string> => {
      if (!walletAddress) throw new Error("Wallet not connected");
      setTxStatus("pending");
      setError("");

      try {
        // In production, this calls window.aptos (Petra wallet)
        const pendingTxn = await (window as any).aptos.signAndSubmitTransaction(
          payload
        );
        await client.waitForTransaction(pendingTxn.hash);
        setTxHash(pendingTxn.hash);
        setTxStatus("success");
        await fetchBalance();
        return pendingTxn.hash;
      } catch (err: any) {
        setError(err.message || "Transaction failed");
        setTxStatus("error");
        throw err;
      }
    },
    [walletAddress, fetchBalance]
  );

  // ── ACCOUNT INITIALIZATION ──────────────────
  const initializeAccount = useCallback(async () => {
    const payload: Types.EntryFunctionPayload = {
      function: `${MODULE_CORE}::initialize_account`,
      type_arguments: [],
      arguments: [],
    };
    return submitTransaction({ type: "entry_function_payload", ...payload });
  }, [submitTransaction]);

  // ── DIRECT PAYMENT ──────────────────────────
  const sendPayment = useCallback(
    async (recipient: string, amountApt: number, memo: string) => {
      const payload: Types.EntryFunctionPayload = {
        function: `${MODULE_CORE}::send_payment`,
        type_arguments: [],
        arguments: [
          recipient,
          aptToOctas(amountApt),
          memo,
        ],
      };
      return submitTransaction({ type: "entry_function_payload", ...payload });
    },
    [submitTransaction]
  );

  // ── PAYMENT REQUEST ─────────────────────────
  const createPaymentRequest = useCallback(
    async (payer: string, amountApt: number, memo: string) => {
      const payload: Types.EntryFunctionPayload = {
        function: `${MODULE_CORE}::create_payment_request`,
        type_arguments: [],
        arguments: [payer, aptToOctas(amountApt), memo],
      };
      return submitTransaction({ type: "entry_function_payload", ...payload });
    },
    [submitTransaction]
  );

  // ── BATCH PAYMENT ───────────────────────────
  const batchSend = useCallback(
    async (
      recipients: string[],
      amounts: number[],
      memo: string
    ) => {
      const payload: Types.EntryFunctionPayload = {
        function: `${MODULE_CORE}::batch_send`,
        type_arguments: [],
        arguments: [
          recipients,
          amounts.map(aptToOctas),
          memo,
        ],
      };
      return submitTransaction({ type: "entry_function_payload", ...payload });
    },
    [submitTransaction]
  );

  // ── ESCROW ───────────────────────────────────
  const createEscrow = useCallback(
    async (
      seller: string,
      totalAmountApt: number,
      description: string,
      milestoneDescriptions: string[],
      milestonePercentages: number[],
      deadlineDays: number
    ) => {
      const payload: Types.EntryFunctionPayload = {
        function: `${MODULE_ESCROW}::create_escrow`,
        type_arguments: [],
        arguments: [
          seller,
          aptToOctas(totalAmountApt),
          description,
          milestoneDescriptions,
          milestonePercentages,
          (deadlineDays * 86400).toString(),
        ],
      };
      return submitTransaction({ type: "entry_function_payload", ...payload });
    },
    [submitTransaction]
  );

  const approveMilestone = useCallback(
    async (escrowId: string, milestoneId: string) => {
      const payload: Types.EntryFunctionPayload = {
        function: `${MODULE_ESCROW}::approve_milestone`,
        type_arguments: [],
        arguments: [escrowId, milestoneId],
      };
      return submitTransaction({ type: "entry_function_payload", ...payload });
    },
    [submitTransaction]
  );

  // ── STREAM ───────────────────────────────────
  const createStream = useCallback(
    async (
      recipient: string,
      totalAmountApt: number,
      durationSeconds: number,
      label: string
    ) => {
      const ratePerSecond = Math.floor(
        (totalAmountApt * 100_000_000) / durationSeconds
      );
      const payload: Types.EntryFunctionPayload = {
        function: `${MODULE_STREAM}::create_stream`,
        type_arguments: [],
        arguments: [
          recipient,
          ratePerSecond.toString(),
          durationSeconds.toString(),
          label,
        ],
      };
      return submitTransaction({ type: "entry_function_payload", ...payload });
    },
    [submitTransaction]
  );

  const withdrawFromStream = useCallback(
    async (senderAddress: string, streamId: string) => {
      const payload: Types.EntryFunctionPayload = {
        function: `${MODULE_STREAM}::withdraw_from_stream`,
        type_arguments: [],
        arguments: [senderAddress, streamId],
      };
      return submitTransaction({ type: "entry_function_payload", ...payload });
    },
    [submitTransaction]
  );

  const cancelStream = useCallback(
    async (streamId: string) => {
      const payload: Types.EntryFunctionPayload = {
        function: `${MODULE_STREAM}::cancel_stream`,
        type_arguments: [],
        arguments: [streamId],
      };
      return submitTransaction({ type: "entry_function_payload", ...payload });
    },
    [submitTransaction]
  );

  // ── SPLIT ────────────────────────────────────
  const createSplit = useCallback(
    async (
      recipient: string,
      title: string,
      participantAddresses: string[],
      participantShares: number[],  // in APT
      expireHours: number
    ) => {
      const payload: Types.EntryFunctionPayload = {
        function: `${MODULE_SPLIT}::create_split`,
        type_arguments: [],
        arguments: [
          recipient,
          title,
          participantAddresses,
          participantShares.map(aptToOctas),
          (expireHours * 3600).toString(),
        ],
      };
      return submitTransaction({ type: "entry_function_payload", ...payload });
    },
    [submitTransaction]
  );

  const payShare = useCallback(
    async (creatorAddress: string, splitId: string) => {
      const payload: Types.EntryFunctionPayload = {
        function: `${MODULE_SPLIT}::pay_share`,
        type_arguments: [],
        arguments: [creatorAddress, splitId],
      };
      return submitTransaction({ type: "entry_function_payload", ...payload });
    },
    [submitTransaction]
  );

  return {
    // State
    balance,
    txStatus,
    txHash,
    error,
    // Account
    initializeAccount,
    fetchBalance,
    // Payments
    sendPayment,
    createPaymentRequest,
    batchSend,
    // Escrow
    createEscrow,
    approveMilestone,
    // Stream
    createStream,
    withdrawFromStream,
    cancelStream,
    // Split
    createSplit,
    payShare,
  };
}
