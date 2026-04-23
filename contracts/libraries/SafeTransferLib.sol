// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "../interfaces/IERC20.sol";

/// @notice Minimal safe native/ERC20 transfer helpers used instead of OpenZeppelin imports.
library SafeTransferLib {
    error NativeTransferFailed(address to, uint256 amount);
    error ERC20TransferFailed(address token, address to, uint256 amount);

    function safeTransferETH(address to, uint256 amount) internal {
        if (amount == 0) return;

        (bool success,) = to.call{value: amount}("");
        if (!success) revert NativeTransferFailed(to, amount);
    }

    function safeTransferToken(address token, address to, uint256 amount) internal {
        if (amount == 0) return;

        (bool success, bytes memory returnData) =
            token.call(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));

        if (
            !success
                || (
                    returnData.length != 0
                        && (returnData.length < 32 || !abi.decode(returnData, (bool)))
                )
        ) {
            revert ERC20TransferFailed(token, to, amount);
        }
    }
}
