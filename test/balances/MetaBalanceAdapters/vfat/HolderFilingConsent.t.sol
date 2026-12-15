// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {NotAContract} from "src/errors.sol";
import {
    MockSickleFactory,
    MockSickle,
    MockDirtyOwnerSickle
} from "test/balances/MetaBalanceAdapters/vfat/SickleMocks.sol";

/// @notice Concrete {HolderFilingConsent} exposing the internal gate.
contract TestConsent is HolderFilingConsent {
    constructor(address sickleFactory_) HolderFilingConsent(sickleFactory_) {}

    function requireConsent(address holder) external view {
        _requireConsent(holder);
    }
}

/// @title HolderFilingConsent unit tests (no fork)
/// @notice Pins who may write into a holder's buckets: the holder, its verified Sickle owner, and filers either of
///         them approved — and nobody else, including an owner the two vfat directions do not both attest to.
contract HolderFilingConsentTest is Test {
    MockSickleFactory factory;
    TestConsent consent;

    address safe = makeAddr("safe");
    address stranger = makeAddr("stranger");
    address keeper = makeAddr("keeper");
    address sickle;

    function setUp() public {
        factory = new MockSickleFactory();
        consent = new TestConsent(address(factory));
        sickle = address(new MockSickle(safe));
        factory.setSickle(safe, sickle);
    }

    function _assertRefused(address caller, address holder) internal {
        assertFalse(consent.canFile(caller, holder));
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, caller, holder));
        consent.requireConsent(holder);
    }

    function _assertAllowed(address caller, address holder) internal {
        assertTrue(consent.canFile(caller, holder));
        vm.prank(caller);
        consent.requireConsent(holder);
    }

    function test_constructor_zeroFactoryAllowed_nonContractRejected() public {
        assertEq(address(new TestConsent(address(0)).SICKLE_FACTORY()), address(0));

        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "SickleFactory"));
        new TestConsent(makeAddr("eoa"));
    }

    function test_strangerRefused() public {
        _assertRefused(stranger, safe);
        _assertRefused(stranger, sickle);
    }

    function test_holderAllowed() public {
        _assertAllowed(safe, safe);
        _assertAllowed(sickle, sickle);
    }

    /// @notice Both vfat directions agree, so the Safe consents for its Sickle.
    function test_verifiedSickleOwnerAllowed() public {
        _assertAllowed(safe, sickle);
    }

    /// @notice A Sickle owner does not get the reverse: the Sickle cannot file for the Safe.
    function test_sickleCannotFileForOwner() public {
        _assertRefused(sickle, safe);
    }

    function test_filerApprovedByHolderAllowed() public {
        vm.expectEmit(true, true, false, true, address(consent));
        emit HolderFilingConsent.FilerSet(sickle, keeper, true);
        vm.prank(sickle);
        consent.setFiler(keeper, true);
        assertTrue(consent.isFiler(sickle, keeper));
        _assertAllowed(keeper, sickle);
        _assertRefused(keeper, safe);
    }

    /// @notice A filer the Safe approved files for the Safe AND for the Safe's verified Sickle; revoking removes both.
    function test_filerApprovedByOwnerAllowed_andRevocable() public {
        vm.prank(safe);
        consent.setFiler(keeper, true);
        _assertAllowed(keeper, safe);
        _assertAllowed(keeper, sickle);

        vm.prank(safe);
        consent.setFiler(keeper, false);
        _assertRefused(keeper, safe);
        _assertRefused(keeper, sickle);
    }

    /// @notice The filer approval of one principal never extends to another's holder.
    function test_filerDoesNotLeakAcrossPrincipals() public {
        vm.prank(stranger);
        consent.setFiler(keeper, true);
        _assertRefused(keeper, safe);
        _assertRefused(keeper, sickle);
    }

    /// @notice REVERSE-CHECK MISMATCH: the Sickle says `safe` owns it, but the factory maps `safe` elsewhere. Neither
    ///         `safe` nor its filers may write for it.
    function test_ownerClaimWithoutFactoryRecordRefused() public {
        address orphan = address(new MockSickle(safe)); // owner() == safe, factory still maps safe -> sickle
        vm.prank(safe);
        consent.setFiler(keeper, true);
        _assertRefused(safe, orphan);
        _assertRefused(keeper, orphan);
    }

    /// @notice FORWARD-CHECK MISMATCH: the factory maps `safe` to the Sickle, but the Sickle names someone else. The
    ///         named owner is refused because the factory does not map it back, and so is `safe`.
    function test_factoryRecordWithoutOwnerClaimRefused() public {
        MockSickle s = MockSickle(sickle);
        s.setOwner(stranger);
        _assertRefused(stranger, sickle);
        _assertRefused(safe, sickle);
    }

    /// @notice A dirty `owner()` word is not an attestation, even when its low 160 bits name the right owner.
    function test_dirtyOwnerWordRefused() public {
        address dirty = address(new MockDirtyOwnerSickle(safe));
        factory.setSickle(safe, dirty);
        _assertRefused(safe, dirty);
    }

    /// @notice With no factory there is no owner path: only the holder and its own filers.
    function test_zeroFactory_onlyHolderAndItsFilers() public {
        TestConsent c = new TestConsent(address(0));
        assertFalse(c.canFile(safe, sickle), "no owner path without a factory");
        assertTrue(c.canFile(sickle, sickle));
        vm.prank(sickle);
        c.setFiler(keeper, true);
        assertTrue(c.canFile(keeper, sickle));
        vm.prank(safe);
        c.setFiler(stranger, true);
        assertFalse(c.canFile(stranger, sickle));
    }
}
