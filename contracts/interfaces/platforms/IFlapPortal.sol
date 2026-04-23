// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IFlapPortal {
    enum DexThreshType {
        TWO_THIRDS,
        FOUR_FIFTHS,
        HALF,
        _95_PERCENT,
        _81_PERCENT,
        _1_PERCENT
    }

    enum MigratorType {
        V3_MIGRATOR,
        V2_MIGRATOR
    }

    enum DEXId {
        DEX0,
        DEX1,
        DEX2
    }

    enum V3LPFeeProfile {
        LP_FEE_PROFILE_STANDARD,
        LP_FEE_PROFILE_LOW,
        LP_FEE_PROFILE_HIGH
    }

    enum TokenVersion {
        TOKEN_LEGACY_MINT_NO_PERMIT,
        TOKEN_LEGACY_MINT_NO_PERMIT_DUPLICATE,
        TOKEN_V2_PERMIT,
        TOKEN_GOPLUS,
        TOKEN_TAXED,
        TOKEN_TAXED_V2,
        TOKEN_TAXED_V3
    }

    enum TokenStatus {
        INVALID,
        TRADABLE,
        IN_DUEL,
        KILLED,
        DEX,
        STAGED
    }

    struct NewTokenV6Params {
        string name;
        string symbol;
        string meta;
        DexThreshType dexThresh;
        bytes32 salt;
        MigratorType migratorType;
        address quoteToken;
        uint256 quoteAmt;
        address beneficiary;
        bytes permitData;
        bytes32 extensionID;
        bytes extensionData;
        DEXId dexId;
        V3LPFeeProfile lpFeeProfile;
        uint16 buyTaxRate;
        uint16 sellTaxRate;
        uint64 taxDuration;
        uint64 antiFarmerDuration;
        uint16 mktBps;
        uint16 deflationBps;
        uint16 dividendBps;
        uint16 lpBps;
        uint256 minimumShareBalance;
        address dividendToken;
        address commissionReceiver;
        TokenVersion tokenVersion;
    }

    struct ExactInputParams {
        address inputToken;
        address outputToken;
        uint256 inputAmount;
        uint256 minOutputAmount;
        bytes permitData;
    }

    struct TokenStateV6 {
        TokenStatus status;
        uint256 reserve;
        uint256 circulatingSupply;
        uint256 price;
        TokenVersion tokenVersion;
        uint256 r;
        uint256 h;
        uint256 k;
        uint256 dexSupplyThresh;
        address quoteTokenAddress;
        bool nativeToQuoteSwapEnabled;
        bytes32 extensionID;
        uint256 taxRate;
        address pool;
        uint256 progress;
    }

    function newTokenV6(NewTokenV6Params calldata params) external payable returns (address token);

    function swapExactInput(ExactInputParams calldata params) external payable returns (uint256 outputAmount);

    function getTokenV6(address token) external view returns (TokenStateV6 memory tokenState);
}
