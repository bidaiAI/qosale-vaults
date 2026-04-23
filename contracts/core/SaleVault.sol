// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IAtomicLaunchExecutor} from "../interfaces/IAtomicLaunchExecutor.sol";
import {IERC20} from "../interfaces/IERC20.sol";
import {SafeTransferLib} from "../libraries/SafeTransferLib.sol";
import {Ownable} from "../utils/Ownable.sol";
import {ReentrancyGuard} from "../utils/ReentrancyGuard.sol";

interface IBuybackVaultMagic {
    function BUYBACK_VAULT_MAGIC() external view returns (bytes4);
}

/// @notice Holds oversubscription funds, atomically executes a launch, and opens pro-rata token claims.
contract SaleVault is Ownable, ReentrancyGuard {
    using SafeTransferLib for address;

    uint16 public constant BPS_DENOMINATOR = 10_000;
    uint16 public constant MIN_LAUNCH_BPS = 2_500;
    uint16 public constant MAX_LAUNCH_BPS = 7_000;
    uint16 public constant MIN_BUYBACK_SHARE_BPS = 4_000;
    uint16 public constant FIXED_VOLUNTARY_REFUND_PENALTY_BPS = 1_000;
    uint16 public constant MAX_VOLUNTARY_REFUND_PENALTY_BPS = FIXED_VOLUNTARY_REFUND_PENALTY_BPS;
    uint256 public constant FIXED_CONTRIBUTION_STEP = 0.1 ether;
    uint256 public constant MIN_OPEN_CONTRIBUTION = 0.001 ether;
    uint256 public constant MAX_WHITELIST_BATCH = 400;
    uint256 public constant STOP_FUNDING_FINALIZE_COOLDOWN_SECONDS = 60;
    uint64 public constant FINALIZE_WINDOW_SECONDS = 48 hours;
    uint64 public constant MAX_VESTING_CLIFF_SECONDS = 365 days;
    uint64 public constant MAX_VESTING_DURATION_SECONDS = 4 * 365 days;
    uint64 public constant MAX_VESTING_TOTAL_SECONDS = 4 * 365 days;
    bytes4 internal constant EXPECTED_BUYBACK_VAULT_MAGIC = bytes4(keccak256("oversub.buyback.vault.v1"));
    uint256 internal constant WAD = 1e18;

    enum ContributionMode {
        Open,
        FixedAmount,
        WhitelistFixedAmount,
        MinMax,
        WhitelistMinMax
    }

    struct SaleParams {
        address owner;
        address treasury;
        address feeRecipient;
        address executor;
        address expectedToken;
        uint64 fundingStart;
        uint64 fundingEnd;
        uint64 finalizeDeadline;
        uint256 softCap;
        uint256 hardCap;
        uint16 launchBps;
        uint16 platformFeeBps;
        ContributionMode contributionMode;
        uint256 fixedContributionAmount;
        uint256 minContribution;
        uint256 maxContribution;
        uint16 voluntaryRefundPenaltyBps;
        address buybackRecipient;
        address postOpsRecipient;
        uint256 postOpsReserveAmount;
        uint16 buybackShareBps;
        uint16 initialUnlockBps;
        uint64 vestingCliffSeconds;
        uint64 vestingDurationSeconds;
    }

    address public immutable treasury;
    address public immutable feeRecipient;
    address public immutable executor;
    address public immutable expectedToken;
    address public immutable buybackRecipient;
    address public immutable postOpsRecipient;

    uint64 public immutable fundingStart;
    uint64 public immutable fundingEnd;
    uint256 public immutable softCap;
    uint256 public immutable hardCap;
    uint16 public immutable launchBps;
    uint16 public immutable platformFeeBps;
    ContributionMode public immutable contributionMode;
    uint256 public immutable fixedContributionAmount;
    uint256 public immutable minContribution;
    uint256 public immutable maxContribution;
    uint16 public immutable voluntaryRefundPenaltyBps;
    uint256 public immutable postOpsReserveAmount;
    uint16 public immutable buybackShareBps;
    uint16 public immutable initialUnlockBps;
    uint64 public immutable vestingCliffSeconds;
    uint64 public immutable vestingDurationSeconds;

    uint256 public totalContributed;
    uint256 public totalRefunded;
    uint256 public totalVoluntaryRefundPenalty;
    uint256 public totalClaimedTokens;
    uint256 public totalClaimedContribution;
    uint256 public totalAssignedContribution;
    uint256 public totalAssignedTokens;
    uint256 public platformFeeAccrued;
    uint256 public buybackReserveAccrued;
    uint256 public postOpsReserveAccrued;
    uint256 public creatorProceedsAccrued;
    uint256 public totalPendingNative;

    bool public canceled;
    bool public finalized;
    bool public fundingStopped;
    uint256 public finalizedAt;
    uint256 public fundingStoppedAt;
    uint256 public hardCapReachedAt;
    address public acquiredToken;
    uint256 public acquiredTokens;

    mapping(address contributor => uint256 amount) public contributionOf;
    mapping(address contributor => bool claimed) public hasClaimed;
    mapping(address contributor => bool initialized) public allocationInitialized;
    mapping(address contributor => uint256 amount) public allocationOf;
    mapping(address contributor => uint256 amount) public claimedTokensOf;
    mapping(address contributor => bool allowed) public whitelist;
    mapping(address recipient => uint256 amount) public pendingNative;

    event Contributed(address indexed contributor, uint256 amount, uint256 totalForContributor);
    event WhitelistUpdated(address indexed contributor, bool allowed);
    event Canceled(address indexed caller);
    event FundingStopped(address indexed caller, uint256 stoppedAt, uint256 totalContributed);
    event HardCapReached(uint256 reachedAt, uint256 totalContributed);
    event Refunded(address indexed contributor, uint256 amount);
    event VoluntaryRefunded(
        address indexed contributor,
        uint256 grossAmount,
        uint256 refundAmount,
        uint256 penaltyAmount
    );
    event Finalized(
        address indexed token,
        uint256 tokensAcquired,
        uint256 launchBudget,
        uint256 platformFee,
        uint256 buybackReserve,
        uint256 postOpsReserve,
        uint256 creatorProceeds
    );
    event Claimed(address indexed contributor, uint256 amount);
    event NativePayoutAccrued(address indexed recipient, uint256 amount);
    event NativePayoutWithdrawn(address indexed recipient, uint256 amount);
    event BuybackReserveFunded(address indexed buybackVault, uint256 amount);

    error ZeroAddress();
    error InvalidTimeWindow();
    error InvalidCaps();
    error InvalidLaunchBps(uint16 launchBps);
    error InvalidPlatformFeeBps(uint16 platformFeeBps);
    error InvalidFixedContributionAmount(uint256 amount);
    error InvalidContributionAmount(uint256 expectedAmount, uint256 actualAmount);
    error InvalidContributionLimits();
    error ContributionBelowMinimum(uint256 minimum, uint256 actualAmount);
    error ContributionAboveMaximum(uint256 maximum, uint256 attemptedTotal);
    error InvalidVoluntaryRefundPenaltyBps(uint16 penaltyBps);
    error InvalidBuybackConfig();
    error InvalidBuybackRecipient(address recipient);
    error BuybackReserveDepositFailed(address recipient, uint256 amount);
    error InvalidVestingConfig();
    error SaleNotOpen();
    error SaleCanceled();
    error SaleFinalized();
    error FundingAlreadyStopped();
    error ZeroContribution();
    error HardCapExceeded(uint256 attemptedTotal, uint256 hardCap);
    error AlreadyContributed(address contributor);
    error NotWhitelisted(address contributor);
    error InvalidWhitelistInput();
    error WhitelistBatchTooLarge(uint256 length, uint256 maximum);
    error FinalizeTooEarly(uint256 nowTimestamp, uint256 fundingEnd);
    error FinalizeDeadlinePassed(uint256 nowTimestamp, uint256 finalizeDeadline);
    error SoftCapNotMet(uint256 totalContributed, uint256 softCap);
    error CancelNotAllowed();
    error VoluntaryRefundNotAllowed();
    error NotCanceled();
    error NotFinalized();
    error AlreadyClaimed(address contributor);
    error NoContribution(address contributor);
    error NoTokensAcquired();
    error ExecutorTokenMismatch(address expectedToken, address actualToken);
    error ExecutorAcquiredTokensMismatch(uint256 reported, uint256 actual);
    error InsufficientTokensAcquired(uint256 minimum, uint256 actual);
    error TokenBalanceShortfall(uint256 required, uint256 available);
    error NativeBalanceShortfall(uint256 required, uint256 available);
    error NoPendingNative(address recipient);
    error NoClaimableTokens(address contributor);
    error DirectNativeTransferDisabled(address sender);
    error FinalizeCooldownActive(uint256 nowTimestamp, uint256 earliestFinalizeTimestamp);

    constructor(SaleParams memory params) Ownable(params.owner) {
        bool buybackConfigEnabled = _buybackConfigEnabled(params);
        if (
            params.treasury == address(0) || params.executor == address(0) || params.expectedToken == address(0)
                || ((params.platformFeeBps != 0 || params.voluntaryRefundPenaltyBps != 0) && params.feeRecipient == address(0))
                || (buybackConfigEnabled && params.buybackRecipient == address(0))
                || (params.postOpsReserveAmount != 0 && params.postOpsRecipient == address(0))
        ) {
            revert ZeroAddress();
        }
        if (params.fundingStart >= params.fundingEnd) {
            revert InvalidTimeWindow();
        }
        uint256 requiredFinalizeDeadline = uint256(params.fundingEnd) + uint256(FINALIZE_WINDOW_SECONDS);
        if (requiredFinalizeDeadline > type(uint64).max || params.finalizeDeadline != requiredFinalizeDeadline) {
            revert InvalidTimeWindow();
        }
        if (params.softCap == 0 || (params.hardCap != 0 && params.hardCap < params.softCap)) {
            revert InvalidCaps();
        }
        if (params.launchBps < MIN_LAUNCH_BPS || params.launchBps > MAX_LAUNCH_BPS) {
            revert InvalidLaunchBps(params.launchBps);
        }
        if (params.platformFeeBps > BPS_DENOMINATOR - params.launchBps) {
            revert InvalidPlatformFeeBps(params.platformFeeBps);
        }
        if (params.voluntaryRefundPenaltyBps != FIXED_VOLUNTARY_REFUND_PENALTY_BPS) {
            revert InvalidVoluntaryRefundPenaltyBps(params.voluntaryRefundPenaltyBps);
        }
        _validateContributionRules(params);
        _validateBuybackConfig(params);
        if (buybackConfigEnabled) {
            _validateBuybackRecipientMagic(params.buybackRecipient);
        }
        _validateVestingConfig(params);

        treasury = params.treasury;
        feeRecipient = params.feeRecipient;
        executor = params.executor;
        expectedToken = params.expectedToken;
        buybackRecipient = params.buybackRecipient;
        postOpsRecipient = params.postOpsRecipient;
        fundingStart = params.fundingStart;
        fundingEnd = params.fundingEnd;
        softCap = params.softCap;
        hardCap = params.hardCap;
        launchBps = params.launchBps;
        platformFeeBps = params.platformFeeBps;
        contributionMode = params.contributionMode;
        fixedContributionAmount = params.fixedContributionAmount;
        minContribution = params.minContribution;
        maxContribution = params.maxContribution;
        voluntaryRefundPenaltyBps = params.voluntaryRefundPenaltyBps;
        postOpsReserveAmount = params.postOpsReserveAmount;
        buybackShareBps = params.buybackShareBps;
        initialUnlockBps = params.initialUnlockBps;
        vestingCliffSeconds = params.vestingCliffSeconds;
        vestingDurationSeconds = params.vestingDurationSeconds;
    }

    /// @notice Accepts only executor refunds during finalize; users must call contribute().
    receive() external payable virtual {
        if (msg.sender != executor) revert DirectNativeTransferDisabled(msg.sender);
    }

    function contribute() external payable nonReentrant {
        _contribute(msg.sender);
    }

    function contributeFor(address beneficiary) external payable nonReentrant {
        if (beneficiary == address(0)) revert ZeroAddress();
        _contribute(beneficiary);
    }

    function setWhitelist(address contributor, bool allowed) external onlyOwner {
        if (contributor == address(0)) revert ZeroAddress();
        whitelist[contributor] = allowed;
        emit WhitelistUpdated(contributor, allowed);
    }

    function setWhitelistBatch(address[] calldata contributors, bool[] calldata allowed) external onlyOwner {
        if (contributors.length != allowed.length) revert InvalidWhitelistInput();
        if (contributors.length > MAX_WHITELIST_BATCH) {
            revert WhitelistBatchTooLarge(contributors.length, MAX_WHITELIST_BATCH);
        }
        for (uint256 i = 0; i < contributors.length; i += 1) {
            address contributor = contributors[i];
            if (contributor == address(0)) revert ZeroAddress();
            whitelist[contributor] = allowed[i];
            emit WhitelistUpdated(contributor, allowed[i]);
        }
    }

    /// @notice Cancels the sale. Owner can abort; anyone can cancel after deadline or missed soft cap.
    function cancel() external nonReentrant {
        if (finalized) revert SaleFinalized();
        if (canceled) revert SaleCanceled();

        bool missedSoftCap = block.timestamp > fundingEnd && totalContributed < softCap;
        bool stoppedBelowSoftCap = fundingStopped && totalContributed < softCap;
        bool missedFinalizeDeadline = block.timestamp > _effectiveFinalizeDeadline();
        bool ownerAbort = msg.sender == owner();
        if (!ownerAbort && !missedSoftCap && !stoppedBelowSoftCap && !missedFinalizeDeadline) {
            revert CancelNotAllowed();
        }

        canceled = true;
        emit Canceled(msg.sender);
    }

    /// @notice Manually stops the oversubscription before fundingEnd.
    /// @dev After this call contributions are closed; finalize is delayed by STOP_FUNDING_FINALIZE_COOLDOWN_SECONDS.
    function stopFunding() external onlyOwner nonReentrant {
        if (finalized) revert SaleFinalized();
        if (canceled) revert SaleCanceled();
        if (fundingStopped) revert FundingAlreadyStopped();
        if (hardCapReachedAt != 0) revert SaleNotOpen();
        if (block.timestamp < fundingStart || block.timestamp > fundingEnd) revert SaleNotOpen();

        fundingStopped = true;
        fundingStoppedAt = block.timestamp;
        emit FundingStopped(msg.sender, block.timestamp, totalContributed);
    }

    function refund() external nonReentrant returns (uint256 amount) {
        return _refund(msg.sender);
    }

    function refundFor(address contributor) external nonReentrant returns (uint256 amount) {
        if (contributor == address(0)) revert ZeroAddress();
        return _refund(contributor);
    }

    /// @notice Lets a contributor exit an active funding round with a configured platform penalty.
    /// @dev Failed sales still use cancel()+refund() for a full user refund.
    function voluntaryRefund() external nonReentrant returns (uint256 refundAmount) {
        return _voluntaryRefund(msg.sender);
    }

    function voluntaryRefundFor(address contributor) external nonReentrant returns (uint256 refundAmount) {
        if (contributor == address(0)) revert ZeroAddress();
        if (contributor != msg.sender) revert VoluntaryRefundNotAllowed();
        return _voluntaryRefund(contributor);
    }

    /// @notice Atomically spends the launch budget via the configured executor and opens claims.
    /// @dev Executor failures are intentionally not caught so the whole transaction reverts.
    function finalize(uint256 minTotalTokens, bytes calldata data) external virtual onlyOwner nonReentrant {
        _requireFinalizable();

        uint256 launchBudgetAmount = _launchBudgetFor(totalContributed);
        uint256 tokenBalanceBefore;
        tokenBalanceBefore = IERC20(expectedToken).balanceOf(address(this));

        IAtomicLaunchExecutor.LaunchContext memory context = IAtomicLaunchExecutor.LaunchContext({
            recipient: address(this),
            expectedToken: expectedToken,
            minTotalTokens: minTotalTokens
        });

        (address token, uint256 tokensAcquired) =
            IAtomicLaunchExecutor(executor).execute{value: launchBudgetAmount}(context, data);

        if (token == address(0)) revert ZeroAddress();
        if (expectedToken != address(0) && token != expectedToken) {
            revert ExecutorTokenMismatch(expectedToken, token);
        }
        uint256 availableTokens = IERC20(token).balanceOf(address(this));
        if (availableTokens < tokenBalanceBefore) {
            revert TokenBalanceShortfall(tokenBalanceBefore, availableTokens);
        }
        uint256 actualTokensAcquired = availableTokens - tokenBalanceBefore;
        if (actualTokensAcquired == 0) revert NoTokensAcquired();
        if (tokensAcquired != actualTokensAcquired) {
            revert ExecutorAcquiredTokensMismatch(tokensAcquired, actualTokensAcquired);
        }
        if (actualTokensAcquired < minTotalTokens) {
            revert InsufficientTokensAcquired(minTotalTokens, actualTokensAcquired);
        }

        finalized = true;
        finalizedAt = block.timestamp;
        acquiredToken = token;
        acquiredTokens = actualTokensAcquired;

        _accrueFinalizePayouts(launchBudgetAmount, token, actualTokensAcquired);
    }

    function claim() external nonReentrant returns (uint256 amount) {
        return _claim(msg.sender);
    }

    function claimFor(address contributor) external nonReentrant returns (uint256 amount) {
        if (contributor == address(0)) revert ZeroAddress();
        return _claim(contributor);
    }

    function launchBudget() public view virtual returns (uint256) {
        return _launchBudgetFor(totalContributed);
    }

    /// @notice Returns the current 48h finalize deadline derived from the real sale-close trigger.
    /// @dev The deadline starts at manual stop, hard-cap fill, or scheduled funding end.
    function finalizeDeadline() public view returns (uint64) {
        return uint64(_effectiveFinalizeDeadline());
    }

    function previewAllocationOf(address contributor) public view returns (uint256 allocation) {
        if (!finalized) return 0;
        if (allocationInitialized[contributor]) return allocationOf[contributor];

        uint256 contributed = contributionOf[contributor];
        if (contributed == 0) return 0;

        uint256 remainingContribution = totalContributed - totalAssignedContribution;
        uint256 remainingTokens = acquiredTokens - totalAssignedTokens;
        allocation = contributed == remainingContribution
            ? remainingTokens
            : (acquiredTokens * contributed) / totalContributed;
    }

    function vestedBpsAt(uint256 timestamp) public view returns (uint256) {
        if (!finalized) return 0;
        if (initialUnlockBps == BPS_DENOMINATOR) return BPS_DENOMINATOR;

        uint256 linearStart = finalizedAt + uint256(vestingCliffSeconds);
        if (timestamp < linearStart) return initialUnlockBps;
        if (vestingDurationSeconds == 0) return BPS_DENOMINATOR;

        uint256 elapsed = timestamp - linearStart;
        if (elapsed >= vestingDurationSeconds) return BPS_DENOMINATOR;

        uint256 lockedBps = BPS_DENOMINATOR - uint256(initialUnlockBps);
        return uint256(initialUnlockBps) + (lockedBps * elapsed) / uint256(vestingDurationSeconds);
    }

    function claimableTokens(address contributor) external view returns (uint256 amount) {
        uint256 allocation = previewAllocationOf(contributor);
        if (allocation == 0) return 0;
        uint256 vestedAmount = (allocation * vestedBpsAt(block.timestamp)) / BPS_DENOMINATOR;
        uint256 alreadyClaimed = claimedTokensOf[contributor];
        if (vestedAmount <= alreadyClaimed) return 0;
        return vestedAmount - alreadyClaimed;
    }

    /// @notice Returns the fixed post-launch buyback share configured at sale creation.
    /// @dev The `raiseAmount` argument is kept for panel/API compatibility; this value is no longer curve-based.
    function buybackBpsAt(uint256) public view returns (uint16) {
        if (buybackRecipient == address(0)) return 0;
        return buybackShareBps;
    }

    /// @notice Pull-based native payout for fee recipient and treasury.
    /// @dev Anyone may trigger withdrawal, but funds are always sent to `recipient`.
    function withdrawNativePayout(address payable recipient) external nonReentrant returns (uint256 amount) {
        if (recipient == address(0)) revert ZeroAddress();

        amount = pendingNative[recipient];
        if (amount == 0) revert NoPendingNative(recipient);

        pendingNative[recipient] = 0;
        totalPendingNative -= amount;
        emit NativePayoutWithdrawn(recipient, amount);
        address(recipient).safeTransferETH(amount);
    }

    function _contribute(address beneficiary) internal {
        if (canceled) revert SaleCanceled();
        if (finalized) revert SaleFinalized();
        if (fundingStopped) revert SaleNotOpen();
        if (hardCapReachedAt != 0) revert SaleNotOpen();
        if (msg.value == 0) revert ZeroContribution();
        if (block.timestamp < fundingStart || block.timestamp > fundingEnd) revert SaleNotOpen();

        ContributionMode mode = contributionMode;
        if (mode == ContributionMode.WhitelistFixedAmount || mode == ContributionMode.WhitelistMinMax) {
            if (!whitelist[beneficiary]) revert NotWhitelisted(beneficiary);
        }
        if (mode == ContributionMode.Open) {
            if (msg.value < MIN_OPEN_CONTRIBUTION) revert ContributionBelowMinimum(MIN_OPEN_CONTRIBUTION, msg.value);
        } else if (mode == ContributionMode.FixedAmount || mode == ContributionMode.WhitelistFixedAmount) {
            if (msg.value != fixedContributionAmount) revert InvalidContributionAmount(fixedContributionAmount, msg.value);
            if (contributionOf[beneficiary] != 0) revert AlreadyContributed(beneficiary);
        } else if (mode == ContributionMode.MinMax || mode == ContributionMode.WhitelistMinMax) {
            if (msg.value < minContribution) revert ContributionBelowMinimum(minContribution, msg.value);
            uint256 attemptedContribution = contributionOf[beneficiary] + msg.value;
            if (attemptedContribution > maxContribution) {
                revert ContributionAboveMaximum(maxContribution, attemptedContribution);
            }
        }

        uint256 newTotal = totalContributed + msg.value;
        if (hardCap != 0 && newTotal > hardCap) revert HardCapExceeded(newTotal, hardCap);

        totalContributed = newTotal;
        uint256 newContribution = contributionOf[beneficiary] + msg.value;
        contributionOf[beneficiary] = newContribution;

        if (hardCap != 0 && newTotal == hardCap) {
            hardCapReachedAt = block.timestamp;
            emit HardCapReached(block.timestamp, newTotal);
        }

        emit Contributed(beneficiary, msg.value, newContribution);
    }

    function _refund(address contributor) internal returns (uint256 amount) {
        if (!canceled) revert NotCanceled();

        amount = contributionOf[contributor];
        if (amount == 0) revert NoContribution(contributor);

        contributionOf[contributor] = 0;
        totalRefunded += amount;

        emit Refunded(contributor, amount);
        contributor.safeTransferETH(amount);
    }

    function _voluntaryRefund(address contributor) internal returns (uint256 refundAmount) {
        if (canceled || finalized || fundingStopped || hardCapReachedAt != 0) revert VoluntaryRefundNotAllowed();
        if (block.timestamp < fundingStart || block.timestamp > fundingEnd) revert VoluntaryRefundNotAllowed();

        uint256 grossAmount = contributionOf[contributor];
        if (grossAmount == 0) revert NoContribution(contributor);

        contributionOf[contributor] = 0;
        totalContributed -= grossAmount;

        uint256 penaltyAmount = (grossAmount * voluntaryRefundPenaltyBps) / BPS_DENOMINATOR;
        refundAmount = grossAmount - penaltyAmount;
        totalRefunded += refundAmount;
        if (penaltyAmount != 0) {
            totalVoluntaryRefundPenalty += penaltyAmount;
            _accrueNativePayout(feeRecipient, penaltyAmount);
        }

        emit VoluntaryRefunded(contributor, grossAmount, refundAmount, penaltyAmount);
        contributor.safeTransferETH(refundAmount);
    }

    function _claim(address contributor) internal returns (uint256 amount) {
        if (!finalized) revert NotFinalized();
        if (hasClaimed[contributor]) revert AlreadyClaimed(contributor);

        uint256 contributed = contributionOf[contributor];
        if (contributed == 0) revert NoContribution(contributor);

        uint256 allocation = _ensureAllocation(contributor, contributed);
        uint256 vestedAmount = (allocation * vestedBpsAt(block.timestamp)) / BPS_DENOMINATOR;
        uint256 alreadyClaimed = claimedTokensOf[contributor];
        if (vestedAmount <= alreadyClaimed) revert NoClaimableTokens(contributor);

        amount = vestedAmount - alreadyClaimed;
        claimedTokensOf[contributor] = vestedAmount;
        totalClaimedTokens += amount;

        if (vestedAmount == allocation) {
            hasClaimed[contributor] = true;
            totalClaimedContribution += contributed;
        }

        emit Claimed(contributor, amount);
        acquiredToken.safeTransferToken(contributor, amount);
    }

    function _ensureAllocation(address contributor, uint256 contributed) internal returns (uint256 allocation) {
        if (allocationInitialized[contributor]) return allocationOf[contributor];

        uint256 remainingContribution = totalContributed - totalAssignedContribution;
        uint256 remainingTokens = acquiredTokens - totalAssignedTokens;
        allocation = contributed == remainingContribution
            ? remainingTokens
            : (acquiredTokens * contributed) / totalContributed;
        if (allocation == 0) revert InsufficientTokensAcquired(1, 0);

        allocationInitialized[contributor] = true;
        allocationOf[contributor] = allocation;
        totalAssignedContribution += contributed;
        totalAssignedTokens += allocation;
    }

    function _accrueFinalizePayouts(uint256 launchBudgetAmount, address token, uint256 actualTokensAcquired) internal {
        uint256 remainingNative = address(this).balance;
        uint256 alreadyPendingNative = totalPendingNative;
        if (alreadyPendingNative > remainingNative) {
            revert NativeBalanceShortfall(alreadyPendingNative, remainingNative);
        }
        remainingNative -= alreadyPendingNative;

        uint256 platformFee = (totalContributed * platformFeeBps) / BPS_DENOMINATOR;
        if (platformFee != 0) {
            if (remainingNative < platformFee) revert NativeBalanceShortfall(platformFee, remainingNative);
            remainingNative -= platformFee;
            platformFeeAccrued += platformFee;
            _accrueNativePayout(feeRecipient, platformFee);
        }

        uint256 postOpsReserve = postOpsReserveAmount;
        if (postOpsReserve > remainingNative) postOpsReserve = remainingNative;
        if (postOpsReserve != 0) {
            remainingNative -= postOpsReserve;
            postOpsReserveAccrued += postOpsReserve;
            _accrueNativePayout(postOpsRecipient, postOpsReserve);
        }

        uint256 buybackReserve;
        uint16 buybackBps = buybackBpsAt(totalContributed);
        if (buybackBps != 0) {
            uint256 creatorShareBps = BPS_DENOMINATOR - uint256(buybackBps);
            uint256 creatorProceedsPreview = (remainingNative * creatorShareBps) / BPS_DENOMINATOR;
            buybackReserve = remainingNative - creatorProceedsPreview;
            if (buybackReserve != 0) {
                remainingNative -= buybackReserve;
                buybackReserveAccrued += buybackReserve;
                _depositBuybackReserve(buybackReserve);
            }
        }

        uint256 creatorProceeds = remainingNative;
        if (creatorProceeds != 0) {
            creatorProceedsAccrued += creatorProceeds;
            _accrueNativePayout(treasury, creatorProceeds);
        }

        emit Finalized(
            token,
            actualTokensAcquired,
            launchBudgetAmount,
            platformFee,
            buybackReserve,
            postOpsReserve,
            creatorProceeds
        );
    }

    function _depositBuybackReserve(uint256 amount) internal {
        (bool success,) = buybackRecipient.call{value: amount}(
            abi.encodeWithSignature("depositBuybackReserve()")
        );
        if (!success) revert BuybackReserveDepositFailed(buybackRecipient, amount);
        emit BuybackReserveFunded(buybackRecipient, amount);
    }

    function _accrueNativePayout(address recipient, uint256 amount) internal {
        pendingNative[recipient] += amount;
        totalPendingNative += amount;
        emit NativePayoutAccrued(recipient, amount);
    }

    function _launchBudgetFor(uint256 contributedAmount) internal view virtual returns (uint256) {
        return (contributedAmount * launchBps) / BPS_DENOMINATOR;
    }

    function _requireFinalizable() internal view {
        if (finalized) revert SaleFinalized();
        if (canceled) revert SaleCanceled();
        if (fundingStopped) {
            uint256 earliestFinalizeTimestamp = fundingStoppedAt + STOP_FUNDING_FINALIZE_COOLDOWN_SECONDS;
            if (block.timestamp < earliestFinalizeTimestamp) {
                revert FinalizeCooldownActive(block.timestamp, earliestFinalizeTimestamp);
            }
        } else if (hardCapReachedAt == 0 && block.timestamp <= fundingEnd) {
            revert FinalizeTooEarly(block.timestamp, fundingEnd);
        }
        uint256 deadline = _effectiveFinalizeDeadline();
        if (block.timestamp > deadline) {
            revert FinalizeDeadlinePassed(block.timestamp, deadline);
        }
        if (totalContributed < softCap) revert SoftCapNotMet(totalContributed, softCap);
    }

    function _effectiveFinalizeDeadline() internal view returns (uint256) {
        if (fundingStopped) return fundingStoppedAt + uint256(FINALIZE_WINDOW_SECONDS);
        if (hardCapReachedAt != 0) return hardCapReachedAt + uint256(FINALIZE_WINDOW_SECONDS);
        return uint256(fundingEnd) + uint256(FINALIZE_WINDOW_SECONDS);
    }

    function _validateContributionRules(SaleParams memory params) internal pure {
        ContributionMode mode = params.contributionMode;
        if (mode == ContributionMode.Open) {
            if (params.fixedContributionAmount != 0) revert InvalidFixedContributionAmount(params.fixedContributionAmount);
            if (params.minContribution != 0 || params.maxContribution != 0) revert InvalidContributionLimits();
        } else if (mode == ContributionMode.FixedAmount || mode == ContributionMode.WhitelistFixedAmount) {
            if (!_validFixedContributionAmount(params.fixedContributionAmount)) {
                revert InvalidFixedContributionAmount(params.fixedContributionAmount);
            }
            if (params.minContribution != 0 || params.maxContribution != 0) revert InvalidContributionLimits();
        } else {
            if (params.fixedContributionAmount != 0) revert InvalidFixedContributionAmount(params.fixedContributionAmount);
            if (params.minContribution == 0 || params.maxContribution < params.minContribution) {
                revert InvalidContributionLimits();
            }
        }
    }

    function _validateBuybackConfig(SaleParams memory params) internal pure {
        if (!_buybackConfigEnabled(params)) {
            if (params.buybackRecipient != address(0)) revert InvalidBuybackConfig();
            return;
        }
        if (params.buybackShareBps < MIN_BUYBACK_SHARE_BPS || params.buybackShareBps > BPS_DENOMINATOR) {
            revert InvalidBuybackConfig();
        }
    }

    function _validateBuybackRecipientMagic(address recipient) internal view {
        if (recipient.code.length == 0) revert InvalidBuybackRecipient(recipient);

        (bool success, bytes memory result) =
            recipient.staticcall(abi.encodeWithSelector(IBuybackVaultMagic.BUYBACK_VAULT_MAGIC.selector));
        if (!success || result.length != 32) revert InvalidBuybackRecipient(recipient);

        bytes4 magic = abi.decode(result, (bytes4));
        if (magic != EXPECTED_BUYBACK_VAULT_MAGIC) revert InvalidBuybackRecipient(recipient);
    }

    function _validateVestingConfig(SaleParams memory params) internal pure {
        if (params.initialUnlockBps > BPS_DENOMINATOR) revert InvalidVestingConfig();
        if (
            params.vestingCliffSeconds > MAX_VESTING_CLIFF_SECONDS
                || params.vestingDurationSeconds > MAX_VESTING_DURATION_SECONDS
                || uint256(params.vestingCliffSeconds) + uint256(params.vestingDurationSeconds)
                    > MAX_VESTING_TOTAL_SECONDS
        ) {
            revert InvalidVestingConfig();
        }
        if (params.initialUnlockBps == BPS_DENOMINATOR) {
            if (params.vestingCliffSeconds != 0 || params.vestingDurationSeconds != 0) {
                revert InvalidVestingConfig();
            }
            return;
        }
        if (params.vestingCliffSeconds == 0 && params.vestingDurationSeconds == 0) {
            revert InvalidVestingConfig();
        }
    }

    function _buybackConfigEnabled(SaleParams memory params) internal pure returns (bool) {
        return params.buybackShareBps != 0;
    }

    function _validFixedContributionAmount(uint256 amount) internal pure returns (bool) {
        return amount >= FIXED_CONTRIBUTION_STEP && amount % FIXED_CONTRIBUTION_STEP == 0;
    }
}
