// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {SaleVault} from "./SaleVault.sol";
import {IERC20} from "../interfaces/IERC20.sol";
import {IPancakeV2Pair} from "../interfaces/dex/IPancakeV2Pair.sol";
import {IPancakeV2Router02} from "../interfaces/dex/IPancakeV2Router02.sol";
import {IPancakeV3Pool} from "../interfaces/dex/IPancakeV3Pool.sol";
import {IPancakeV3SwapRouter} from "../interfaces/dex/IPancakeV3SwapRouter.sol";
import {IFlapPortal} from "../interfaces/platforms/IFlapPortal.sol";

/// @notice Flap-specific vault that calls Portal directly and keeps launch tokens in the vault for pro-rata claims.
/// @dev This avoids a separate executor receiving Flap launch tokens and immediately transferring them back to the vault.
contract FlapSaleVault is SaleVault {
    enum PostDexBuyMode {
        None,
        PancakeV2,
        PancakeV3
    }

    uint256 public constant LAUNCH_BUDGET_DUST_ALLOWANCE = 1e12;

    struct FlapFinalizeParams {
        bool createToken;
        IFlapPortal.NewTokenV6Params newTokenParams;
        address token;
        uint256 createValue;
        uint256 curveBuyAmount;
        uint256 curveBuyMinTokens;
        bytes curveBuyPermitData;
        bool requireGraduation;
        PostDexBuyMode postDexBuyMode;
        address postDexRouter;
        uint256 postDexBuyAmount;
        uint256 postDexMinTokens;
        address[] postDexPath;
        uint256 postDexDeadline;
        uint24 v3Fee;
        uint160 v3SqrtPriceLimitX96;
    }

    address public immutable portal;
    address private activeNativeRefundSender;
    uint160 private constant TAX_SUFFIX = 0x7777;
    uint16 private constant FLAP_TAX_RATE_1_PERCENT = 100;
    uint16 private constant FLAP_TAX_RATE_3_PERCENT = 300;
    uint16 private constant FLAP_TAX_RATE_5_PERCENT = 500;

    error InvalidPortal();
    error CreatedTokenMismatch(address expectedToken, address createdToken);
    error UnsupportedFlapQuoteToken(address quoteToken);
    error NativePermitDataUnsupported();
    error CreateExpectedTokenRequired();
    error InvalidFlapBeneficiary(address expectedBeneficiary, address actualBeneficiary);
    error CreateValueMismatch(uint256 createValue, uint256 quoteAmount);
    error FlapSpendExceedsLaunchBudget(uint256 requiredSpend, uint256 launchBudget);
    error FlapSpendBelowLaunchBudget(uint256 requiredSpend, uint256 launchBudget, uint256 dustAllowance);
    error FlapOutputBelowMinimum(uint256 outputAmount, uint256 minOutputAmount);
    error FlapNotGraduated(IFlapPortal.TokenStatus status, address pool, uint256 progress);
    error InvalidPostDexBuyMode(uint8 mode);
    error InvalidRouter();
    error InvalidDexPath();
    error InvalidV2Pool(address pool);
    error InvalidV3Pool(address pool);
    error ExpiredDeadline(uint256 deadline);
    error PostDexAmountRequired();
    error PostDexOutputBelowMinimum(uint256 outputAmount, uint256 minOutputAmount);
    error FlapBaseFinalizeDisabled();
    error InvalidFlapTokenProfile(address expectedToken, uint8 tokenVersion);
    error InvalidFlapTaxRate(uint16 buyTaxRate, uint16 sellTaxRate);
    error InvalidFlapTaxRouting(uint256 totalBps);

    constructor(address portal_, SaleParams memory params) SaleVault(_withPortalExecutor(params, portal_)) {
        if (portal_ == address(0)) revert InvalidPortal();
        portal = portal_;
    }

    /// @notice Accepts Portal refunds and a configured post-DEX router refund only during finalizeFlap execution.
    receive() external payable override {
        if (msg.sender != executor && msg.sender != activeNativeRefundSender) {
            revert DirectNativeTransferDisabled(msg.sender);
        }
    }

    /// @notice Flap vaults must finalize through finalizeFlap so Portal token custody and post-DEX spend are explicit.
    function finalize(uint256, bytes calldata) external pure override {
        revert FlapBaseFinalizeDisabled();
    }

    /// @notice Returns the protocol-calculated Flap launch budget for the current realized subscription total.
    function launchBudget() public view override returns (uint256) {
        return _flapLaunchBudget(totalContributed);
    }

    /// @notice Finalizes by calling Flap Portal directly; the vault itself receives and holds the claim token.
    /// @dev Any Portal/token failure reverts the whole finalize transaction, preserving the vault's native funds.
    function finalizeFlap(uint256 minTotalTokens, FlapFinalizeParams calldata params) external onlyOwner nonReentrant {
        _requireFinalizable();

        uint256 launchBudgetAmount = _flapLaunchBudget(totalContributed);
        uint256 requiredSpend = params.createValue + params.curveBuyAmount + params.postDexBuyAmount;
        if (requiredSpend > launchBudgetAmount) revert FlapSpendExceedsLaunchBudget(requiredSpend, launchBudgetAmount);
        _validatePostDexConfig(params);

        address expectedFlapToken = params.createToken
            ? (params.token != address(0) ? params.token : expectedToken)
            : params.token;
        if (expectedFlapToken == address(0)) revert ZeroAddress();
        _validateFlapProfile(params, expectedFlapToken);
        if (requiredSpend + LAUNCH_BUDGET_DUST_ALLOWANCE < launchBudgetAmount) {
            revert FlapSpendBelowLaunchBudget(requiredSpend, launchBudgetAmount, LAUNCH_BUDGET_DUST_ALLOWANCE);
        }
        uint256 tokenBalanceBefore = _tokenBalanceOrZero(expectedFlapToken);

        address token = params.createToken ? _createFlapToken(params) : params.token;
        if (token == address(0)) revert ZeroAddress();
        if (token != expectedToken) revert ExecutorTokenMismatch(expectedToken, token);

        if (params.curveBuyAmount != 0) {
            uint256 outputAmount = _buyOnFlapCurve(token, params.curveBuyAmount, params.curveBuyMinTokens, params.curveBuyPermitData);
            if (outputAmount < params.curveBuyMinTokens) {
                revert FlapOutputBelowMinimum(outputAmount, params.curveBuyMinTokens);
            }
        }

        if (params.requireGraduation || params.postDexBuyMode != PostDexBuyMode.None) {
            IFlapPortal.TokenStateV6 memory state = _requireFlapGraduated(token);
            if (params.postDexBuyMode != PostDexBuyMode.None) {
                _buyPostDex(token, state, params);
            }
        }

        uint256 availableTokens = IERC20(token).balanceOf(address(this));
        if (availableTokens < tokenBalanceBefore) revert TokenBalanceShortfall(tokenBalanceBefore, availableTokens);
        uint256 actualTokensAcquired = availableTokens - tokenBalanceBefore;
        if (actualTokensAcquired == 0) revert NoTokensAcquired();
        if (actualTokensAcquired < minTotalTokens) revert InsufficientTokensAcquired(minTotalTokens, actualTokensAcquired);

        finalized = true;
        finalizedAt = block.timestamp;
        acquiredToken = token;
        acquiredTokens = actualTokensAcquired;

        _accrueFinalizePayouts(launchBudgetAmount, token, actualTokensAcquired);
    }

    function _flapLaunchBudget(uint256 contributedAmount) private pure returns (uint256) {
        return (contributedAmount * uint256(_flapLaunchBps(contributedAmount))) / BPS_DENOMINATOR;
    }

    function _flapLaunchBps(uint256 value) private pure returns (uint16) {
        if (value <= 1 ether) return 8841;
        if (value >= 1000 ether) return 1000;
        if (value <= 10 ether) return uint16(8841 - ((value - 1 ether) * 3177) / 9 ether);
        if (value <= 100 ether) return uint16(5664 - ((value - 10 ether) * 3081) / 90 ether);
        if (value <= 500 ether) return uint16(2583 - ((value - 100 ether) * 1256) / 400 ether);
        return uint16(1327 - ((value - 500 ether) * 327) / 500 ether);
    }

    function _createFlapToken(FlapFinalizeParams calldata params) private returns (address token) {
        if (params.newTokenParams.quoteToken != address(0)) revert UnsupportedFlapQuoteToken(params.newTokenParams.quoteToken);
        if (params.newTokenParams.permitData.length != 0) revert NativePermitDataUnsupported();
        if (!_isTaxTokenVersion(params.newTokenParams.tokenVersion) && params.newTokenParams.beneficiary != address(this)) {
            revert InvalidFlapBeneficiary(address(this), params.newTokenParams.beneficiary);
        }
        if (_isTaxTokenVersion(params.newTokenParams.tokenVersion) && params.newTokenParams.beneficiary == address(0)) {
            revert InvalidFlapBeneficiary(address(this), address(0));
        }
        if (params.createValue != params.newTokenParams.quoteAmt) {
            revert CreateValueMismatch(params.createValue, params.newTokenParams.quoteAmt);
        }

        address expectedCreatedToken = params.token != address(0) ? params.token : expectedToken;
        if (expectedCreatedToken == address(0)) revert CreateExpectedTokenRequired();

        token = IFlapPortal(portal).newTokenV6{value: params.createValue}(params.newTokenParams);
        if (token == address(0)) revert ZeroAddress();
        if (token != expectedCreatedToken) revert CreatedTokenMismatch(expectedCreatedToken, token);
    }

    function _isTaxTokenVersion(IFlapPortal.TokenVersion tokenVersion) private pure returns (bool) {
        return tokenVersion == IFlapPortal.TokenVersion.TOKEN_TAXED
            || tokenVersion == IFlapPortal.TokenVersion.TOKEN_TAXED_V2
            || tokenVersion == IFlapPortal.TokenVersion.TOKEN_TAXED_V3;
    }

    function _validateFlapProfile(FlapFinalizeParams calldata params, address expectedFlapToken) private view {
        bool taxProfile = _isTaxSuffix(expectedFlapToken);
        if (params.postDexBuyMode != PostDexBuyMode.None) {
            if (taxProfile) {
                if (params.postDexBuyMode != PostDexBuyMode.PancakeV2) {
                    revert InvalidPostDexBuyMode(uint8(params.postDexBuyMode));
                }
                if (params.v3Fee != 0 || params.v3SqrtPriceLimitX96 != 0) revert InvalidDexPath();
            } else {
                if (params.postDexBuyMode != PostDexBuyMode.PancakeV3) {
                    revert InvalidPostDexBuyMode(uint8(params.postDexBuyMode));
                }
                if (params.postDexPath.length != 0) revert InvalidDexPath();
            }
        }

        if (!params.createToken) return;
        if (taxProfile) _validateTaxTokenParams(params.newTokenParams, expectedFlapToken);
        else _validateStandardTokenParams(params.newTokenParams);
    }

    function _validateStandardTokenParams(IFlapPortal.NewTokenV6Params calldata params) private view {
        if (
            params.tokenVersion != IFlapPortal.TokenVersion.TOKEN_V2_PERMIT
                || params.migratorType != IFlapPortal.MigratorType.V3_MIGRATOR
                || params.beneficiary != address(this)
        ) {
            revert InvalidFlapTokenProfile(expectedToken, uint8(params.tokenVersion));
        }
        if (params.buyTaxRate != 0 || params.sellTaxRate != 0) {
            revert InvalidFlapTaxRate(params.buyTaxRate, params.sellTaxRate);
        }
        uint256 taxRoutingBps = _taxRoutingBps(params);
        if (
            taxRoutingBps != 0 || params.taxDuration != 0 || params.antiFarmerDuration != 0
                || params.minimumShareBalance != 0 || params.dividendToken != address(0)
                || params.commissionReceiver != address(0)
        ) {
            revert InvalidFlapTaxRouting(taxRoutingBps);
        }
    }

    function _validateTaxTokenParams(IFlapPortal.NewTokenV6Params calldata params, address expectedFlapToken)
        private
        view
    {
        if (
            !_isTaxSuffix(expectedFlapToken)
                || params.tokenVersion != IFlapPortal.TokenVersion.TOKEN_TAXED_V3
                || params.migratorType != IFlapPortal.MigratorType.V2_MIGRATOR
                || params.beneficiary == address(0)
        ) {
            revert InvalidFlapTokenProfile(expectedFlapToken, uint8(params.tokenVersion));
        }
        if (params.beneficiary != treasury) {
            revert InvalidFlapBeneficiary(treasury, params.beneficiary);
        }
        if (params.buyTaxRate != params.sellTaxRate || !_isAllowedTaxRate(params.buyTaxRate)) {
            revert InvalidFlapTaxRate(params.buyTaxRate, params.sellTaxRate);
        }
        uint256 taxRoutingBps = _taxRoutingBps(params);
        if (taxRoutingBps != BPS_DENOMINATOR) revert InvalidFlapTaxRouting(taxRoutingBps);
    }

    function _taxRoutingBps(IFlapPortal.NewTokenV6Params calldata params) private pure returns (uint256) {
        return uint256(params.mktBps) + uint256(params.deflationBps) + uint256(params.dividendBps)
            + uint256(params.lpBps);
    }

    function _isAllowedTaxRate(uint16 taxRate) private pure returns (bool) {
        return taxRate == FLAP_TAX_RATE_1_PERCENT || taxRate == FLAP_TAX_RATE_3_PERCENT
            || taxRate == FLAP_TAX_RATE_5_PERCENT;
    }

    function _isTaxSuffix(address token) private pure returns (bool) {
        return uint160(token) & 0xffff == TAX_SUFFIX;
    }

    function _buyOnFlapCurve(address token, uint256 amountIn, uint256 minOutputAmount, bytes calldata permitData)
        private
        returns (uint256 outputAmount)
    {
        if (permitData.length != 0) revert NativePermitDataUnsupported();
        IFlapPortal.ExactInputParams memory inputParams = IFlapPortal.ExactInputParams({
            inputToken: address(0),
            outputToken: token,
            inputAmount: amountIn,
            minOutputAmount: minOutputAmount,
            permitData: permitData
        });
        outputAmount = IFlapPortal(portal).swapExactInput{value: amountIn}(inputParams);
    }

    function _requireFlapGraduated(address token) private view returns (IFlapPortal.TokenStateV6 memory state) {
        state = IFlapPortal(portal).getTokenV6(token);
        if (state.status != IFlapPortal.TokenStatus.DEX || state.pool == address(0) || state.progress < WAD) {
            revert FlapNotGraduated(state.status, state.pool, state.progress);
        }
    }

    function _validatePostDexConfig(FlapFinalizeParams calldata params) private view {
        PostDexBuyMode mode = params.postDexBuyMode;
        if (mode == PostDexBuyMode.None) {
            if (params.postDexBuyAmount != 0) revert InvalidPostDexBuyMode(uint8(mode));
            return;
        }
        if (mode != PostDexBuyMode.PancakeV2 && mode != PostDexBuyMode.PancakeV3) {
            revert InvalidPostDexBuyMode(uint8(mode));
        }
        if (params.postDexBuyAmount == 0) revert PostDexAmountRequired();
        if (params.postDexRouter == address(0)) revert InvalidRouter();
        if (block.timestamp > params.postDexDeadline) revert ExpiredDeadline(params.postDexDeadline);
    }

    function _buyPostDex(
        address token,
        IFlapPortal.TokenStateV6 memory state,
        FlapFinalizeParams calldata params
    ) private {
        uint256 beforeBalance = IERC20(token).balanceOf(address(this));
        if (params.postDexBuyMode == PostDexBuyMode.PancakeV2) {
            _buyPostDexV2(token, state.pool, params);
        } else if (params.postDexBuyMode == PostDexBuyMode.PancakeV3) {
            _buyPostDexV3(token, state.pool, params);
        } else {
            revert InvalidPostDexBuyMode(uint8(params.postDexBuyMode));
        }

        uint256 afterBalance = IERC20(token).balanceOf(address(this));
        if (afterBalance < beforeBalance) revert TokenBalanceShortfall(beforeBalance, afterBalance);
        uint256 outputAmount = afterBalance - beforeBalance;
        if (outputAmount < params.postDexMinTokens) {
            revert PostDexOutputBelowMinimum(outputAmount, params.postDexMinTokens);
        }
    }

    function _buyPostDexV2(address token, address pool, FlapFinalizeParams calldata params) private {
        address routerWeth = IPancakeV2Router02(params.postDexRouter).WETH();
        address[] calldata path = params.postDexPath;
        if (path.length != 2 || path[0] != routerWeth || path[1] != token) revert InvalidDexPath();
        _requireV2Pool(pool, routerWeth, token);
        activeNativeRefundSender = params.postDexRouter;
        IPancakeV2Router02(params.postDexRouter).swapExactETHForTokensSupportingFeeOnTransferTokens{
            value: params.postDexBuyAmount
        }(params.postDexMinTokens, path, address(this), params.postDexDeadline);
        activeNativeRefundSender = address(0);
    }

    function _buyPostDexV3(address token, address pool, FlapFinalizeParams calldata params) private {
        address routerWeth = IPancakeV3SwapRouter(params.postDexRouter).WETH9();
        _requireV3Pool(pool, routerWeth, token, params.v3Fee);
        IPancakeV3SwapRouter.ExactInputSingleParams memory inputParams = IPancakeV3SwapRouter.ExactInputSingleParams({
            tokenIn: routerWeth,
            tokenOut: token,
            fee: params.v3Fee,
            recipient: address(this),
            deadline: params.postDexDeadline,
            amountIn: params.postDexBuyAmount,
            amountOutMinimum: params.postDexMinTokens,
            sqrtPriceLimitX96: params.v3SqrtPriceLimitX96
        });
        activeNativeRefundSender = params.postDexRouter;
        IPancakeV3SwapRouter(params.postDexRouter).exactInputSingle{value: params.postDexBuyAmount}(inputParams);
        activeNativeRefundSender = address(0);
    }

    function _requireV2Pool(address pool, address quoteToken, address token) private view {
        try IPancakeV2Pair(pool).getReserves() returns (uint112, uint112, uint32) {
            // Continue to token validation below.
        } catch {
            revert InvalidV2Pool(pool);
        }
        try IPancakeV2Pair(pool).token0() returns (address token0) {
            address token1 = IPancakeV2Pair(pool).token1();
            bool direct = token0 == quoteToken && token1 == token;
            bool inverse = token0 == token && token1 == quoteToken;
            if (!direct && !inverse) revert InvalidV2Pool(pool);
        } catch {
            revert InvalidV2Pool(pool);
        }
    }

    function _requireV3Pool(address pool, address quoteToken, address token, uint24 expectedFee) private view {
        try IPancakeV3Pool(pool).fee() returns (uint24 poolFee) {
            if (poolFee != expectedFee) revert InvalidV3Pool(pool);
        } catch {
            revert InvalidV3Pool(pool);
        }
        try IPancakeV3Pool(pool).liquidity() returns (uint128) {
            // Continue to token validation below.
        } catch {
            revert InvalidV3Pool(pool);
        }
        try IPancakeV3Pool(pool).token0() returns (address token0) {
            address token1 = IPancakeV3Pool(pool).token1();
            bool direct = token0 == quoteToken && token1 == token;
            bool inverse = token0 == token && token1 == quoteToken;
            if (!direct && !inverse) revert InvalidV3Pool(pool);
        } catch {
            revert InvalidV3Pool(pool);
        }
    }

    function _tokenBalanceOrZero(address token) private view returns (uint256) {
        if (token.code.length == 0) return 0;
        return IERC20(token).balanceOf(address(this));
    }

    function _withPortalExecutor(SaleParams memory params, address portal_) private pure returns (SaleParams memory) {
        params.executor = portal_;
        return params;
    }
}
