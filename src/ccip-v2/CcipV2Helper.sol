// SPDX-License-Identifier: MIT
pragma solidity >=0.8.5;

/// library imports
import "forge-std/Test.sol";

/// local imports
import {Client} from "../ccip/interfaces/Client.sol";
import {IRouter} from "../ccip/interfaces/IRouter.sol";
import {IAny2EVMMessageReceiver} from "../ccip/interfaces/IAny2EVMMessageReceiver.sol";
import {MessageV1Codec} from "./libraries/MessageV1Codec.sol";

interface ICcipV2ERC165 {
    function supportsInterface(bytes4 interfaceId) external view returns (bool);
}

interface ICcipV2ERC20 {
    function balanceOf(address account) external view returns (uint256);
}

/// @notice The CCIP 2.0 `OffRamp` views the helper reads on the destination fork. Structs mirror `OffRamp.sol` 2.0.0.
interface ICcipV2OffRamp {
    struct StaticConfig {
        uint64 localChainSelector;
        uint16 gasForCallExactCheck;
        address rmnRemote;
        address tokenAdminRegistry;
        uint32 maxGasBufferToUpdateState;
    }

    struct SourceChainConfig {
        address router;
        bool isEnabled;
        bytes[] onRamps;
        address[] defaultCCVs;
        address[] laneMandatedCCVs;
    }

    function getStaticConfig() external view returns (StaticConfig memory);

    function getSourceChainConfig(uint64 sourceChainSelector) external view returns (SourceChainConfig memory);

    function getCCVsForMessage(bytes calldata encodedMessage)
        external
        view
        returns (address[] memory requiredCCVs, address[] memory optionalCCVs, uint8 threshold);
}

/// @title CcipV2Helper
/// @notice Helps simulate Chainlink CCIP 2.0 message + token transfers across forked chains.
/// @dev For CCIP 1.5 and 1.6 lanes use `CcipHelper` (src/ccip/CcipHelper.sol). This helper only reads the CCIP 2.0
/// `OnRamp.CCIPMessageSent(uint64,address,bytes32,address,uint256,bytes,Receipt[],bytes[])` source-side event
/// (OnRamp 2.0.0) and ignores every other log.
/// @dev For each match it switches to the destination fork, deals the destination token to the message's
/// `tokenReceiver`, and pranks as the OffRamp named in the message to call `IRouter.routeMessage` with the message's
/// `ccipReceiveGasLimit`, so the receiver's `ccipReceive` runs under realistic `onlyOffRamp` semantics. Only EVM
/// destinations are supported.
/// @dev Before delivering, the helper applies the checks the real OffRamp makes on the message, reading the OffRamp
/// on the destination fork:
/// - the OffRamp named in the message is registered on `dstRouter` for the source chain;
/// - the OffRamp's own chain selector equals the message's destination selector (several destination chains share
///   one OffRamp address, so the address alone does not identify the chain);
/// - the source chain is enabled on the OffRamp, routes through `dstRouter`, and allows the message's OnRamp;
/// - `OffRamp.getCCVsForMessage(encodedMessage)` succeeds. This is the OffRamp's own receiver/pool/lane resolution,
///   and it is where a faster-than-finality message to a receiver that did not opt in is rejected.
/// On the source side, the log must have been emitted by the OnRamp named in the message.
/// @dev With `expDstChainSelector == 0` (accept any), a message that is not for this fork (non-EVM destination,
/// OffRamp not registered on `dstRouter`, or another chain's selector) is skipped and left undelivered, so a later
/// `help` for the right fork still delivers it. With an explicit selector those cases revert: the fork, router and
/// selector passed in do not belong together. Every other failed check reverts in both modes.
/// @dev Token amounts are converted from source to destination decimals the way `TokenPool._calculateLocalAmount` does,
/// when the source pool data is the standard `abi.encode(uint8 sourceDecimals)`. Pools that put anything else there
/// (e.g. a rate) are credited the source-denominated amount unchanged.
/// @dev The receiver is called only if it supports `IAny2EVMMessageReceiver` through the same three-step ERC-165 check
/// the OffRamp uses (the receiver interface, not `0xffffffff`, then ERC-165 itself, each with a 30k gas cap).
/// @dev This helper exercises the receiver callback only. It does NOT exercise the real OffRamp execution path, so
/// verifier signatures, `TokenPool.releaseOrMint`, rate limits, RMN curse checks, and CCTP attestations are NOT
/// simulated. Tokens are credited via `StdCheats.deal`, and the amount reported to the receiver is the computed one
/// (the OffRamp reports the receiver's balance change, which differs for fee-on-transfer tokens).
/// @dev The fee emitted by `helpWithEstimates` is the sum of the receipts' `feeTokenAmount` (the quoted fee, not any
/// overpaid `msg.value`).
/// @dev If `help` reverts, the fork that was active before the call is selected again and the revert data is re-raised
/// unchanged.
contract CcipV2Helper is Test {
    /// @dev keccak256 of the CCIP 2.0 `OnRamp.CCIPMessageSent` event signature.
    /// signature: CCIPMessageSent(uint64,address,bytes32,address,uint256,bytes,(address,uint32,uint32,uint256,bytes)[],bytes[])
    bytes32 public constant CCIP_MESSAGE_SENT_SELECTOR =
        0x371bc2ff0a006f4ef863b1d27a065d4e9f938b6d883eb154572b4aea593b32cc;

    /// @dev Vendored CCIP 2.0 `OnRamp.Receipt` struct. Used only for log decoding.
    struct OnRampReceipt {
        address issuer;
        uint32 destGasLimit;
        uint32 destBytesOverhead;
        uint256 feeTokenAmount;
        bytes extraArgs;
    }

    /// @notice A decoded CCIP 2.0 send (EVM destination, at most one token transfer as CCIP 2.0 allows)
    struct Message {
        bytes32 messageId;
        uint64 sourceChainSelector;
        uint64 destChainSelector;
        address sender;
        address receiver;
        uint32 ccipReceiveGasLimit;
        bytes4 finality; // requested finality (see Chainlink's `FinalityCodec`); 0 = wait for finality
        bytes data;
        address onRamp; // source OnRamp named in the message
        address offRamp; // destination OffRamp the source OnRamp addressed the message to
        address feeToken;
        uint256 feeTokenAmount; // sum of the receipts' feeTokenAmount
        uint256 amountBeforePoolFees;
        bool hasToken;
        address sourceToken;
        address destToken;
        address tokenReceiver;
        uint256 amount; // after source pool fees, in SOURCE token decimals (see `sourcePoolData`)
        bytes sourcePoolData; // source pool's extraData; standard pools: abi.encode(uint8 sourceDecimals)
        bytes encodedMessage; // the `MessageV1Codec`-packed message; its keccak256 is the messageId
    }

    struct HelpArgs {
        uint256 dstForkId; // destination fork id created via vm.createSelectFork
        address dstRouter; // destination chain Router (Router 1.2.0)
        uint64 expDstChainSelector; // expected destination chain selector; 0 ⇒ accept any
        address srcOnRamp; // expected emitter of CCIPMessageSent; address(0) ⇒ accept any
        Vm.Log[] logs; // logs captured via vm.recordLogs / vm.getRecordedLogs
    }

    error ReceiverCallFailed(bytes returnData);
    error OnlySelf();
    /// @dev the log was not emitted by the OnRamp named in the message
    error OnRampMismatch(address emitter, address messageOnRamp);
    /// @dev the message's OffRamp is not registered on `dstRouter` for the source chain: wrong fork, router or block
    error OffRampNotRegistered(address offRamp, uint64 sourceChainSelector);
    /// @dev the destination fork is a different chain from the one the message is addressed to
    error WrongDestinationFork(uint64 messageDestChainSelector, uint64 forkChainSelector);
    error SourceChainNotEnabled(uint64 sourceChainSelector);
    /// @dev the OffRamp routes this source chain through a different Router than `dstRouter`
    error RouterMismatch(address offRampRouter, address dstRouter);
    error OnRampNotAllowed(address onRamp);
    /// @dev `OffRamp.getCCVsForMessage` reverted, e.g. `InvalidRequestedFinality` for a faster-than-finality message
    /// to a receiver that only accepts finalized messages
    error OffRampRejectedMessage(bytes revertData);
    error MessageIdMismatch(bytes32 messageId);
    error HeaderMismatch();
    error NotEvmAddress(uint256 length);
    error NotMessageSent();
    error DecimalsOverflow(uint8 sourceDecimals, uint8 localDecimals);

    mapping(bytes32 => bool) internal _processedMessageIds;

    /// @dev The helper calls itself on the destination fork and keeps its delivered-message record across forks, so it
    /// must exist on every fork, whichever one it was deployed or is called on.
    constructor() {
        vm.makePersistent(address(this));
    }

    //////////////////////////////////////////////////////////////
    //                  EXTERNAL FUNCTIONS                      //
    //////////////////////////////////////////////////////////////

    /// @notice helps relay CCIP 2.0 messages to a single destination
    /// @param args the relay arguments
    function help(HelpArgs memory args) external {
        _help(args, false);
    }

    /// @notice helps relay CCIP 2.0 messages to multiple destinations
    /// @param argsArray array of per-destination relay arguments
    function help(HelpArgs[] memory argsArray) external {
        for (uint256 i; i < argsArray.length; ++i) {
            _help(argsArray[i], false);
        }
    }

    /// @notice relays CCIP 2.0 messages and emits the source-side fee paid for each delivered message
    /// @param args the relay arguments
    /// @dev emits `ccipFeePaid` (uint256, the sum of the receipts, i.e. the quoted fee) and `ccipFeeToken` (address)
    /// per message.
    function helpWithEstimates(HelpArgs memory args) external {
        _help(args, true);
    }

    /// @notice decodes a CCIP 2.0 `CCIPMessageSent` log
    /// @dev external so `MessageV1Codec` can decode from calldata; also usable from tests to assert message fields
    /// @param topics the log topics
    /// @param data the log data
    /// @return m the decoded message
    function decodeLog(bytes32[] calldata topics, bytes calldata data) external pure returns (Message memory m) {
        if (topics.length != 4 || topics[0] != CCIP_MESSAGE_SENT_SELECTOR) revert NotMessageSent();

        OnRampReceipt[] memory receipts;
        (m.feeToken, m.amountBeforePoolFees,, receipts,) =
            abi.decode(data, (address, uint256, bytes, OnRampReceipt[], bytes[]));

        m.destChainSelector = uint64(uint256(topics[1]));
        m.sender = address(uint160(uint256(topics[2])));
        m.messageId = topics[3];
        bytes calldata encoded = _encodedMessage(data);
        if (keccak256(encoded) != m.messageId) revert MessageIdMismatch(m.messageId);

        for (uint256 i; i < receipts.length; ++i) {
            m.feeTokenAmount += receipts[i].feeTokenAmount;
        }

        MessageV1Codec.MessageV1 memory msgV1 = MessageV1Codec._decodeMessageV1(encoded);
        if (msgV1.destChainSelector != m.destChainSelector || abi.decode(msgV1.sender, (address)) != m.sender) {
            revert HeaderMismatch();
        }

        m.sourceChainSelector = msgV1.sourceChainSelector;
        m.receiver = _rawAddress(msgV1.receiver);
        m.onRamp = abi.decode(msgV1.onRampAddress, (address));
        m.offRamp = _rawAddress(msgV1.offRampAddress);
        m.ccipReceiveGasLimit = msgV1.ccipReceiveGasLimit;
        m.finality = msgV1.finality;
        m.data = msgV1.data;
        m.encodedMessage = encoded;

        // MessageV1Codec only ever decodes 0 or 1 token transfers
        if (msgV1.tokenTransfer.length == 1) {
            MessageV1Codec.TokenTransferV1 memory t = msgV1.tokenTransfer[0];
            m.hasToken = true;
            m.amount = t.amount;
            m.sourceToken = abi.decode(t.sourceTokenAddress, (address));
            m.destToken = _rawAddress(t.destTokenAddress);
            // OnRamp 2.0 always writes tokenReceiver (the message receiver unless set in extraArgs)
            m.tokenReceiver = _rawAddress(t.tokenReceiver);
            m.sourcePoolData = t.extraData;
        }
    }

    /// @notice filter logs to the CCIP 2.0 `CCIPMessageSent` events
    /// @param logs the recorded logs
    /// @param length the expected number of matching logs
    /// @return found array of matching logs
    function findLogs(Vm.Log[] calldata logs, uint256 length) external pure returns (Vm.Log[] memory found) {
        return _findLogs(logs, CCIP_MESSAGE_SENT_SELECTOR, length);
    }

    /// @notice filter logs by an explicit selector
    /// @param logs the recorded logs
    /// @param selector the event selector to match on `topics[0]`
    /// @param length the expected number of matching logs
    /// @return found array of matching logs
    function findLogs(Vm.Log[] calldata logs, bytes32 selector, uint256 length)
        external
        pure
        returns (Vm.Log[] memory found)
    {
        return _findLogs(logs, selector, length);
    }

    //////////////////////////////////////////////////////////////
    //                  INTERNAL FUNCTIONS                      //
    //////////////////////////////////////////////////////////////

    /// @notice scans logs, decodes each CCIP 2.0 message, and routes it to the destination fork
    function _help(HelpArgs memory args, bool emitEstimates) internal {
        uint256 prevForkId = vm.activeFork();

        for (uint256 i; i < args.logs.length; ++i) {
            Vm.Log memory l = args.logs[i];
            if (l.topics.length == 0 || l.topics[0] != CCIP_MESSAGE_SENT_SELECTOR) continue;
            if (args.srcOnRamp != address(0) && l.emitter != args.srcOnRamp) continue;

            // The destination fork is selected here, outside the call that may revert, and a failed delivery puts the
            // caller's fork back before re-raising: fork selection is not undone by a revert.
            vm.selectFork(args.dstForkId);
            try this.processLog(l, args, emitEstimates) {}
            catch (bytes memory reason) {
                vm.selectFork(prevForkId);
                _rethrow(reason);
            }
        }

        vm.selectFork(prevForkId);
    }

    /// @notice handles one CCIP 2.0 `CCIPMessageSent` log; expects the destination fork to be selected
    /// @dev external only so `_help` can catch a revert and restore the fork; callable by the helper itself only
    function processLog(Vm.Log memory l, HelpArgs memory args, bool emitEstimates) external {
        if (msg.sender != address(this)) revert OnlySelf();
        if (l.topics.length < 4) return;

        bool acceptAny = args.expDstChainSelector == 0;
        if (!acceptAny && uint64(uint256(l.topics[1])) != args.expDstChainSelector) return;
        if (_processedMessageIds[l.topics[3]]) return;

        Message memory m;
        try this.decodeLog(l.topics, l.data) returns (Message memory decoded) {
            m = decoded;
        } catch (bytes memory reason) {
            // accept-any sees every destination's messages: one bound for a non-EVM chain is not this fork's
            if (acceptAny && bytes4(reason) == NotEvmAddress.selector) return;
            _rethrow(reason);
        }
        if (m.onRamp != l.emitter) revert OnRampMismatch(l.emitter, m.onRamp);

        // Is this fork the message's destination? The OffRamp address alone does not say: several destination chains
        // share one OffRamp address, so its own chain selector is compared as well.
        if (!IRouter(args.dstRouter).isOffRamp(m.sourceChainSelector, m.offRamp)) {
            if (acceptAny) return;
            revert OffRampNotRegistered(m.offRamp, m.sourceChainSelector);
        }
        ICcipV2OffRamp.StaticConfig memory staticConfig = ICcipV2OffRamp(m.offRamp).getStaticConfig();
        if (staticConfig.localChainSelector != m.destChainSelector) {
            if (acceptAny) return;
            revert WrongDestinationFork(m.destChainSelector, staticConfig.localChainSelector);
        }

        _checkOffRampAccepts(args.dstRouter, m);
        _processedMessageIds[m.messageId] = true;

        if (emitEstimates) {
            emit log_named_uint("ccipFeePaid", m.feeTokenAmount);
            emit log_named_address("ccipFeeToken", m.feeToken);
        }

        _route(args.dstRouter, staticConfig.gasForCallExactCheck, m);
    }

    /// @notice the message checks the real OffRamp makes before executing (`OffRamp.executeSingleMessage`)
    function _checkOffRampAccepts(address dstRouter, Message memory m) internal view {
        ICcipV2OffRamp.SourceChainConfig memory source =
            ICcipV2OffRamp(m.offRamp).getSourceChainConfig(m.sourceChainSelector);
        if (!source.isEnabled) revert SourceChainNotEnabled(m.sourceChainSelector);
        if (source.router != dstRouter) revert RouterMismatch(source.router, dstRouter);

        bytes32 onRampHash = keccak256(abi.encode(m.onRamp));
        bool onRampAllowed;
        for (uint256 i; i < source.onRamps.length; ++i) {
            if (keccak256(source.onRamps[i]) == onRampHash) {
                onRampAllowed = true;
                break;
            }
        }
        if (!onRampAllowed) revert OnRampNotAllowed(m.onRamp);

        // The OffRamp's own resolution of what the receiver, pool and lane require. It reverts when the message's
        // requested finality is not allowed by the receiver.
        (bool ok, bytes memory ret) =
            m.offRamp.staticcall(abi.encodeCall(ICcipV2OffRamp.getCCVsForMessage, (m.encodedMessage)));
        if (!ok) revert OffRampRejectedMessage(ret);
    }

    /// @notice destination-fork routing
    function _route(address dstRouter, uint16 gasForCallExactCheck, Message memory m) internal {
        Client.EVMTokenAmount[] memory destTokenAmounts = new Client.EVMTokenAmount[](m.hasToken ? 1 : 0);
        if (m.hasToken) {
            uint256 amount = _toLocalAmount(m.amount, m.sourcePoolData, m.destToken);
            destTokenAmounts[0] = Client.EVMTokenAmount({token: m.destToken, amount: amount});
            uint256 prior = ICcipV2ERC20(m.destToken).balanceOf(m.tokenReceiver);
            deal(m.destToken, m.tokenReceiver, prior + amount);
        }

        bool hasData = m.data.length > 0 || m.ccipReceiveGasLimit > 0;
        bool hasCode = m.receiver.code.length > 0;
        bool isReceiver = hasCode && _supportsReceiverInterface(m.receiver);
        if (!hasData || !hasCode || !isReceiver) return;

        Client.Any2EVMMessage memory anyMsg = Client.Any2EVMMessage({
            messageId: m.messageId,
            sourceChainSelector: m.sourceChainSelector,
            sender: abi.encode(m.sender),
            data: m.data,
            destTokenAmounts: destTokenAmounts
        });

        vm.prank(m.offRamp);
        (bool success, bytes memory retData,) =
            IRouter(dstRouter).routeMessage(anyMsg, gasForCallExactCheck, m.ccipReceiveGasLimit, m.receiver);
        if (!success) revert ReceiverCallFailed(retData);
    }

    /// @notice re-raises revert data unchanged
    function _rethrow(bytes memory reason) internal pure {
        assembly {
            revert(add(reason, 32), mload(reason))
        }
    }

    /// @notice returns the `encodedMessage` field of `CCIPMessageSent` data as a calldata slice
    /// @dev data head: feeToken, tokenAmountBeforeTokenPoolFees, offset(encodedMessage), ...
    function _encodedMessage(bytes calldata data) internal pure returns (bytes calldata encoded) {
        uint256 offset = uint256(bytes32(data[64:96]));
        uint256 length = uint256(bytes32(data[offset:offset + 32]));
        encoded = data[offset + 32:offset + 32 + length];
    }

    /// @notice reads a raw 20-byte EVM address (CCIP 2.0 destination-side encoding)
    function _rawAddress(bytes memory b) internal pure returns (address a) {
        if (b.length != 20) revert NotEvmAddress(b.length);
        assembly {
            a := shr(96, mload(add(b, 32)))
        }
    }

    /// @notice ERC-165 check for IAny2EVMMessageReceiver, as the OffRamp does it (`ERC165CheckerReverting`)
    /// @dev The receiver must support the receiver interface, must not claim `0xffffffff`, and must support ERC-165
    /// itself. Each probe is a staticcall capped at 30k gas; a probe that reverts counts as "not supported".
    function _supportsReceiverInterface(address receiver) internal view returns (bool) {
        return _probeInterface(receiver, type(IAny2EVMMessageReceiver).interfaceId)
            && !_probeInterface(receiver, 0xffffffff) && _probeInterface(receiver, type(ICcipV2ERC165).interfaceId);
    }

    function _probeInterface(address account, bytes4 interfaceId) internal view returns (bool) {
        (bool ok, bytes memory ret) = account.staticcall{gas: 30_000}(
            abi.encodeWithSelector(ICcipV2ERC165.supportsInterface.selector, interfaceId)
        );
        return ok && ret.length >= 32 && abi.decode(ret, (uint256)) != 0;
    }

    /// @notice converts a source-denominated token amount into destination decimals (`TokenPool._calculateLocalAmount`)
    /// @dev applies only when `sourcePoolData` is the standard `abi.encode(uint8 sourceDecimals)` and `localToken` exposes
    /// `decimals()`; otherwise the amount is returned unchanged
    function _toLocalAmount(uint256 amount, bytes memory sourcePoolData, address localToken)
        internal
        view
        returns (uint256)
    {
        if (sourcePoolData.length != 32) return amount;
        uint256 sourceDecimals = abi.decode(sourcePoolData, (uint256));
        if (sourceDecimals > type(uint8).max) return amount;
        (bool ok, bytes memory ret) = localToken.staticcall(abi.encodeWithSignature("decimals()"));
        if (!ok || ret.length < 32) return amount;
        uint256 localDecimals = abi.decode(ret, (uint256));
        if (localDecimals > type(uint8).max) return amount;
        return _scaleDecimals(amount, uint8(sourceDecimals), uint8(localDecimals));
    }

    /// @notice `TokenPool._calculateLocalAmount` arithmetic
    function _scaleDecimals(uint256 amount, uint8 sourceDecimals, uint8 localDecimals) internal pure returns (uint256) {
        if (sourceDecimals == localDecimals) return amount;
        if (sourceDecimals > localDecimals) {
            uint8 diff = sourceDecimals - localDecimals;
            if (diff > 77) revert DecimalsOverflow(sourceDecimals, localDecimals);
            return amount / 10 ** diff;
        }
        uint8 up = localDecimals - sourceDecimals;
        if (up > 77 || amount > type(uint256).max / 10 ** up) revert DecimalsOverflow(sourceDecimals, localDecimals);
        return amount * 10 ** up;
    }

    /// @notice find logs with a specific selector
    function _findLogs(Vm.Log[] memory logs, bytes32 selector, uint256 length)
        internal
        pure
        returns (Vm.Log[] memory found)
    {
        found = new Vm.Log[](length);
        uint256 idx;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == selector) {
                found[idx++] = logs[i];
                if (idx == length) break;
            }
        }
    }
}
