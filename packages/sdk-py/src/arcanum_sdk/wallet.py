"""Agent client for ArcanumWallet."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any, Literal

from eth_abi import decode
from eth_account.signers.local import LocalAccount
from web3 import Web3
from web3.logs import DISCARD

from .abi import ARCANUM_WALLET_ABI
from .errors import (
    AgentNotAuthorizedError,
    ArcanumError,
    EscalationRequiredError,
    PolicyDeniedError,
    TransactionRecoveryError,
    TransferRevertedError,
    WalletFrozenError,
)
from .types import ChainConfig

WALLET_VERDICTS = ("ALLOW", "ESCALATE", "DENY", "FREEZE")
# Reason ordinals of ArcanumWallet. Append-only on the contract side.
WALLET_REASONS = (
    "NONE",
    "AGENT_INACTIVE",
    "TOKEN_DISABLED",
    "BLOCKED_VENDOR",
    "ALLOWLIST_REQUIRED",
    "CATEGORY_DISABLED",
    "PER_TX_CAP",
    "PER_VENDOR_CAP",
    "WALLET_DAILY_CAP",
    "WALLET_MONTHLY_CAP",
    "AGENT_DAILY_CAP",
    "AGENT_MONTHLY_CAP",
    "ESCALATION_THRESHOLD",
    "HOOK",
)
ZERO_MEMO = b"\x00" * 32

_ERRORS = {
    Web3.to_hex(Web3.keccak(text=f"{e['name']}({','.join(i['type'] for i in e['inputs'])})"))[
        :10
    ]: e
    for e in ARCANUM_WALLET_ABI
    if e.get("type") == "error"
}


@dataclass(frozen=True)
class WalletPayResult:
    status: Literal["paid", "escalated", "frozen"]
    tx_hash: str
    fee: int | None = None
    escalation_id: str | None = None
    reason: str | None = None


def _name(table: tuple[str, ...], index: int) -> str:
    return table[index] if 0 <= index < len(table) else "NONE"


# Arc silently drops transactions whose maxFeePerGas is below 20 gwei: no error, never in a block.
MIN_FEE_PER_GAS = 20_000_000_000


def with_fee_floor(tx: dict[str, Any]) -> dict[str, Any]:
    """Floors maxFeePerGas at 20 gwei (the tip never exceeds the cap) on an EIP-1559 transaction."""
    max_fee = max(int(tx.get("maxFeePerGas") or 0), MIN_FEE_PER_GAS)
    tx["maxFeePerGas"] = max_fee
    tx["maxPriorityFeePerGas"] = min(int(tx.get("maxPriorityFeePerGas") or 0), max_fee)
    return tx


def with_gas_headroom(estimate: int) -> int:
    """Gas to send for an estimate: 30% more, and at least 60,000 more. A payment that lands in
    the next hour or day bucket of the rolling limits than the estimate saw needs about 37,000
    more gas."""
    return estimate + max(estimate * 3 // 10, 60_000)


def to_arcanum_error(error: Exception) -> Exception:
    """Maps an ArcanumWallet revert to an ArcanumError; anything else is returned unchanged."""
    data = _find_revert_data(error)
    entry = _ERRORS.get(data[:10].lower()) if data else None
    if entry is None:
        return error
    args = decode([i["type"] for i in entry["inputs"]], bytes.fromhex(data[10:]))
    name = entry["name"]
    if name == "PaymentDenied":
        reason = _name(WALLET_REASONS, args[0])
        # The council reverts with this reason when a payment is above the escalation line and the
        # wallet has no council: it is not a limit the agent can wait out.
        if reason == "ESCALATION_THRESHOLD":
            return EscalationRequiredError("NO_COUNCIL")
        return PolicyDeniedError(reason)
    if name == "BatchItemRejected":
        verdict, reason = _name(WALLET_VERDICTS, args[1]), _name(WALLET_REASONS, args[2])
        if verdict == "ESCALATE":
            return EscalationRequiredError(reason)
        if verdict == "FREEZE":
            return WalletFrozenError(reason)
        return PolicyDeniedError(reason)
    if name == "Frozen":
        return WalletFrozenError()
    if name == "NotAgent":
        return AgentNotAuthorizedError("not an active agent of this wallet")
    return error


class ArcanumWalletClient:
    def __init__(
        self,
        wallet_address: str,
        chain: ChainConfig,
        rpc_url: str,
        agent_signer: LocalAccount | None = None,
    ):
        self.wallet_address = Web3.to_checksum_address(wallet_address)
        self.chain = chain
        self.agent_signer = agent_signer
        self.web3 = Web3(Web3.HTTPProvider(rpc_url))
        self.wallet = self.web3.eth.contract(address=self.wallet_address, abi=ARCANUM_WALLET_ABI)

    def is_frozen(self) -> bool:
        return bool(self.wallet.functions.frozen().call())

    def agent_config(self, agent: str) -> dict[str, Any]:
        (active, valid_after, valid_until, categories, allowlist_only), valid = (
            self.wallet.functions.agentConfig(Web3.to_checksum_address(agent)).call()
        )
        return {
            "active": active,
            "valid_after": valid_after,
            "valid_until": valid_until,
            "categories": categories,
            "allowlist_only": allowlist_only,
            "valid": valid,
        }

    def agent_limits(self, agent: str, token: str) -> dict[str, int]:
        per_tx, daily, monthly = self.wallet.functions.agentLimits(
            Web3.to_checksum_address(agent), Web3.to_checksum_address(token)
        ).call()
        return {"per_tx": per_tx, "daily": daily, "monthly": monthly}

    def agent_spent(self, agent: str, token: str) -> dict[str, int]:
        day, month = self.wallet.functions.agentSpent(
            Web3.to_checksum_address(agent), Web3.to_checksum_address(token)
        ).call()
        return {"day": day, "month": month}

    def wallet_spent(self, token: str) -> dict[str, int]:
        day, month = self.wallet.functions.walletSpent(Web3.to_checksum_address(token)).call()
        return {"day": day, "month": month}

    def simulate_pay(
        self, token: str, to: str, amount: int, memo: bytes = ZERO_MEMO
    ) -> tuple[str, str]:
        """What pay would do now, without sending anything. Denials raise, as pay does."""
        verdict, escalation_id = self._call(self._pay_fn(token, to, amount, memo))
        return _name(WALLET_VERDICTS, verdict), Web3.to_hex(escalation_id)

    def pay(self, token: str, to: str, amount: int, memo: bytes = ZERO_MEMO) -> WalletPayResult:
        """Pays one payment. Simulates first, so a denied payment raises before any gas is spent."""
        fn = self._pay_fn(token, to, amount, memo)
        self._call(fn)
        tx_hash, receipt = self._send(fn)
        paid = self._events("PaymentExecuted", receipt)
        if paid:
            return WalletPayResult("paid", tx_hash, fee=paid[0]["args"]["fee"])
        held = self._events("PaymentEscalated", receipt)
        if held:
            return WalletPayResult(
                "escalated", tx_hash, escalation_id=Web3.to_hex(held[0]["args"]["escalationId"])
            )
        froze = self._events("WalletFrozen", receipt)
        if froze:
            return WalletPayResult(
                "frozen", tx_hash, reason=_name(WALLET_REASONS, froze[0]["args"]["reason"])
            )
        # The transaction succeeded, so this is not a revert: retrying could pay twice.
        raise TransactionRecoveryError(tx_hash, "OUTCOME_MISSING", "No payment event in receipt.")

    def pay_batch(
        self, payments: list[tuple[str, str, int, bytes]]
    ) -> tuple[str, list[int], str | None]:
        """Pays every (token, to, amount, memo) item or none; nothing is escalated.

        One exception: an item with a FREEZE verdict freezes the wallet and ends the batch, so
        the items before it stay paid. The third value is then the freeze reason, and the fees
        cover only the paid items. It is None otherwise.
        """
        items = [
            (Web3.to_checksum_address(t), Web3.to_checksum_address(to), amount, memo)
            for t, to, amount, memo in payments
        ]
        fn = self.wallet.functions.payBatch(items)
        self._call(fn)
        tx_hash, receipt = self._send(fn)
        fees = [log["args"]["fee"] for log in self._events("PaymentExecuted", receipt)]
        froze = self._events("WalletFrozen", receipt)
        frozen = _name(WALLET_REASONS, froze[0]["args"]["reason"]) if froze else None
        if frozen is None and len(fees) != len(payments):
            raise TransactionRecoveryError(
                tx_hash,
                "OUTCOME_INCONSISTENT",
                f"Expected {len(payments)} payments in receipt, found {len(fees)}.",
            )
        return tx_hash, fees, frozen

    def _pay_fn(self, token: str, to: str, amount: int, memo: bytes) -> Any:
        return self.wallet.functions.pay(
            Web3.to_checksum_address(token), Web3.to_checksum_address(to), amount, memo
        )

    def _signer(self) -> LocalAccount:
        if self.agent_signer is None:
            raise ArcanumError("AGENT_SIGNER_REQUIRED", "DENY", "Construct with agent_signer.")
        return self.agent_signer

    def _call(self, fn: Any) -> Any:
        try:
            return fn.call({"from": self._signer().address})
        except ArcanumError:
            raise
        # Providers raise different classes for a revert; only a decoded wallet error is mapped.
        except Exception as error:
            raise to_arcanum_error(error) from error

    def _send(self, fn: Any) -> tuple[str, Any]:
        signer = self._signer()
        tx = fn.build_transaction(
            {
                "from": signer.address,
                "nonce": self.web3.eth.get_transaction_count(signer.address, "pending"),
                "chainId": int(self.chain["id"]),
            }
        )
        tx["gas"] = with_gas_headroom(tx["gas"])
        tx.pop("gasPrice", None)
        with_fee_floor(tx)
        signed = signer.sign_transaction(tx)
        tx_hash = Web3.to_hex(self.web3.eth.send_raw_transaction(signed.raw_transaction))
        try:
            receipt = self.web3.eth.wait_for_transaction_receipt(tx_hash)
        except Exception as error:
            # Sent but not confirmed (timeout or RPC failure): the payment may still land.
            raise TransactionRecoveryError(
                tx_hash, "CONFIRMATION_UNAVAILABLE", "Could not confirm the transaction."
            ) from error
        if _receipt_status(receipt) != 1:
            raise TransferRevertedError(tx_hash)
        return tx_hash, receipt

    def _events(self, name: str, receipt: Any) -> list[Any]:
        logs = getattr(self.wallet.events, name)().process_receipt(receipt, errors=DISCARD)
        return [log for log in logs if log["address"] == self.wallet_address]


def _receipt_status(receipt: Any) -> int:
    status = receipt.get("status")
    if isinstance(status, str):
        return int(status, 16) if status.startswith("0x") else int(status)
    return int(status)


def _find_revert_data(value: object) -> str | None:
    if isinstance(value, str):
        return value if value.startswith("0x") and len(value) >= 10 else None
    if isinstance(value, dict):
        for nested in value.values():
            found = _find_revert_data(nested)
            if found is not None:
                return found
    if isinstance(value, (list, tuple)):
        for nested in value:
            found = _find_revert_data(nested)
            if found is not None:
                return found
    for attribute in ("data", "args"):
        if hasattr(value, attribute):
            found = _find_revert_data(getattr(value, attribute))
            if found is not None:
                return found
    return None
