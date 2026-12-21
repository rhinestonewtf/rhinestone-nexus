// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "../../../utils/NexusTest_Base.t.sol";
import { Initializable } from "../../../../../contracts/lib/Initializable.sol";
import { IModuleManager } from "../../../../../contracts/interfaces/base/IModuleManager.sol";

/// @notice Delegatecall target used to exercise a second `initializeAccount` payload that
///         reconfigures an already-initialized account WITHOUT going through the standard
///         bootstrap (so the sentinel-list re-init guard is not what stops it). Installs an
///         extra validator directly in the account's storage context.
contract AltConfigurator {
    function configure(address validator, bytes calldata data) external {
        // Runs via delegatecall from `_initializeAccount`, so address(this) is the account.
        // The self-call satisfies the account's onlyEntryPointOrSelf check.
        IModuleManager(address(this)).installModule(MODULE_TYPE_VALIDATOR, validator, data);
    }
}

/// @notice Performs the deploy + second `initializeAccount` in a SINGLE top-level call, so the
///         whole sequence shares one transaction (and one transient-storage context) regardless
///         of the test runner's `--isolate` mode. Without this, modelling the attack as two
///         separate top-level calls would let the guard pass as a tautology under `--isolate`.
contract SameTxAttacker {
    function deployThenReinit(NexusAccountFactory factory, bytes calldata initData, bytes32 salt, bytes calldata altInitData) external {
        address payable account = factory.createAccount(initData, salt);
        INexus(account).initializeAccount(altInitData);
    }

    /// @dev Same single-transaction sequence, but the second init is wrapped in try/catch so the
    ///      deployed account survives the reverting call — letting the caller assert post-state
    ///      (that no reconfiguration took effect), not just that the call reverted.
    function deployThenTryReinit(
        NexusAccountFactory factory,
        bytes calldata initData,
        bytes32 salt,
        bytes calldata altInitData
    )
        external
        returns (address payable account, bool reinitReverted)
    {
        account = factory.createAccount(initData, salt);
        try INexus(account).initializeAccount(altInitData) {
            reinitReverted = false;
        } catch {
            reinitReverted = true;
        }
    }
}

/// @title TestNexusAccountFactory_InitializationGuard
/// @notice Verifies that `initializeAccount` is single-use per account: the transient
///         initializable flag raised by the proxy constructor is consumed by the first
///         initialization, so any further initialization in the same transaction is rejected.
contract TestNexusAccountFactory_InitializationGuard is NexusTest_Base {
    Vm.Wallet internal user;
    bytes internal ownerInitData;
    bytes32 internal constant SALT = keccak256("0");

    function setUp() public {
        super.setupTestEnvironment();
        user = newWallet("user");
        vm.deal(user.addr, 1 ether);
        ownerInitData = abi.encodePacked(user.addr);
    }

    function _initData() internal view returns (bytes memory) {
        BootstrapConfig[] memory validators = BootstrapLib.createArrayConfig(address(VALIDATOR_MODULE), ownerInitData);
        BootstrapConfig memory hook = BootstrapLib.createSingleConfig(address(0), "");
        return abi.encode(
            address(BOOTSTRAPPER),
            abi.encodeCall(BOOTSTRAPPER.initNexusScoped, (validators, hook, RegistryConfig({ registry: REGISTRY, attesters: ATTESTERS, threshold: THRESHOLD })))
        );
    }

    /// @notice Baseline: a fresh deployment initializes exactly once and installs the configured validator.
    function test_Initialization_SucceedsOnDeployment() public {
        address payable account = FACTORY.createAccount(_initData(), SALT);
        assertTrue(
            IModuleManager(account).isModuleInstalled(MODULE_TYPE_VALIDATOR, address(VALIDATOR_MODULE), ""),
            "configured validator should be installed after first initialization"
        );
    }

    /// @notice A second initialization in the same transaction, re-using the standard bootstrap, is rejected.
    function test_Initialization_RevertsOnRepeat_StandardBootstrap() public {
        SameTxAttacker attacker = new SameTxAttacker();
        vm.expectRevert(Initializable.NotInitializable.selector);
        attacker.deployThenReinit(FACTORY, _initData(), SALT, _initData());
    }

    /// @notice The important case: a second initialization in the same transaction using an
    ///         alternate configurator (which bypasses the bootstrap's sentinel re-init guard and
    ///         would otherwise install an unrelated validator on the freshly deployed account) is
    ///         rejected before any reconfiguration can run, and no extra validator is installed.
    function test_Initialization_RevertsOnRepeat_AlternateConfigurator() public {
        // On the pre-fix code this second init succeeds and installs otherValidator (the test
        // registry is a no-op, so the unattested module is not rejected). The flaw being guarded
        // is that the second initializeAccount is reachable at all — independent of the registry.
        AltConfigurator configurator = new AltConfigurator();
        MockValidator otherValidator = new MockValidator();

        bytes memory altInitData =
            abi.encode(address(configurator), abi.encodeCall(AltConfigurator.configure, (address(otherValidator), abi.encodePacked(makeAddr("attacker")))));

        // Catch the revert inside the single deploy tx so the account persists and its post-state
        // can be asserted: the second init must revert AND leave no extra validator installed.
        SameTxAttacker attacker = new SameTxAttacker();
        (address payable account, bool reinitReverted) = attacker.deployThenTryReinit(FACTORY, _initData(), SALT, altInitData);

        assertTrue(reinitReverted, "second initialization must revert");
        assertFalse(
            IModuleManager(account).isModuleInstalled(MODULE_TYPE_VALIDATOR, address(otherValidator), ""),
            "no extra validator should be installed on the deployed account"
        );
    }
}
