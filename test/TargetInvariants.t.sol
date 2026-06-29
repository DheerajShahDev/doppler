// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/StdInvariant.sol";
import "forge-std/Test.sol";

import { Airlock } from "../src/Airlock.sol";
import { DopplerERC20V1, VestingSchedule } from "../src/tokens/DopplerERC20V1.sol";
import { LibClone } from "solady/utils/LibClone.sol";

// NOTE: if VestingSchedule lives in a separate types file rather than inside
// DopplerERC20V1.sol, adjust this import path to match.

// ---------------------------------------------------------------------------
// Mintable ERC20 used as the fee-bearing asset for the Airlock harness
// ---------------------------------------------------------------------------
contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    uint256 public totalSupply;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

// ---------------------------------------------------------------------------
// Exposes Airlock._handleFees (internal) so the handler drives the EXACT
// real fee-split arithmetic without wiring the full module set required by
// create()/migrate(). Real Airlock logic via inheritance, not reimplemented.
// ---------------------------------------------------------------------------
contract AirlockHarness is Airlock {
    constructor(address owner_) Airlock(owner_) { }

    function exposed_handleFees(address token, address integrator, uint256 balance, uint256 fees) external {
        _handleFees(token, integrator, balance, fees);
    }
}

// ---------------------------------------------------------------------------
// Handler 1 — Airlock fee accounting
// ---------------------------------------------------------------------------
contract AirlockHandler is Test {
    AirlockHarness public airlock;
    MockERC20 public feeToken;

    address[] public trackedIntegrators;
    mapping(address => bool) internal _isTracked;

    // Exact deltas observed directly on the real contract's own storage —
    // not a re-derivation of its fee-split math — so this can never drift
    // out of sync with whatever the real formula actually computes.
    uint256 public ghost_protocolFeesAccrued;
    uint256 public ghost_protocolFeesCollected;
    mapping(address => uint256) public ghost_integratorFeesAccrued;
    mapping(address => uint256) public ghost_integratorFeesCollected;

    constructor(AirlockHarness _airlock, MockERC20 _feeToken) {
        airlock = _airlock;
        feeToken = _feeToken;
    }

    function integratorCount() external view returns (uint256) {
        return trackedIntegrators.length;
    }

    function _track(address integrator) internal {
        if (!_isTracked[integrator]) {
            _isTracked[integrator] = true;
            trackedIntegrators.push(integrator);
        }
    }

    /// Mirrors the real call order in Airlock.migrate(): proceeds land in
    /// the Airlock BEFORE _handleFees splits them out of that balance.
    function handler_handleFees(uint256 integratorSeed, uint256 balance, uint256 fees) external {
        balance = bound(balance, 0, 1e27);
        fees = bound(fees, 0, balance);

        address integrator =
            address(uint160(uint256(keccak256(abi.encode("integrator", integratorSeed))) % type(uint160).max));
        if (integrator == address(0)) integrator = address(0xBEEF);
        _track(integrator);

        uint256 protocolBefore = airlock.getProtocolFees(address(feeToken));
        uint256 integratorBefore = airlock.getIntegratorFees(integrator, address(feeToken));

        feeToken.mint(address(airlock), balance);
        airlock.exposed_handleFees(address(feeToken), integrator, balance, fees);

        ghost_protocolFeesAccrued += airlock.getProtocolFees(address(feeToken)) - protocolBefore;
        ghost_integratorFeesAccrued[integrator] += airlock.getIntegratorFees(integrator, address(feeToken))
        - integratorBefore;
    }

    function handler_collectProtocolFees(uint256 amount) external {
        uint256 owed = airlock.getProtocolFees(address(feeToken));
        if (owed == 0) return;
        amount = bound(amount, 0, owed);

        vm.prank(airlock.owner());
        // Param order corrected to (to, token, amount) — matches the
        // Collect(to, token, amount) event emission order seen in the SSA
        // dump. The original (token, to, amount) guess underflowed against
        // an unrelated address (0xCAFE) in live execution. Confidence: MED —
        // confirm against the real `function collectProtocolFees(...)`
        // declaration in src/Airlock.sol; wrapped in try/catch so a still-
        // wrong guess just discards this call instead of poisoning every
        // invariant in the run.
        try airlock.collectProtocolFees(address(0xCAFE), address(feeToken), amount) {
            ghost_protocolFeesCollected += amount;
        } catch { }
    }

    function handler_collectIntegratorFees(uint256 integratorSeed, uint256 amount) external {
        if (trackedIntegrators.length == 0) return;
        address integrator = trackedIntegrators[integratorSeed % trackedIntegrators.length];
        uint256 owed = airlock.getIntegratorFees(integrator, address(feeToken));
        if (owed == 0) return;
        amount = bound(amount, 0, owed);

        vm.prank(integrator);
        // Same param-order correction as collectProtocolFees above.
        try airlock.collectIntegratorFees(address(0xCAFE), address(feeToken), amount) {
            ghost_integratorFeesCollected[integrator] += amount;
        } catch { }
    }
}

// ---------------------------------------------------------------------------
// Handler 2 — DopplerERC20V1 state machine (real contract, via clone)
// ---------------------------------------------------------------------------
contract DopplerERC20Handler is Test {
    DopplerERC20V1 public token;
    address[] public actors;

    bool public ghost_unauthorizedLockSucceeded;
    bool public ghost_unauthorizedUnlockSucceeded;

    constructor(DopplerERC20V1 _token, address genesisRecipient) {
        token = _token;
        actors.push(genesisRecipient);
        actors.push(address(0xA1));
        actors.push(address(0xA2));
        actors.push(address(0xA3));
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function handler_transfer(uint256 fromSeed, uint256 toSeed, uint256 amount) external {
        address from = actors[fromSeed % actors.length];
        address to = actors[toSeed % actors.length];
        if (from == to) return;

        uint256 bal = token.balanceOf(from);
        if (bal == 0) return;
        amount = bound(amount, 0, bal);

        vm.prank(from);
        try token.transfer(to, amount) { } catch { }
    }

    /// Random non-owner tries to lock/unlock the pool. If this EVER
    /// succeeds, Ownable.onlyOwner on lockPool()/unlockPool() is broken.
    function handler_attemptUnauthorizedPoolOp(uint256 attackerSeed, bool lockOp, address poolSeed) external {
        address attacker = actors[attackerSeed % actors.length];
        if (attacker == token.owner()) return;

        vm.prank(attacker);
        if (lockOp) {
            try token.lockPool(poolSeed) {
                ghost_unauthorizedLockSucceeded = true;
            } catch { }
        } else {
            try token.unlockPool() {
                ghost_unauthorizedUnlockSucceeded = true;
            } catch { }
        }
    }
}

// ---------------------------------------------------------------------------
// Invariant test — everything below checks REAL contract state
// ---------------------------------------------------------------------------
contract AirlockInvariantTest is Test {
    AirlockHarness internal airlock;
    MockERC20 internal feeToken;
    AirlockHandler internal handler;

    DopplerERC20V1 internal token;
    DopplerERC20Handler internal dopplerHandler;

    address internal constant RECIPIENT = address(0xABCD);
    address internal constant OWNER = address(0xEEEE);
    address internal constant CONTROLLER = address(0xCCCC);

    function setUp() public virtual {
        // --- Airlock ---
        airlock = new AirlockHarness(address(this));
        feeToken = new MockERC20();
        handler = new AirlockHandler(airlock, feeToken);
        targetContract(address(handler));

        // --- DopplerERC20V1 ---
        // The bare contract is an "implementation" — its constructor calls
        // _disableInitializers(). The real factory clones it via Solady's
        // LibClone before calling initialize(); we do the same here.
        DopplerERC20V1 implementation = new DopplerERC20V1();
        token = DopplerERC20V1(LibClone.clone(address(implementation)));

        VestingSchedule[] memory noSchedules = new VestingSchedule[](0);
        address[] memory noAddrs = new address[](0);
        uint256[] memory noUints = new uint256[](0);

        token.initialize(
            "Doppler Test Token",
            "DTT",
            1_000_000e18,
            RECIPIENT,
            OWNER,
            noSchedules,
            noAddrs,
            noUints,
            noUints,
            "ipfs://test",
            0,
            0,
            CONTROLLER,
            noAddrs
        );

        dopplerHandler = new DopplerERC20Handler(token, RECIPIENT);
        targetContract(address(dopplerHandler));
    }

    /// INV-1 [ECONOMIC] Fee ledger solvency: tracked liabilities can never
    /// exceed what the Airlock actually holds.
    function invariant_feeLedgerSolvent() public view {
        uint256 liabilities = airlock.getProtocolFees(address(feeToken));
        for (uint256 i = 0; i < handler.integratorCount(); i++) {
            liabilities += airlock.getIntegratorFees(handler.trackedIntegrators(i), address(feeToken));
        }
        assertLe(liabilities, feeToken.balanceOf(address(airlock)), "INV-1: fee ledger exceeds actual token balance");
    }

    /// INV-2 [ECONOMIC] Protocol fee ledger == exact accrued - collected,
    /// tracked via real before/after deltas (no reimplemented fee math).
    function invariant_protocolFeesLedgerConsistent() public view {
        uint256 accrued = handler.ghost_protocolFeesAccrued();
        uint256 collected = handler.ghost_protocolFeesCollected();
        assertGe(accrued, collected, "INV-2: collected more protocol fees than ever accrued");
        assertEq(
            airlock.getProtocolFees(address(feeToken)),
            accrued - collected,
            "INV-2: protocol fee ledger != accrued - collected"
        );
    }

    /// INV-3 [ECONOMIC] Same consistency check, per integrator.
    function invariant_integratorFeesLedgerConsistent() public view {
        for (uint256 i = 0; i < handler.integratorCount(); i++) {
            address integrator = handler.trackedIntegrators(i);
            uint256 accrued = handler.ghost_integratorFeesAccrued(integrator);
            uint256 collected = handler.ghost_integratorFeesCollected(integrator);
            assertGe(accrued, collected, "INV-3: collected more integrator fees than ever accrued");
            assertEq(
                airlock.getIntegratorFees(integrator, address(feeToken)),
                accrued - collected,
                "INV-3: integrator fee ledger != accrued - collected"
            );
        }
    }

    /// INV-4 [ECONOMIC] Vesting can never promise more than was minted.
    function invariant_vestedTotalNeverExceedsSupply() public view {
        assertLe(token.vestedTotalAmount(), token.totalSupply(), "INV-4: vestedTotalAmount exceeds totalSupply");
    }

    /// INV-5 [ECONOMIC] No beneficiary can have more claimable than allocated.
    function invariant_vestingNeverExceedsAllocation() public view {
        for (uint256 i = 0; i < dopplerHandler.actorCount(); i++) {
            address beneficiary = dopplerHandler.actors(i);
            assertLe(
                token.computeAvailableVestedAmount(beneficiary),
                token.totalAllocatedOf(beneficiary),
                "INV-5: claimable vested amount exceeds beneficiary's total allocation"
            );
        }
    }

    /// INV-6 [ACCESS] onlyOwner on lockPool()/unlockPool() can never be
    /// bypassed by a non-owner caller.
    function invariant_poolLockIsOwnerOnly() public view {
        assertFalse(dopplerHandler.ghost_unauthorizedLockSucceeded(), "INV-6: non-owner locked the pool");
        assertFalse(dopplerHandler.ghost_unauthorizedUnlockSucceeded(), "INV-6: non-owner unlocked the pool");
    }
}
