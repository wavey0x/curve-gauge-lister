// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "../Test.sol";
import {CurveGaugeLister} from "../../contracts/CurveGaugeLister.sol";
import {GaugeControllerAdmin} from "../../contracts/GaugeControllerAdmin.sol";
import {IGaugeValidator, ILiquidityGauge, IFeeDistributor} from "../../contracts/Interfaces.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {Mainnet} from "../../script/Mainnet.sol";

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

interface IKillableGauge {
    function factory() external view returns (address);
    function set_killed(bool killed) external;
}

interface IOwned {
    function owner() external view returns (address);
}

interface IAdministered {
    function admin() external view returns (address);
}

interface IVoteMarketWhitelist {
    function setPlatformWhitelist(address platform, bool whitelisted) external;
}

interface IVoting {
    function voteTime() external view returns (uint64);
    function newVote(bytes calldata script, string calldata metadata, bool castVote, bool executesIfDecided)
        external
        returns (uint256 voteId);
    function vote(uint256 voteId, bool inFavor, bool executesIfDecided) external;
    function executeVote(uint256 voteId) external;
}

/// @notice The whole system against the real mainnet contracts at a pinned
/// block: controller, validator, crvUSD, FeeDistributor, Votium, the
/// VoteMarket bridge and the DAO's Voting app. Every test starts from the
/// deployment script and a real install vote. Later DAO actions are
/// impersonated.
contract MainnetForkTest is Test {
    uint256 internal constant FORK_BLOCK = 26_401_019;

    address internal constant DAO = Mainnet.DAO;
    IController internal constant controller = IController(Mainnet.CONTROLLER);
    IToken internal constant crvUSD = IToken(Mainnet.CRVUSD);
    IMainnetFeeDistributor internal constant feeDistributor = IMainnetFeeDistributor(Mainnet.FEE_DISTRIBUTOR);
    IVoting internal constant voting = IVoting(Mainnet.VOTING);
    address internal constant VALIDATOR = Mainnet.VALIDATOR;
    address internal constant VOTIUM = Mainnet.VOTIUM;
    address internal constant CAMPAIGN_REMOTE_MANAGER = Mainnet.CAMPAIGN_REMOTE_MANAGER;
    /// @dev Where the bridge locks crvUSD that it has sent to Arbitrum.
    address internal constant BRIDGE_VAULT = 0x96006425Da428E45c282008b00004a00002B345e;
    /// @dev Convex's veCRV voter. It holds 54% of veCRV at the pinned block,
    /// enough to create and pass a DAO vote on its own.
    address internal constant CONVEX_VOTER = 0x989AEb4d175e16225E39E87d0D97A3360524AD80;

    /// @dev Gauges the validator accepts and the controller does not have yet.
    /// GAUGE is from the stableswap-ng factory.
    address internal constant GAUGE = 0x9f96B45A2ea3Fea791513aa3A7921d474105B23e;
    address internal constant OTHER_GAUGE = 0xfB389aCa09ddC676fC9D5aC3cfD2Cd133bf44E19;
    /// @dev A root gauge: the mainnet end of a gauge for an Arbitrum pool.
    address internal constant ROOT_GAUGE = 0x4eD2ea51f31e226567D63cf009051E6e81c0aF97;
    address internal constant ROOT_GAUGE_FACTORY = 0xabC000d88f23Bb45525E447528DBF656A9D55bf5;
    /// @dev The gauge of a LlamaLend lending vault.
    address internal constant VAULT_GAUGE = 0x173c8B67823a4F7d80cB4D2B4ef375c2137d70cd;
    address internal constant LLAMALEND_FACTORY = 0xeA6876DDE9e3467564acBeE1Ed5bac88783205E0;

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

        // The mainnet DAO address stands in for the Arbitrum campaign manager.
        Deploy script = new Deploy();
        bytes memory voteScript;
        (router, lister, voteScript) = script.deploy(6_500, DAO);
        _passVote(voteScript);

        vm.prank(CRVUSD_HOLDER);
        crvUSD.transfer(payer, FEE);
        vm.prank(payer);
        crvUSD.approve(address(lister), FEE);
        vm.deal(keeper, 1 ether);
    }

    /// @dev Create the vote, vote for it, wait out the voting period and
    /// execute it, all through the DAO's real Voting app and Agent.
    function _passVote(bytes memory script) internal {
        vm.startPrank(CONVEX_VOTER);
        uint256 voteId = voting.newVote(script, "Install the gauge lister", false, false);
        voting.vote(voteId, true, false);
        vm.stopPrank();
        vm.warp(block.timestamp + voting.voteTime() + 1);
        voting.executeVote(voteId);
    }

    function _list() internal {
        vm.prank(payer);
        lister.list(GAUGE);
    }

    function test_install_vote() public view {
        assertEq(controller.admin(), address(router), "router is controller admin");
        assertTrue(router.isAdder(address(lister)), "lister may add gauges");
    }

    function test_install_directAdminCallsNowFail() public {
        vm.prank(DAO);
        vm.expectRevert();
        controller.add_gauge(GAUGE, 0, 0);
    }

    function test_deploy_checksDependencies() public {
        // The controller now belongs to the router, so a second deployment
        // is refused before it deploys anything.
        Deploy script = new Deploy();
        vm.expectRevert(bytes("controller admin is not the DAO"));
        script.deploy(6_500, DAO);
    }

    /// @dev Undo the install so a second deployment can be checked.
    function _returnAdminToDao() internal {
        vm.startPrank(address(router));
        controller.commit_transfer_ownership(DAO);
        controller.apply_transfer_ownership();
        vm.stopPrank();
    }

    function test_deploy_rejectsBadParameters() public {
        _returnAdminToDao();
        Deploy script = new Deploy();
        vm.expectRevert(bytes("Votium share above 100%"));
        script.deploy(10_001, DAO);
        vm.expectRevert(bytes("no campaign manager"));
        script.deploy(6_500, address(0));
    }

    /// @dev Stake DAO has since taken this VoteMarket off the bridge's
    /// whitelist, as here. A lister that pays VoteMarket is then refused; a
    /// Votium-only lister never calls the bridge and still deploys.
    function test_deploy_checksOnlyTheVenuesItPays() public {
        _returnAdminToDao();
        vm.prank(IOwned(CAMPAIGN_REMOTE_MANAGER).owner());
        IVoteMarketWhitelist(CAMPAIGN_REMOTE_MANAGER).setPlatformWhitelist(Mainnet.VOTEMARKET, false);

        Deploy script = new Deploy();
        vm.expectRevert(bytes("VoteMarket is not whitelisted"));
        script.deploy(6_500, DAO);
        (, CurveGaugeLister votiumOnly,) = script.deploy(10_000, DAO);
        assertEq(votiumOnly.votiumBps(), 10_000, "Votium-only lister deployed");
    }

    // ------------------------------------------------------- other gauge kinds

    function test_rootGauge_listSettleKill() public {
        assertEq(IKillableGauge(ROOT_GAUGE).factory(), ROOT_GAUGE_FACTORY, "root gauge factory");
        _listSettleKill(ROOT_GAUGE, IOwned(ROOT_GAUGE_FACTORY).owner());
    }

    function test_vaultGauge_listSettleKill() public {
        assertEq(IKillableGauge(VAULT_GAUGE).factory(), LLAMALEND_FACTORY, "LlamaLend factory");
        _listSettleKill(VAULT_GAUGE, IAdministered(LLAMALEND_FACTORY).admin());
    }

    /// @dev List `gauge`, pay its first tranche to both venues, then have its
    /// factory's kill authority kill it and forfeit the rest.
    function _listSettleKill(address gauge, address killer) internal {
        assertTrue(IGaugeValidator(VALIDATOR).validateGauge(gauge), "validator accepts the gauge");
        vm.prank(payer);
        lister.list(gauge);
        assertEq(uint256(int256(controller.gauge_types(gauge))), 0, "added as type 0");
        assertEq(controller.get_gauge_weight(gauge), 0, "no initial weight");

        vm.warp(block.timestamp + 1 weeks);
        uint256 votiumFee = TO_VOTIUM * IVotiumFees(VOTIUM).platformFee() / 10_000;
        uint256 votiumBefore = crvUSD.balanceOf(VOTIUM);
        uint256 bridgedBefore = crvUSD.balanceOf(BRIDGE_VAULT);
        vm.prank(keeper);
        lister.settle{value: 0.01 ether}(gauge);
        assertEq(crvUSD.balanceOf(VOTIUM) - votiumBefore, TO_VOTIUM - votiumFee, "votium incentive");
        assertEq(crvUSD.balanceOf(BRIDGE_VAULT) - bridgedBefore, TO_VOTEMARKET, "bridged to votemarket");

        vm.prank(killer);
        IKillableGauge(gauge).set_killed(true);
        assertTrue(ILiquidityGauge(gauge).is_killed(), "gauge killed");

        uint256 forfeitedBefore = crvUSD.balanceOf(address(feeDistributor));
        vm.prank(keeper);
        lister.settle(gauge);
        assertEq(crvUSD.balanceOf(address(feeDistributor)) - forfeitedBefore, FEE - TRANCHE, "remainder forfeited");
        assertEq(crvUSD.balanceOf(address(lister)), 0, "escrow empty");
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
