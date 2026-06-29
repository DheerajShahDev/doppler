// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";

import { IHooks } from "@v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "@v4-core/interfaces/IPoolManager.sol";
import { TickMath } from "@v4-core/libraries/TickMath.sol";
import { PoolKey } from "@v4-core/types/PoolKey.sol";

import { Curve, Multicurve } from "src/libraries/Multicurve.sol";
import { TickNotAligned } from "src/libraries/TickLibrary.sol";
import { StreamableFeesLockerV2 } from "src/lockers/StreamableFeesLockerV2.sol";
import { BeneficiaryData } from "src/types/BeneficiaryData.sol";
import { WAD } from "src/types/Wad.sol";

// Your repo currently keeps this migrator under legacy/src.
// This is still the real UniswapV4MulticurveMigrator code path.
import { UniswapV4MulticurveMigrator } from "legacy/src/migrators/UniswapV4MulticurveMigrator.sol";

contract AirlockMock {
    address public owner;

    constructor(address owner_) {
        owner = owner_;
    }
}

contract MockERC20 {
    string public name;
    string public symbol;
    uint8 public decimals = 18;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory name_, string memory symbol_) {
        name = name_;
        symbol = symbol_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "BALANCE");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOf[from] >= amount, "BALANCE");
        require(allowance[from][msg.sender] >= amount, "ALLOWANCE");

        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;

        return true;
    }
}

contract MockPoolManager {
    event InitializeCalled(PoolKey key, uint160 sqrtPriceX96, int24 returnedTick);

    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick) {
        tick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
        emit InitializeCalled(key, sqrtPriceX96, tick);
    }
}

contract MulticurveHarness {
    function adjust(
        Curve[] memory curves,
        int24 offset,
        int24 tickSpacing,
        bool isToken0
    ) external pure returns (Curve[] memory adjustedCurves, int24 lowerTickBoundary, int24 upperTickBoundary) {
        return Multicurve.adjustCurves(curves, offset, tickSpacing, isToken0);
    }
}

contract NonAlignedFarTickMigrationDoSPoC is Test {
    int24 internal constant TICK_SPACING = 200;
    int24 internal constant FAR_TICK_NON_ALIGNED = 199;
    int24 internal constant FAR_TICK_ALIGNED = 200;

    address internal owner = makeAddr("owner");
    address internal recipient = makeAddr("recipient");

    AirlockMock internal airlock;
    MockPoolManager internal poolManager;
    MulticurveHarness internal harness;

    MockERC20 internal tokenA;
    MockERC20 internal tokenB;

    address internal token0;
    address internal token1;

    UniswapV4MulticurveMigrator internal migrator;

    function setUp() public {
        airlock = new AirlockMock(owner);
        poolManager = new MockPoolManager();
        harness = new MulticurveHarness();

        tokenA = new MockERC20("Token A", "TKA");
        tokenB = new MockERC20("Token B", "TKB");

        token0 = address(tokenA) < address(tokenB) ? address(tokenA) : address(tokenB);
        token1 = address(tokenA) < address(tokenB) ? address(tokenB) : address(tokenA);

        migrator = new UniswapV4MulticurveMigrator(
            address(airlock), IPoolManager(address(poolManager)), IHooks(address(0)), StreamableFeesLockerV2(payable(address(0)))
        );

        BeneficiaryData[] memory beneficiaries = new BeneficiaryData[](1);
        beneficiaries[0] = BeneficiaryData({ beneficiary: owner, shares: uint96(WAD) });

        bytes memory migratorData = abi.encode(
            uint24(0), // fee
            TICK_SPACING, // tickSpacing
            uint32(30 days), // lockDuration
            beneficiaries,
            _validCreateTimeCurves()
        );

        // Airlock initializes the migrator.
        vm.prank(address(airlock));
        migrator.initialize(token0, token1, migratorData);

        // Give the migrator balances so the revert is not caused by empty balances.
        MockERC20(token0).mint(address(migrator), 100 ether);
        MockERC20(token1).mint(address(migrator), 100 ether);
    }

    function test_nonAlignedFarTick_isReachableAtCreate_butBricksMigration() public {
        Curve[] memory curves = _validCreateTimeCurves();

        // -----------------------------
        // CREATE / INITIALIZER SIDE
        // -----------------------------
        //
        // This mirrors the initializer's create-time condition:
        // adjusted at offset 0, then farTick only checked for reachability.
        //
        // Curve is [0, 1000], tickSpacing = 200.
        // farTick = 199 is inside [0, 1000), so it is reachable.
        // But farTick is not aligned to 200.

        (Curve[] memory adjustedCurves, int24 lowerTickBoundary, int24 upperTickBoundary) =
            harness.adjust(curves, 0, TICK_SPACING, true);

        emit log_string("========== CREATE SIDE ==========");
        emit log_named_int("tickSpacing", TICK_SPACING);
        emit log_named_int("curveLower", adjustedCurves[0].tickLower);
        emit log_named_int("curveUpper", adjustedCurves[0].tickUpper);
        emit log_named_int("lowerTickBoundary", lowerTickBoundary);
        emit log_named_int("upperTickBoundary", upperTickBoundary);
        emit log_named_int("nonAlignedFarTick", FAR_TICK_NON_ALIGNED);
        emit log_named_int("farTickModuloTickSpacing", FAR_TICK_NON_ALIGNED % TICK_SPACING);

        assertEq(lowerTickBoundary, 0);
        assertEq(upperTickBoundary, 1000);

        // This is the exact reachability condition for the token0 branch:
        // farTick >= startTick && farTick < upperTickBoundary.
        assertTrue(FAR_TICK_NON_ALIGNED >= lowerTickBoundary);
        assertTrue(FAR_TICK_NON_ALIGNED < upperTickBoundary);

        // The missing validation:
        // farTick should have been required to be tickSpacing-aligned,
        // because migrator later uses it as an offset.
        assertTrue(FAR_TICK_NON_ALIGNED % TICK_SPACING != 0);

        // -----------------------------
        // MIGRATION SIDE
        // -----------------------------
        //
        // exitLiquidity returns sqrtPriceX96 at farTick.
        // Migrator converts it back to offset = farTick.
        // Multicurve.adjustCurves(offset=199, tickSpacing=200) reverts.

        uint160 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(FAR_TICK_NON_ALIGNED);
        int24 derivedOffset = TickMath.getTickAtSqrtPrice(sqrtPriceX96);

        emit log_string("========== MIGRATION SIDE ==========");
        emit log_named_int("derivedOffsetFromSqrtPrice", derivedOffset);
        emit log_named_uint("token0BalanceInMigrator", MockERC20(token0).balanceOf(address(migrator)));
        emit log_named_uint("token1BalanceInMigrator", MockERC20(token1).balanceOf(address(migrator)));

        assertEq(derivedOffset, FAR_TICK_NON_ALIGNED);

        vm.prank(address(airlock));
        vm.expectRevert(abi.encodeWithSelector(TickNotAligned.selector, FAR_TICK_NON_ALIGNED));
        migrator.migrate(sqrtPriceX96, token0, token1, recipient);
    }

    function test_directMulticurveAdjustment_nonAlignedOffsetReverts() public {
        Curve[] memory curves = _validCreateTimeCurves();

        emit log_string("========== DIRECT MULTICURVE CHECK ==========");
        emit log_named_int("offset", FAR_TICK_NON_ALIGNED);
        emit log_named_int("tickSpacing", TICK_SPACING);

        // Migrator uses !isToken0 during migration.
        // Since our asset is token0, migration-side adjustment uses false.
        vm.expectRevert(abi.encodeWithSelector(TickNotAligned.selector, FAR_TICK_NON_ALIGNED));
        harness.adjust(curves, FAR_TICK_NON_ALIGNED, TICK_SPACING, false);
    }

    function test_control_alignedFarTickDoesNotFailOffsetAlignment() public {
        Curve[] memory curves = _validCreateTimeCurves();

        emit log_string("========== CONTROL ==========");
        emit log_named_int("alignedOffset", FAR_TICK_ALIGNED);
        emit log_named_int("tickSpacing", TICK_SPACING);

        // Same curve, same tickSpacing, but aligned offset.
        // This proves the failure is specifically the non-aligned migration offset.
        (Curve[] memory adjustedCurves, int24 lowerTickBoundary, int24 upperTickBoundary) =
            harness.adjust(curves, FAR_TICK_ALIGNED, TICK_SPACING, false);

        emit log_named_int("adjustedLower", adjustedCurves[0].tickLower);
        emit log_named_int("adjustedUpper", adjustedCurves[0].tickUpper);
        emit log_named_int("lowerTickBoundary", lowerTickBoundary);
        emit log_named_int("upperTickBoundary", upperTickBoundary);

        assertEq(FAR_TICK_ALIGNED % TICK_SPACING, 0);
    }

    function _validCreateTimeCurves() internal pure returns (Curve[] memory curves) {
        curves = new Curve[](1);

        // Valid at create time:
        // - tickLower aligned to 200
        // - tickUpper aligned to 200
        // - ordered
        // - one position
        // - full WAD share
        //
        // farTick=199 sits inside this valid range but is not aligned.
        curves[0] = Curve({ tickLower: 0, tickUpper: 1000, numPositions: 1, shares: uint96(WAD) });
    }
}
