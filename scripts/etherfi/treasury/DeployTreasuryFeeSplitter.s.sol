// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {console2} from 'forge-std/console2.sol';

import {TreasuryFeeSplitterBase} from 'scripts/etherfi/treasury/TreasuryFeeSplitterBase.sol';
import {
  AaveV4EtherfiCashTreasuryFeeSplitter as Splitter
} from 'src/etherfi/AaveV4EtherfiCash.sol';

/// @title DeployTreasuryFeeSplitter
/// @notice Deploys the ether.fi Cash TreasuryFeeSplitter on OP Mainnet via the cash-v3
/// EtherFiDeployer (CREATE3, `AaveV4EtherfiCashTreasuryFeeSplitter.SALT`). Broadcasts with the
/// DEPLOYER_PRIVATE_KEY env var (0x-prefixed), which must belong to a registered deployer, otherwise
/// deploy() reverts with OnlyDeployer(). The address depends only on
/// the EtherFiDeployer and the salt, so the handover operation
/// (EtherfiCashTreasurySplitterHandover.s.sol) can be scheduled before this runs.
/// Idempotent: with code already at the address it only verifies the code and parameters, and does
/// not read the key.
///
///   forge script scripts/etherfi/treasury/DeployTreasuryFeeSplitter.s.sol --sig 'predict()' \
///     --rpc-url optimism
///   op run --environment <1Password environment id> -- \
///     forge script scripts/etherfi/treasury/DeployTreasuryFeeSplitter.s.sol --sig 'deploy()' \
///     --rpc-url optimism --slow --broadcast --verify
contract DeployTreasuryFeeSplitterScript is TreasuryFeeSplitterBase {
  error DeployedAddressMismatch(address deployed, address predicted);

  /// @notice The CREATE3 address the splitter deploys to (read-only).
  function predict() external view returns (address splitter) {
    splitter = _splitterAddress();
    console2.log('TreasuryFeeSplitter predicted at:', splitter);
    console2.log('deployed:', splitter.code.length != 0);
  }

  function deploy() external returns (address splitter) {
    _requireOpMainnet();
    splitter = _splitterAddress();
    if (splitter.code.length == 0) {
      uint256 deployerKey = vm.envUint('DEPLOYER_PRIVATE_KEY');
      console2.log('deployer:', vm.addr(deployerKey));
      vm.startBroadcast(deployerKey);
      address deployed = DEPLOYER.deploy(Splitter.SALT, _splitterInitCode());
      vm.stopBroadcast();
      require(deployed == splitter, DeployedAddressMismatch(deployed, splitter));
      console2.log('TreasuryFeeSplitter deployed at:', splitter);
    } else {
      console2.log('TreasuryFeeSplitter already deployed at:', splitter, '- verifying only');
    }
    _verifySplitter(splitter);
    console2.log('[done] splitter code + parameters verified');
    if (Splitter.SPLITTER == address(0)) {
      console2.log('ACTION: pin AaveV4EtherfiCashTreasuryFeeSplitter.SPLITTER =', splitter);
    }
  }
}
