// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {InvoiceV2Lib} from "../../../src/bridge/v2/InvoiceV2Lib.sol";

/// External wrappers, so reverts inside the library surface as call reverts the tests can expect.
contract InvoiceV2LibHarness {
    function encode(InvoiceV2Lib.Invoice memory i) external pure returns (bytes memory) {
        return InvoiceV2Lib.encode(i);
    }

    function decode(bytes memory data) external pure returns (InvoiceV2Lib.Invoice memory) {
        return InvoiceV2Lib.decode(data);
    }

    function hash(InvoiceV2Lib.Invoice memory i) external pure returns (bytes32) {
        return InvoiceV2Lib.hash(i);
    }

    function epochOf(uint64 timestamp, uint64 epochLength) external pure returns (uint64) {
        return InvoiceV2Lib.epochOf(timestamp, epochLength);
    }

    function toCanonical(uint256 amount, uint8 decimals) external pure returns (uint256) {
        return InvoiceV2Lib.toCanonical(amount, decimals);
    }

    function fromCanonical(uint256 canonical, uint8 decimals) external pure returns (uint256) {
        return InvoiceV2Lib.fromCanonical(canonical, decimals);
    }
}

contract InvoiceV2LibTest is Test {
    InvoiceV2LibHarness internal h;

    function setUp() public {
        h = new InvoiceV2LibHarness();
    }

    function _sample() internal pure returns (InvoiceV2Lib.Invoice memory) {
        return InvoiceV2Lib.Invoice({
            sourceChainId: 1,
            destinationChainId: 42161,
            adapterId: keccak256("CCIP/v2"),
            fund: address(0xF00D),
            asset: bytes32("USDC"),
            nonce: 7,
            epoch: 499296,
            credit: 1_000e18,
            dispatchedAt: 1797468000
        });
    }

    function _assertEq(InvoiceV2Lib.Invoice memory a, InvoiceV2Lib.Invoice memory b) internal pure {
        assertEq(a.sourceChainId, b.sourceChainId, "sourceChainId");
        assertEq(a.destinationChainId, b.destinationChainId, "destinationChainId");
        assertEq(a.adapterId, b.adapterId, "adapterId");
        assertEq(a.fund, b.fund, "fund");
        assertEq(a.asset, b.asset, "asset");
        assertEq(a.nonce, b.nonce, "nonce");
        assertEq(a.epoch, b.epoch, "epoch");
        assertEq(a.credit, b.credit, "credit");
        assertEq(a.dispatchedAt, b.dispatchedAt, "dispatchedAt");
    }

    // ------------------------------------------------------------------ encoding

    function testFuzz_roundTrip(InvoiceV2Lib.Invoice memory i) public view {
        bytes memory data = h.encode(i);
        assertEq(data.length, InvoiceV2Lib.ENCODED_LENGTH, "fixed length");
        _assertEq(h.decode(data), i);
    }

    function test_versionIsTheFirstWord() public view {
        bytes memory data = h.encode(_sample());
        assertEq(uint256(bytes32(data)), InvoiceV2Lib.VERSION);
    }

    /// Every field changes the hash: a payload the destination accepts cannot differ from the dispatched one in any
    /// field the counters or the release depend on. `which` picks the field, `salt` the new value.
    function testFuzz_everyFieldChangesTheHash(uint8 which, uint256 salt) public view {
        InvoiceV2Lib.Invoice memory a = _sample();
        InvoiceV2Lib.Invoice memory b = _sample();
        which = which % 9;
        if (which == 0) {
            b.sourceChainId = uint64(salt) == a.sourceChainId ? a.sourceChainId + 1 : uint64(salt);
        } else if (which == 1) {
            b.destinationChainId = uint64(salt) == a.destinationChainId ? a.destinationChainId + 1 : uint64(salt);
        } else if (which == 2) {
            b.adapterId = bytes32(salt) == a.adapterId ? ~a.adapterId : bytes32(salt);
        } else if (which == 3) {
            b.fund = address(uint160(salt)) == a.fund ? address(~uint160(a.fund)) : address(uint160(salt));
        } else if (which == 4) {
            b.asset = bytes32(salt) == a.asset ? ~a.asset : bytes32(salt);
        } else if (which == 5) {
            b.nonce = uint64(salt) == a.nonce ? a.nonce + 1 : uint64(salt);
        } else if (which == 6) {
            b.epoch = uint64(salt) == a.epoch ? a.epoch + 1 : uint64(salt);
        } else if (which == 7) {
            b.credit = salt == a.credit ? a.credit + 1 : salt;
        } else {
            b.dispatchedAt = uint64(salt) == a.dispatchedAt ? a.dispatchedAt + 1 : uint64(salt);
        }
        assertTrue(h.hash(a) != h.hash(b), "a changed field must change the hash");
        _assertEq(h.decode(h.encode(b)), b);
    }

    function testFuzz_otherLengthsRevert(uint16 length) public {
        vm.assume(length != InvoiceV2Lib.ENCODED_LENGTH);
        bytes memory data = new bytes(length);
        vm.expectRevert(abi.encodeWithSelector(InvoiceV2Lib.InvalidPayloadLength.selector, uint256(length)));
        h.decode(data);
    }

    function test_trailingBytesRevert() public {
        bytes memory data = abi.encodePacked(h.encode(_sample()), bytes1(0x01));
        vm.expectRevert(abi.encodeWithSelector(InvoiceV2Lib.InvalidPayloadLength.selector, data.length));
        h.decode(data);
    }

    function test_otherVersionReverts() public {
        bytes memory data = h.encode(_sample());
        assembly {
            mstore(add(data, 32), 2)
        }
        vm.expectRevert(abi.encodeWithSelector(InvoiceV2Lib.UnsupportedVersion.selector, uint8(2)));
        h.decode(data);
    }

    /// A word with high bits set beyond its type is rejected, so one byte string decodes to exactly one invoice.
    function test_dirtyHighBitsRevert() public {
        bytes memory data = h.encode(_sample());
        // word 4 is `fund` (address): set a bit above the low 160
        assembly {
            mstore8(add(data, add(32, mul(4, 32))), 0x01)
        }
        vm.expectRevert();
        h.decode(data);
    }

    // ------------------------------------------------------------------ route id

    function test_routeIdIsDirectionalAndAdapterSpecific() public pure {
        bytes32 ccip = keccak256("CCIP/v2");
        bytes32 stargate = keccak256("Stargate/v2");
        bytes32 r = InvoiceV2Lib.routeId(1, 42161, ccip);
        assertTrue(r != InvoiceV2Lib.routeId(42161, 1, ccip), "direction matters");
        assertTrue(r != InvoiceV2Lib.routeId(1, 42161, stargate), "adapter matters");
        assertEq(InvoiceV2Lib.routeIdOf(_sample()), r);
    }

    // ------------------------------------------------------------------ epochs

    function test_epochOf_hourBoundaries() public view {
        uint64 hour = 3600;
        assertEq(h.epochOf(0, hour), 0);
        assertEq(h.epochOf(hour - 1, hour), 0, "last second of epoch 0");
        assertEq(h.epochOf(hour, hour), 1, "first second of epoch 1");
        assertEq(h.epochOf(1797468000, hour), 499296);
    }

    function test_epochOf_zeroLengthReverts() public {
        vm.expectRevert(InvoiceV2Lib.ZeroEpochLength.selector);
        h.epochOf(1, 0);
    }

    // ------------------------------------------------------------------ canonical scale

    function test_toCanonical_commonDecimals() public view {
        assertEq(h.toCanonical(1e6, 6), 1e18, "USDC: 1 token");
        assertEq(h.toCanonical(1e18, 18), 1e18, "18 decimals unchanged");
        assertEq(h.toCanonical(1e8, 8), 1e18, "WBTC: 1 token");
        assertEq(h.toCanonical(1e24, 24), 1e18, "24 decimals: 1 token");
        assertEq(h.toCanonical(1e6 - 1, 24), 0, "below 1 canonical unit rounds down");
    }

    function testFuzz_canonicalRoundTripUpTo18(uint128 amount, uint8 decimals) public view {
        decimals = decimals % 19; // 0..18
        assertEq(h.fromCanonical(h.toCanonical(amount, decimals), decimals), amount);
    }

    /// Above 18 decimals the conversion rounds down: the canonical credit never exceeds the token amount's value.
    function testFuzz_toCanonicalNeverRoundsUp(uint128 amount, uint8 decimals) public view {
        decimals = 19 + (decimals % 18); // 19..36
        assertLe(h.fromCanonical(h.toCanonical(amount, decimals), decimals), amount);
    }

    function test_decimalsAboveMaxRevert() public {
        vm.expectRevert(abi.encodeWithSelector(InvoiceV2Lib.DecimalsTooLarge.selector, uint8(37)));
        h.toCanonical(1, 37);
        vm.expectRevert(abi.encodeWithSelector(InvoiceV2Lib.DecimalsTooLarge.selector, uint8(37)));
        h.fromCanonical(1, 37);
    }
}
