import re
from pathlib import Path
from types import SimpleNamespace

import pytest
from eth_abi import encode
from eth_account import Account
from web3 import Web3

from arcanum_sdk.errors import (
    AgentNotAuthorizedError,
    ArcanumError,
    EscalationRequiredError,
    PolicyDeniedError,
    TransactionRecoveryError,
    WalletFrozenError,
)
from arcanum_sdk.wallet import (
    MIN_FEE_PER_GAS,
    WALLET_REASONS,
    WALLET_VERDICTS,
    ArcanumWalletClient,
    to_arcanum_error,
    with_fee_floor,
    with_gas_headroom,
)

CONTRACTS = Path(__file__).resolve().parents[2] / "contracts" / "src" / "protocol"


def _enum(name: str) -> tuple[str, ...]:
    source = (CONTRACTS / "interfaces" / "IArcanumProtocol.sol").read_text()
    body = re.search(rf"enum {name} \{{(.*?)\}}", source, re.DOTALL).group(1)
    return tuple(re.findall(r"[A-Z_]+", body))


def _revert(signature: str, types: list[str], values: list[object]) -> Exception:
    selector = Web3.to_hex(Web3.keccak(text=signature))[:10]
    return Exception({"data": selector + encode(types, values).hex()})


def test_reason_and_verdict_tables_match_the_contract():
    assert _enum("Reason") == WALLET_REASONS
    assert _enum("Verdict") == WALLET_VERDICTS


def test_denied_payment_names_its_reason():
    error = to_arcanum_error(
        _revert("PaymentDenied(uint8)", ["uint8"], [WALLET_REASONS.index("AGENT_DAILY_CAP")])
    )
    assert isinstance(error, PolicyDeniedError)
    assert error.reason == "AGENT_DAILY_CAP"


def test_escalated_batch_item_and_missing_council_need_escalation():
    batch = to_arcanum_error(
        _revert("BatchItemRejected(uint256,uint8,uint8)", ["uint256", "uint8", "uint8"], [2, 1, 12])
    )
    assert isinstance(batch, EscalationRequiredError)
    assert batch.reason == "ESCALATION_THRESHOLD"
    no_council = to_arcanum_error(
        _revert("PaymentDenied(uint8)", ["uint8"], [WALLET_REASONS.index("ESCALATION_THRESHOLD")])
    )
    assert isinstance(no_council, EscalationRequiredError)
    assert no_council.reason == "NO_COUNCIL"


def test_frozen_and_unknown_agent():
    assert isinstance(to_arcanum_error(_revert("Frozen()", [], [])), WalletFrozenError)
    assert isinstance(to_arcanum_error(_revert("NotAgent()", [], [])), AgentNotAuthorizedError)


def test_fee_floor_never_goes_below_20_gwei():
    assert with_fee_floor({"maxFeePerGas": 1, "maxPriorityFeePerGas": 1}) == {
        "maxFeePerGas": MIN_FEE_PER_GAS,
        "maxPriorityFeePerGas": 1,
    }
    assert with_fee_floor({})["maxFeePerGas"] == MIN_FEE_PER_GAS
    kept = with_fee_floor({"maxFeePerGas": 41_000_000_000, "maxPriorityFeePerGas": 1_000_000_000})
    assert kept == {"maxFeePerGas": 41_000_000_000, "maxPriorityFeePerGas": 1_000_000_000}
    # The tip never exceeds the cap.
    assert with_fee_floor({"maxFeePerGas": 5, "maxPriorityFeePerGas": 10**11}) == {
        "maxFeePerGas": MIN_FEE_PER_GAS,
        "maxPriorityFeePerGas": MIN_FEE_PER_GAS,
    }


def test_gas_headroom_covers_the_next_rolling_limit_bucket():
    # Measured on an Arc fork: estimated 192,339 in one hour bucket, used 229,503 in the next.
    assert with_gas_headroom(192_339) >= 229_503
    assert with_gas_headroom(100_000) == 160_000
    assert with_gas_headroom(1_000_000) == 1_300_000


def test_other_errors_pass_through():
    plain = RuntimeError("rpc down")
    assert to_arcanum_error(plain) is plain
    zero = _revert("ZeroAmount()", [], [])
    assert to_arcanum_error(zero) is zero


# Outcome unknown: the payment may have gone through, so the SDK must not report it as a revert.

WALLET = "0x427f1a10080ff83B92020eaE6bD0149D7B4de0EA"
USDC = "0x3600000000000000000000000000000000000000"


class _Fn:
    def build_transaction(self, tx):
        return {**tx, "to": WALLET, "value": 0, "data": "0x", "gas": 100_000}


class _Eth:
    def __init__(self, wait):
        self._wait = wait

    def get_transaction_count(self, address, block):
        return 0

    def send_raw_transaction(self, raw):
        return b"\x11" * 32

    def wait_for_transaction_receipt(self, tx_hash):
        return self._wait()


def _client(wait=lambda: {"status": 1}):
    client = ArcanumWalletClient(WALLET, {"id": 5042}, "http://127.0.0.1:1", Account.create())
    client.web3 = SimpleNamespace(eth=_Eth(wait))
    # No RPC: the transaction is built and confirmed by the stand-ins above.
    client.wallet = SimpleNamespace(functions=SimpleNamespace(payBatch=lambda items: _Fn()))
    client._pay_fn = lambda *args: _Fn()
    client._call = lambda fn: None
    return client


def test_confirmation_timeout_is_a_recovery_error_with_the_hash():
    def timeout():
        raise TimeoutError("no receipt in 120s")

    with pytest.raises(TransactionRecoveryError) as caught:
        _client(timeout)._send(_Fn())
    assert caught.value.code == "CONFIRMATION_UNAVAILABLE"
    assert caught.value.tx_hash == "0x" + "11" * 32
    assert not isinstance(caught.value, ArcanumError)


def test_successful_pay_without_an_event_is_not_reported_as_a_revert():
    client = _client()
    client._events = lambda name, receipt: []
    with pytest.raises(TransactionRecoveryError) as caught:
        client.pay(USDC, WALLET, 1)
    assert caught.value.code == "OUTCOME_MISSING"


def test_batch_with_missing_payments_is_not_reported_as_a_revert():
    client = _client()
    client._events = lambda name, receipt: (
        [{"args": {"fee": 0}}] if name == "PaymentExecuted" else []
    )
    with pytest.raises(TransactionRecoveryError) as caught:
        client.pay_batch([(USDC, WALLET, 1, b"\x00" * 32), (USDC, WALLET, 2, b"\x00" * 32)])
    assert caught.value.code == "OUTCOME_INCONSISTENT"
