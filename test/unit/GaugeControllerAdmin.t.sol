// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "../Test.sol";
import {GaugeControllerAdmin} from "../../contracts/GaugeControllerAdmin.sol";
import {MockGaugeController} from "./Mocks.sol";

contract GaugeControllerAdminTest is Test {
    address internal dao = makeAddr("dao");
    address internal adder = makeAddr("adder");
    address internal stranger = makeAddr("stranger");
    address internal gauge = makeAddr("gauge");

    MockGaugeController internal controller;
    GaugeControllerAdmin internal router;

    function setUp() public {
        controller = new MockGaugeController(dao);
        router = new GaugeControllerAdmin(address(controller), dao);
        _install();
        vm.prank(dao);
        router.setAdder(adder, true);
    }

    /// @dev The DAO hands controller admin to the router.
    function _install() internal {
        vm.startPrank(dao);
        controller.commit_transfer_ownership(address(router));
        controller.apply_transfer_ownership();
        vm.stopPrank();
    }

    function _handBack() internal {
        vm.startPrank(dao);
        router.execute(abi.encodeCall(controller.commit_transfer_ownership, (dao)));
        router.execute(abi.encodeCall(controller.apply_transfer_ownership, ()));
        vm.stopPrank();
    }

    function test_setAdder_onlyDao() public {
        vm.prank(stranger);
        vm.expectRevert(GaugeControllerAdmin.NotDao.selector);
        router.setAdder(stranger, true);

        vm.expectEmit(address(router));
        emit GaugeControllerAdmin.AdderSet(stranger, true);
        vm.prank(dao);
        router.setAdder(stranger, true);
        assertTrue(router.isAdder(stranger), "granted");
    }

    function test_addGauge_addsTypeZeroWithNoWeight() public {
        vm.prank(adder);
        router.addGauge(gauge);
        assertEq(uint256(int256(controller.gauge_types(gauge))), 0, "type");
        assertEq(controller.get_gauge_weight(gauge), 0, "weight");
    }

    function test_addGauge_onlyAdders() public {
        vm.prank(stranger);
        vm.expectRevert(GaugeControllerAdmin.NotAdder.selector);
        router.addGauge(gauge);

        // The DAO is not an adder; it uses `execute`.
        vm.prank(dao);
        vm.expectRevert(GaugeControllerAdmin.NotAdder.selector);
        router.addGauge(gauge);
    }

    function test_addGauge_stopsWhenRevoked() public {
        vm.prank(dao);
        router.setAdder(adder, false);
        vm.prank(adder);
        vm.expectRevert(GaugeControllerAdmin.NotAdder.selector);
        router.addGauge(gauge);
    }

    function test_execute_onlyDao() public {
        vm.prank(adder);
        vm.expectRevert(GaugeControllerAdmin.NotDao.selector);
        router.execute(abi.encodeCall(controller.add_gauge, (gauge, 0, 1)));
    }

    function test_execute_forwardsAnyAdminCall() public {
        vm.startPrank(dao);
        router.execute(abi.encodeCall(controller.add_gauge, (gauge, 0, 123)));
        router.execute(abi.encodeCall(controller.add_type, ("new type", 1e18)));
        vm.stopPrank();
        assertEq(controller.get_gauge_weight(gauge), 123, "weight chosen by the DAO");
        assertEq(uint256(int256(controller.n_gauge_types())), 2, "type added");
    }

    function test_execute_returnsControllerData() public {
        vm.prank(dao);
        bytes memory result = router.execute(abi.encodeCall(controller.n_gauge_types, ()));
        assertEq(uint256(int256(abi.decode(result, (int128)))), 1, "return data");
    }

    function test_execute_bubblesControllerRevert() public {
        vm.startPrank(dao);
        router.execute(abi.encodeCall(controller.add_gauge, (gauge, 0, 0)));
        vm.expectRevert("cannot add the same gauge twice");
        router.execute(abi.encodeCall(controller.add_gauge, (gauge, 0, 0)));
        vm.stopPrank();
    }

    function test_handBack_returnsAdminToTheDao() public {
        _handBack();
        assertEq(controller.admin(), dao, "admin");

        // The DAO administers the controller directly again.
        vm.prank(dao);
        controller.add_gauge(gauge, 0, 5);

        // The router can no longer do anything.
        vm.prank(adder);
        vm.expectRevert("admin only");
        router.addGauge(makeAddr("another gauge"));
    }

    function test_handBack_canBeUndone() public {
        _handBack();
        _install();
        vm.prank(adder);
        router.addGauge(gauge);
        assertEq(uint256(int256(controller.gauge_types(gauge))), 0, "router works again");
    }
}
