// SPDX-License-Identifier: MIT
pragma solidity >=0.8.5;

import "forge-std/Test.sol";

import {Client} from "src/ccip/interfaces/Client.sol";
import {IRouter} from "src/ccip/interfaces/IRouter.sol";
import {IRouterClient} from "src/ccip/interfaces/IRouterClient.sol";
import {IAny2EVMMessageReceiver} from "src/ccip/interfaces/IAny2EVMMessageReceiver.sol";

import {CcipV2Helper, ICcipV2OffRamp} from "src/ccip-v2/CcipV2Helper.sol";

interface IERC20V2 {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

interface ITypeAndVersionV2 {
    function typeAndVersion() external view returns (string memory);
}

/// @dev CCIP receiver that records every call; can be told to revert
contract V2Target is IAny2EVMMessageReceiver {
    bytes32[] public ids;
    uint64 public lastSourceChainSelector;
    address public lastSender;
    bytes public lastData;
    address public lastToken;
    uint256 public lastAmount;
    bool public shouldRevert;

    function setRevert(bool r) external {
        shouldRevert = r;
    }

    function ccipReceive(Client.Any2EVMMessage calldata m) external override {
        require(!shouldRevert, "boom");
        ids.push(m.messageId);
        lastSourceChainSelector = m.sourceChainSelector;
        lastSender = abi.decode(m.sender, (address));
        lastData = m.data;
        if (m.destTokenAmounts.length == 1) {
            lastToken = m.destTokenAmounts[0].token;
            lastAmount = m.destTokenAmounts[0].amount;
        }
    }

    function callCount() external view returns (uint256) {
        return ids.length;
    }

    function lastMessageId() external view returns (bytes32) {
        return ids[ids.length - 1];
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IAny2EVMMessageReceiver).interfaceId || id == 0x01ffc9a7; // IERC165
    }
}

/// @dev Has ccipReceive but no ERC-165: the OffRamp treats it as a plain token receiver
contract V2No165 {
    uint256 public calls;

    function ccipReceive(Client.Any2EVMMessage calldata) external {
        calls++;
    }
}

/// @dev Claims every interface, including 0xffffffff: fails the OffRamp's ERC-165 check
contract V2ClaimsEverything {
    uint256 public calls;

    function ccipReceive(Client.Any2EVMMessage calldata) external {
        calls++;
    }

    function supportsInterface(bytes4) external pure returns (bool) {
        return true;
    }
}

/// @notice CcipV2Helper on a CCIP 2.0 lane: Ethereum (Router 1.2.0 -> OnRamp 2.0.0) to Base (OffRamp 2.0.0)
contract CcipV2HelperTest is Test {
    CcipV2Helper ccipHelper;
    V2Target target;

    uint256 ETH_FORK_ID;
    uint256 BASE_FORK_ID;

    uint64 constant ETH_CHAIN_SELECTOR = 5009297550715157269;
    uint64 constant BASE_CHAIN_SELECTOR = 15971525489660198786;

    address constant ETH_ROUTER = 0x80226fc0Ee2b096224EeAc085Bb9a8cba1146f7D;
    address constant BASE_ROUTER = 0x881e3A65B4d4a04dD529061dd0071cf975F58bCD;
    address constant ETH_ONRAMP_V2 = 0xc3423F3FB30857D9C14717b119884b1B63d250b7;

    uint64 constant POLYGON_CHAIN_SELECTOR = 4051577828743386545;
    address constant POLYGON_ROUTER = 0x849c5ED5a80F5B408Dd4969b78c2C8fdf0565Bfe;
    /// @dev A destination whose OffRamp address (as named by the Ethereum OnRamp) is the same as Polygon's
    uint64 constant SHARED_OFFRAMP_CHAIN_SELECTOR = 3229138320728879060;

    address constant LINK_ETH = 0x514910771AF9Ca656af840dff83E8264EcF986CA;
    address constant LINK_BASE = 0x88Fb150BDc53A65fe94Dea0c9BA0a6dAf8C6e196;
    address constant WETH_ETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    /// @dev CCIP 1.6 `OnRamp.CCIPMessageSent(uint64,uint64,Internal.EVM2AnyRampMessage)`, handled by `CcipHelper`
    bytes32 constant CCIP_V16_MESSAGE_SENT_SELECTOR =
        0x192442a2b2adb6a7948f097023cb6b57d29d3a7a5dd33e6666d33c39cc456f32;

    string RPC_ETH = vm.envString("ETH_MAINNET_RPC_URL");
    string RPC_BASE = vm.envString("BASE_MAINNET_RPC_URL");

    function setUp() external {
        // Blocks after the Ethereum -> Base lane moved to OnRamp 2.0.0
        ETH_FORK_ID = vm.createSelectFork(RPC_ETH, 26_628_000);
        ccipHelper = new CcipV2Helper();
        // Guard: these tests are only meaningful on a 2.0 lane
        assertEq(ITypeAndVersionV2(IRouter(ETH_ROUTER).getOnRamp(BASE_CHAIN_SELECTOR)).typeAndVersion(), "OnRamp 2.0.0");
        assertEq(IRouter(ETH_ROUTER).getOnRamp(BASE_CHAIN_SELECTOR), ETH_ONRAMP_V2);

        BASE_FORK_ID = vm.createSelectFork(RPC_BASE, 70_330_000);
        target = new V2Target();

        vm.selectFork(ETH_FORK_ID);
    }

    //////////////////////////////////////////////////////////////
    //                        DELIVERY                          //
    //////////////////////////////////////////////////////////////

    function testV2TokenOnly() external {
        address receiver = makeAddr("receiver");
        uint256 amount = 1_000e18;

        vm.recordLogs();
        (bytes32 id, uint256 fee) = _send(receiver, LINK_ETH, amount, "", 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // The event is the CCIP 2.0 one and decodes to what was sent
        Vm.Log[] memory found = ccipHelper.findLogs(logs, 1);
        assertEq(found[0].topics[0], ccipHelper.CCIP_MESSAGE_SENT_SELECTOR(), "CCIP 2.0 event");
        assertEq(found[0].emitter, ETH_ONRAMP_V2, "emitted by OnRamp 2.0");
        CcipV2Helper.Message memory m = ccipHelper.decodeLog(found[0].topics, found[0].data);
        assertEq(m.messageId, id, "messageId");
        assertEq(m.sourceChainSelector, ETH_CHAIN_SELECTOR);
        assertEq(m.destChainSelector, BASE_CHAIN_SELECTOR);
        assertEq(m.sender, address(this));
        assertEq(m.receiver, receiver);
        assertEq(m.tokenReceiver, receiver);
        assertEq(m.ccipReceiveGasLimit, 0, "token only");
        assertEq(m.data.length, 0);
        assertTrue(m.hasToken);
        assertEq(m.sourceToken, LINK_ETH);
        assertEq(m.destToken, LINK_BASE);
        assertEq(m.amount, amount);
        assertEq(m.amountBeforePoolFees, amount);
        assertEq(m.sourcePoolData, abi.encode(uint256(18)), "standard pool data: source decimals");
        assertEq(m.feeToken, WETH_ETH, "native fee is wrapped by the router");
        assertEq(m.feeTokenAmount, fee, "receipts add up to the quoted fee");

        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));

        vm.selectFork(BASE_FORK_ID);
        assertTrue(IRouter(BASE_ROUTER).isOffRamp(ETH_CHAIN_SELECTOR, m.offRamp), "message names a Base OffRamp");
        assertEq(IERC20V2(LINK_BASE).balanceOf(receiver), amount, "receiver credited on Base");
    }

    function testV2DataOnly() external {
        vm.recordLogs();
        (bytes32 id,) = _send(address(target), address(0), 0, abi.encode(uint256(42)), 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));

        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 1, "ccipReceive called");
        assertEq(target.lastMessageId(), id);
        assertEq(target.lastSourceChainSelector(), ETH_CHAIN_SELECTOR);
        assertEq(target.lastSender(), address(this));
        assertEq(abi.decode(target.lastData(), (uint256)), 42);
    }

    function testV2TokenAndData() external {
        uint256 amount = 500e18;
        bytes memory payload = abi.encode("hello base");

        vm.recordLogs();
        (bytes32 id,) = _send(address(target), LINK_ETH, amount, payload, 400_000); // V2Target writes ~10 fresh slots
        Vm.Log[] memory logs = vm.getRecordedLogs();

        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));

        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 1);
        assertEq(target.lastMessageId(), id);
        assertEq(target.lastSourceChainSelector(), ETH_CHAIN_SELECTOR);
        assertEq(target.lastSender(), address(this));
        assertEq(target.lastToken(), LINK_BASE);
        assertEq(target.lastAmount(), amount);
        assertEq(IERC20V2(LINK_BASE).balanceOf(address(target)), amount);
        assertEq(target.lastData(), payload);
    }

    function testV2TokenOnlyToReceiverContractNoCallback() external {
        vm.recordLogs();
        _send(address(target), LINK_ETH, 5e18, "", 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));

        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 0, "no data and no gas limit: token-only, no callback");
        assertEq(IERC20V2(LINK_BASE).balanceOf(address(target)), 5e18);
    }

    function testV2TwoSendsHelpArray() external {
        vm.recordLogs();
        (bytes32 id1,) = _send(address(target), address(0), 0, hex"01", 200_000);
        (bytes32 id2,) = _send(address(target), address(0), 0, hex"02", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // First entry is a fork that is not the destination with the accept-any filter: it must leave both messages
        CcipV2Helper.HelpArgs[] memory a = new CcipV2Helper.HelpArgs[](2);
        a[0] = CcipV2Helper.HelpArgs({
            dstForkId: ETH_FORK_ID, dstRouter: ETH_ROUTER, expDstChainSelector: 0, srcOnRamp: address(0), logs: logs
        });
        a[1] = _args(logs, BASE_CHAIN_SELECTOR);
        a[1].srcOnRamp = ETH_ONRAMP_V2;
        ccipHelper.help(a);

        assertEq(vm.activeFork(), ETH_FORK_ID, "source fork selected again");
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 2);
        assertEq(target.ids(0), id1);
        assertEq(target.ids(1), id2);
    }

    //////////////////////////////////////////////////////////////
    //                         FILTERS                          //
    //////////////////////////////////////////////////////////////

    function testV2SkipOtherDestinationThenDeliver() external {
        vm.recordLogs();
        _send(address(target), address(0), 0, abi.encode(uint256(1)), 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        ccipHelper.help(_args(logs, ETH_CHAIN_SELECTOR)); // wrong destination on purpose
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 0, "not delivered");

        vm.selectFork(ETH_FORK_ID);
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 1, "still deliverable after being skipped");
    }

    function testV2SrcOnRampFilter() external {
        vm.recordLogs();
        _send(address(target), address(0), 0, hex"01", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        CcipV2Helper.HelpArgs memory a = _args(logs, BASE_CHAIN_SELECTOR);
        a.srcOnRamp = address(0xdead);
        ccipHelper.help(a);
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 0, "other emitter: skipped");

        vm.selectFork(ETH_FORK_ID);
        a.srcOnRamp = ETH_ONRAMP_V2;
        ccipHelper.help(a);
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 1, "real OnRamp: delivered");
    }

    function testV2DeliversOnce() external {
        vm.recordLogs();
        _send(address(target), address(0), 0, abi.encode(uint256(1)), 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));

        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 1, "same messageId delivered once");
    }

    function testV2ShortTopicsSkipped() external {
        vm.recordLogs();
        _send(address(target), address(0), 0, hex"01", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == ccipHelper.CCIP_MESSAGE_SENT_SELECTOR()) {
                bytes32[] memory t = new bytes32[](3);
                (t[0], t[1], t[2]) = (logs[i].topics[0], logs[i].topics[1], logs[i].topics[2]);
                logs[i].topics = t;
            }
        }

        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 0);
    }

    //////////////////////////////////////////////////////////////
    //                        ESTIMATES                         //
    //////////////////////////////////////////////////////////////

    function testV2EstimatesNativeFee() external {
        vm.recordLogs();
        (, uint256 fee) = _send(address(target), address(0), 0, hex"07", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        vm.expectEmit(address(ccipHelper));
        emit log_named_uint("ccipFeePaid", fee);
        vm.expectEmit(address(ccipHelper));
        emit log_named_address("ccipFeeToken", WETH_ETH);
        ccipHelper.helpWithEstimates(_args(logs, BASE_CHAIN_SELECTOR));

        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 1);
    }

    function testV2EstimatesLinkFee() external {
        vm.recordLogs();
        (, uint256 fee) = _sendWithFeeToken(address(target), address(0), 0, hex"07", 200_000, LINK_ETH);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        vm.expectEmit(address(ccipHelper));
        emit log_named_uint("ccipFeePaid", fee);
        vm.expectEmit(address(ccipHelper));
        emit log_named_address("ccipFeeToken", LINK_ETH);
        ccipHelper.helpWithEstimates(_args(logs, BASE_CHAIN_SELECTOR));
    }

    /// @dev Router 1.2.0 keeps the whole msg.value, but the 2.0 receipts carry the quote
    function testV2EstimatesReportQuoteNotOverpayment() external {
        Client.EVM2AnyMessage memory message = _message(address(target), address(0), 0, hex"01", 200_000, address(0));
        uint256 fee = IRouterClient(ETH_ROUTER).getFee(BASE_CHAIN_SELECTOR, message);
        vm.deal(address(this), fee * 2);

        vm.recordLogs();
        IRouterClient(ETH_ROUTER).ccipSend{value: fee * 2}(BASE_CHAIN_SELECTOR, message);
        Vm.Log[] memory found = ccipHelper.findLogs(vm.getRecordedLogs(), 1);

        assertEq(ccipHelper.decodeLog(found[0].topics, found[0].data).feeTokenAmount, fee);
    }

    //////////////////////////////////////////////////////////////
    //                        RECEIVERS                         //
    //////////////////////////////////////////////////////////////

    function testV2EoaWithDataCredited() external {
        address eoa = makeAddr("eoa");
        vm.recordLogs();
        _send(eoa, LINK_ETH, 10e18, hex"0102", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
        vm.selectFork(BASE_FORK_ID);
        assertEq(IERC20V2(LINK_BASE).balanceOf(eoa), 10e18);
    }

    function testV2ReceiverWithoutErc165GetsTokensOnly() external {
        vm.selectFork(BASE_FORK_ID);
        V2No165 no165 = new V2No165();
        vm.selectFork(ETH_FORK_ID);

        vm.recordLogs();
        _send(address(no165), LINK_ETH, 10e18, hex"01", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
        vm.selectFork(BASE_FORK_ID);
        assertEq(no165.calls(), 0);
        assertEq(IERC20V2(LINK_BASE).balanceOf(address(no165)), 10e18);
    }

    function testV2ReceiverClaimingEveryInterfaceNotCalled() external {
        vm.selectFork(BASE_FORK_ID);
        V2ClaimsEverything r = new V2ClaimsEverything();
        vm.selectFork(ETH_FORK_ID);

        vm.recordLogs();
        _send(address(r), address(0), 0, hex"01", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
        vm.selectFork(BASE_FORK_ID);
        assertEq(r.calls(), 0, "claims 0xffffffff: fails the OffRamp's ERC-165 check");
    }

    function testV2RevertingReceiver() external {
        vm.selectFork(BASE_FORK_ID);
        target.setRevert(true);
        vm.selectFork(ETH_FORK_ID);

        vm.recordLogs();
        _send(address(target), address(0), 0, hex"01", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        vm.expectRevert(
            abi.encodeWithSelector(
                CcipV2Helper.ReceiverCallFailed.selector, abi.encodeWithSignature("Error(string)", "boom")
            )
        );
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
    }

    /// @dev Data with a zero gas limit still triggers the callback (as on the OffRamp), which then runs out of gas
    function testV2DataWithZeroGasLimitFails() external {
        vm.recordLogs();
        _send(address(target), address(0), 0, hex"01", 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        vm.expectRevert(abi.encodeWithSelector(CcipV2Helper.ReceiverCallFailed.selector, ""));
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
    }

    /// @dev Empty extraArgs: the OnRamp writes the lane's default gas limit into the message
    function testV2EmptyExtraArgs() external {
        Client.EVM2AnyMessage memory message = _message(address(target), address(0), 0, hex"01", 0, address(0));
        message.extraArgs = "";
        uint256 fee = IRouterClient(ETH_ROUTER).getFee(BASE_CHAIN_SELECTOR, message);
        vm.deal(address(this), fee);

        vm.recordLogs();
        IRouterClient(ETH_ROUTER).ccipSend{value: fee}(BASE_CHAIN_SELECTOR, message);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        Vm.Log[] memory found = ccipHelper.findLogs(logs, 1);
        assertEq(ccipHelper.decodeLog(found[0].topics, found[0].data).ccipReceiveGasLimit, 200_000);

        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 1);
    }

    //////////////////////////////////////////////////////////////
    //                         DECODING                         //
    //////////////////////////////////////////////////////////////

    function testV2DecodeRejectsTamperedLogs() external {
        vm.recordLogs();
        _send(address(target), address(0), 0, hex"01", 200_000);
        Vm.Log[] memory found = ccipHelper.findLogs(vm.getRecordedLogs(), 1);
        bytes32[] memory topics = found[0].topics;

        bytes32[] memory t = new bytes32[](4);
        (t[0], t[1], t[2], t[3]) = (topics[0], topics[1], topics[2], bytes32(uint256(topics[3]) ^ 1));
        vm.expectRevert(abi.encodeWithSelector(CcipV2Helper.MessageIdMismatch.selector, t[3]));
        ccipHelper.decodeLog(t, found[0].data);

        (t[2], t[3]) = (bytes32(uint256(uint160(address(0xbeef)))), topics[3]);
        vm.expectRevert(CcipV2Helper.HeaderMismatch.selector);
        ccipHelper.decodeLog(t, found[0].data);

        (t[1], t[2]) = (bytes32(uint256(ETH_CHAIN_SELECTOR)), topics[2]);
        vm.expectRevert(CcipV2Helper.HeaderMismatch.selector);
        ccipHelper.decodeLog(t, found[0].data);
    }

    function testV2DecodeRejectsOtherLogs() external {
        bytes32[] memory t = new bytes32[](4);
        t[0] = CCIP_V16_MESSAGE_SENT_SELECTOR; // a 1.6 log
        vm.expectRevert(CcipV2Helper.NotMessageSent.selector);
        ccipHelper.decodeLog(t, "");

        bytes32[] memory short = new bytes32[](3);
        short[0] = ccipHelper.CCIP_MESSAGE_SENT_SELECTOR();
        vm.expectRevert(CcipV2Helper.NotMessageSent.selector);
        ccipHelper.decodeLog(short, "");
    }

    function testV2FindLogsOnlyMatchesV2() external view {
        Vm.Log[] memory logs = new Vm.Log[](3);
        bytes32[] memory t;
        t = new bytes32[](1);
        t[0] = CCIP_V16_MESSAGE_SENT_SELECTOR;
        logs[0].topics = t;
        t = new bytes32[](1);
        t[0] = ccipHelper.CCIP_MESSAGE_SENT_SELECTOR();
        logs[1].topics = t;
        t = new bytes32[](1);
        t[0] = keccak256("Other()");
        logs[2].topics = t;

        Vm.Log[] memory f = ccipHelper.findLogs(logs, 1);
        assertEq(f.length, 1);
        assertEq(f[0].topics[0], ccipHelper.CCIP_MESSAGE_SENT_SELECTOR());
    }

    function testV2IgnoresV16Logs() external {
        Vm.Log[] memory logs = new Vm.Log[](1);
        bytes32[] memory t = new bytes32[](3);
        t[0] = CCIP_V16_MESSAGE_SENT_SELECTOR;
        logs[0].topics = t;
        logs[0].emitter = ETH_ONRAMP_V2;

        // a 1.6 log is not decoded (it would revert on the malformed data) and nothing is delivered
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
        assertEq(vm.activeFork(), ETH_FORK_ID);
    }

    //////////////////////////////////////////////////////////////
    //                   DESTINATION CHECKS                     //
    //////////////////////////////////////////////////////////////

    /// @dev Several destination chains share one OffRamp address. A message for one of them must not be delivered on
    /// another chain's fork just because that address is a registered OffRamp there.
    function testV2SharedOffRampAddressNotDeliveredOnOtherChain() external {
        uint256 polygonFork = vm.createSelectFork(vm.envString("POLYGON_MAINNET_RPC_URL"), 99_426_000);
        V2Target polygonTarget = new V2Target();
        vm.selectFork(ETH_FORK_ID);

        vm.recordLogs();
        _sendTo(SHARED_OFFRAMP_CHAIN_SELECTOR, address(polygonTarget), hex"01", _extraArgs(200_000));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory found = ccipHelper.findLogs(logs, 1);
        CcipV2Helper.Message memory m = ccipHelper.decodeLog(found[0].topics, found[0].data);
        assertEq(m.destChainSelector, SHARED_OFFRAMP_CHAIN_SELECTOR);

        // Guard: the message's OffRamp address really is a registered OffRamp on Polygon
        vm.selectFork(polygonFork);
        assertTrue(IRouter(POLYGON_ROUTER).isOffRamp(ETH_CHAIN_SELECTOR, m.offRamp), "guard: shared OffRamp address");
        vm.selectFork(ETH_FORK_ID);

        CcipV2Helper.HelpArgs memory a = CcipV2Helper.HelpArgs({
            dstForkId: polygonFork, dstRouter: POLYGON_ROUTER, expDstChainSelector: 0, srcOnRamp: address(0), logs: logs
        });
        ccipHelper.help(a);
        assertEq(vm.activeFork(), ETH_FORK_ID);
        vm.selectFork(polygonFork);
        assertEq(polygonTarget.callCount(), 0, "accept-any: another chain's message is skipped");

        vm.selectFork(ETH_FORK_ID);
        a.expDstChainSelector = SHARED_OFFRAMP_CHAIN_SELECTOR;
        vm.expectRevert(
            abi.encodeWithSelector(
                CcipV2Helper.WrongDestinationFork.selector, SHARED_OFFRAMP_CHAIN_SELECTOR, POLYGON_CHAIN_SELECTOR
            )
        );
        ccipHelper.help(a);
    }

    /// @dev A destination fork where the message's OffRamp is not registered (here: a block before the lane moved to
    /// 2.0) is not delivered through some other OffRamp
    function testV2UnregisteredOffRamp() external {
        uint256 oldBaseFork = vm.createSelectFork(RPC_BASE, 50_000_000);
        V2Target oldTarget = new V2Target();
        vm.selectFork(ETH_FORK_ID);

        vm.recordLogs();
        _send(address(oldTarget), address(0), 0, hex"01", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory found = ccipHelper.findLogs(logs, 1);
        address offRamp = ccipHelper.decodeLog(found[0].topics, found[0].data).offRamp;

        CcipV2Helper.HelpArgs memory a = _args(logs, 0);
        a.dstForkId = oldBaseFork;
        ccipHelper.help(a);
        vm.selectFork(oldBaseFork);
        assertEq(oldTarget.callCount(), 0, "accept-any: skipped");

        vm.selectFork(ETH_FORK_ID);
        a.expDstChainSelector = BASE_CHAIN_SELECTOR;
        try ccipHelper.help(a) {
            fail();
        } catch (bytes memory reason) {
            assertEq(
                reason, abi.encodeWithSelector(CcipV2Helper.OffRampNotRegistered.selector, offRamp, ETH_CHAIN_SELECTOR)
            );
        }
        assertEq(vm.activeFork(), ETH_FORK_ID, "back on the source fork after a revert");
        vm.selectFork(oldBaseFork);
        assertEq(oldTarget.callCount(), 0, "explicit selector: not delivered");
    }

    /// @dev A faster-than-finality message to a receiver that did not opt in (no `IAny2EVMMessageReceiverV2`) sends
    /// fine on the source chain and is rejected by the OffRamp; the helper asks the OffRamp and rejects it too
    function testV2FasterThanFinalityToPlainReceiverRejected() external {
        // GenericExtraArgsV3: tag, gasLimit, finality (block depth 1), 7 zero bytes
        bytes memory extraArgs = abi.encodePacked(bytes4(0xa69dd4aa), uint32(200_000), bytes4(uint32(1)), bytes7(0));
        vm.recordLogs();
        _sendTo(BASE_CHAIN_SELECTOR, address(target), hex"01", extraArgs);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory found = ccipHelper.findLogs(logs, 1);
        assertEq(ccipHelper.decodeLog(found[0].topics, found[0].data).finality, bytes4(uint32(1)));

        try ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR)) {
            fail();
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), CcipV2Helper.OffRampRejectedMessage.selector);
            bytes memory offRampError = abi.decode(_dropSelector(reason), (bytes));
            assertEq(bytes4(offRampError), bytes4(keccak256("InvalidRequestedFinality(bytes4,bytes4)")));
        }
        assertEq(vm.activeFork(), ETH_FORK_ID, "back on the source fork after a revert");
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 0);
    }

    /// @dev A `CCIPMessageSent` log from any other emitter than the OnRamp named in the message is not a CCIP send
    function testV2ForgedEmitterReverts() external {
        vm.recordLogs();
        _send(address(target), address(0), 0, hex"01", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == ccipHelper.CCIP_MESSAGE_SENT_SELECTOR()) {
                logs[i].emitter = address(0xBAD);
            }
        }

        vm.expectRevert(abi.encodeWithSelector(CcipV2Helper.OnRampMismatch.selector, address(0xBAD), ETH_ONRAMP_V2));
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
    }

    /// @dev A failed delivery restores the caller's fork, credits nothing, and can be retried
    function testV2RevertRestoresForkAndRetryDelivers() external {
        vm.selectFork(BASE_FORK_ID);
        target.setRevert(true);
        vm.selectFork(ETH_FORK_ID);

        vm.recordLogs();
        _send(address(target), LINK_ETH, 5e18, hex"01", 400_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        try ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR)) {
            fail();
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), CcipV2Helper.ReceiverCallFailed.selector);
        }
        assertEq(vm.activeFork(), ETH_FORK_ID, "back on the source fork after a revert");

        vm.selectFork(BASE_FORK_ID);
        assertEq(IERC20V2(LINK_BASE).balanceOf(address(target)), 0, "no tokens for a failed delivery");
        target.setRevert(false);

        vm.selectFork(ETH_FORK_ID);
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 1, "retry delivers");
        assertEq(IERC20V2(LINK_BASE).balanceOf(address(target)), 5e18);
    }

    /// @dev One recorded batch with sends to two destinations: accept-any on each fork delivers only that fork's
    /// message, once
    function testV2TwoDestinationsInOneBatchAcceptAny() external {
        uint256 polygonFork = vm.createSelectFork(vm.envString("POLYGON_MAINNET_RPC_URL"), 99_426_000);
        V2Target polygonTarget = new V2Target();
        vm.selectFork(ETH_FORK_ID);

        vm.recordLogs();
        bytes32 polygonId = _sendTo(POLYGON_CHAIN_SELECTOR, address(polygonTarget), hex"02", _extraArgs(200_000));
        (bytes32 baseId,) = _send(address(target), address(0), 0, hex"01", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        CcipV2Helper.HelpArgs[] memory a = new CcipV2Helper.HelpArgs[](2);
        a[0] = _args(logs, 0);
        a[1] = CcipV2Helper.HelpArgs({
            dstForkId: polygonFork, dstRouter: POLYGON_ROUTER, expDstChainSelector: 0, srcOnRamp: address(0), logs: logs
        });
        ccipHelper.help(a);
        ccipHelper.help(a); // a second pass delivers nothing
        assertEq(vm.activeFork(), ETH_FORK_ID);

        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 1, "Base got one message");
        assertEq(target.lastMessageId(), baseId);
        assertEq(target.lastData(), hex"01");

        vm.selectFork(polygonFork);
        assertEq(polygonTarget.callCount(), 1, "Polygon got one message");
        assertEq(polygonTarget.lastMessageId(), polygonId);
        assertEq(polygonTarget.lastData(), hex"02");
    }

    /// @dev The reverse direction of the lane: Base (OnRamp 2.0.0) to Ethereum, token and data
    function testV2BaseToEthereumTokenAndData() external {
        V2Target ethTarget = new V2Target();
        vm.selectFork(BASE_FORK_ID);
        assertEq(ITypeAndVersionV2(IRouter(BASE_ROUTER).getOnRamp(ETH_CHAIN_SELECTOR)).typeAndVersion(), "OnRamp 2.0.0");

        uint256 amount = 7e18;
        bytes memory payload = abi.encode("hello ethereum");
        deal(LINK_BASE, address(this), amount);
        IERC20V2(LINK_BASE).approve(BASE_ROUTER, amount);
        Client.EVM2AnyMessage memory message =
            _message(address(ethTarget), LINK_BASE, amount, payload, 400_000, address(0));
        uint256 fee = IRouterClient(BASE_ROUTER).getFee(ETH_CHAIN_SELECTOR, message);
        vm.deal(address(this), fee);

        vm.recordLogs();
        bytes32 id = IRouterClient(BASE_ROUTER).ccipSend{value: fee}(ETH_CHAIN_SELECTOR, message);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(IERC20V2(LINK_BASE).balanceOf(address(this)), 0, "tokens left the sender on Base");

        ccipHelper.help(
            CcipV2Helper.HelpArgs({
                dstForkId: ETH_FORK_ID,
                dstRouter: ETH_ROUTER,
                expDstChainSelector: ETH_CHAIN_SELECTOR,
                srcOnRamp: IRouter(BASE_ROUTER).getOnRamp(ETH_CHAIN_SELECTOR),
                logs: logs
            })
        );
        assertEq(vm.activeFork(), BASE_FORK_ID, "back on the fork help was called from");

        vm.selectFork(ETH_FORK_ID);
        assertEq(ethTarget.callCount(), 1);
        assertEq(ethTarget.lastMessageId(), id);
        assertEq(ethTarget.lastSourceChainSelector(), BASE_CHAIN_SELECTOR);
        assertEq(ethTarget.lastSender(), address(this));
        assertEq(ethTarget.lastToken(), LINK_ETH);
        assertEq(ethTarget.lastAmount(), amount);
        assertEq(IERC20V2(LINK_ETH).balanceOf(address(ethTarget)), amount);
        assertEq(ethTarget.lastData(), payload);
    }

    /// @dev Destination token with fewer decimals than the source token: both the credited balance and the amount
    /// reported to the receiver are in destination decimals
    function testV2TokenAmountScaledToDestinationDecimals() external {
        vm.recordLogs();
        _send(address(target), LINK_ETH, 500e18, hex"01", 400_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // LINK is 18 decimals on both chains; make the Base side report 6
        vm.mockCall(LINK_BASE, abi.encodeWithSignature("decimals()"), abi.encode(uint8(6)));
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));

        vm.selectFork(BASE_FORK_ID);
        assertEq(target.lastAmount(), 500e6);
        assertEq(IERC20V2(LINK_BASE).balanceOf(address(target)), 500e6);
    }

    /// @dev The callback runs with the message's `ccipReceiveGasLimit`, not with whatever gas the test has
    function testV2CallbackCappedAtCcipReceiveGasLimit() external {
        vm.recordLogs();
        _send(address(target), address(0), 0, abi.encode("needs ~10 fresh slots"), 30_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        try ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR)) {
            fail();
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), CcipV2Helper.ReceiverCallFailed.selector);
        }
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 0);

        // the same payload with enough gas is delivered
        vm.selectFork(ETH_FORK_ID);
        vm.recordLogs();
        _send(address(target), address(0), 0, abi.encode("needs ~10 fresh slots"), 400_000);
        ccipHelper.help(_args(vm.getRecordedLogs(), BASE_CHAIN_SELECTOR));
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 1);
    }

    /// @dev A message bound for a non-EVM chain (32-byte receiver): skipped under accept-any, an error when the
    /// caller says it is for this fork
    function testV2NonEvmDestination() external {
        vm.recordLogs();
        _send(address(target), address(0), 0, hex"01", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == ccipHelper.CCIP_MESSAGE_SENT_SELECTOR()) {
                logs[i] = _withThirtyTwoByteReceiver(logs[i]);
            }
        }

        ccipHelper.help(_args(logs, 0));
        assertEq(vm.activeFork(), ETH_FORK_ID);
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 0, "accept-any: skipped");

        vm.selectFork(ETH_FORK_ID);
        vm.expectRevert(abi.encodeWithSelector(CcipV2Helper.NotEvmAddress.selector, 32));
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
    }

    /// @dev The OffRamp's source-chain config is honoured: disabled lane, another Router, OnRamp not allowed
    function testV2OffRampSourceConfigChecks() external {
        vm.recordLogs();
        _send(address(target), address(0), 0, hex"01", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory found = ccipHelper.findLogs(logs, 1);
        address offRamp = ccipHelper.decodeLog(found[0].topics, found[0].data).offRamp;
        bytes memory call = abi.encodeCall(ICcipV2OffRamp.getSourceChainConfig, (ETH_CHAIN_SELECTOR));

        vm.selectFork(BASE_FORK_ID);
        ICcipV2OffRamp.SourceChainConfig memory real = ICcipV2OffRamp(offRamp).getSourceChainConfig(ETH_CHAIN_SELECTOR);
        assertTrue(real.isEnabled, "guard");
        assertEq(real.router, BASE_ROUTER, "guard");
        vm.selectFork(ETH_FORK_ID);

        ICcipV2OffRamp.SourceChainConfig memory c = real;
        c.isEnabled = false;
        vm.mockCall(offRamp, call, abi.encode(c));
        vm.expectRevert(abi.encodeWithSelector(CcipV2Helper.SourceChainNotEnabled.selector, ETH_CHAIN_SELECTOR));
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));

        c.isEnabled = true;
        c.router = address(0xB0B);
        vm.mockCall(offRamp, call, abi.encode(c));
        vm.expectRevert(abi.encodeWithSelector(CcipV2Helper.RouterMismatch.selector, address(0xB0B), BASE_ROUTER));
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));

        c.router = BASE_ROUTER;
        c.onRamps = new bytes[](1);
        c.onRamps[0] = abi.encode(address(0xBAD));
        vm.mockCall(offRamp, call, abi.encode(c));
        vm.expectRevert(abi.encodeWithSelector(CcipV2Helper.OnRampNotAllowed.selector, ETH_ONRAMP_V2));
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));

        // with the real config back, the same message is delivered: none of the failed attempts consumed it
        vm.clearMockedCalls();
        ccipHelper.help(_args(logs, BASE_CHAIN_SELECTOR));
        vm.selectFork(BASE_FORK_ID);
        assertEq(target.callCount(), 1);
    }

    function testV2ProcessLogOnlyCallableByHelper() external {
        vm.recordLogs();
        _send(address(target), address(0), 0, hex"01", 200_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory found = ccipHelper.findLogs(logs, 1);

        vm.expectRevert(CcipV2Helper.OnlySelf.selector);
        ccipHelper.processLog(found[0], _args(logs, BASE_CHAIN_SELECTOR), false);
    }

    //////////////////////////////////////////////////////////////
    //                         HELPERS                          //
    //////////////////////////////////////////////////////////////

    function _args(Vm.Log[] memory logs, uint64 dstSelector) internal view returns (CcipV2Helper.HelpArgs memory) {
        return CcipV2Helper.HelpArgs({
            dstForkId: BASE_FORK_ID,
            dstRouter: BASE_ROUTER,
            expDstChainSelector: dstSelector,
            srcOnRamp: address(0),
            logs: logs
        });
    }

    /// @dev Sends a data-only message to any destination with raw extraArgs, paying the fee in native
    function _sendTo(uint64 dstChainSelector, address receiver, bytes memory data, bytes memory extraArgs)
        internal
        returns (bytes32 id)
    {
        Client.EVM2AnyMessage memory message = _message(receiver, address(0), 0, data, 0, address(0));
        message.extraArgs = extraArgs;
        uint256 fee = IRouterClient(ETH_ROUTER).getFee(dstChainSelector, message);
        vm.deal(address(this), fee);
        id = IRouterClient(ETH_ROUTER).ccipSend{value: fee}(dstChainSelector, message);
    }

    function _extraArgs(uint256 gasLimit) internal pure returns (bytes memory) {
        return Client._argsToBytes(Client.GenericExtraArgsV2({gasLimit: gasLimit, allowOutOfOrderExecution: true}));
    }

    function _dropSelector(bytes memory b) internal pure returns (bytes memory out) {
        out = new bytes(b.length - 4);
        for (uint256 i; i < out.length; ++i) {
            out[i] = b[i + 4];
        }
    }

    /// @dev Rewrites a real `CCIPMessageSent` log so its receiver is 32 bytes long, as on a non-EVM lane, keeping the
    /// log self-consistent (messageId = keccak256 of the new encoded message)
    function _withThirtyTwoByteReceiver(Vm.Log memory l) internal pure returns (Vm.Log memory) {
        (
            address feeToken,
            uint256 amount,
            bytes memory encoded,
            CcipV2Helper.OnRampReceipt[] memory receipts,
            bytes[] memory blobs
        ) = abi.decode(l.data, (address, uint256, bytes, CcipV2Helper.OnRampReceipt[], bytes[]));

        // MessageV1 wire format: 69 fixed bytes, then length-prefixed onRamp, offRamp, sender, receiver, ...
        uint256 offset = 69;
        for (uint256 i; i < 3; ++i) {
            offset += 1 + uint8(encoded[offset]);
        }
        uint256 receiverLength = uint8(encoded[offset]);
        bytes memory rewritten = abi.encodePacked(
            _slice(encoded, 0, offset),
            uint8(32),
            bytes32(uint256(0xdead)),
            _slice(encoded, offset + 1 + receiverLength, encoded.length)
        );

        l.topics[3] = keccak256(rewritten);
        l.data = abi.encode(feeToken, amount, rewritten, receipts, blobs);
        return l;
    }

    function _slice(bytes memory b, uint256 start, uint256 end) internal pure returns (bytes memory out) {
        out = new bytes(end - start);
        for (uint256 i; i < out.length; ++i) {
            out[i] = b[start + i];
        }
    }

    /// @dev Sends to Base paying the fee in native; `token == address(0)` sends data only
    function _send(address receiver, address token, uint256 amount, bytes memory data, uint256 gasLimit)
        internal
        returns (bytes32 id, uint256 fee)
    {
        return _sendWithFeeToken(receiver, token, amount, data, gasLimit, address(0));
    }

    function _sendWithFeeToken(
        address receiver,
        address token,
        uint256 amount,
        bytes memory data,
        uint256 gasLimit,
        address feeToken
    ) internal returns (bytes32 id, uint256 fee) {
        if (token != address(0)) {
            deal(token, address(this), IERC20V2(token).balanceOf(address(this)) + amount);
            IERC20V2(token).approve(ETH_ROUTER, type(uint256).max);
        }
        Client.EVM2AnyMessage memory message = _message(receiver, token, amount, data, gasLimit, feeToken);
        fee = IRouterClient(ETH_ROUTER).getFee(BASE_CHAIN_SELECTOR, message);
        if (feeToken == address(0)) {
            vm.deal(address(this), fee);
            id = IRouterClient(ETH_ROUTER).ccipSend{value: fee}(BASE_CHAIN_SELECTOR, message);
        } else {
            deal(feeToken, address(this), IERC20V2(feeToken).balanceOf(address(this)) + fee);
            IERC20V2(feeToken).approve(ETH_ROUTER, type(uint256).max);
            id = IRouterClient(ETH_ROUTER).ccipSend(BASE_CHAIN_SELECTOR, message);
        }
    }

    function _message(
        address receiver,
        address token,
        uint256 amount,
        bytes memory data,
        uint256 gasLimit,
        address feeToken
    ) internal pure returns (Client.EVM2AnyMessage memory) {
        Client.EVMTokenAmount[] memory tokenAmounts = new Client.EVMTokenAmount[](token == address(0) ? 0 : 1);
        if (token != address(0)) tokenAmounts[0] = Client.EVMTokenAmount({token: token, amount: amount});
        return Client.EVM2AnyMessage({
            receiver: abi.encode(receiver),
            data: data,
            tokenAmounts: tokenAmounts,
            feeToken: feeToken,
            extraArgs: Client._argsToBytes(
                Client.GenericExtraArgsV2({gasLimit: gasLimit, allowOutOfOrderExecution: true})
            )
        });
    }
}

/// @dev Exposes the decimals conversion
contract CcipV2HelperScaleHarness is CcipV2Helper {
    function scale(uint256 amount, uint8 sourceDecimals, uint8 localDecimals) external pure returns (uint256) {
        return _scaleDecimals(amount, sourceDecimals, localDecimals);
    }

    function toLocal(uint256 amount, bytes memory sourcePoolData, address localToken) external view returns (uint256) {
        return _toLocalAmount(amount, sourcePoolData, localToken);
    }
}

contract V2MockToken {
    uint8 public decimals;

    constructor(uint8 d) {
        decimals = d;
    }
}

/// @notice Source-to-destination decimals conversion (no fork needed)
contract CcipV2HelperScaleTest is Test {
    CcipV2HelperScaleHarness h;

    function setUp() external {
        h = new CcipV2HelperScaleHarness();
    }

    function testScaleDecimals() external view {
        assertEq(h.scale(1e6, 6, 18), 1e18, "6 -> 18 scales up");
        assertEq(h.scale(1e18, 18, 6), 1e6, "18 -> 6 scales down");
        assertEq(h.scale(1e18 + 1, 18, 6), 1e6, "scaling down truncates like TokenPool");
        assertEq(h.scale(123, 8, 8), 123, "equal decimals unchanged");
    }

    function testScaleDecimalsOverflowReverts() external {
        vm.expectRevert(abi.encodeWithSelector(CcipV2Helper.DecimalsOverflow.selector, uint8(0), uint8(78)));
        h.scale(1, 0, 78);
        vm.expectRevert(abi.encodeWithSelector(CcipV2Helper.DecimalsOverflow.selector, uint8(0), uint8(18)));
        h.scale(type(uint256).max, 0, 18);
    }

    function testToLocalAmountUsesStandardPoolData() external {
        V2MockToken usdc18 = new V2MockToken(18);
        assertEq(h.toLocal(5e6, abi.encode(uint256(6)), address(usdc18)), 5e18);
    }

    function testToLocalAmountLeavesNonStandardPoolDataUnchanged() external {
        V2MockToken t18 = new V2MockToken(18);
        assertEq(h.toLocal(5e6, "", address(t18)), 5e6, "no pool data");
        assertEq(h.toLocal(5e6, abi.encode(uint256(548486690755556177365)), address(t18)), 5e6, "rate, not decimals");
        assertEq(h.toLocal(5e6, abi.encode(uint256(6), uint256(1)), address(t18)), 5e6, "longer pool data");
        assertEq(h.toLocal(5e6, abi.encode(uint256(6)), address(0xbeef)), 5e6, "token without decimals()");
    }
}
