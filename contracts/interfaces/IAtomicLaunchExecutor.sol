// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IAtomicLaunchExecutor {
    struct LaunchContext {
        address recipient;
        address expectedToken;
        uint256 minTotalTokens;
    }

    /// @notice Execute adapter-specific launch/buy/graduation logic with the native launch budget.
    /// @dev Must revert on any critical failure. Any unspent native value should be refunded to msg.sender.
    /// @param context SaleVault-provided recipient and minimum output constraints.
    /// @param data Adapter-specific encoded parameters.
    /// @return token The acquired token address.
    /// @return tokensAcquired Number of tokens acquired by `context.recipient` during this call.
    function execute(LaunchContext calldata context, bytes calldata data)
        external
        payable
        returns (address token, uint256 tokensAcquired);
}
