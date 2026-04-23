# QOSale Public Vault Contracts

This repository snapshot is intended for the public QOSale vault source release.
It contains only the user-facing vault contracts used to hold and account for
presale funds and configured buyback funds.

## Included

- `contracts/core/SaleVault.sol`
- `contracts/core/FlapSaleVault.sol`
- `contracts/core/BuybackVault.sol`
- Required interfaces, libraries, and utility base contracts.

## Excluded on purpose

- Factory contracts.
- Deployment orchestration and broadcast scripts.
- Private admin tooling.
- Private RPC, API keys, and operational configuration.

The QOSale factory is a platform-managed deployment component. Public sale pages
may show the factory address and create transaction for traceability, but the
factory is not part of this open-source commitment.

## Verification policy

For each public sale, QOSale should link to BscScan source verification for:

1. the deployed `SaleVault` / `FlapSaleVault`, and
2. the configured `BuybackVault`, when present.

Source verification improves transparency. It does not guarantee token value,
liquidity, project quality, or investment returns.

## Compiler settings

See `compiler-settings.json`.
