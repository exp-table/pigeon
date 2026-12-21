<img align="right" width="150" height="150" top="100" src="./public/readme.png">

# pigeon • [![tests](https://github.com/exp-table/pigeon/actions/workflows/ci.yml/badge.svg?label=tests)](https://github.com/exp-table/pigeon/actions/workflows/ci.yml) ![license](https://img.shields.io/github/license/refcell/femplate?label=license) ![solidity](https://img.shields.io/badge/solidity-%5E0.8.21-lightgrey)

**Pigeon** is an open-source modular testing toolkit for cross-chain application development using Arbitrary Message Bridges (AMBs) or RFQ-based bridges.

- Simulates cross-chain transactions as close to mainnet.
- Helps run cross-chain unit tests on forked mainnet.
- Simulate the off-chain infrastructure of AMBs.

The library is designed to work with the Foundry testing framework and can be used to streamline the testing process for applications that rely on cross-chain communication.

## Why Pigeon?
Arbitrary Message Bridges (AMB) like LayerZero, Axelar, Hyperlane, Celer IM, Wormhole, etc. and RFQ-based bridges like Across. operate alongside multiple off-chain actors. Hence mocking their entire infrastructure during unit testing is tricky for cross-chain application developers. 

Thanks to Pigeon, which will simplify the life of cross-chain application developers by simulating the off-chain infrastructure of such AMBs, helping developers write unit testing across multiple forked networks seamlessly.

By doing near mainnet testing, developers can quickly check sender authentication & other security assumptions associated with cross-chain application development.

### Supported Bridges

| Bridge | Messaging | Gas Estimation |
| --------- | :----------: | :---------: |
| Hyperlane |      ✅      | ✅  |
| LayerZero |      ✅      | ✅  |
| LayerZero V2 |      ✅      | ✅  |
| Celer     |      ✅      |   |
| Axelar    |      ✅      |   |
| Wormhole    |      ✅      |   |
| Stargate  |      ✅      |   |
| Across    |      ✅      |   |
| CCIP      |      ✅      | ✅  |
| CCIP 2.0  |      ✅      | ✅  |
| a.DI      |      ✅      |    |
| Arbitrum (native) |      ✅      |    |
| Relay     |      ✅      |    |
| CCTP V2   |      ✅      |    |
| Circle Gateway |      ✅      |    |
## Getting Started

### Installation

To install with [**Foundry(git)**](https://github.com/foundry-rs/foundry):

```sh
$ forge install exp-table/pigeon
```
Add `pigeon/=lib/pigeon/` to foundry remappings

### Usage

Once installed, you can use the helper contracts of Pigeon by importing them into your test files.

It is made to be as simple as instantiating the helper in your test file and simply calling `help` with the appropriate parameters.
We have provided examples in the test files.

Without gas estimation (Hyperlane):

```solidity
vm.recordLogs();
_someCrossChainFunctionInYourContract(L2_DOMAIN, TypeCasts.addressToBytes32(address(target)));
Vm.Log[] memory logs = vm.getRecordedLogs();
hyperlaneHelper.help(L1_HLMailbox, L2_HLMailbox, L2_FORK_ID, logs);
```

With gas estimation (Hyperlane):

```solidity
vm.recordLogs();
_someCrossChainFunctionInYourContract(L2_DOMAIN, TypeCasts.addressToBytes32(address(target)));
Vm.Log[] memory logs = vm.getRecordedLogs();
hyperlaneHelper.helpWithEstimates(L1_Mailbox, L2_HLMailbox, L2_FORK_ID, logs);
```

CCIP (Chainlink CCIP — supports both 1.5 `CCIPSendRequested` and 1.6 `CCIPMessageSent` events):

```solidity
vm.recordLogs();
_yourCcipSendOnSourceChain(DST_CHAIN_SELECTOR, address(target), data);
Vm.Log[] memory logs = vm.getRecordedLogs();
ccipHelper.help(CcipHelper.HelpArgs({
    dstForkId: DST_FORK_ID,
    dstRouter: DST_ROUTER,
    expDstChainSelector: DST_CHAIN_SELECTOR,
    srcOnRamp: address(0), // optional emitter filter; 0 = accept any OnRamp
    logs: logs
}));
```

`helpWithEstimates(...)` additionally emits `ccipFeePaid`, `ccipFeeToken`, (and `ccipFeeValueJuels` for 1.6) decoded from the source emission. The helper invokes the receiver via `Router.routeMessage` from a prank as the resolved OffRamp, and credits destination tokens to the receiver via `deal()`. It does **not** exercise `TokenPool.releaseOrMint`, rate limits, RMN curse checks, or USDC CCTP attestations. CCIP 1.5 messages with non-empty `tokenAmounts` revert.

CCIP 2.0 (lanes on OnRamp 2.0.0 — a separate helper; `CcipHelper` above does not read 2.0 events):

```solidity
vm.recordLogs();
_yourCcipSendOnSourceChain(DST_CHAIN_SELECTOR, address(target), data);
Vm.Log[] memory logs = vm.getRecordedLogs();
ccipV2Helper.help(CcipV2Helper.HelpArgs({
    dstForkId: DST_FORK_ID,
    dstRouter: DST_ROUTER,
    expDstChainSelector: DST_CHAIN_SELECTOR, // 0 ⇒ accept any
    srcOnRamp: address(0),                   // address(0) ⇒ accept any
    logs: logs
}));
```

`CcipV2Helper` credits the destination token to the message's `tokenReceiver` via `deal()` and invokes the receiver via `Router.routeMessage` with the message's `ccipReceiveGasLimit`, from a prank as the OffRamp named in the message. It does **not** exercise verifier signatures, `TokenPool.releaseOrMint`, rate limits, RMN curse checks, or USDC CCTP attestations. Notes:

- EVM destinations only.
- Before delivering, the helper applies the OffRamp's own message checks on the destination fork: the message's OffRamp is registered on `dstRouter`, the OffRamp's chain selector is the message's destination, the source chain is enabled and allows the message's OnRamp, and `OffRamp.getCCVsForMessage` accepts the message. The last one rejects a faster-than-finality message sent to a receiver that did not opt in (`OffRampRejectedMessage` wrapping `InvalidRequestedFinality`).
- With `expDstChainSelector: 0`, a message that is not for this fork (another chain's selector, an OffRamp not registered on `dstRouter`, or a non-EVM destination) is skipped and left for a later `help` call with the right fork. With an explicit selector the same mismatch reverts (`OffRampNotRegistered`, `WrongDestinationFork`): the fork, router and selector passed in do not belong together. There is no fallback to another OffRamp.
- The log must be emitted by the OnRamp named in the message (`OnRampMismatch` otherwise).
- If `help` reverts, the previously active fork is selected again and the original revert data is re-raised.
- `helpWithEstimates(...)` emits `ccipFeePaid` and `ccipFeeToken`; `ccipFeePaid` is the sum of the message receipts, i.e. the quoted fee, not any overpaid `msg.value`.
- `decodeLog(topics, data)` returns the decoded message for assertions.
- Token amounts are converted from source to destination decimals when the source pool data is the standard `abi.encode(uint8 decimals)`; pools that encode something else (e.g. a rate) are credited the source amount unchanged.
- The receiver is called only if it passes the OffRamp's ERC-165 check: it must support `IAny2EVMMessageReceiver`, must not claim `0xffffffff`, and must support ERC-165.
- When a lane migrates to 2.0 its OnRamp address changes and it emits the 2.0 event, which `CcipHelper` ignores: switch that lane's tests to `CcipV2Helper`. `AdiHelper` composes `CcipHelper` only, so a.DI over a lane that has migrated to 2.0 is not delivered yet.
- Call `vm.stopPrank()` before `help`: the helper's own OffRamp prank cannot override an ongoing `startPrank`.

a.DI (Aave Delivery Infrastructure — composes `CcipHelper`, `LayerZeroV2Helper`, `HyperlaneHelper`, and `ArbitrumNativeHelper`):

```solidity
// Eth → Arb (Arbitrum native bridge)
adiHelper.helpEthToArb(AdiHelper.EthToArbArgs({
    l2ForkId: ARB_FORK_ID,
    l1Inbox: ARB_INBOX,
    l1Bridge: ARB_BRIDGE,
    expectedL1CCC: L1_CCC,
    logs: logs
}));

// Arb → Eth (multi-bridge consensus — set address(0) on AMBs you want to skip)
adiHelper.helpMultiBridge(AdiHelper.MultiBridgeArgs({
    dstForkId: ETH_FORK_ID,
    dstCcipRouter: ETH_CCIP_ROUTER,
    dstCcipChainSelector: ETH_CCIP_CHAIN_SELECTOR,
    srcCcipOnRamp: address(0),
    dstLzEndpoint: LZ_ENDPOINT_V2,
    srcHlMailbox: address(0), // skip Hyperlane on this lane
    dstHlMailbox: address(0),
    logs: logs
}));
```

**Funding**: a.DI's `CrossChainController` must hold native to pay AMB fees. Caller MUST `vm.deal(address(L1_CCC), N ether)` BEFORE invoking `forwardMessage` — the helper does NOT fund the CCC.

**AMB endpoint addresses**: read each deployed adapter's configured AMB endpoint via its public getter (`HL_MAIL_BOX()`, `LZ_ENDPOINT()`, `getRouter()`) and pass that to `MultiBridgeArgs`. Do NOT hardcode canonical AMB addresses — deployments may use custom AMB infrastructure (different validator sets / ISMs / etc.).

Circle Gateway (unified USDC balance — there is NO source-chain message to relay; the helper plays Circle's attestation signer):

```solidity
CircleGatewayHelper gw = new CircleGatewayHelper(0); // 0 = default test signer key; persistent across forks

// optional source-side realism: fund + deposit into GatewayWallet on the source fork
gw.helpDeposit(ETH_FORK_ID, ETH_USDC, depositor, 1000e6);

// describe the transfer (Gateway domains: Ethereum 0, Avalanche 1, OP 2, Arbitrum 3, Base 6, Polygon 7, ...)
CircleGatewayHelper.TransferSpec memory spec =
    gw.buildSpec(0, 3, ETH_USDC, ARB_USDC, depositor, recipient, destinationCaller, 1000e6, hookData);

// mint on the destination fork through the REAL GatewayMinter (pranked as destinationCaller when set)
CircleGatewayHelper.Attested memory a = gw.help(ARB_FORK_ID, spec);
// or hand the signed payload to a destination adapter that calls gatewayMint itself
gw.helpMintViaAdapter(ARB_FORK_ID, address(adapter), spec);
// or just attest and drive gatewayMint yourself (optionally with an explicit maxBlockHeight)
a = gw.helpAttest(ARB_FORK_ID, spec);
```

`helpSet` / `helpMintViaAdapterSet` / `helpAttestSet` use the `AttestationSet` wire format (several specs, one atomic mint; a set of one stays a set). `a.transferSpecHashes` are the minter's replay keys (`isTransferSpecHashUsed`). Attestations are EIP-191 (`personal_sign` over `keccak256(payload)`), valid through 1000 blocks from the destination fork's block by default; the minter's own checks (signer, expiry, domain, caller, token, replay, denylist, pause) all run for real. A reverting destination call restores your previously selected fork before re-raising.

To display estimations, run the `npm install` and `npm run compile` commands from the [utils/scripts directory](./utils/scripts) before running your tests. Then run tests with the `--ffi` flag and `ENABLE_ESTIMATES` env variable set to `true.`

**Gas estimation** is the gas costs required in native tokens to pay for the message delivery.

**Warning** As of now, it only supports the message execution and is not sensible to gas limits (a function of the fee you usually pay to the protocols).

## Local Development
Welcoming all open-source contributors to maintain & continue integrating more cross-chain messaging bridges to Pigeon. To do so,

**Step 1:** Clone the repository
```sh
$ git clone https://github.com/exp-table/pigeon
```

**Step 2:** Add Environment variables. Create a new file `.env` in the root directory and add the following lines.

```sh
ETH_MAINNET_RPC_URL=
POLYGON_MAINNET_RPC_URL=
ARBITRUM_MAINNET_RPC_URL=
BASE_MAINNET_RPC_URL=


# optional (true/false)
ENABLE_ESTIMATES=
```

**note**: Publicly available RPCs can also be used, but for better performance archive node urls are suggested.

**Step 3:** Install required node_modules (only if you wish to explore gas estimation)

```sh
$  npm install 
$  npm run compile
```

**Step 4:** Create a PR to the `main` branch. Clearly specify your changes in the PR description with a suitable title. Please make sure to double-check if the tests are passing.

If you have any further questions or need assistance, please don't hesitate to reach out by opening an issue on the GitHub repository.

### Notable Mentions

- [femplate](https://github.com/refcell/femplate)
- [foundry](https://github.com/foundry-rs/foundry)
- [solady](https://github.com/Vectorized/solady)
- [forge-std](https://github.com/brockelmore/forge-std)
- [forge-template](https://github.com/foundry-rs/forge-template)
- [foundry-toolchain](https://github.com/foundry-rs/foundry-toolchain)

### Disclaimer

_These smart contracts are being provided as is. No guarantee, representation or warranty is being made, express or implied, as to the safety or correctness of the user interface or the smart contracts. They have not been audited and as such there can be no assurance they will work as intended, and users may experience delays, failures, errors, omissions, loss of transmitted information or loss of funds. The creators are not liable for any of the foregoing. Users should proceed with caution and use at their own risk._

See [LICENSE](./LICENSE) for more details.
