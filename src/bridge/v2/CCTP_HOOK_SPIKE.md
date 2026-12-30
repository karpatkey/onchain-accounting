# CCTP V2 hookData spike (plan task 6a)

How a CCTP V2 burn carries our invoice payload hash in `hookData`, and how the destination
verifies it, settled **before** the CCTP adapter v2 (task 6) is written. Demonstration code:
`test/bridge/v2/CctpHook.spike.fork.t.sol` — all 6 tests pass on an Ethereum mainnet fork
(command at the end). Task 6 implements the shapes proven here; nothing in this spike is production code.

## Verified sources

Circle's EVM contracts are proxies; the note cites the **implementation** sources verified
Sourcify `exact_match` (bytecode-identical to chain, so line numbers below are the deployed logic):

| Proxy (mainnet) | Implementation | Verified |
|---|---|---|
| TokenMessengerV2 `0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d` | `0x555e272506c06e7e559d57418563742afe363ec8` | sourcify.dev/server/v2/contract/1/0x555e2725…363ec8, exact_match |
| MessageTransmitterV2 `0x81D40F21F12A8F0E3252Bccb954D722d4c464B64` | `0xa30c41865729c248067704d4db9f38385cbe1186` | sourcify.dev/server/v2/contract/1/0xa30c4186…be1186, exact_match |
| TokenMinterV2 (the local minter) `0xfd78EE919681417d192449715b2594ab58f5D002` | — | Circle docs + fork read `tokenMessenger.localMinter()` |

Same addresses on every EVM chain (Circle docs, contract-addresses; fork read: Ethereum
`remoteTokenMessengers(3)` == `0x28b5a0e9…` == the Arbitrum TokenMessengerV2). File/line citations
refer to the sources in `circlefin/evm-cctp-contracts` (`src/v2/…`, `src/messages/v2/…`, `src/roles/…`).

Fork-read configuration (block 26633910, through the proxies):

```
MessageTransmitterV2.version()          = 1      (header format version; "V2" is the LAYOUT)
MessageTransmitterV2.localDomain()      = 0
MessageTransmitterV2.maxMessageBodySize = 8192   (8 KiB body cap)
MessageTransmitterV2.signatureThreshold = 2
MessageTransmitterV2.getNumEnabledAttesters = 2
MessageTransmitterV2.attesterManager    = 0xc16b03F84563C1467017C9F7216F8ad6098dc95a
TokenMessengerV2.messageBodyVersion()   = 1      (body format version)
TokenMessengerV2.localMinter()          = 0xfd78EE919681417d192449715b2594ab58f5D002 (TokenMinterV2)
TokenMessengerV2.remoteTokenMessengers(3) = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d
```

## 1. Source side: `depositForBurnWithHook`

Exact signature (TokenMessengerV2.sol:201-217):

```solidity
function depositForBurnWithHook(
    uint256 amount, uint32 destinationDomain, bytes32 mintRecipient, address burnToken,
    bytes32 destinationCaller, uint256 maxFee, uint32 minFinalityThreshold, bytes calldata hookData
) external notDenylistedCallers;
```

`require(hookData.length > 0, "Hook data is empty")` (:211) — the hook variant refuses empty
hookData; plain `depositForBurn` (:158-176) passes `msg.data[0:0]`. `_depositForBurn` then requires
`amount > 0`, `mintRecipient != 0` and `maxFee < amount` (:307-309), burns via the local minter
(BaseTokenMessenger.sol:236-257: `transferFrom(msg.sender → minter)` then `minter.burn`), formats
the body (BurnMessageV2.sol:68-89) and calls `MessageTransmitterV2.sendMessage`
(TokenMessengerV2.sol:330-337) with `(destinationDomain, destinationTokenMessenger,
destinationCaller, minFinalityThreshold, body)`.

**Where hookData lands** — BurnMessageV2 body layout (BurnMessageV2.sol:24-40, `HOOK_DATA_INDEX = 228`
:52, `_getHookData` :138-145; `hookData` runs to end-of-body, no length prefix):

```
body:   version@0(4) burnToken@4(32) mintRecipient@36(32) amount@68(32) messageSender@100(32)
        maxFee@132(32) feeExecuted@164(32) expirationBlock@196(32) hookData@228(..)
```

Header layout (MessageV2.sol:31-47, `MESSAGE_BODY_INDEX = 148`), full-message offsets for the note:

```
header: version@0(4) sourceDomain@4(4) destinationDomain@8(4) nonce@12(32) sender@44(32)
        recipient@76(32) destinationCaller@108(32) minFinalityThreshold@140(4)
        finalityThresholdExecuted@144(4) messageBody@148(..)
hookData: message byte 376 (= 148 header + 228 fixed body) .. message end
```

**Limits.** On-chain: hookData non-empty (TokenMessengerV2.sol:211); the whole body ≤
`maxMessageBodySize` — `sendMessage` requires `messageBody.length <= maxMessageBodySize`
(MessageTransmitterV2.sol:151-154; mainnet value 8192 → hookData ≤ 7964 bytes). The destination
additionally re-verifies `fee == 0 || fee < amount` and `fee <= maxFee`
(TokenMessengerV2.sol:425-426) and expiry `expirationBlock == 0 || > block.number` (:418-421) —
`_formatMessageForRelay` always writes `expirationBlock = 0` (BurnMessageV2.sol:84-86), so burns
never expire. [INFERENCE] Circle's Attestation API may cap total message size off-chain; for our
32-byte hash it is irrelevant.

**Events.** `DepositForBurn` carries `bytes hookData` as its last parameter
(TokenMessengerV2.sol:50-61) and `MessageSent(bytes message)` carries the whole message
(MessageTransmitterV2.sol:38, :171-183). Fork-proven (test
`test_sourceSide_burnWithHook_landsHookDataAtOffset376`): a real `depositForBurnWithHook` emits a
408-byte message whose byte 376 holds exactly the `keccak256(payload)` we passed.

**The emitted message is not the attested message.** At send time the message carries
`nonce = 0` and `finalityThresholdExecuted = 0` (MessageV2.sol:63-64 declare `EMPTY_NONCE` /
`EMPTY_FINALITY_THRESHOLD_EXECUTED`; :93/:98 write them in `_formatMessageForRelay`); Circle
assigns both off-chain before attesting — the real
attested message in §5 has nonce `0x0aa1768d…` and `finalityThresholdExecuted = 2000`. So the
source adapter cannot learn its nonce from the call (it also gets no return value), and the
**completion side must take the message bytes from Circle's Attestation API**, not from events.

**Fee model (R1).** With `maxFee = 0`: source requires `0 < amount` ✓; destination requires
`feeExecuted <= maxFee` → `feeExecuted = 0` → `handleReceiveFinalizedMessage` mints
`amount - 0` to `mintRecipient` and mints nothing to the feeRecipient
(TokenMessengerV2.sol:373-377, BaseTokenMessenger.sol:278-308). The real attested message in §5
has `maxFee = 0`, `feeExecuted = 0` — attested in the wild. Credit = burned amount = delivered.

**Finality.** `minFinalityThreshold = 2000` (standard). The attested
`finalityThresholdExecuted ≥ minFinalityThreshold`; `receiveMessage` routes ≥ 2000 to
`handleReceiveFinalizedMessage` (no extra check), < 2000 to
`handleReceiveUnfinalizedMessage` which requires ≥ 500 (TokenMessengerV2.sol:277-279;
FinalityThresholds.sol:21-27). R7 (release only after finalized dispatch) ⇒ burn with 2000.

## 2. Destination side: who consumes hookData

`MessageTransmitterV2.receiveMessage(message, attestation)` (MessageTransmitterV2.sol:204-249):
verifies the attestation against **plain `keccak256(message)`** (Attestable.sol:227-262, digest at
:240 — no EIP-712 wrapper; 65-byte signatures, strictly increasing recovered attester order,
`signatureThreshold` of them; mainnet threshold 2), checks `destinationDomain == localDomain`,
`destinationCaller` (below), version, and nonce-unused (:296-313), marks the nonce used (:221),
then calls `IMessageHandlerV2(recipient).handleReceiveFinalizedMessage(...)` — `recipient` is the
**header** recipient, the local TokenMessengerV2.

`TokenMessengerV2.handleReceiveFinalizedMessage / handleReceiveUnfinalizedMessage`
(TokenMessengerV2.sol:236-288): check `msg.sender == localMessageTransmitter` and
`sender == remoteTokenMessengers[sourceDomain]` (BaseTokenMessenger.sol:213-233), then
`_handleReceiveMessage` → `_validatedReceivedMessage` (reads version, expiry, amount, fees,
mintRecipient, burnToken — **never reads hookData**) → `_mintAndWithdraw` mints to `mintRecipient`
via the local TokenMinterV2 (BaseTokenMessenger.sol:278-308) and emits `MintAndWithdraw`.

**Nothing on-chain calls back into the mint recipient.** hookData is inert data inside the
attested message; no Circle contract parses or executes it on the destination. There is **no
mandatory on-chain hook executor** in CCTP V2's USDC path: the integrator's own destination
contract is expected to read hookData. Circle's optional `GenericExecutor`
(`0xFa7be2f04F3Ad4ca969260729c6d45B5625984A7`, docs "contract-addresses") is the post-mint
executor their Forwarding Service drives; the "wrapper contract" doc
(developers.circle.com/cctp/post-mint-actions/wrapper-contract-requirements) describes replacing
it with your own contract — exactly our adapter. (The auto-executing hook of "CCTP for non-USDC"
/ Gateway is a different product layer with `executeWithCrossChainToken`; not applicable here.)
Because Circle attests hookData, the wrapper doc's rule applies verbatim: "Accept no extra
arguments … Because Circle attests to hookData, other callers who forward the transaction can't
alter those parameters", "Mint in the same call", "Allow any caller: the attestation grants
permission to mint, not the caller".

**destinationCaller semantics** (MessageTransmitterV2.sol:296-305): if the header
`destinationCaller != 0`, `receiveMessage` requires `msg.sender == destinationCaller`; if 0,
anyone may relay. This is how "completion open to anyone" composes with our adapter: the adapter
is the destinationCaller, so only the adapter can trigger the mint, and **anyone** may call the
adapter's completion (the attestation grants the mint, not the caller). Fork-proven (test
`test_destinationSide_destinationCallerGatesDirectRelay`): a third party calling
`receiveMessage` directly reverts `"Invalid caller for message"` and mints nothing.

## 3. Task-6 design decision

**Recommended (5 lines):**
1. Source: `escrow.dispatch` → adapter calls `depositForBurnWithHook(amount, dstDomain,
   mintRecipient = destination adapter, burnToken, destinationCaller = destination adapter,
   maxFee = 0, minFinalityThreshold = 2000, hookData = InvoiceV2Lib.hash(payload))`.
2. Destination: `complete(payload, message, attestation)` on the adapter — **permissionless**;
   first check `hookData == InvoiceV2Lib.hash(payload)` from the attested message (payload cannot
   be swapped), then `#387`'s provenance: header.recipient = local TokenMessengerV2,
   destinationCaller = self, finalityThresholdExecuted ≥ 2000, body.mintRecipient = self,
   body.messageSender = trusted sibling, body.amount == payload.credit (maxFee/feeExecuted = 0).
3. Relay: `messageTransmitter.receiveMessage(message, attestation)` (the adapter is the sole
   destinationCaller) → USDC mints to the adapter; verify by balance delta == body.amount.
4. Forward everything delivered to the escrow and release against the payload (funded
   pass-through, ADR 0012); bind `messageToInvoiceId[sourceDomain][nonce]` for bookkeeping.
5. Replay: the MessageTransmitter consumes `usedNonces[nonce]` (bytes32 nonce, Circle-assigned at
   attestation; nonce 0 pre-claimed) + the adapter's own usedNonces as defense in depth (#387).

Alternatives compared:
- **destinationCaller = 0 (anyone relays straight to the MessageTransmitter):** then a third party
  can mint into the adapter *without* the adapter's checks (front-running the relay). The
  completion can no longer bind "this tx's mint" by balance delta, and needs a second,
  event/nonce-attributed release path — the exact stuck-delivery complexity R5 then has to paper
  over. Strictly worse.
- **Circle's hook executor (Gateway/CCTPx `executeWithCrossChainToken`):** a different product
  (non-USDC expanded assets); not available for a plain USDC burn-and-mint, and its hooks run
  *inside* Circle's service — our R4 audit surface would leave the repo. Rejected.

The wrapper shape is Circle's own documented pattern (destinationCaller = wrapper, mintRecipient =
wrapper, hookData authenticated, any caller, one message per call, direct CALL no DELEGATECALL).

## 4. Positive-path test strategy (chosen and demonstrated)

Chosen: **(a) fork with the attester set patched** — Circle's `attesterManager`
(`0xc16b03F8…dc95a`) can `enableAttester` and `setSignatureThreshold` (Attestable.sol:96-107,
:158-164; manager-change itself is `onlyOwner` :124-129). `vm.prank(attesterManager)` of the real
manager is enough — no Circle key needed. Mainnet threshold is **2** and the attestation is two
65-byte signatures over plain `keccak256(message)`; the spike enables two test keys and assembles
the attestation ordered by increasing attester address (Attestable.sol:246-256).

Demonstrated in `CctpHookSpikeForkTest` (Ethereum fork at block 26633910, same-fork destination
simulation):
- `test_sourceSide_burnWithHook_landsHookDataAtOffset376` — real `depositForBurnWithHook` burn
  (whale, maxFee 0, finality 2000); emitted message parsed: hookData at 376, all fields at the
  documented offsets, nonce/finalityExecuted 0 at send; `DepositForBurn` event carries hookData.
- `test_sourceSide_limitChecks` — empty hookData reverts `"Hook data is empty"`, maxFee ≥ amount
  reverts `"Max fee must be less than amount"`; body cap leaves room for the hash.
- `test_destinationSide_testAttesterSignsHookMessage_adapterRelayMints` — test attesters enabled
  via the real manager; a crafted Arbitrum→Ethereum burn-with-hook message (body.version and
  header values read off the fork; burnToken = the real message's Arbitrum USDC so the real
  TokenMinterV2 maps it; mintRecipient = destinationCaller = the destination stub; messageSender =
  the trusted sibling) signed by the test keys is relayed by an **unprivileged caller** through
  the stub; the real `receiveMessage` path mints **real USDC** to the stub, nonce consumed.
  A swapped payload is rejected with `PayloadSwap` *before* any relay.
- `test_destinationSide_destinationCallerGatesDirectRelay` and `test_destinationSide_replayReverts`
  — destinationCaller gating and replay (see §2/§3).

Not chosen: (b) Circle's testnet sandbox — needs real Sepolia burns, Circle API keys and a
testnet MessageTransmitter attestation flow; slower and not reproducible in CI. The fork approach
reuses the repo's `BridgeTestBase` pattern and the real mainnet contracts.

## 5. Negative path: #387's real Circle-attested message

`test_realCircleMessage_emptyHookData_rejected` relays #387's real attested message (mainnet tx
`0x803bda77…c1552`, Arbitrum→Ethereum, 2.88 USDC) and parses it at the documented offsets:

```
len 376 (= 148+228) ⇒ hookData field EMPTY; sourceDomain 3; destinationDomain 0
nonce 0x0aa1768d…d09 (Circle-assigned); sender == recipient == 0x28b5a0e9… (same-address deploys)
destinationCaller 0 (this legacy one could be relayed by anyone); minFinality/Executed 2000/2000
body: burnToken 0xaf88d065…5831 (Arbitrum USDC); mintRecipient == messageSender == 0xC4A38A50…DD00
      amount 0x2bf200 == 2_880_000; maxFee 0; feeExecuted 0; expirationBlock 0
attestation: 130 bytes = 2 signatures (threshold 2)
```

The stub rejects it with `PayloadSwap` (empty hookData can never equal a payload hash) **before**
calling `receiveMessage` — nothing mints, the nonce stays free. A genuine Circle transfer without
our hook cannot settle an invoice, exactly the task-6 negative test.

## 6. Redesign risks for the plan's CCTP task

None found; the plan's task 6 stands as written. Checks:
- **hookData is authenticated** — the attestation signs `keccak256(message)` which *contains*
  hookData; payload binding through it is Circle-signed. ✓
- **Call shape** — `depositForBurnWithHook` differs from `depositForBurn` only by the trailing
  `bytes hookData`; empty hookData is refused, so invoices must always use the hook variant. ✓
- **Fee model** — `maxFee = 0` valid (`maxFee < amount`), `feeExecuted = 0` enforced ⇒
  delivered == burned == credit (R1); nothing mints to feeRecipient. ✓
- **maxFee = 0 / credit = amount** — attested in the wild (§5's real message). ✓
- **Lengths** — body cap 8192 ⇒ hookData ≤ 7964 bytes; our 32-byte hash fine. ✓
- **Finality** — standard 2000 takes the `handleReceiveFinalizedMessage` path with no extra
  destination-side check; R7 satisfied. Fast (1000) exists but we don't use it. ✓
- **destinationCaller = destination adapter is mandatory in our design** — with hookData and no
  Circle executor, leaving it 0 would let anyone mint into the adapter outside the adapter's
  checks; dispatch must require the wired sibling (destination adapter address) and revert
  otherwise. [INFERENCE from Circle's wrapper doc + destinationCaller semantics.]
- **Nonce unknowable at burn time** (Circle assigns it at attestation; no return value) — the
  adapter binds invoice→nonce at completion, not dispatch (#387 already does). Our *payload*
  nonce (task 1) is our own dispatch nonce — unrelated. ✓
- **Per-chain adapter addresses** — unlike TokenMessengerV2/MessageTransmitterV2 (same address
  everywhere), our adapters differ per chain (constructor args): burn-time
  `mintRecipient`/`destinationCaller` reference the *destination* adapter, and the destination's
  `trustedRemoteAdapter[source]` references the *source* adapter. Three cross-references wired per
  chain pair at deploy (plan §Addresses). The spike exercises distinct sibling/adapter addresses. ✓
- **Malicious message aimed at our destinationCaller** (third-party burn with our destinationCaller
  and garbage hookData): only our adapter can relay it; our adapter rejects it; no state, no mint.
  Griefing-free. ✓

## Test command and result

```
export ETH_RPC_URL="https://eth-mainnet.g.alchemy.com/v2/$ALCHEMY_API_KEY"
forge test --match-path test/bridge/v2/CctpHook.spike.fork.t.sol -vv
```

```
Ran 6 tests for test/bridge/v2/CctpHook.spike.fork.t.sol:CctpHookSpikeForkTest
[PASS] test_destinationSide_destinationCallerGatesDirectRelay() (gas: 140202)
[PASS] test_destinationSide_replayReverts() (gas: 361322)
[PASS] test_destinationSide_testAttesterSignsHookMessage_adapterRelayMints() (gas: 484966)
[PASS] test_realCircleMessage_emptyHookData_rejected() (gas: 93713)
[PASS] test_sourceSide_burnWithHook_landsHookDataAtOffset376() (gas: 491554)
[PASS] test_sourceSide_limitChecks() (gas: 404775)
Suite result: ok. 6 passed; 0 failed; 0 skipped; finished in 567.69ms (42.67ms CPU time)
```
