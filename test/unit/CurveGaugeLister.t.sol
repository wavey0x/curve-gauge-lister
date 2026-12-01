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
import {
    MockERC20,
    MockGaugeController,
    MockValidator,
    MockGauge,
    UnreadableGauge,
    MockFeeDistributor,
    MockVotium,
    MockCampaignRemoteManager,
    NoReceive
} from "./Mocks.sol";

contract CurveGaugeListerTest is Test {
    uint256 internal constant FEE = 10_000e18;
    uint256 internal constant TRANCHE = 2_500e18;
    uint256 internal constant WEEK = 1 weeks;
    uint256 internal constant VOTIUM_BPS = 6_500;
    uint256 internal constant TO_VOTIUM = 1_625e18; // 65% of a tranche
    uint256 internal constant TO_VOTEMARKET = 875e18;
    uint256 internal constant BRIDGE_FEE = 0.001 ether;

    address internal dao = makeAddr("dao");
    address internal payer = makeAddr("payer");
    address internal keeper = makeAddr("keeper");
    address internal feeDistributor;
    address internal voteMarket = makeAddr("voteMarket");
    address internal campaignManager = makeAddr("campaignManager");

    MockERC20 internal crvUSD;
    MockGaugeController internal controller;
    GaugeControllerAdmin internal router;
    MockValidator internal validator;
    MockVotium internal votium;
    MockCampaignRemoteManager internal crm;
    CurveGaugeLister internal lister;
    address internal gauge;

    function setUp() public {
        vm.warp(1_800_000_000);

        crvUSD = new MockERC20();
        feeDistributor = address(new MockFeeDistributor(address(crvUSD)));
        controller = new MockGaugeController(dao);
        router = new GaugeControllerAdmin(address(controller), dao);
        validator = new MockValidator();
        votium = new MockVotium();
        crm = new MockCampaignRemoteManager();
        lister = _deployLister(VOTIUM_BPS);

        vm.startPrank(dao);
        controller.commit_transfer_ownership(address(router));
        controller.apply_transfer_ownership();
        router.setAdder(address(lister), true);
        vm.stopPrank();

        gauge = _newGauge();
        crvUSD.mint(payer, 10 * FEE);
        vm.prank(payer);
        crvUSD.approve(address(lister), type(uint256).max);
        vm.deal(keeper, 1 ether);
    }

    function _deployLister(uint256 votiumBps) internal returns (CurveGaugeLister) {
        return new CurveGaugeLister(
            IERC20(address(crvUSD)),
            router,
            IGaugeValidator(address(validator)),
            feeDistributor,
            IVotium(address(votium)),
            votiumBps,
            ICampaignRemoteManager(address(crm)),
            voteMarket,
            campaignManager
        );
    }

    function _newGauge() internal returns (address g) {
        g = address(new MockGauge());
        validator.set(g, true);
    }

    function _list(address g) internal {
        vm.prank(payer);
        lister.list(g);
    }

    function _settle(address g) internal {
        vm.prank(keeper);
        lister.settle{value: BRIDGE_FEE}(g);
    }

    function _escrow(address g) internal view returns (uint256 escrow) {
        (, escrow) = lister.listings(g);
    }

    function _assertPending(address g, uint256 release, uint256 forfeit) internal view {
        (uint256 r, uint256 f) = lister.pending(g);
        assertEq(r, release, "pending release");
        assertEq(f, forfeit, "pending forfeit");
    }

    // ---------------------------------------------------------------- list

    function test_list_takesFeeAndAddsGauge() public {
        vm.expectEmit(address(lister));
        emit CurveGaugeLister.Listed(gauge, payer);
        _list(gauge);

        assertEq(crvUSD.balanceOf(address(lister)), FEE, "fee held");
        assertEq(crvUSD.balanceOf(payer), 9 * FEE, "fee paid");
        assertEq(uint256(int256(controller.gauge_types(gauge))), 0, "gauge type");
        assertEq(controller.get_gauge_weight(gauge), 0, "no initial weight");

        (uint256 listedAt, uint256 escrow) = lister.listings(gauge);
        assertEq(listedAt, block.timestamp, "listedAt");
        assertEq(escrow, FEE, "escrow");
    }

    function test_list_revertsForUntrustedGauge() public {
        validator.set(gauge, false);
        vm.prank(payer);
        vm.expectRevert(CurveGaugeLister.UntrustedGauge.selector);
        lister.list(gauge);
    }

    function test_list_revertsIfAlreadyListed() public {
        _list(gauge);
        vm.prank(payer);
        vm.expectRevert(CurveGaugeLister.AlreadyListed.selector);
        lister.list(gauge);
    }

    function test_list_rejectsUnreadableKillFlag() public {
        address unreadable = address(new UnreadableGauge());
        validator.set(unreadable, true);
        vm.prank(payer);
        vm.expectRevert("unreadable");
        lister.list(unreadable);
        assertEq(_escrow(unreadable), 0, "no escrow");
        assertEq(crvUSD.balanceOf(payer), 10 * FEE, "no fee taken");
    }

    function test_list_revertsIfControllerAlreadyHasGauge() public {
        vm.prank(dao);
        router.execute(abi.encodeCall(controller.add_gauge, (gauge, 0, 0)));

        vm.prank(payer);
        vm.expectRevert("cannot add the same gauge twice");
        lister.list(gauge);
        assertEq(crvUSD.balanceOf(payer), 10 * FEE, "no fee taken");
    }

    function test_list_revertsWithoutFee() public {
        address broke = makeAddr("broke");
        vm.prank(broke);
        vm.expectRevert();
        lister.list(gauge);
    }

    function test_list_stopsWhenDaoRevokesLister() public {
        _list(gauge);
        vm.prank(dao);
        router.setAdder(address(lister), false);

        address second = _newGauge();
        vm.prank(payer);
        vm.expectRevert(GaugeControllerAdmin.NotAdder.selector);
        lister.list(second);

        // Existing listings still settle.
        vm.warp(block.timestamp + WEEK);
        _settle(gauge);
        assertEq(crvUSD.balanceOf(address(lister)), FEE - TRANCHE, "tranche paid after revocation");
    }

    // -------------------------------------------------------------- settle

    function test_settle_paysNothingBeforeFirstPeriod() public {
        _list(gauge);
        vm.warp(block.timestamp + WEEK - 1);
        _assertPending(gauge, 0, 0);
        _settle(gauge);
        assertEq(crvUSD.balanceOf(address(lister)), FEE, "nothing paid");
        assertEq(keeper.balance, 1 ether, "ETH returned");
    }

    function test_settle_paysOneTrancheSplitBetweenVenues() public {
        _list(gauge);
        vm.warp(block.timestamp + WEEK);
        _assertPending(gauge, TRANCHE, 0);

        vm.expectEmit(address(lister));
        emit CurveGaugeLister.Released(gauge, TO_VOTIUM, TO_VOTEMARKET);
        _settle(gauge);

        assertEq(votium.deposited(gauge), TO_VOTIUM, "votium share");
        assertEq(crm.deposited(gauge), TO_VOTEMARKET, "votemarket share");
        assertEq(crvUSD.balanceOf(address(lister)), FEE - TRANCHE, "escrow left");
        assertEq(crvUSD.allowance(address(lister), address(votium)), 0, "no votium allowance left");
        assertEq(crvUSD.allowance(address(lister), address(crm)), 0, "no votemarket allowance left");
        assertEq(_escrow(gauge), FEE - TRANCHE, "escrow recorded");
        _assertPending(gauge, 0, 0);
    }

    function test_settle_isIdempotentWithinAPeriod() public {
        _list(gauge);
        vm.warp(block.timestamp + WEEK);
        _settle(gauge);
        _settle(gauge);
        assertEq(votium.deposits(), 1, "one votium deposit");
        assertEq(crm.campaigns(), 1, "one campaign");
        assertEq(crvUSD.balanceOf(address(lister)), FEE - TRANCHE, "one tranche");
    }

    function test_settle_catchesUpMissedTranchesInOneDeposit() public {
        _list(gauge);
        vm.warp(block.timestamp + 3 * WEEK + 1 days);
        _assertPending(gauge, 3 * TRANCHE, 0);
        _settle(gauge);

        assertEq(votium.deposited(gauge), 3 * TO_VOTIUM, "votium share");
        assertEq(crm.deposited(gauge), 3 * TO_VOTEMARKET, "votemarket share");
        assertEq(crm.campaigns(), 1, "one campaign, one bridge fee");
        assertEq(keeper.balance, 1 ether - BRIDGE_FEE, "one bridge fee");
    }

    function test_settle_paysWholeFeeOverFourPeriods() public {
        _list(gauge);
        for (uint256 i = 0; i < 4; ++i) {
            vm.warp(block.timestamp + WEEK);
            _settle(gauge);
        }
        assertEq(crvUSD.balanceOf(address(lister)), 0, "escrow empty");
        assertEq(votium.deposited(gauge) + crm.deposited(gauge), FEE, "whole fee at the venues");

        // Nothing more happens, whatever the gauge does later.
        MockGauge(gauge).set_killed(true);
        vm.warp(block.timestamp + 52 * WEEK);
        _assertPending(gauge, 0, 0);
        _settle(gauge);
        assertEq(crvUSD.balanceOf(feeDistributor), 0, "nothing forfeited");
        assertEq(_escrow(gauge), 0, "escrow");
    }

    function test_settle_ignoresUnlistedGauge() public {
        address unlisted = _newGauge();
        _assertPending(unlisted, 0, 0);
        _settle(unlisted);
        assertEq(keeper.balance, 1 ether, "ETH returned");
    }

    function test_settle_keepsListingsSeparate() public {
        address second = _newGauge();
        _list(gauge);
        vm.warp(block.timestamp + 2 * WEEK);
        _list(second);
        vm.warp(block.timestamp + WEEK);

        _settle(gauge);
        _settle(second);
        assertEq(votium.deposited(gauge) + crm.deposited(gauge), 3 * TRANCHE, "first gauge");
        assertEq(votium.deposited(second) + crm.deposited(second), TRANCHE, "second gauge");
        assertEq(crvUSD.balanceOf(address(lister)), 2 * FEE - 4 * TRANCHE, "escrow");
    }

    // ---------------------------------------------------------- forfeiture

    function test_settle_forfeitsEverythingIfKilledBeforeFirstPeriod() public {
        _list(gauge);
        MockGauge(gauge).set_killed(true);
        _assertPending(gauge, 0, FEE);

        vm.expectEmit(address(lister));
        emit CurveGaugeLister.Forfeited(gauge, FEE);
        _settle(gauge);

        assertEq(crvUSD.balanceOf(feeDistributor), FEE, "fee distributor");
        assertEq(crvUSD.balanceOf(address(lister)), 0, "escrow empty");
        assertEq(votium.deposits() + crm.campaigns(), 0, "venues untouched");
        assertEq(keeper.balance, 1 ether, "ETH returned");
    }

    function test_settle_forfeitsRemainderIfKilledMidway() public {
        _list(gauge);
        vm.warp(block.timestamp + 2 * WEEK);
        _settle(gauge);

        // Two more tranches have matured, but the kill takes precedence.
        vm.warp(block.timestamp + 2 * WEEK);
        MockGauge(gauge).set_killed(true);
        _settle(gauge);

        assertEq(crvUSD.balanceOf(feeDistributor), 2 * TRANCHE, "remainder forfeited");
        assertEq(votium.deposited(gauge) + crm.deposited(gauge), 2 * TRANCHE, "only what was paid before the kill");
    }

    function test_settle_staysForfeitedIfUnkilled() public {
        _list(gauge);
        MockGauge(gauge).set_killed(true);
        _settle(gauge);
        MockGauge(gauge).set_killed(false);

        vm.warp(block.timestamp + 4 * WEEK);
        _assertPending(gauge, 0, 0);
        _settle(gauge);
        assertEq(votium.deposits() + crm.campaigns(), 0, "venues untouched");
        assertEq(crvUSD.balanceOf(feeDistributor), FEE, "still forfeited");
    }

    function test_settle_killOnlyCountsWhenObserved() public {
        _list(gauge);
        MockGauge(gauge).set_killed(true);
        MockGauge(gauge).set_killed(false);
        vm.warp(block.timestamp + WEEK);
        _settle(gauge);
        assertEq(crvUSD.balanceOf(feeDistributor), 0, "nothing forfeited");
        assertEq(votium.deposited(gauge), TO_VOTIUM, "tranche paid");
    }

    function test_settle_forfeitsAfterExpiry() public {
        _list(gauge);
        vm.warp(block.timestamp + WEEK);
        _settle(gauge);

        vm.warp(block.timestamp + 11 * WEEK - 1);
        _assertPending(gauge, 3 * TRANCHE, 0);
        vm.warp(block.timestamp + 1);
        _assertPending(gauge, 0, 3 * TRANCHE);
        _settle(gauge);
        assertEq(crvUSD.balanceOf(feeDistributor), 3 * TRANCHE, "remainder forfeited");
    }

    // ------------------------------------------------------- broken venues

    function test_settle_revertsWhileAVenueIsDownThenRecovers() public {
        _list(gauge);
        vm.warp(block.timestamp + WEEK);

        votium.setBroken(true);
        vm.prank(keeper);
        vm.expectRevert("votium down");
        lister.settle{value: BRIDGE_FEE}(gauge);

        votium.setBroken(false);
        crm.setBroken(true);
        vm.prank(keeper);
        vm.expectRevert("bridge down");
        lister.settle{value: BRIDGE_FEE}(gauge);

        // Nothing moved, including the Votium share of the failed attempt.
        assertEq(crvUSD.balanceOf(address(lister)), FEE, "escrow intact");
        assertEq(votium.deposited(gauge), 0, "votium rolled back");
        _assertPending(gauge, TRANCHE, 0);

        crm.setBroken(false);
        _settle(gauge);
        assertEq(crvUSD.balanceOf(address(lister)), FEE - TRANCHE, "paid once the venue is back");
    }

    function test_settle_killedGaugeForfeitsEvenIfVenuesAreDown() public {
        _list(gauge);
        votium.setBroken(true);
        crm.setBroken(true);
        MockGauge(gauge).set_killed(true);
        _settle(gauge);
        assertEq(crvUSD.balanceOf(feeDistributor), FEE, "forfeited");
    }

    function test_settle_expiryFreesFeeStuckBehindADeadVenue() public {
        _list(gauge);
        votium.setBroken(true);
        vm.warp(block.timestamp + 12 * WEEK);
        _settle(gauge);
        assertEq(crvUSD.balanceOf(feeDistributor), FEE, "forfeited");
        assertEq(crvUSD.balanceOf(address(lister)), 0, "escrow empty");
    }

    function test_settle_expiryDoesNotNeedTheGauge() public {
        _list(gauge);
        vm.mockCall(gauge, abi.encodeCall(ILiquidityGauge.is_killed, ()), hex"");

        vm.warp(block.timestamp + WEEK);
        vm.prank(keeper);
        vm.expectRevert();
        lister.settle(gauge);

        vm.warp(block.timestamp + 11 * WEEK);
        _settle(gauge);
        assertEq(crvUSD.balanceOf(feeDistributor), FEE, "forfeited");
    }

    function test_settle_rejectsDistributorForAnotherToken() public {
        _list(gauge);
        MockGauge(gauge).set_killed(true);
        vm.mockCall(feeDistributor, abi.encodeCall(IFeeDistributor.token, ()), abi.encode(makeAddr("other token")));
        vm.expectRevert(CurveGaugeLister.FeeDistributorUnavailable.selector);
        lister.settle(gauge);
        assertEq(_escrow(gauge), FEE, "escrow intact");
        assertEq(crvUSD.balanceOf(feeDistributor), 0, "nothing transferred");
    }

    // ---------------------------------------------------------- bridge fee

    function test_settle_forwardsEthAndReturnsTheChange() public {
        _list(gauge);
        vm.warp(block.timestamp + WEEK);
        vm.prank(keeper);
        lister.settle{value: 0.5 ether}(gauge);

        assertEq(keeper.balance, 1 ether - BRIDGE_FEE, "caller pays only the bridge fee");
        assertEq(address(crm).balance, BRIDGE_FEE, "bridge fee");
        assertEq(address(lister).balance, 0, "lister keeps no ETH");
    }

    function test_settle_revertsIfBridgeFeeIsShort() public {
        _list(gauge);
        vm.warp(block.timestamp + WEEK);
        vm.prank(keeper);
        vm.expectRevert("bridge fee");
        lister.settle{value: BRIDGE_FEE - 1}(gauge);
    }

    function test_settle_revertsIfCallerCannotTakeChange() public {
        _list(gauge);
        vm.warp(block.timestamp + WEEK);
        NoReceive caller = new NoReceive();

        vm.expectRevert(CurveGaugeLister.RefundFailed.selector);
        caller.settle{value: BRIDGE_FEE + 1}(address(lister), gauge);

        // Exact payment leaves no change to return.
        caller.settle{value: BRIDGE_FEE}(address(lister), gauge);
        assertEq(crm.deposited(gauge), TO_VOTEMARKET, "settled");
    }

    function test_settle_passesStrayEthToTheNextCaller() public {
        vm.deal(address(lister), 1 wei);
        _list(gauge);
        _settle(gauge);
        assertEq(keeper.balance, 1 ether + 1 wei, "stray ETH swept");
    }

    // --------------------------------------------------------------- split

    function test_campaignParameters() public {
        _list(gauge);
        vm.warp(block.timestamp + WEEK);
        _settle(gauge);

        ICampaignRemoteManager.CampaignCreationParams memory expected = ICampaignRemoteManager.CampaignCreationParams({
            chainId: block.chainid,
            gauge: gauge,
            manager: campaignManager,
            rewardToken: address(crvUSD),
            numberOfPeriods: 2,
            maxRewardPerVote: type(uint256).max,
            totalRewardAmount: TO_VOTEMARKET,
            addresses: new address[](0),
            hook: address(0),
            isWhitelist: false
        });
        assertTrue(keccak256(crm.lastParams()) == keccak256(abi.encode(expected)), "campaign params");
        assertEq(crm.lastDestinationChainId(), 42161, "Arbitrum");
        assertEq(crm.lastGasLimit(), 2_000_000, "bridge gas");
        assertEq(crm.lastVoteMarket(), voteMarket, "votemarket");
    }

    function test_split_allToVotiumNeedsNoBridgeFee() public {
        CurveGaugeLister all = _deployLister(10_000);
        _activate(all);
        vm.prank(payer);
        all.list(gauge);
        vm.warp(block.timestamp + WEEK);

        vm.prank(keeper);
        all.settle(gauge);
        assertEq(votium.deposited(gauge), TRANCHE, "all to votium");
        assertEq(crm.campaigns(), 0, "votemarket never called");
    }

    function test_split_allToVoteMarket() public {
        CurveGaugeLister none = _deployLister(0);
        _activate(none);
        vm.prank(payer);
        none.list(gauge);
        vm.warp(block.timestamp + WEEK);

        vm.prank(keeper);
        none.settle{value: BRIDGE_FEE}(gauge);
        assertEq(crm.deposited(gauge), TRANCHE, "all to votemarket");
        assertEq(votium.deposits(), 0, "votium never called");
    }

    function test_constructor_rejectsSplitAboveOneHundredPercent() public {
        vm.expectRevert(CurveGaugeLister.BadSplit.selector);
        _deployLister(10_001);
    }

    function _activate(CurveGaugeLister l) internal {
        vm.prank(dao);
        router.setAdder(address(l), true);
        vm.prank(payer);
        crvUSD.approve(address(l), type(uint256).max);
    }

    // ---------------------------------------------------------------- fuzz

    /// @dev Whatever the timing and whenever the gauge is killed, the fee is
    /// fully accounted for: escrow + paid to venues + forfeited == FEE, and
    /// after expiry nothing is left in escrow.
    function testFuzz_feeIsConserved(uint256 seed) public {
        _list(gauge);
        uint256 killAt = seed % 20; // steps 8..19 never happen: gauge is never killed
        for (uint256 step = 0; step < 8; ++step) {
            seed = uint256(keccak256(abi.encode(seed)));
            vm.warp(block.timestamp + seed % (3 * WEEK));
            if (step == killAt) MockGauge(gauge).set_killed(true);

            (uint256 release, uint256 forfeit) = lister.pending(gauge);
            uint256 escrowBefore = crvUSD.balanceOf(address(lister));
            _settle(gauge);
            assertEq(escrowBefore - crvUSD.balanceOf(address(lister)), release + forfeit, "pending matches settle");
            _assertConserved();
        }

        vm.warp(block.timestamp + 12 * WEEK);
        _settle(gauge);
        _assertConserved();
        assertEq(crvUSD.balanceOf(address(lister)), 0, "nothing left after expiry");
    }

    function _assertConserved() internal view {
        uint256 paid = votium.deposited(gauge) + crm.deposited(gauge);
        uint256 forfeited = crvUSD.balanceOf(feeDistributor);
        assertEq(crvUSD.balanceOf(address(lister)), _escrow(gauge), "recorded escrow is what is held");
        assertEq(_escrow(gauge) + paid + forfeited, FEE, "fee conserved");
    }
}
