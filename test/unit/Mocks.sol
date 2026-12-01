// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ICampaignRemoteManager} from "../../contracts/Interfaces.sol";

contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev Same admin rules as Curve's GaugeController: admin-only writes, no
/// duplicate gauges, two-step ownership where the current admin applies.
contract MockGaugeController {
    address public admin;
    address public future_admin;
    int128 public n_gauge_types = 1;
    mapping(address => uint256) public get_gauge_weight;
    mapping(address => int128) private _typePlusOne;

    constructor(address admin_) {
        admin = admin_;
    }

    modifier onlyAdmin() {
        require(msg.sender == admin, "admin only");
        _;
    }

    function add_gauge(address gauge, int128 gaugeType, uint256 weight) external onlyAdmin {
        require(gaugeType >= 0 && gaugeType < n_gauge_types, "bad type");
        require(_typePlusOne[gauge] == 0, "cannot add the same gauge twice");
        _typePlusOne[gauge] = gaugeType + 1;
        get_gauge_weight[gauge] = weight;
    }

    function gauge_types(address gauge) external view returns (int128) {
        require(_typePlusOne[gauge] != 0, "unknown gauge");
        return _typePlusOne[gauge] - 1;
    }

    function add_type(string calldata, uint256) external onlyAdmin {
        n_gauge_types += 1;
    }

    function commit_transfer_ownership(address next) external onlyAdmin {
        future_admin = next;
    }

    function apply_transfer_ownership() external onlyAdmin {
        require(future_admin != address(0), "admin not set");
        admin = future_admin;
    }
}

contract MockValidator {
    mapping(address => bool) public validateGauge;

    function set(address gauge, bool valid) external {
        validateGauge[gauge] = valid;
    }
}

contract MockGauge {
    bool public is_killed;

    function set_killed(bool killed) external {
        is_killed = killed;
    }
}

/// @dev A gauge whose kill flag cannot be read.
contract UnreadableGauge {
    function is_killed() external pure returns (bool) {
        revert("unreadable");
    }
}

contract MockFeeDistributor {
    address public immutable token;
    bool public constant is_killed = false;
    bool public constant can_checkpoint_token = true;
    uint256 public last_token_time = block.timestamp;

    constructor(address token_) {
        token = token_;
    }

    function checkpoint_token() external {
        require(block.timestamp - last_token_time > 1 days, "cooldown");
        last_token_time = block.timestamp;
    }
}

contract MockVotium {
    bool public broken;
    uint256 public deposits;
    mapping(address gauge => uint256) public deposited;

    function setBroken(bool broken_) external {
        broken = broken_;
    }

    function depositIncentiveSimple(address token, uint256 amount, address gauge) external {
        require(!broken, "votium down");
        require(MockERC20(token).transferFrom(msg.sender, address(this), amount), "pull");
        deposited[gauge] += amount;
        deposits += 1;
    }
}

/// @dev Pulls the reward, keeps `bridgeFee` of the ETH sent and refunds the
/// rest to the caller, as the real manager's bridge does.
contract MockCampaignRemoteManager {
    uint256 public bridgeFee = 0.001 ether;
    bool public broken;
    uint256 public campaigns;
    mapping(address gauge => uint256) public deposited;

    bytes public lastParams; // abi.encode of the params struct
    uint256 public lastDestinationChainId;
    uint256 public lastGasLimit;
    address public lastVoteMarket;

    function setBroken(bool broken_) external {
        broken = broken_;
    }

    function createCampaign(
        ICampaignRemoteManager.CampaignCreationParams calldata params,
        uint256 destinationChainId,
        uint256 additionalGasLimit,
        address votemarket
    ) external payable {
        require(!broken, "bridge down");
        require(msg.value >= bridgeFee, "bridge fee");
        require(MockERC20(params.rewardToken).transferFrom(msg.sender, address(this), params.totalRewardAmount), "pull");
        deposited[params.gauge] += params.totalRewardAmount;
        campaigns += 1;

        lastParams = abi.encode(params);
        lastDestinationChainId = destinationChainId;
        lastGasLimit = additionalGasLimit;
        lastVoteMarket = votemarket;

        (bool ok,) = msg.sender.call{value: msg.value - bridgeFee}("");
        require(ok, "refund");
    }
}

/// @dev A settle caller that cannot receive ETH.
contract NoReceive {
    function settle(address lister, address gauge) external payable {
        (bool ok, bytes memory err) = lister.call{value: msg.value}(abi.encodeWithSignature("settle(address)", gauge));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(err, 32), mload(err))
            }
        }
    }
}
