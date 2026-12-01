// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IGaugeController} from "./Interfaces.sol";

/// @title GaugeControllerAdmin
/// @notice Sits between the Curve DAO and the GaugeController as the
/// controller's admin. The DAO keeps every admin power through `execute`, and
/// can let other contracts add gauges through `addGauge`.
/// @dev To hand admin back, the DAO sends the controller's own
/// `commit_transfer_ownership` and `apply_transfer_ownership` through
/// `execute`. After that every call here reverts at the controller.
contract GaugeControllerAdmin {
    address public immutable controller;
    address public immutable dao;

    /// @notice Contracts allowed to call `addGauge`.
    mapping(address => bool) public isAdder;

    event AdderSet(address indexed adder, bool allowed);

    error NotDao();
    error NotAdder();

    modifier onlyDao() {
        require(msg.sender == dao, NotDao());
        _;
    }

    constructor(address controller_, address dao_) {
        controller = controller_;
        dao = dao_;
    }

    function setAdder(address adder, bool allowed) external onlyDao {
        isAdder[adder] = allowed;
        emit AdderSet(adder, allowed);
    }

    /// @notice Add a standard mainnet gauge (type 0) with no initial weight.
    /// Anything else is the DAO's to do through `execute`.
    function addGauge(address gauge) external {
        require(isAdder[msg.sender], NotAdder());
        IGaugeController(controller).add_gauge(gauge, 0, 0);
    }

    /// @notice Call the controller with any calldata. Returns its return data
    /// and bubbles its revert data.
    function execute(bytes calldata data) external onlyDao returns (bytes memory result) {
        bool ok;
        (ok, result) = controller.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
    }
}
