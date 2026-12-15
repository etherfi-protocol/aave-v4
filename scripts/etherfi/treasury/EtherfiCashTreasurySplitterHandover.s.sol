// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {console2} from 'forge-std/console2.sol';

import {TreasuryFeeSplitterBase} from 'scripts/etherfi/treasury/TreasuryFeeSplitterBase.sol';
import {GnosisTxBuilder} from 'scripts/etherfi/utils/GnosisTxBuilder.sol';
import {
  AaveV4EtherfiCash as Cash,
  AaveV4EtherfiCashSpokes as Spokes,
  AaveV4EtherfiCashTimelock as Timelock,
  AaveV4EtherfiCashTreasuryFeeSplitter as Splitter,
  AaveV4EtherfiCashRoles as R
} from 'src/etherfi/AaveV4EtherfiCash.sol';
import {TreasuryFeeSplitter} from 'src/etherfi/TreasuryFeeSplitter.sol';
import {IAccessManager} from 'src/dependencies/openzeppelin/IAccessManager.sol';
import {TimelockController} from 'src/dependencies/openzeppelin/TimelockController.sol';
import {Ownable2Step} from 'src/dependencies/openzeppelin/Ownable2Step.sol';
import {Ownable2StepUpgradeable} from 'src/dependencies/openzeppelin-upgradeable/Ownable2StepUpgradeable.sol';

/// @title EtherfiCashTreasurySplitterHandover
/// @notice Hands ownership of the ether.fi Cash TreasurySpoke (OP Mainnet) from the EtherFiTimelock
/// to the TreasuryFeeSplitter at its deterministic address and seats the fee minter, in ONE
/// timelock operation (salt OP_SALT_TREASURY_SPLITTER_HANDOVER), scheduled and executed by the
/// Timelock Safe:
///   1. TreasurySpoke.transferOwnership(splitter)                 pendingOwner = splitter
///   2. splitter.executeOnTreasury(acceptOwnership())             owner = splitter
///   3. AccessManager.grantRole(102, FEE_MINTER, 0)               FEE_MINTER may call
///                                                                Hub.mintFeeShares (no delay)
/// FEE_MINTER (AaveV4EtherfiCashTreasuryFeeSplitter) is staged as address(0): every run reverts
/// with StagedConstant('FEE_MINTER') until it is set. It is not a splitter
/// constructor argument. The Owner Safe keeps its role 102 seat.
/// The Hub feeReceiver stays the TreasurySpoke; the splitter withdraws from it in splitRevenue.
/// The TreasurySpoke ProxyAdmin (upgrades) stays with the timelock. Reversible: the timelock can
/// call splitter.executeOnTreasury(transferOwnership(timelock)) and then accept.
///
///   Scheduling does NOT wait for the splitter: the calldata only needs its address. Executing
///   does: step 2 calls the splitter, so a Ready operation is held ([hold]) until the splitter has
///   code (DeployTreasuryFeeSplitter.s.sol) and its code and parameters verify.
///
///   configure() read-only; verifies the TreasurySpoke is owned by the timelock (or already by the
///               splitter), then writes to output/etherfi/treasury/:
///               treasury-splitter-handover-schedule.json   Timelock Safe: scheduleBatch
///               treasury-splitter-handover-execute.json    Timelock Safe: executeBatch (pre-written
///                                                          from the first run, [next] once Ready)
///               Re-run after each Safe execution and after the 24h delay until COMPLETE, which
///               reads the ownership, the fee minter's role and every splitter parameter back.
///   plan()      configure(), then applies each batch in this VM (deploying the splitter in the VM
///               if it has no code yet, and letting the delay pass) through to COMPLETE.
///
///   forge script scripts/etherfi/treasury/EtherfiCashTreasurySplitterHandover.s.sol \
///     --sig 'configure()' --rpc-url optimism
///   forge script scripts/etherfi/treasury/EtherfiCashTreasurySplitterHandover.s.sol \
///     --sig 'plan()' --rpc-url optimism
contract EtherfiCashTreasurySplitterHandoverScript is TreasuryFeeSplitterBase {
  enum Phase {
    HELD,
    HANDOVER,
    COMPLETE
  }

  error Held();
  error UnexpectedTreasuryOwner(address owner);
  error OperationAlreadyExecuted(bytes32 id);

  string internal constant NAME = 'treasury-splitter-handover';

  uint256 internal _steps;

  function configure() external returns (Phase) {
    return _configure();
  }

  function plan() external returns (Phase live) {
    return Phase(_plan(_step, uint256(Phase.COMPLETE), Timelock.MIN_DELAY));
  }

  /// @dev The first call reads the live chain. Later (simulated) steps deploy the splitter in this
  /// VM if it has no code yet, so the plan can run the execute batch.
  function _step() internal returns (uint256) {
    if (_steps++ != 0) {
      address splitter = _splitterAddress();
      if (splitter.code.length == 0) {
        vm.prank(DEPLOYER.getDeployers()[0]);
        DEPLOYER.deploy(Splitter.SALT, _splitterInitCode());
        console2.log('[sim] splitter deployed in this VM at', splitter);
      }
    }
    Phase phase = _configure();
    require(phase != Phase.HELD, Held());
    return uint256(phase);
  }

  function _configure() internal returns (Phase) {
    _requireOpMainnet();
    _requireAuditedCode();
    _clearAlso();
    require(Splitter.FEE_MINTER != address(0), StagedConstant('FEE_MINTER'));
    address timelock = Cash.TIMELOCK;
    _requireCode('EtherFiTimelock', timelock);
    address splitter = _splitterAddress();
    console2.log('[info] TreasuryFeeSplitter (CREATE3):', splitter);
    bool deployed = splitter.code.length != 0;
    if (deployed) {
      _verifySplitter(splitter);
      _done('splitter deployed, code + parameters verified');
    } else {
      console2.log('[deploy] splitter has no code yet: run DeployTreasuryFeeSplitter deploy()');
    }

    address owner = _owner(Spokes.TREASURY_SPOKE);
    if (owner == splitter) {
      _clearNext();
      require(deployed, UnexpectedTreasuryOwner(owner));
      _checkAddr(
        'TREASURY_SPOKE.pendingOwner',
        Ownable2StepUpgradeable(Spokes.TREASURY_SPOKE).pendingOwner(),
        address(0)
      );
      (bool isMinter, uint32 minterDelay) = IAccessManager(Cash.ACCESS_MANAGER).hasRole(
        R.HUB_FEE_MINTER_ROLE,
        Splitter.FEE_MINTER
      );
      _checkBool('FEE_MINTER holds HUB_FEE_MINTER_ROLE', isMinter, true);
      _check('FEE_MINTER execution delay', minterDelay, 0);
      _assertNoMismatches('TreasurySpoke ownership + fee minter');
      console2.log(
        '=== COMPLETE: TreasurySpoke owned by the TreasuryFeeSplitter, FEE_MINTER seated ==='
      );
      return Phase.COMPLETE;
    }
    require(owner == timelock, UnexpectedTreasuryOwner(owner));

    GnosisTxBuilder.Tx[] memory txs = _handoverCalls(splitter);
    bytes32 id = _operationId(timelock, Timelock.OP_SALT_TREASURY_SPLITTER_HANDOVER, txs);
    TimelockController.OperationState state = TimelockController(payable(timelock))
      .getOperationState(id);
    // executed, yet the timelock owns the TreasurySpoke again: handed back, bump the salt
    require(state != TimelockController.OperationState.Done, OperationAlreadyExecuted(id));

    if (state == TimelockController.OperationState.Ready && !deployed) {
      _clearNext();
      _previewExecute(
        timelock,
        Cash.TIMELOCK_SAFE,
        NAME,
        Timelock.OP_SALT_TREASURY_SPLITTER_HANDOVER,
        txs
      );
      console2.log('[hold]', NAME, ': Ready, but the splitter has no code. Deploy it first');
      return Phase.HELD;
    }
    _driveOperation(
      timelock,
      Cash.TIMELOCK_SAFE,
      Cash.TIMELOCK_SAFE,
      NAME,
      Timelock.OP_SALT_TREASURY_SPLITTER_HANDOVER,
      Timelock.MIN_DELAY,
      txs
    );
    return Phase.HANDOVER;
  }

  /// @dev The operation's three calls, all sent by the timelock (role 102's admin is ADMIN_ROLE,
  /// held by the timelock).
  function _handoverCalls(
    address splitter
  ) internal pure returns (GnosisTxBuilder.Tx[] memory txs) {
    txs = new GnosisTxBuilder.Tx[](3);
    txs[0] = _transferOwnership(Spokes.TREASURY_SPOKE, splitter);
    txs[1] = _tx(
      splitter,
      abi.encodeCall(
        TreasuryFeeSplitter.executeOnTreasury,
        (abi.encodeCall(Ownable2Step.acceptOwnership, ()))
      ),
      'TreasuryFeeSplitter.executeOnTreasury(TreasurySpoke.acceptOwnership())'
    );
    txs[2] = _grantRole(R.HUB_FEE_MINTER_ROLE, Splitter.FEE_MINTER);
  }

  function _done(string memory what) internal pure {
    console2.log('[done]', what);
  }
}
