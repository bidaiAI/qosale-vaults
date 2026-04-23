// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPancakeV2Router02} from "../interfaces/dex/IPancakeV2Router02.sol";
import {IPancakeV3SwapRouter} from "../interfaces/dex/IPancakeV3SwapRouter.sol";
import {IFlapPortal} from "../interfaces/platforms/IFlapPortal.sol";
import {IERC20} from "../interfaces/IERC20.sol";
import {SafeTransferLib} from "../libraries/SafeTransferLib.sol";
import {Ownable} from "../utils/Ownable.sol";
import {ReentrancyGuard} from "../utils/ReentrancyGuard.sol";

/// @notice Holds sale-funded buyback reserves and lets only the dev/platform execute atomic buybacks.
/// @dev Sale-funded reserve cannot be withdrawn; only non-sale-funded extra native can be recovered.
contract BuybackVault is Ownable, ReentrancyGuard {
    using SafeTransferLib for address;

    enum BuybackMode {
        Burn,
        Treasury
    }

    address public constant DEFAULT_BURN_RECIPIENT = 0x000000000000000000000000000000000000dEaD;
    bytes4 public constant BUYBACK_VAULT_MAGIC = bytes4(keccak256("oversub.buyback.vault.v1"));
    uint64 public constant DEFAULT_BUYBACK_WINDOW_SECONDS = 0;
    uint16 public constant DEFAULT_BUYBACK_BATCH_COUNT = 1;
    uint16 public constant MAX_BUYBACK_BATCH_COUNT = 96;

    mapping(address router => bool allowed) public allowedRouters;

    address public immutable targetToken;
    bool public routerAllowlistFrozen;
    address public platformOperator;
    address public devOperator;
    address public treasuryRecipient;
    address public authorizedDepositor;
    uint64 public immutable buybackWindowSeconds;
    uint16 public immutable buybackBatchCount;
    BuybackMode public immutable buybackMode;

    uint256 public saleFundedDeposits;
    uint256 public unsolicitedDeposits;
    uint256 public totalBuybackSpent;
    uint256 public buybackCount;
    uint256 public fundedAt;
    uint256 public lastBuybackAt;
    address public lastBuybackToken;
    address public lastBuybackRecipient;
    uint256 public lastBuybackAmountIn;
    BuybackMode public lastBuybackMode;

    event AuthorizedDepositorSet(address indexed authorizedDepositor);
    event BuybackReserveDeposited(address indexed sender, uint256 amount, uint256 saleFundedDeposits);
    event UnsolicitedNativeReceived(address indexed sender, uint256 amount, uint256 unsolicitedDeposits);
    event UnsolicitedNativeRecovered(address indexed recipient, uint256 amount, uint256 unsolicitedDeposits);
    event RouterAllowedUpdated(address indexed router, bool allowed);
    event RouterAllowlistFrozen();
    event PlatformOperatorUpdated(address indexed oldOperator, address indexed newOperator);
    event DevOperatorUpdated(address indexed oldOperator, address indexed newOperator);
    event TreasuryRecipientUpdated(address indexed oldRecipient, address indexed newRecipient);
    event BuybackExecuted(
        address indexed router,
        address indexed token,
        uint256 amountIn,
        uint256 minTokensOut,
        address indexed recipient,
        BuybackMode mode
    );

    error ZeroAddress();
    error RouterNotAllowed(address router);
    error InvalidPath();
    error InvalidAmount();
    error InvalidSchedule();
    error InvalidBuybackMode(BuybackMode expected, BuybackMode actual);
    error ExpiredDeadline(uint256 deadline);
    error UnauthorizedDepositor(address caller);
    error AuthorizedDepositorAlreadySet(address authorizedDepositor);
    error UnauthorizedBuybackOperator(address caller);
    error BuybackAmountExceedsUnlocked(uint256 requested, uint256 available);
    error RouterAllowlistIsFrozen();
    error BuybackOutputBelowMinimum(uint256 actualAmountOut, uint256 minTokensOut);
    error UnsolicitedRecoveryExceedsExtra(uint256 requested, uint256 available);

    constructor(
        address owner_,
        address platformOperator_,
        address devOperator_,
        address treasuryRecipient_,
        address targetToken_,
        address authorizedDepositor_,
        uint64 buybackWindowSeconds_,
        uint16 buybackBatchCount_,
        BuybackMode buybackMode_
    ) Ownable(owner_) {
        if (
            platformOperator_ == address(0) || devOperator_ == address(0) || treasuryRecipient_ == address(0)
                || targetToken_ == address(0)
        ) {
            revert ZeroAddress();
        }

        uint64 resolvedWindow = buybackWindowSeconds_ == 0
            ? DEFAULT_BUYBACK_WINDOW_SECONDS
            : buybackWindowSeconds_;
        uint16 resolvedBatchCount = buybackBatchCount_ == 0
            ? DEFAULT_BUYBACK_BATCH_COUNT
            : buybackBatchCount_;
        if (
            resolvedBatchCount == 0 || resolvedBatchCount > MAX_BUYBACK_BATCH_COUNT
                || (resolvedBatchCount > 1 && resolvedWindow == 0)
        ) {
            revert InvalidSchedule();
        }

        platformOperator = platformOperator_;
        devOperator = devOperator_;
        treasuryRecipient = treasuryRecipient_;
        targetToken = targetToken_;
        authorizedDepositor = authorizedDepositor_;
        buybackWindowSeconds = resolvedWindow;
        buybackBatchCount = resolvedBatchCount;
        buybackMode = buybackMode_;

        if (authorizedDepositor_ != address(0)) {
            emit AuthorizedDepositorSet(authorizedDepositor_);
        }
    }

    receive() external payable {
        _recordUnsolicitedNative(msg.value);
    }

    /// @notice Accepts only sale-vault funded buyback reserves.
    function depositBuybackReserve() external payable {
        if (msg.sender != authorizedDepositor) revert UnauthorizedDepositor(msg.sender);
        if (msg.value == 0) revert InvalidAmount();
        if (fundedAt == 0) fundedAt = block.timestamp;

        saleFundedDeposits += msg.value;
        emit BuybackReserveDeposited(msg.sender, msg.value, saleFundedDeposits);
    }

    /// @notice One-time wiring used by the factory after the sale vault address is known.
    function setAuthorizedDepositorOnce(address newAuthorizedDepositor) external onlyOwner {
        if (newAuthorizedDepositor == address(0)) revert ZeroAddress();
        if (authorizedDepositor != address(0)) revert AuthorizedDepositorAlreadySet(authorizedDepositor);

        authorizedDepositor = newAuthorizedDepositor;
        emit AuthorizedDepositorSet(newAuthorizedDepositor);
    }

    function nativeBalance() external view returns (uint256) {
        return address(this).balance;
    }

    /// @notice Backward-compatible name for sale-funded deposits only, not unsolicited/forced native.
    function totalDeposited() external view returns (uint256) {
        return saleFundedDeposits;
    }

    function unspentSaleFundedReserve() public view returns (uint256) {
        if (totalBuybackSpent >= saleFundedDeposits) return 0;
        return saleFundedDeposits - totalBuybackSpent;
    }

    /// @notice Extra native beyond sale-funded unspent reserve; includes voluntary donations and forced ETH.
    function extraNativeBalance() public view returns (uint256) {
        uint256 unspentReserve = unspentSaleFundedReserve();
        uint256 balance = address(this).balance;
        if (balance <= unspentReserve) return 0;
        return balance - unspentReserve;
    }

    /// @notice Recovers only non-sale-funded native balance such as direct transfers or forced ETH.
    /// @dev This cannot withdraw sale-funded buyback reserve because amount is capped by extraNativeBalance().
    function recoverUnsolicitedNative(address recipient, uint256 amount) external onlyOwner nonReentrant {
        if (recipient == address(0)) revert ZeroAddress();
        if (amount == 0) revert InvalidAmount();

        uint256 recoverableAmount = extraNativeBalance();
        if (amount > recoverableAmount) revert UnsolicitedRecoveryExceedsExtra(amount, recoverableAmount);

        uint256 trackedUnsolicited = unsolicitedDeposits;
        unsolicitedDeposits = amount >= trackedUnsolicited ? 0 : trackedUnsolicited - amount;
        emit UnsolicitedNativeRecovered(recipient, amount, unsolicitedDeposits);

        recipient.safeTransferETH(amount);
    }

    function unlockedBatchCountAt(uint256 timestamp) public view returns (uint256) {
        if (fundedAt == 0 || timestamp < fundedAt) return 0;
        if (buybackBatchCount == 1) return 1;

        uint256 elapsed = timestamp - fundedAt;
        if (elapsed >= buybackWindowSeconds) return buybackBatchCount;

        uint256 unlocked = 1 + (elapsed * buybackBatchCount) / buybackWindowSeconds;
        if (unlocked > buybackBatchCount) return buybackBatchCount;
        return unlocked;
    }

    function unlockedBuybackAmountAt(uint256 timestamp) public view returns (uint256) {
        uint256 unlockedBatches = unlockedBatchCountAt(timestamp);
        if (unlockedBatches == 0) return 0;
        return (saleFundedDeposits * unlockedBatches) / uint256(buybackBatchCount);
    }

    function executableBuybackAmount() public view returns (uint256) {
        uint256 unlockedAmount = unlockedBuybackAmountAt(block.timestamp);
        if (unlockedAmount <= totalBuybackSpent) return 0;

        uint256 executableAmount = unlockedAmount - totalBuybackSpent;
        uint256 balance = address(this).balance;
        if (executableAmount > balance) return balance;
        return executableAmount;
    }

    function setRouterAllowed(address router, bool allowed) external onlyOwner {
        if (routerAllowlistFrozen) revert RouterAllowlistIsFrozen();
        if (router == address(0)) revert ZeroAddress();
        allowedRouters[router] = allowed;
        emit RouterAllowedUpdated(router, allowed);
    }

    function freezeRouterAllowlist() external onlyOwner {
        routerAllowlistFrozen = true;
        emit RouterAllowlistFrozen();
    }

    function setPlatformOperator(address newPlatformOperator) external onlyOwner {
        if (newPlatformOperator == address(0)) revert ZeroAddress();
        address oldOperator = platformOperator;
        platformOperator = newPlatformOperator;
        emit PlatformOperatorUpdated(oldOperator, newPlatformOperator);
    }

    function setDevOperator(address newDevOperator) external onlyOwner {
        if (newDevOperator == address(0)) revert ZeroAddress();
        address oldOperator = devOperator;
        devOperator = newDevOperator;
        emit DevOperatorUpdated(oldOperator, newDevOperator);
    }

    function setTreasuryRecipient(address newTreasuryRecipient) external onlyOwner {
        if (newTreasuryRecipient == address(0)) revert ZeroAddress();
        address oldRecipient = treasuryRecipient;
        treasuryRecipient = newTreasuryRecipient;
        emit TreasuryRecipientUpdated(oldRecipient, newTreasuryRecipient);
    }

    /// @notice Executes one atomic Pancake V2-style buyback. Any router failure reverts and keeps BNB in this vault.
    function executeBuyback(
        address router,
        uint256 amountIn,
        uint256 minTokensOut,
        address[] calldata path,
        uint256 deadline,
        BuybackMode mode
    ) external onlyBuybackOperator nonReentrant {
        _validateMode(mode);
        _validateRouterAmountAndDeadline(router, amountIn, deadline);
        if (path.length < 2) revert InvalidPath();

        address routerWeth = IPancakeV2Router02(router).WETH();
        if (path[0] != routerWeth || path[path.length - 1] != targetToken) revert InvalidPath();

        address recipient = _buybackRecipient();
        uint256 recipientBalanceBefore = IERC20(targetToken).balanceOf(recipient);
        IPancakeV2Router02(router).swapExactETHForTokensSupportingFeeOnTransferTokens{value: amountIn}(
            minTokensOut,
            path,
            recipient,
            deadline
        );
        _requireTokenOutput(recipient, recipientBalanceBefore, minTokensOut);

        _recordBuyback(router, targetToken, amountIn, minTokensOut, recipient, mode);
    }

    /// @notice Executes one atomic Pancake V3 exactInputSingle buyback for Flap standard graduated pools.
    function executeBuybackV3(
        address router,
        uint256 amountIn,
        uint256 minTokensOut,
        uint24 fee,
        uint256 deadline,
        uint160 sqrtPriceLimitX96,
        BuybackMode mode
    ) external onlyBuybackOperator nonReentrant returns (uint256 amountOut) {
        _validateMode(mode);
        _validateRouterAmountAndDeadline(router, amountIn, deadline);

        address recipient = _buybackRecipient();
        IPancakeV3SwapRouter.ExactInputSingleParams memory inputParams = IPancakeV3SwapRouter
            .ExactInputSingleParams({
                tokenIn: IPancakeV3SwapRouter(router).WETH9(),
                tokenOut: targetToken,
                fee: fee,
                recipient: recipient,
                deadline: deadline,
                amountIn: amountIn,
                amountOutMinimum: minTokensOut,
                sqrtPriceLimitX96: sqrtPriceLimitX96
            });
        uint256 recipientBalanceBefore = IERC20(targetToken).balanceOf(recipient);
        amountOut = IPancakeV3SwapRouter(router).exactInputSingle{value: amountIn}(inputParams);
        _requireTokenOutput(recipient, recipientBalanceBefore, minTokensOut);

        _recordBuyback(router, targetToken, amountIn, minTokensOut, recipient, mode);
    }

    /// @notice Executes one atomic Flap bonding-curve buyback before DEX graduation.
    function executeFlapCurveBuyback(
        address portal,
        uint256 amountIn,
        uint256 minTokensOut,
        bytes calldata permitData,
        uint256 deadline,
        BuybackMode mode
    ) external onlyBuybackOperator nonReentrant returns (uint256 amountOut) {
        _validateMode(mode);
        _validateRouterAmountAndDeadline(portal, amountIn, deadline);

        address recipient = _buybackRecipient();
        uint256 recipientBalanceBefore = IERC20(targetToken).balanceOf(recipient);
        uint256 vaultBalanceBefore = IERC20(targetToken).balanceOf(address(this));
        amountOut = IFlapPortal(portal).swapExactInput{value: amountIn}(
            IFlapPortal.ExactInputParams({
                inputToken: address(0),
                outputToken: targetToken,
                inputAmount: amountIn,
                minOutputAmount: minTokensOut,
                permitData: permitData
            })
        );
        uint256 vaultBalanceAfter = IERC20(targetToken).balanceOf(address(this));
        if (vaultBalanceAfter < vaultBalanceBefore) revert BuybackOutputBelowMinimum(0, minTokensOut);
        uint256 actualAmountOut = vaultBalanceAfter - vaultBalanceBefore;
        if (actualAmountOut < minTokensOut) revert BuybackOutputBelowMinimum(actualAmountOut, minTokensOut);

        targetToken.safeTransferToken(recipient, actualAmountOut);
        _requireTokenOutput(recipient, recipientBalanceBefore, minTokensOut);
        _recordBuyback(portal, targetToken, amountIn, minTokensOut, recipient, mode);
    }

    modifier onlyBuybackOperator() {
        if (msg.sender != owner() && msg.sender != platformOperator && msg.sender != devOperator) {
            revert UnauthorizedBuybackOperator(msg.sender);
        }
        _;
    }

    function _buybackRecipient() private view returns (address) {
        return buybackMode == BuybackMode.Burn ? DEFAULT_BURN_RECIPIENT : treasuryRecipient;
    }

    function _validateMode(BuybackMode mode) private view {
        if (mode != buybackMode) revert InvalidBuybackMode(buybackMode, mode);
    }

    function _validateRouterAmountAndDeadline(address router, uint256 amountIn, uint256 deadline) private view {
        if (!allowedRouters[router]) revert RouterNotAllowed(router);
        if (amountIn == 0 || amountIn > address(this).balance) revert InvalidAmount();
        if (block.timestamp > deadline) revert ExpiredDeadline(deadline);

        uint256 executableAmount = executableBuybackAmount();
        if (amountIn > executableAmount) {
            revert BuybackAmountExceedsUnlocked(amountIn, executableAmount);
        }
    }

    function _recordBuyback(
        address router,
        address token,
        uint256 amountIn,
        uint256 minTokensOut,
        address recipient,
        BuybackMode mode
    ) private {
        totalBuybackSpent += amountIn;
        buybackCount += 1;
        lastBuybackAt = block.timestamp;
        lastBuybackToken = token;
        lastBuybackRecipient = recipient;
        lastBuybackAmountIn = amountIn;
        lastBuybackMode = mode;

        emit BuybackExecuted(router, token, amountIn, minTokensOut, recipient, mode);
    }

    function _requireTokenOutput(address recipient, uint256 balanceBefore, uint256 minTokensOut) private view {
        uint256 balanceAfter = IERC20(targetToken).balanceOf(recipient);
        if (balanceAfter < balanceBefore) revert BuybackOutputBelowMinimum(0, minTokensOut);

        uint256 actualAmountOut = balanceAfter - balanceBefore;
        if (actualAmountOut < minTokensOut) {
            revert BuybackOutputBelowMinimum(actualAmountOut, minTokensOut);
        }
    }

    function _recordUnsolicitedNative(uint256 amount) private {
        if (amount == 0) revert InvalidAmount();
        unsolicitedDeposits += amount;
        emit UnsolicitedNativeReceived(msg.sender, amount, unsolicitedDeposits);
    }
}
