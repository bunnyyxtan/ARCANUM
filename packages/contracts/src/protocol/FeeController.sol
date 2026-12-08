// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";

import { IFeeController } from "./interfaces/IArcanumProtocol.sol";
import { FeeMath } from "./libraries/FeeMath.sol";
import { RollingWindow } from "./libraries/RollingWindow.sol";

/// @notice Arcanum's protocol fee. Every rule is public and onchain.
/// @dev Owned by the protocol timelock, so every change waits 48 hours in public. The fee:
///      - applies to agent payments only (wallets call `quote` and `record`);
///      - is zero for the first `freeAllowance` of a wallet's rolling 30-day volume per token;
///      - above that, uses the tier matching that volume, rates never rising as volume grows;
///      - is capped per payment and can never exceed `MAX_FEE_BPS`.
///      The fee manager can only lower one wallet's rate.
contract FeeController is IFeeController, Ownable2Step {
    using RollingWindow for RollingWindow.Window;

    /// @notice Hard ceiling: 0.3%. Nothing can raise it.
    uint256 public constant MAX_FEE_BPS = FeeMath.MAX_FEE_BPS;
    uint256 public constant MAX_TIERS = 4;

    error InvalidConfig();
    error NotFeeManager();

    event RecipientSet(address recipient);
    event FeeManagerSet(address feeManager);
    event TokenFeeSet(
        address indexed token, uint256 freeAllowance, uint256 maxPerPayment, Tier[] tiers
    );
    event WalletRateSet(address indexed wallet, bool set, uint256 bps);

    struct Tier {
        /// @dev Rolling 30-day volume from which this tier applies. The first tier starts at 0.
        uint256 fromVolume;
        uint256 bps;
    }

    struct TokenFee {
        uint256 freeAllowance;
        /// @dev Zero means no per-payment cap.
        uint256 maxPerPayment;
        Tier[] tiers;
    }

    struct WalletRate {
        bool set;
        uint16 bps;
    }

    /// @notice USDC on this chain. Wallets read it to keep USDC's owner exit open.
    address public immutable usdc;
    address public recipient;
    address public feeManager;

    mapping(address token => TokenFee) private _fees;
    mapping(address wallet => mapping(address token => RollingWindow.Window)) private _volume;
    mapping(address wallet => WalletRate) public walletRates;

    constructor(address owner_, address usdc_, address recipient_, address feeManager_)
        Ownable(owner_)
    {
        if (usdc_.code.length == 0 || recipient_ == address(0)) revert InvalidConfig();
        usdc = usdc_;
        recipient = recipient_;
        feeManager = feeManager_;
        emit RecipientSet(recipient_);
        emit FeeManagerSet(feeManager_);
    }

    // ---------------------------------------------------------------- wallets

    /// @inheritdoc IFeeController
    function quote(address wallet, address token, uint256 amount)
        external
        view
        returns (uint256 fee, address recipient_)
    {
        recipient_ = recipient;
        TokenFee storage config = _fees[token];
        uint256 tierCount = config.tiers.length;
        if (tierCount == 0) return (0, recipient_);

        uint256 volume = _volume[wallet][token].peek(RollingWindow.DAY, RollingWindow.MONTH_BUCKETS);
        uint256 free = config.freeAllowance > volume ? config.freeAllowance - volume : 0;
        if (amount <= free) return (0, recipient_);

        uint256 bps = config.tiers[0].bps;
        for (uint256 i = 1; i < tierCount; ++i) {
            if (volume < config.tiers[i].fromVolume) break;
            bps = config.tiers[i].bps;
        }

        WalletRate storage rate = walletRates[wallet];
        if (rate.set && rate.bps < bps) bps = rate.bps;

        fee = FeeMath.quote(amount, free, bps, config.maxPerPayment);
    }

    /// @inheritdoc IFeeController
    function record(address token, uint256 amount) external {
        RollingWindow.Window storage window = _volume[msg.sender][token];
        window.roll(RollingWindow.DAY, RollingWindow.MONTH_BUCKETS);
        window.add(amount, RollingWindow.DAY, RollingWindow.MONTH_BUCKETS);
    }

    // ---------------------------------------------------------------- governance (timelock)

    /// @notice Sets one token's free allowance, per-payment cap and tiers. Tiers start at zero
    ///         volume, rise in volume and never rise in rate. An empty list turns the fee off.
    function setTokenFee(
        address token,
        uint256 freeAllowance,
        uint256 maxPerPayment,
        Tier[] calldata tiers
    ) external onlyOwner {
        if (tiers.length > MAX_TIERS) revert InvalidConfig();
        for (uint256 i = 0; i < tiers.length; ++i) {
            if (tiers[i].bps > MAX_FEE_BPS) revert InvalidConfig();
            if (i == 0) {
                if (tiers[i].fromVolume != 0) revert InvalidConfig();
            } else if (
                tiers[i].fromVolume <= tiers[i - 1].fromVolume || tiers[i].bps > tiers[i - 1].bps
            ) {
                revert InvalidConfig();
            }
        }
        TokenFee storage config = _fees[token];
        config.freeAllowance = freeAllowance;
        config.maxPerPayment = maxPerPayment;
        delete config.tiers;
        for (uint256 i = 0; i < tiers.length; ++i) {
            config.tiers.push(tiers[i]);
        }
        emit TokenFeeSet(token, freeAllowance, maxPerPayment, tiers);
    }

    function setRecipient(address recipient_) external onlyOwner {
        if (recipient_ == address(0)) revert InvalidConfig();
        recipient = recipient_;
        emit RecipientSet(recipient_);
    }

    /// @notice Removes one wallet's rate cap, so it pays the normal schedule again. Timelock only,
    ///         so a discount is only ever withdrawn in public, with notice.
    function clearWalletRate(address wallet) external onlyOwner {
        delete walletRates[wallet];
        emit WalletRateSet(wallet, false, 0);
    }

    function setFeeManager(address feeManager_) external onlyOwner {
        feeManager = feeManager_;
        emit FeeManagerSet(feeManager_);
    }

    // ---------------------------------------------------------------- fee manager (discounts only)

    /// @notice Caps one wallet's rate. The fee manager can only lower what the wallet pays,
    ///         never raise it: once a cap is set, a new one must be lower. Only the timelock can
    ///         remove a cap, with `clearWalletRate`.
    function setWalletRate(address wallet, bool set, uint256 bps) external {
        if (msg.sender != feeManager) revert NotFeeManager();
        if (!set || bps > MAX_FEE_BPS) revert InvalidConfig();
        WalletRate storage current = walletRates[wallet];
        if (current.set && bps >= current.bps) revert InvalidConfig();
        walletRates[wallet] = WalletRate({ set: set, bps: uint16(bps) });
        emit WalletRateSet(wallet, set, bps);
    }

    // ---------------------------------------------------------------- views

    function tokenFee(address token)
        external
        view
        returns (uint256 freeAllowance, uint256 maxPerPayment, Tier[] memory tiers)
    {
        TokenFee storage config = _fees[token];
        return (config.freeAllowance, config.maxPerPayment, config.tiers);
    }

    /// @notice A wallet's rolling 30-day agent volume for one token.
    function volumeOf(address wallet, address token) external view returns (uint256) {
        return _volume[wallet][token].peek(RollingWindow.DAY, RollingWindow.MONTH_BUCKETS);
    }
}
