// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {CurveGaugeLister} from "../contracts/CurveGaugeLister.sol";
import {GaugeControllerAdmin} from "../contracts/GaugeControllerAdmin.sol";
import {IERC20, IGaugeValidator, IFeeDistributor, IVotium, ICampaignRemoteManager} from "../contracts/Interfaces.sol";
import {Mainnet} from "./Mainnet.sol";

interface ScriptVm {
    function envUint(string calldata name) external view returns (uint256);
    function envAddress(string calldata name) external view returns (address);
    function startBroadcast() external;
    function stopBroadcast() external;
}

// Calls the script makes that the contracts do not.

interface IController {
    function admin() external view returns (address);
    function commit_transfer_ownership(address next) external;
    function apply_transfer_ownership() external;
}

interface IToken {
    function symbol() external view returns (string memory);
    function decimals() external view returns (uint8);
}

interface IOwned {
    function owner() external view returns (address);
}

interface IVotiumAllowlist {
    function requireAllowlist() external view returns (bool);
    function tokenAllowed(address token) external view returns (bool);
}

interface IVoteMarketPlatforms {
    function whitelistedPlatforms(address votemarket) external view returns (bool);
}

/// @dev The DAO's Aragon Agent, which runs the calls in a passed vote.
interface IAgent {
    function execute(address target, uint256 value, bytes calldata data) external;
}

/// @notice Deploys the router and lister, and returns the script for the DAO
/// vote that installs them:
///
///   VOTIUM_BPS=6500 CAMPAIGN_MANAGER=<arbitrum address> \
///     forge script script/Deploy.s.sol --rpc-url $MAINNET_RPC_URL --broadcast --account <deployer>
///
/// Without `--broadcast` it is a dry run. It checks every mainnet dependency
/// before deploying and reads back every setting after, and reverts on any
/// mismatch.
contract Deploy {
    ScriptVm private constant vm = ScriptVm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function run() external returns (GaugeControllerAdmin router, CurveGaugeLister lister, bytes memory voteScript) {
        uint256 votiumBps = vm.envUint("VOTIUM_BPS");
        address campaignManager = vm.envAddress("CAMPAIGN_MANAGER");
        vm.startBroadcast();
        (router, lister, voteScript) = _deploy(votiumBps, campaignManager);
        vm.stopBroadcast();
    }

    /// @notice `run` without broadcasting, for fork tests.
    function deploy(uint256 votiumBps, address campaignManager)
        external
        returns (GaugeControllerAdmin router, CurveGaugeLister lister, bytes memory voteScript)
    {
        return _deploy(votiumBps, campaignManager);
    }

    function _deploy(uint256 votiumBps, address campaignManager)
        private
        returns (GaugeControllerAdmin router, CurveGaugeLister lister, bytes memory voteScript)
    {
        require(votiumBps <= 10_000, "Votium share above 100%");
        checkDependencies(votiumBps);
        require(campaignManager != address(0), "no campaign manager");

        router = new GaugeControllerAdmin(Mainnet.CONTROLLER, Mainnet.DAO);
        lister = new CurveGaugeLister(
            IERC20(Mainnet.CRVUSD),
            router,
            IGaugeValidator(Mainnet.VALIDATOR),
            Mainnet.FEE_DISTRIBUTOR,
            IVotium(Mainnet.VOTIUM),
            votiumBps,
            ICampaignRemoteManager(Mainnet.CAMPAIGN_REMOTE_MANAGER),
            Mainnet.VOTEMARKET,
            campaignManager
        );

        checkDeployment(router, lister, votiumBps, campaignManager);
        voteScript = installVote(router, lister);
    }

    /// @notice Reverts unless every mainnet dependency is in the state the
    /// deployment assumes. A venue whose share is zero is never called, so it
    /// is not checked.
    function checkDependencies(uint256 votiumBps) public view {
        require(block.chainid == 1, "not mainnet");
        require(IController(Mainnet.CONTROLLER).admin() == Mainnet.DAO, "controller admin is not the DAO");

        IToken crvUSD = IToken(Mainnet.CRVUSD);
        require(keccak256(bytes(crvUSD.symbol())) == keccak256("crvUSD") && crvUSD.decimals() == 18, "not crvUSD");

        IFeeDistributor distributor = IFeeDistributor(Mainnet.FEE_DISTRIBUTOR);
        require(distributor.token() == Mainnet.CRVUSD, "FeeDistributor is not for crvUSD");
        require(!distributor.is_killed() && distributor.can_checkpoint_token(), "FeeDistributor is not live");

        require(IOwned(Mainnet.VALIDATOR).owner() == Mainnet.DAO, "validator is not owned by the DAO");

        if (votiumBps != 0) {
            IVotiumAllowlist votium = IVotiumAllowlist(Mainnet.VOTIUM);
            require(!votium.requireAllowlist() || votium.tokenAllowed(Mainnet.CRVUSD), "Votium does not accept crvUSD");
        }
        if (votiumBps != 10_000) {
            // The bridge owner can take VoteMarket off this whitelist at any
            // time, which would make every settle revert until it is restored.
            require(
                IVoteMarketPlatforms(Mainnet.CAMPAIGN_REMOTE_MANAGER).whitelistedPlatforms(Mainnet.VOTEMARKET),
                "VoteMarket is not whitelisted"
            );
        }
    }

    /// @notice Reverts unless the deployed contracts hold exactly the intended settings.
    function checkDeployment(
        GaugeControllerAdmin router,
        CurveGaugeLister lister,
        uint256 votiumBps,
        address campaignManager
    ) public view {
        require(router.controller() == Mainnet.CONTROLLER && router.dao() == Mainnet.DAO, "router settings");
        require(!router.isAdder(address(lister)), "lister is already an adder");
        require(
            address(lister.crvUSD()) == Mainnet.CRVUSD && address(lister.router()) == address(router)
                && address(lister.validator()) == Mainnet.VALIDATOR
                && lister.feeDistributor() == Mainnet.FEE_DISTRIBUTOR,
            "lister settings"
        );
        require(
            address(lister.votium()) == Mainnet.VOTIUM && lister.votiumBps() == votiumBps
                && address(lister.campaignRemoteManager()) == Mainnet.CAMPAIGN_REMOTE_MANAGER
                && lister.voteMarket() == Mainnet.VOTEMARKET && lister.campaignManager() == campaignManager,
            "lister venue settings"
        );
    }

    /// @notice The EVMScript to pass to `newVote` on the DAO's Voting app. A
    /// passed vote has the Agent hand controller admin to the router and let
    /// the lister add gauges.
    function installVote(GaugeControllerAdmin router, CurveGaugeLister lister) public pure returns (bytes memory) {
        return bytes.concat(
            hex"00000001", // Aragon CallsScript
            _agentCall(Mainnet.CONTROLLER, abi.encodeCall(IController.commit_transfer_ownership, (address(router)))),
            _agentCall(Mainnet.CONTROLLER, abi.encodeCall(IController.apply_transfer_ownership, ())),
            _agentCall(address(router), abi.encodeCall(GaugeControllerAdmin.setAdder, (address(lister), true)))
        );
    }

    /// @dev One CallsScript action: the Agent calls `target` with `data`.
    function _agentCall(address target, bytes memory data) private pure returns (bytes memory) {
        bytes memory call = abi.encodeCall(IAgent.execute, (target, 0, data));
        return abi.encodePacked(Mainnet.DAO, uint32(call.length), call);
    }
}
