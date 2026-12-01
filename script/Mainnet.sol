// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Mainnet addresses the system depends on. The deployment script
/// checks each one before deploying.
library Mainnet {
    address internal constant CONTROLLER = 0x2F50D538606Fa9EDD2B11E2446BEb18C9D5846bB;
    /// @dev The Curve DAO's Agent: the controller's admin and what DAO votes call.
    address internal constant DAO = 0x40907540d8a6C65c637785e8f8B742ae6b0b9968;
    /// @dev The Aragon Voting app whose passed votes the Agent executes.
    address internal constant VOTING = 0xE478de485ad2fe566d49342Cbd03E49ed7DB3356;
    address internal constant CRVUSD = 0xf939E0A03FB07F59A73314E73794Be0E57ac1b4E;
    address internal constant FEE_DISTRIBUTOR = 0xD16d5eC345Dd86Fb63C6a9C43c517210F1027914;
    address internal constant VALIDATOR = 0x888888c34a46d0b2A34e9204e5273208E670e784;
    address internal constant VOTIUM = 0x63942E31E98f1833A234077f47880A66136a2D1e;
    address internal constant CAMPAIGN_REMOTE_MANAGER = 0x53aD4Cd1F1e52DD02aa9FC4A8250A1b74F351CA2;
    /// @dev On Arbitrum.
    address internal constant VOTEMARKET = 0x8c2c5A295450DDFf4CB360cA73FCCC12243D14D9;
}
