// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

// The parts of each mainnet dependency that these contracts call.

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}

/// @notice Curve's GaugeController. `add_gauge` is admin-only and rejects a
/// gauge it already has.
interface IGaugeController {
    function add_gauge(address gauge, int128 gaugeType, uint256 weight) external;
}

/// @notice The DAO-owned GaugeValidator: true only for a gauge deployed by a
/// factory the DAO trusts. Never reverts.
interface IGaugeValidator {
    function validateGauge(address gauge) external view returns (bool);
}

interface ILiquidityGauge {
    function is_killed() external view returns (bool);
}

interface IFeeDistributor {
    function token() external view returns (address);
    function is_killed() external view returns (bool);
    function can_checkpoint_token() external view returns (bool);
    function last_token_time() external view returns (uint256);
    function checkpoint_token() external;
}

/// @notice Votium v2. Pulls `amount` from the caller as an incentive for
/// `gauge` in the current round.
interface IVotium {
    function depositIncentiveSimple(address token, uint256 amount, address gauge) external;
}

/// @notice Stake DAO's L1 entry point for VoteMarket v2 campaigns. Pulls the
/// reward from the caller and bridges a campaign-creation message. `msg.value`
/// pays the bridge fee; the unused part is sent back to the caller.
interface ICampaignRemoteManager {
    struct CampaignCreationParams {
        uint256 chainId;
        address gauge;
        address manager;
        address rewardToken;
        uint8 numberOfPeriods;
        uint256 maxRewardPerVote;
        uint256 totalRewardAmount;
        address[] addresses;
        address hook;
        bool isWhitelist;
    }

    function createCampaign(
        CampaignCreationParams calldata params,
        uint256 destinationChainId,
        uint256 additionalGasLimit,
        address votemarket
    ) external payable;
}
