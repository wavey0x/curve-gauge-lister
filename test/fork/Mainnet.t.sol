// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "../Test.sol";
import {CurveGaugeLister} from "../../contracts/CurveGaugeLister.sol";
import {GaugeControllerAdmin} from "../../contracts/GaugeControllerAdmin.sol";
import {
    IERC20,
    IGaugeValidator,
    ILiquidityGauge,
    IFeeDistributor,
    IVotium,
    ICampaignRemoteManager
} from "../../contracts/Interfaces.sol";

interface IToken {
    function balanceOf(address) external view returns (uint256);
    function allowance(address, address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IController {
    function admin() external view returns (address);
    function gauge_types(address) external view returns (int128);
    function get_gauge_weight(address) external view returns (uint256);
    function n_gauge_types() external view returns (int128);
    function add_gauge(address, int128, uint256) external;
    function add_type(string calldata, uint256) external;
    function commit_transfer_ownership(address) external;
    function apply_transfer_ownership() external;
}

interface IMainnetFeeDistributor is IFeeDistributor {
    function admin() external view returns (address);
    function token_last_balance() external view returns (uint256);
    function tokens_per_week(uint256 week) external view returns (uint256);
    function toggle_allow_checkpoint_token() external;
    function kill_me() external;
}

interface IVotiumFees {
    function platformFee() external view returns (uint256);
    function feeAddress() external view returns (address);
}

interface IGaugeKiller {
    function set_killed(address gauge) external;
}

/// @notice The whole system against the real mainnet contracts at a pinned
/// block: controller, validator, crvUSD, FeeDistributor, Votium and the
/// VoteMarket bridge. Nothing is mocked; governance is impersonated.
contract MainnetForkTest is Test {
    uint256 internal constant FORK_BLOCK = 26_401_019;

    address internal constant DAO = 0x40907540d8a6C65c637785e8f8B742ae6b0b9968;
    IController internal constant controller = IController(0x2F50D538606Fa9EDD2B11E2446BEb18C9D5846bB);
    IToken internal constant crvUSD = IToken(0xf939E0A03FB07F59A73314E73794Be0E57ac1b4E);
    IMainnetFeeDistributor internal constant feeDistributor =
        IMainnetFeeDistributor(0xD16d5eC345Dd86Fb63C6a9C43c517210F1027914);
    address internal constant VALIDATOR = 0x888888c34a46d0b2A34e9204e5273208E670e784;
    address internal constant VOTIUM = 0x63942E31E98f1833A234077f47880A66136a2D1e;
    address internal constant CAMPAIGN_REMOTE_MANAGER = 0x53aD4Cd1F1e52DD02aa9FC4A8250A1b74F351CA2;
    address internal constant VOTEMARKET = 0x8c2c5A295450DDFf4CB360cA73FCCC12243D14D9;
    /// @dev Where the bridge locks crvUSD that it has sent to Arbitrum.
    address internal constant BRIDGE_VAULT = 0x96006425Da428E45c282008b00004a00002B345e;

    /// @dev Factory gauges the validator accepts and the controller does not have yet.
    address internal constant GAUGE = 0x9f96B45A2ea3Fea791513aa3A7921d474105B23e;
    address internal constant OTHER_GAUGE = 0xfB389aCa09ddC676fC9D5aC3cfD2Cd133bf44E19;
    /// @dev Curve's emergency DAO kills gauges through the factory's owner proxy.
    address internal constant EMERGENCY_DAO = 0x467947EE34aF926cF1DCac093870f613C96B1E0c;
    address internal constant GAUGE_OWNER_PROXY = 0xeDA0108D5bB8cdE2ba4A59E22F3Ed5d211C77187;
    address internal constant CRVUSD_HOLDER = 0x0655977FEb2f289A4aB78af67BAB0d17aAb84367;

    uint256 internal constant FEE = 10_000e18;
    uint256 internal constant TRANCHE = 2_500e18;
    uint256 internal constant TO_VOTIUM = 1_625e18;
    uint256 internal constant TO_VOTEMARKET = 875e18;

    address internal payer = makeAddr("payer");
    address internal keeper = makeAddr("keeper");

    GaugeControllerAdmin internal router;
    CurveGaugeLister internal lister;

    function setUp() public {
        vm.createSelectFork(vm.envString("MAINNET_RPC_URL"), FORK_BLOCK);

        router = new GaugeControllerAdmin(address(controller), DAO);
        lister = new CurveGaugeLister(
            IERC20(address(crvUSD)),
            router,
            IGaugeValidator(VALIDATOR),
            address(feeDistributor),
            IVotium(VOTIUM),
            6_500,
            ICampaignRemoteManager(CAMPAIGN_REMOTE_MANAGER),
            VOTEMARKET,
            DAO
        );

        // The three governance actions that install the system.
        vm.startPrank(DAO);
        controller.commit_transfer_ownership(address(router));
        controller.apply_transfer_ownership();
        router.setAdder(address(lister), true);
        vm.stopPrank();

        vm.prank(CRVUSD_HOLDER);
        crvUSD.transfer(payer, FEE);
        vm.prank(payer);
        crvUSD.approve(address(lister), FEE);
        vm.deal(keeper, 1 ether);
    }

    function _list() internal {
        vm.prank(payer);
        lister.list(GAUGE);
    }

    function _kill() internal {
        vm.prank(EMERGENCY_DAO);
        IGaugeKiller(GAUGE_OWNER_PROXY).set_killed(GAUGE);
        assertTrue(ILiquidityGauge(GAUGE).is_killed(), "gauge killed");
    }

    function test_list_addsARealGaugeWithNoWeight() public {
        _list();
        assertEq(uint256(int256(controller.gauge_types(GAUGE))), 0, "gauge type");
        assertEq(controller.get_gauge_weight(GAUGE), 0, "no initial weight");
        assertEq(crvUSD.balanceOf(address(lister)), FEE, "fee held");
        assertEq(crvUSD.balanceOf(payer), 0, "fee paid");
    }

    function test_list_rejectsWhatTheValidatorDoesNotTrust() public {
        vm.startPrank(payer);
        vm.expectRevert(CurveGaugeLister.UntrustedGauge.selector);
        lister.list(makeAddr("not a contract"));
        vm.expectRevert(CurveGaugeLister.UntrustedGauge.selector);
        lister.list(address(crvUSD));
        vm.stopPrank();
    }

    function test_list_rejectsAGaugeTheControllerAlreadyHas() public {
        vm.prank(DAO);
        router.execute(abi.encodeCall(controller.add_gauge, (GAUGE, 0, 0)));
        vm.prank(payer);
        vm.expectRevert();
        lister.list(GAUGE);
    }

    function test_list_rejectsKilledGaugeBeforeCollectingFee() public {
        _kill();
        assertTrue(IGaugeValidator(VALIDATOR).validateGauge(GAUGE), "factory still trusted");
        vm.startPrank(payer);
        crvUSD.approve(address(lister), 0);
        vm.expectRevert(CurveGaugeLister.GaugeKilled.selector);
        lister.list(GAUGE);
        vm.stopPrank();
        assertEq(crvUSD.balanceOf(payer), FEE, "payer kept fee");
        (uint256 listedAt,) = lister.listings(GAUGE);
        assertEq(listedAt, 0, "no listing");
        vm.expectRevert();
        controller.gauge_types(GAUGE);
    }

    function test_settle_fundsVotiumAndVoteMarket() public {
        _list();
        vm.warp(block.timestamp + 1 weeks);

        address votiumFeeAddress = IVotiumFees(VOTIUM).feeAddress();
        uint256 votiumFee = TO_VOTIUM * IVotiumFees(VOTIUM).platformFee() / 10_000;
        uint256 votiumBefore = crvUSD.balanceOf(VOTIUM);
        uint256 votiumFeesBefore = crvUSD.balanceOf(votiumFeeAddress);
        uint256 bridgedBefore = crvUSD.balanceOf(BRIDGE_VAULT);

        vm.prank(keeper);
        lister.settle{value: 0.01 ether}(GAUGE);

        assertEq(crvUSD.balanceOf(VOTIUM) - votiumBefore, TO_VOTIUM - votiumFee, "votium incentive");
        assertEq(crvUSD.balanceOf(votiumFeeAddress) - votiumFeesBefore, votiumFee, "votium platform fee");
        assertEq(crvUSD.balanceOf(BRIDGE_VAULT) - bridgedBefore, TO_VOTEMARKET, "bridged to votemarket");
        assertEq(crvUSD.balanceOf(address(lister)), FEE - TRANCHE, "escrow left");
        assertEq(crvUSD.allowance(address(lister), VOTIUM), 0, "no votium allowance left");
        assertEq(crvUSD.allowance(address(lister), CAMPAIGN_REMOTE_MANAGER), 0, "no bridge allowance left");

        // The caller paid the real bridge fee and got the rest back.
        uint256 bridgeFee = 1 ether - keeper.balance;
        assertTrue(bridgeFee > 0 && bridgeFee < 0.002 ether, "bridge fee");
        assertEq(address(lister).balance, 0, "lister keeps no ETH");
    }

    function test_settle_paysTheWholeFeeInOneCatchUp() public {
        _list();
        vm.warp(block.timestamp + 4 weeks);
        uint256 bridgedBefore = crvUSD.balanceOf(BRIDGE_VAULT);

        vm.prank(keeper);
        lister.settle{value: 0.01 ether}(GAUGE);

        assertEq(crvUSD.balanceOf(address(lister)), 0, "escrow empty");
        assertEq(crvUSD.balanceOf(BRIDGE_VAULT) - bridgedBefore, 4 * TO_VOTEMARKET, "bridged to votemarket");
    }

    function test_settle_revertsWithoutTheBridgeFee() public {
        _list();
        vm.warp(block.timestamp + 1 weeks);
        vm.prank(keeper);
        vm.expectRevert();
        lister.settle(GAUGE);
        assertEq(crvUSD.balanceOf(address(lister)), FEE, "escrow intact");
    }

    function test_kill_forfeitsToTheFeeDistributor() public {
        _list();
        vm.warp(block.timestamp + 1 weeks);
        vm.prank(keeper);
        lister.settle{value: 0.01 ether}(GAUGE);

        // Public checkpointing is still in cooldown at exactly one day.
        vm.prank(feeDistributor.admin());
        feeDistributor.checkpoint_token();
        assertEq(feeDistributor.last_token_time(), block.timestamp, "cooldown running");
        vm.warp(block.timestamp + 1 days);

        _kill();
        uint256 week = block.timestamp / 1 weeks * 1 weeks;
        uint256 allocatedBefore = feeDistributor.tokens_per_week(week);
        uint256 before = crvUSD.balanceOf(address(feeDistributor));
        vm.prank(keeper);
        lister.settle(GAUGE);
        assertEq(crvUSD.balanceOf(address(feeDistributor)) - before, FEE - TRANCHE, "remainder forfeited");
        assertEq(crvUSD.balanceOf(address(lister)), 0, "escrow empty");

        // The distributor counts the forfeited crvUSD at its next checkpoint.
        vm.warp(block.timestamp + 1);
        feeDistributor.checkpoint_token();
        assertEq(feeDistributor.token_last_balance(), crvUSD.balanceOf(address(feeDistributor)), "accounted");
        assertEq(feeDistributor.tokens_per_week(week) - allocatedBefore, FEE - TRANCHE, "allocated to veCRV");
    }

    function _assertForfeitureBlocked() internal {
        uint256 before = crvUSD.balanceOf(address(feeDistributor));
        vm.prank(keeper);
        vm.expectRevert(CurveGaugeLister.FeeDistributorUnavailable.selector);
        lister.settle(GAUGE);
        (, uint256 escrow) = lister.listings(GAUGE);
        assertEq(escrow, FEE, "listing keeps its escrow");
        assertEq(crvUSD.balanceOf(address(lister)), FEE, "lister keeps its crvUSD");
        assertEq(crvUSD.balanceOf(address(feeDistributor)), before, "no transfer");
    }

    function test_expiry_keepsEscrowWhenDistributorIsKilled() public {
        _list();
        vm.warp(block.timestamp + 12 weeks);
        vm.prank(feeDistributor.admin());
        feeDistributor.kill_me();
        _assertForfeitureBlocked();
    }

    function test_kill_waitsForPublicCheckpointingThenAllocates() public {
        _list();
        _kill();
        uint256 week = (block.timestamp / 1 weeks + 1) * 1 weeks;
        vm.warp(week);
        address admin = feeDistributor.admin();
        vm.startPrank(admin);
        feeDistributor.checkpoint_token();
        feeDistributor.toggle_allow_checkpoint_token();
        vm.stopPrank();
        _assertForfeitureBlocked();

        vm.prank(admin);
        feeDistributor.toggle_allow_checkpoint_token();
        vm.warp(week + 1 days + 1);
        uint256 before = feeDistributor.tokens_per_week(week);
        vm.prank(keeper);
        lister.settle(GAUGE);
        assertEq(feeDistributor.tokens_per_week(week) - before, FEE, "whole fee allocated during settle");
    }

    function test_expiry_allocatesAllTwentyWeeksAtTheCoverageLimit() public {
        _list();
        uint256 firstWeek = (block.timestamp / 1 weeks + 1) * 1 weeks;
        vm.warp(firstWeek);
        vm.prank(feeDistributor.admin());
        feeDistributor.checkpoint_token();

        vm.warp(firstWeek + 20 weeks);
        vm.prank(keeper);
        lister.settle(GAUGE);
        for (uint256 i = 0; i < 20; ++i) {
            assertEq(feeDistributor.tokens_per_week(firstWeek + i * 1 weeks), FEE / 20, "weekly allocation");
        }
    }

    function test_expiry_retriesAfterStaleCheckpointIsRefreshed() public {
        _list();
        vm.prank(feeDistributor.admin());
        feeDistributor.checkpoint_token();
        uint256 firstWeek = feeDistributor.last_token_time() / 1 weeks * 1 weeks;
        vm.warp(firstWeek + 20 weeks + 1);
        _assertForfeitureBlocked();

        feeDistributor.checkpoint_token();
        uint256 week = block.timestamp / 1 weeks * 1 weeks;
        uint256 before = feeDistributor.tokens_per_week(week);
        vm.prank(keeper);
        lister.settle(GAUGE);
        vm.warp(block.timestamp + 1 days + 1);
        feeDistributor.checkpoint_token();
        assertEq(feeDistributor.tokens_per_week(week) - before, FEE, "whole fee allocated after retry");
    }

    function test_dao_keepsFullControlOfTheController() public {
        int128 types = controller.n_gauge_types();
        vm.startPrank(DAO);
        router.execute(abi.encodeCall(controller.add_gauge, (OTHER_GAUGE, 0, 1e18)));
        router.execute(abi.encodeCall(controller.add_type, ("New type", 1e18)));
        vm.stopPrank();
        assertEq(controller.get_gauge_weight(OTHER_GAUGE), 1e18, "weight chosen by the DAO");
        assertEq(uint256(int256(controller.n_gauge_types())), uint256(int256(types)) + 1, "type added");
    }

    function test_dao_canStopListingsAndTakeAdminBack() public {
        vm.prank(DAO);
        router.setAdder(address(lister), false);
        vm.prank(payer);
        vm.expectRevert(GaugeControllerAdmin.NotAdder.selector);
        lister.list(GAUGE);

        vm.startPrank(DAO);
        router.execute(abi.encodeCall(controller.commit_transfer_ownership, (DAO)));
        router.execute(abi.encodeCall(controller.apply_transfer_ownership, ()));
        assertEq(controller.admin(), DAO, "admin returned");
        controller.add_gauge(GAUGE, 0, 0);
        vm.stopPrank();
    }
}
