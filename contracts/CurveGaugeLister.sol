// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {GaugeControllerAdmin} from "./GaugeControllerAdmin.sol";
import {
    IERC20,
    IGaugeValidator,
    ILiquidityGauge,
    IFeeDistributor,
    IVotium,
    ICampaignRemoteManager
} from "./Interfaces.sol";

/// @title CurveGaugeLister
/// @notice Adds a Curve gauge to the GaugeController for anyone who pre-funds
/// FEE crvUSD of vote incentives for it. The fee is paid out to Votium and
/// VoteMarket in equal tranches, one per PERIOD. If the gauge is killed before
/// a tranche is paid, everything still held goes to the crvUSD FeeDistributor.
/// @dev No owner and nothing to configure. The DAO stops new listings by
/// revoking this contract at the router; existing listings still settle.
contract CurveGaugeLister {
    uint256 public constant FEE = 10_000e18;
    uint256 public constant TRANCHES = 4;
    uint256 public constant TRANCHE = FEE / TRANCHES;
    /// @notice One tranche matures each PERIOD after listing, so the DAO always
    /// has a full PERIOD to kill a gauge before any of its fee is spent.
    uint256 public constant PERIOD = 1 weeks;
    /// @notice Fee still held this long after listing becomes due to the FeeDistributor.
    uint256 public constant EXPIRY = 12 weeks;

    uint256 private constant BPS = 10_000;
    uint256 private constant ARBITRUM = 42161;
    uint8 private constant CAMPAIGN_PERIODS = 2;
    /// @dev Gas the bridge buys on Arbitrum to create the campaign.
    uint256 private constant CAMPAIGN_GAS = 2_000_000;

    IERC20 public immutable crvUSD;
    GaugeControllerAdmin public immutable router;
    IGaugeValidator public immutable validator;
    address public immutable feeDistributor;

    IVotium public immutable votium;
    /// @notice Votium's share of each tranche in basis points; VoteMarket gets the rest.
    uint256 public immutable votiumBps;

    ICampaignRemoteManager public immutable campaignRemoteManager;
    /// @notice VoteMarket on Arbitrum.
    address public immutable voteMarket;
    /// @notice Arbitrum address that manages the campaigns and can reclaim
    /// rewards they do not spend.
    address public immutable campaignManager;

    struct Listing {
        uint256 listedAt; // 0 if the gauge was never listed here
        uint256 escrow; // crvUSD of its fee still held here
    }

    mapping(address gauge => Listing) public listings;

    event Listed(address indexed gauge, address indexed payer);
    event Released(address indexed gauge, uint256 toVotium, uint256 toVoteMarket);
    event Forfeited(address indexed gauge, uint256 amount);

    error AlreadyListed();
    error UntrustedGauge();
    error GaugeKilled();
    error FeeDistributorUnavailable();
    error BadSplit();
    error TokenCallFailed();
    error RefundFailed();

    constructor(
        IERC20 crvUSD_,
        GaugeControllerAdmin router_,
        IGaugeValidator validator_,
        address feeDistributor_,
        IVotium votium_,
        uint256 votiumBps_,
        ICampaignRemoteManager campaignRemoteManager_,
        address voteMarket_,
        address campaignManager_
    ) {
        require(votiumBps_ <= BPS, BadSplit());
        crvUSD = crvUSD_;
        router = router_;
        validator = validator_;
        feeDistributor = feeDistributor_;
        votium = votium_;
        votiumBps = votiumBps_;
        campaignRemoteManager = campaignRemoteManager_;
        voteMarket = voteMarket_;
        campaignManager = campaignManager_;
    }

    /// @notice Pay FEE to add `gauge` to the GaugeController with no weight.
    /// The gauge must be live, pass the DAO's validator and be new to the controller.
    function list(address gauge) external {
        require(listings[gauge].listedAt == 0, AlreadyListed());
        require(validator.validateGauge(gauge), UntrustedGauge());
        require(!ILiquidityGauge(gauge).is_killed(), GaugeKilled());
        listings[gauge] = Listing({listedAt: block.timestamp, escrow: FEE});
        require(crvUSD.transferFrom(msg.sender, address(this), FEE), TokenCallFailed());
        router.addGauge(gauge);
        emit Listed(gauge, msg.sender);
    }

    /// @notice Amount due for release or forfeiture. Settlement also requires
    /// the receiving venues or FeeDistributor to be available.
    function pending(address gauge) public view returns (uint256 release, uint256 forfeit) {
        Listing memory listing = listings[gauge];
        if (listing.escrow == 0) return (0, 0);

        uint256 elapsed = block.timestamp - listing.listedAt;
        if (elapsed >= EXPIRY || ILiquidityGauge(gauge).is_killed()) {
            return (0, listing.escrow);
        }
        uint256 matured = elapsed / PERIOD;
        if (matured > TRANCHES) matured = TRANCHES;
        uint256 alreadyReleased = FEE - listing.escrow;
        return (matured * TRANCHE - alreadyReleased, 0);
    }

    /// @notice Pay out every matured tranche of `gauge`'s fee, or forfeit
    /// what is left if the gauge is killed or the listing has expired. Anyone
    /// may call.
    /// @dev Send ETH to cover VoteMarket's bridge fee. Whatever the bridge
    /// does not use comes back to the caller, who must be able to receive it.
    function settle(address gauge) external payable {
        (uint256 release, uint256 forfeit) = pending(gauge);
        listings[gauge].escrow -= release + forfeit;

        if (forfeit != 0) {
            _forfeit(forfeit);
            emit Forfeited(gauge, forfeit);
        } else if (release != 0) {
            _payVenues(gauge, release);
        }

        uint256 change = address(this).balance;
        if (change != 0) {
            (bool ok,) = msg.sender.call{value: change}("");
            require(ok, RefundFailed());
        }
    }

    function _forfeit(uint256 amount) private {
        IFeeDistributor distributor = IFeeDistributor(feeDistributor);
        require(
            distributor.token() == address(crvUSD) && !distributor.is_killed() && distributor.can_checkpoint_token(),
            FeeDistributorUnavailable()
        );

        // Curve allocates at most 20 weekly buckets, starting with the week containing its last checkpoint.
        uint256 lastCheckpoint = distributor.last_token_time();
        uint256 firstWeek = lastCheckpoint / 1 weeks * 1 weeks;
        require(
            lastCheckpoint != 0 && lastCheckpoint <= block.timestamp && block.timestamp - firstWeek <= 20 weeks,
            FeeDistributorUnavailable()
        );

        require(crvUSD.transfer(feeDistributor, amount), TokenCallFailed());
        // Within the public cooldown the next checkpoint picks up the transfer.
        if (block.timestamp - lastCheckpoint > 1 days) distributor.checkpoint_token();
    }

    /// @dev Each venue pulls exactly what it was approved for, so no allowance
    /// is left behind. A venue that reverts reverts the whole settle.
    function _payVenues(address gauge, uint256 amount) private {
        uint256 toVotium = amount * votiumBps / BPS;
        uint256 toVoteMarket = amount - toVotium;

        if (toVotium != 0) {
            require(crvUSD.approve(address(votium), toVotium), TokenCallFailed());
            votium.depositIncentiveSimple(address(crvUSD), toVotium, gauge);
        }
        if (toVoteMarket != 0) {
            require(crvUSD.approve(address(campaignRemoteManager), toVoteMarket), TokenCallFailed());
            campaignRemoteManager.createCampaign{value: address(this).balance}(
                ICampaignRemoteManager.CampaignCreationParams({
                    chainId: block.chainid,
                    gauge: gauge,
                    manager: campaignManager,
                    rewardToken: address(crvUSD),
                    numberOfPeriods: CAMPAIGN_PERIODS,
                    maxRewardPerVote: type(uint256).max,
                    totalRewardAmount: toVoteMarket,
                    addresses: new address[](0),
                    hook: address(0),
                    isWhitelist: false
                }),
                ARBITRUM,
                CAMPAIGN_GAS,
                voteMarket
            );
        }
        emit Released(gauge, toVotium, toVoteMarket);
    }

    /// @dev Receives the bridge's refund of unused fee during `settle`.
    receive() external payable {}
}
