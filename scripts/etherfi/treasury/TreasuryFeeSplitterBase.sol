// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {EtherfiCashGovernanceBase} from 'scripts/etherfi/utils/EtherfiCashGovernanceBase.sol';
import {
  AaveV4EtherfiCash as Cash,
  AaveV4EtherfiCashHubs as Hubs,
  AaveV4EtherfiCashSpokes as Spokes,
  AaveV4EtherfiCashTreasuryFeeSplitter as Splitter
} from 'src/etherfi/AaveV4EtherfiCash.sol';
import {TreasuryFeeSplitter} from 'src/etherfi/TreasuryFeeSplitter.sol';

/// @notice The cash-v3 EtherFiDeployer functions used here (cash-v3 src/utils/EtherFiDeployer.sol).
interface IEtherFiDeployer {
  error OnlyDeployer();

  function deploy(bytes32 salt, bytes calldata initCode) external payable returns (address);

  function getDeployers() external view returns (address[] memory);

  function getDeterministicAddress(bytes32 salt) external view returns (address);
}

/// @title TreasuryFeeSplitterBase
/// @notice Shared by the TreasuryFeeSplitter deploy and handover scripts: the init code
/// built from `AaveV4EtherfiCashTreasuryFeeSplitter`, the predicted CREATE3 address
/// (EtherFiDeployer), and the read-back of a deployed splitter.
abstract contract TreasuryFeeSplitterBase is EtherfiCashGovernanceBase {
  error StagedConstant(string name);
  error PinnedAddressMismatch(string name, address pinned, address predicted);
  error SplitterCodeMismatch(address splitter);
  error UnauditedSplitterCode(bytes32 built, bytes32 audited);

  IEtherFiDeployer internal constant DEPLOYER = IEtherFiDeployer(Splitter.DEPLOYER);

  function _outputDir() internal pure override returns (string memory) {
    return 'output/etherfi/treasury/';
  }

  /// @dev The local build must be the audited creation code. Constructor arguments are not part of
  /// the hash; `_verifySplitter` reads those back from the deployed splitter.
  function _requireAuditedCode() internal pure {
    bytes32 built = keccak256(type(TreasuryFeeSplitter).creationCode);
    require(
      built == Splitter.AUDITED_CREATION_CODE_HASH,
      UnauditedSplitterCode(built, Splitter.AUDITED_CREATION_CODE_HASH)
    );
  }

  /// @dev Constructor: (TreasurySpoke, [CashHub], owner = timelock, A, B, split A in bps).
  function _splitterInitCode() internal pure returns (bytes memory) {
    _requireAuditedCode();
    require(Cash.TIMELOCK != address(0), StagedConstant('TIMELOCK'));
    require(Splitter.RECIPIENT_A != address(0), StagedConstant('RECIPIENT_A'));
    require(Splitter.RECIPIENT_B != address(0), StagedConstant('RECIPIENT_B'));
    address[] memory hubs = new address[](1);
    hubs[0] = Hubs.CASH_HUB;
    return
      abi.encodePacked(
        type(TreasuryFeeSplitter).creationCode,
        abi.encode(
          Spokes.TREASURY_SPOKE,
          hubs,
          Cash.TIMELOCK,
          Splitter.RECIPIENT_A,
          Splitter.RECIPIENT_B,
          Splitter.SPLIT_PERCENTAGE_RECIPIENT_A
        )
      );
  }

  /// @notice Predicted CREATE3 address; asserted against `Splitter.SPLITTER` once it is pinned.
  function _splitterAddress() internal view returns (address predicted) {
    _requireCode('EtherFiDeployer', Splitter.DEPLOYER);
    predicted = DEPLOYER.getDeterministicAddress(Splitter.SALT);
    require(
      Splitter.SPLITTER == address(0) || Splitter.SPLITTER == predicted,
      PinnedAddressMismatch('SPLITTER', Splitter.SPLITTER, predicted)
    );
  }

  /// @dev Runtime code and every constructor parameter read back from the deployed splitter. The
  /// CREATE3 address does not commit to the init code, so the code is compared with a reference
  /// deployed in this VM from the same init code (never broadcast).
  function _verifySplitter(address splitter) internal {
    bytes memory initCode = _splitterInitCode();
    address expected;
    assembly ('memory-safe') {
      expected := create(0, add(initCode, 0x20), mload(initCode))
    }
    require(
      expected != address(0) && splitter.codehash == expected.codehash,
      SplitterCodeMismatch(splitter)
    );
    TreasuryFeeSplitter s = TreasuryFeeSplitter(payable(splitter));
    _checkAddr('splitter.TREASURY_SPOKE', address(s.TREASURY_SPOKE()), Spokes.TREASURY_SPOKE);
    _checkAddr('splitter.owner', s.owner(), Cash.TIMELOCK);
    _checkAddr('splitter.pendingOwner', s.pendingOwner(), address(0));
    _checkAddr('splitter.recipientA', s.recipientA(), Splitter.RECIPIENT_A);
    _checkAddr('splitter.recipientB', s.recipientB(), Splitter.RECIPIENT_B);
    _check(
      'splitter.SPLIT_PERCENTAGE_RECIPIENT_A',
      s.SPLIT_PERCENTAGE_RECIPIENT_A(),
      Splitter.SPLIT_PERCENTAGE_RECIPIENT_A
    );
    _checkBool('splitter.isHubAllowed(CashHub)', s.isHubAllowed(Hubs.CASH_HUB), true);
    _assertNoMismatches('TreasuryFeeSplitter');
  }
}
