// SPDX-License-Identifier: MIT
pragma solidity >=0.8.5;

/// @notice Decode-only copy of Chainlink CCIP 2.0 `MessageV1Codec` (MIT), used by CcipV2Helper to read the
/// `encodedMessage` of the CCIP 2.0 `OnRamp.CCIPMessageSent` event.
/// @dev Source: smartcontractkit/chainlink-ccip `chains/evm/contracts/libraries/MessageV1Codec.sol`, as verified on
/// Etherscan for the Ethereum OnRamp 2.0.0 at 0xc3423F3FB30857D9C14717b119884b1B63d250b7. Encode helpers were dropped.
library MessageV1Codec {
    error InvalidDataLength(EncodingErrorLocation location);
    error InvalidEncodingVersion(uint8 version);

    uint256 public constant MAX_NUMBER_OF_TOKENS = 1;
    // Base size of a MessageV1 without variable length fields.
    // 1 (version) + 8 (sourceChain) + 8 (destChain) + 8 (msgNum) + 4 (executionGasLimit) +
    // 4 (ccipReceiveGasLimit) + 4 (finality) + 32 (ccvAndExecutorHash) + 1 (onRampLen) + 1 (offRampLen) +
    // 1 (senderLen) + 1 (receiverLen) + 2 (destBlobLen) + 2 (tokenTransferLen) + 2 (dataLen) = 79.
    uint256 public constant MESSAGE_V1_BASE_SIZE = 1 + 8 + 8 + 8 + 4 + 4 + 4 + 32 + 1 + 1 + 1 + 1 + 2 + 2 + 2;
    // The base size plus 32 bytes for abi.encoded(sender) and 32 bytes for abi.encoded(onRamp) addresses.
    // To be added:
    // - receiver, offRamp and destBlob are dest chain specific.
    // - data is user specified.
    // - token transfer is optional and has variable size fields.
    uint256 public constant MESSAGE_V1_EVM_SOURCE_BASE_SIZE = MESSAGE_V1_BASE_SIZE + 32 + 32;
    uint256 public constant MESSAGE_V1_REMOTE_CHAIN_ADDRESSES = 2;

    // Base size of a TokenTransferV1 without variable length fields.
    // 1 (version) + 32 (amount) + 1 (sourcePoolLen) + 1 (sourceTokenLen) + 1 (destTokenLen) +
    // 1 (tokenReceiverLen) + 2 (extraDataLen).
    uint256 public constant TOKEN_TRANSFER_V1_BASE_SIZE = 1 + 32 + 1 + 1 + 1 + 1 + 2;
    // The base size plus 32 bytes for abi.encoded(sourcePool), 32 bytes for abi.encoded(sourceToken).
    // To be added:
    // - destToken is dest chain specific.
    // - extraData is a variable length field that is billed separately.
    uint256 public constant TOKEN_TRANSFER_V1_EVM_SOURCE_BASE_SIZE = TOKEN_TRANSFER_V1_BASE_SIZE + 32 + 32;

    enum EncodingErrorLocation {
        // Message-level components.
        MESSAGE_MIN_SIZE,
        MESSAGE_ONRAMP_ADDRESS_LENGTH,
        MESSAGE_ONRAMP_ADDRESS_CONTENT,
        MESSAGE_OFFRAMP_ADDRESS_LENGTH,
        MESSAGE_OFFRAMP_ADDRESS_CONTENT,
        MESSAGE_SENDER_LENGTH,
        MESSAGE_SENDER_CONTENT,
        MESSAGE_RECEIVER_LENGTH,
        MESSAGE_RECEIVER_CONTENT,
        MESSAGE_DEST_BLOB_LENGTH,
        MESSAGE_DEST_BLOB_CONTENT,
        MESSAGE_TOKEN_TRANSFER_LENGTH,
        MESSAGE_TOKEN_TRANSFER_CONTENT,
        MESSAGE_DATA_LENGTH,
        MESSAGE_DATA_CONTENT,
        MESSAGE_FINAL_OFFSET,
        // Token transfer components.
        TOKEN_TRANSFER_VERSION,
        TOKEN_TRANSFER_AMOUNT,
        TOKEN_TRANSFER_SOURCE_POOL_LENGTH,
        TOKEN_TRANSFER_SOURCE_POOL_CONTENT,
        TOKEN_TRANSFER_SOURCE_TOKEN_LENGTH,
        TOKEN_TRANSFER_SOURCE_TOKEN_CONTENT,
        TOKEN_TRANSFER_DEST_TOKEN_LENGTH,
        TOKEN_TRANSFER_DEST_TOKEN_CONTENT,
        TOKEN_TRANSFER_TOKEN_RECEIVER_LENGTH,
        TOKEN_TRANSFER_TOKEN_RECEIVER_CONTENT,
        TOKEN_TRANSFER_EXTRA_DATA_LENGTH,
        TOKEN_TRANSFER_EXTRA_DATA_CONTENT,
        // Encoding validation components.
        ENCODE_ONRAMP_ADDRESS_LENGTH,
        ENCODE_OFFRAMP_ADDRESS_LENGTH,
        ENCODE_SENDER_LENGTH,
        ENCODE_RECEIVER_LENGTH,
        ENCODE_DEST_BLOB_LENGTH,
        ENCODE_TOKEN_TRANSFER_ARRAY_LENGTH,
        ENCODE_TOKEN_TRANSFER_LENGTH,
        ENCODE_DATA_LENGTH,
        ENCODE_TOKEN_SOURCE_POOL_LENGTH,
        ENCODE_TOKEN_SOURCE_TOKEN_LENGTH,
        ENCODE_TOKEN_DEST_TOKEN_LENGTH,
        ENCODE_TOKEN_TOKEN_RECEIVER_LENGTH,
        ENCODE_TOKEN_EXTRA_DATA_LENGTH
    }

    /// @notice Chain agnostic message format used in the v1 protocol.
    /// Static length fields.
    ///   uint8 version;              Version, for future use and backwards compatibility.
    ///   uint64 sourceChainSelector; Source Chain Selector.
    ///   uint64 destChainSelector;   Destination Chain Selector.
    ///   uint64 messageNumber;       Auto-incrementing number for the message.
    ///   uint32 executionGasLimit;   Gas limit for message execution on the destination chain.
    ///   uint32 ccipReceiveGasLimit; Gas limit for the user callback on the destination chain.
    ///   bytes4 finality;            Configurable per-message finality value (see `FinalityCodec`).
    ///   bytes32 ccvAndExecutorHash; Hash of the verifiers and executor addresses.
    ///
    /// Variable length fields.
    ///
    ///   uint8 onRampAddressLength;  Length of the padded onRamp Address in bytes.
    ///   bytes onRampAddress;        Source Chain OnRamp as padded bytes.
    ///   uint8 offRampAddressLength; Length of the unpadded offRamp Address in bytes.
    ///   bytes offRampAddress;       Destination Chain OffRamp as unpadded bytes.
    ///   uint8 senderLength;         Length of the padded Sender Address in bytes.
    ///   bytes sender;               Sender address as padded bytes.
    ///   uint8 receiverLength;       Length of the unpadded Receiver Address in bytes.
    ///   bytes receiver;             Receiver address on the destination chain as unpadded bytes.
    ///   uint16 destBlobLength;      Length of the Destination Blob in bytes.
    ///   bytes destBlob;             Destination chain-specific blob that contains data required for execution e.g.
    ///                               Solana accounts.
    ///   uint16 tokenTransferLength; Length of the Token Transfer structure in bytes.
    ///   bytes tokenTransfer;        Byte representation of the token transfer structure.
    ///   uint16 dataLength;          Length of the user specified data payload.
    ///   bytes data;                 Arbitrary data payload supplied by the message sender that is passed to the
    /// receiver.
    /// @dev Address encoding rules:
    ///      - Source-side EVM addresses (onRamp, sender, sourcePoolAddress, sourceTokenAddress) are abi.encode(address)
    ///        i.e. 32 bytes.
    ///      - Destination-side addresses (offRampAddress, receiver, destTokenAddress, tokenReceiver) are
    /// length-prefixed and use the minimal bytes for the destination chain (20 bytes for EVM).
    ///      - Other chain families follow their native byte-length expectations.
    /// @dev Inefficient struct packing does not matter as this is not a storage struct, and if it were ever written to
    ///      storage it would be in its encoded form.
    // solhint-disable-next-line gas-struct-packing
    struct MessageV1 {
        /// @notice Source Chain Selector.
        uint64 sourceChainSelector;
        /// @notice Destination Chain Selector.
        uint64 destChainSelector;
        /// @notice Per-lane-unique number for the message. When faster-than-finality is used the guarantee that
        /// this value is unique no longer holds. After a re-org, a message could end up with a different message
        /// number.
        /// Messages that are older than the chain finality delay should all have unique per-lane message numbers.
        uint64 messageNumber;
        // Gas limit for message execution on the destination chain.
        uint32 executionGasLimit;
        // Gas limit for the user callback on the destination chain.
        uint32 ccipReceiveGasLimit;
        // Configurable per-message finality value.
        bytes4 finality;
        // A hash of the verifiers and executor addresses. This is used by the offchain systems to validate the list of
        // CCVs
        // and executor that should be used for this message. This has no meaning on the destination chain and is not
        // checked against anything.
        bytes32 ccvAndExecutorHash;
        // Variable length fields - must match wire format order.
        // Source chain onRamp, abi encoded for EVM chains.
        bytes onRampAddress;
        // Destination chain offRamp, NOT abi encoded but raw bytes matching destination chains address byte length.
        // This means for EVM chains it is 20 bytes.
        bytes offRampAddress;
        // Source chain sender address, abi encoded for EVM chains.
        bytes sender;
        // Destination chain receiver address, NOT abi encoded but raw bytes matching destination chains address byte
        // length. This means for EVM chains it is 20 bytes.
        bytes receiver;
        // Destination specific blob that contains chain-family specific data.
        bytes destBlob;
        // Contains either 0 or 1 token transfer structs. It is encoded as an array for gas efficiency.
        TokenTransferV1[] tokenTransfer;
        // Arbitrary data payload supplied by the message sender.
        bytes data;
    }

    struct TokenTransferV1 {
        uint256 amount; // Number of tokens.
        // This can be relied upon by the destination pool to validate the source pool. abi encoded for EVM chains.
        bytes sourcePoolAddress;
        bytes sourceTokenAddress; // Address of source token, abi encoded for EVM chains.
        // Address of destination token, NOT abi encoded but raw bytes matching destination chains address byte length.
        // This means for EVM chains it is 20 bytes.
        bytes destTokenAddress;
        // Token receiver address on the destination chain, NOT abi encoded but raw bytes matching destination chains
        // address byte length. This means for EVM chains it is 20 bytes.
        bytes tokenReceiver;
        // Optional pool data to be transferred to the destination chain. Be default this is capped at
        // CCIP_LOCK_OR_BURN_V1_RET_BYTES bytes. If more data is required, the TokenTransferFeeConfig.destBytesOverhead
        // has to be set for the specific token.
        bytes extraData;
    }

    /// @notice Decodes bytes into a TokenTransferV1 struct.
    /// @param encoded The encoded token transfer bytes to decode.
    /// @param offset The starting offset in the encoded bytes.
    /// @return tokenTransfer The decoded TokenTransferV1 struct.
    /// @return newOffset The new offset after decoding.
    function _decodeTokenTransferV1(
        bytes calldata encoded,
        uint256 offset
    )
        internal
        pure
        returns (TokenTransferV1 memory tokenTransfer, uint256 newOffset)
    {
        // Unchecked is safe because the offset is only incremented with validated lengths.
        unchecked {
            // version (1 byte).
            if (offset >= encoded.length) revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_VERSION);
            uint8 version = uint8(encoded[offset++]);
            if (version != 1) revert InvalidEncodingVersion(version);

            // amount (32 bytes).
            if (offset + 32 > encoded.length) revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_AMOUNT);
            tokenTransfer.amount = uint256(bytes32(encoded[offset:offset + 32]));
            offset += 32;

            // sourcePoolAddressLength and sourcePoolAddress.
            if (offset >= encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_SOURCE_POOL_LENGTH);
            }
            uint8 sourcePoolAddressLength = uint8(encoded[offset++]);
            if (offset + sourcePoolAddressLength > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_SOURCE_POOL_CONTENT);
            }

            tokenTransfer.sourcePoolAddress = encoded[offset:offset + sourcePoolAddressLength];
            offset += sourcePoolAddressLength;

            // sourceTokenAddressLength and sourceTokenAddress.
            if (offset >= encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_SOURCE_TOKEN_LENGTH);
            }
            uint8 sourceTokenAddressLength = uint8(encoded[offset++]);
            if (offset + sourceTokenAddressLength > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_SOURCE_TOKEN_CONTENT);
            }

            tokenTransfer.sourceTokenAddress = encoded[offset:offset + sourceTokenAddressLength];
            offset += sourceTokenAddressLength;

            // destTokenAddressLength and destTokenAddress.
            if (offset >= encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_DEST_TOKEN_LENGTH);
            }
            uint8 destTokenAddressLength = uint8(encoded[offset++]);
            if (offset + destTokenAddressLength > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_DEST_TOKEN_CONTENT);
            }

            tokenTransfer.destTokenAddress = encoded[offset:offset + destTokenAddressLength];
            offset += destTokenAddressLength;

            // tokenReceiverLength and tokenReceiver.
            if (offset >= encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_TOKEN_RECEIVER_LENGTH);
            }
            uint8 tokenReceiverLength = uint8(encoded[offset++]);
            if (offset + tokenReceiverLength > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_TOKEN_RECEIVER_CONTENT);
            }

            tokenTransfer.tokenReceiver = encoded[offset:offset + tokenReceiverLength];
            offset += tokenReceiverLength;

            // extraDataLength and extraData.
            if (offset + 2 > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_EXTRA_DATA_LENGTH);
            }
            uint16 extraDataLength = uint16(bytes2(encoded[offset:offset + 2]));
            offset += 2;
            if (offset + extraDataLength > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.TOKEN_TRANSFER_EXTRA_DATA_CONTENT);
            }

            tokenTransfer.extraData = encoded[offset:offset + extraDataLength];
            offset += extraDataLength;
        }
        return (tokenTransfer, offset);
    }

    /// @notice Decodes bytes into a MessageV1 struct following the v1 protocol format.
    /// @param encoded The encoded message bytes to decode.
    /// @return message The decoded MessageV1 struct.
    function _decodeMessageV1(bytes calldata encoded) internal pure returns (MessageV1 memory message) {
        // Unchecked is safe because the offset is only incremented with validated lengths.
        unchecked {
            if (encoded.length < MESSAGE_V1_BASE_SIZE) {
                revert InvalidDataLength(EncodingErrorLocation.MESSAGE_MIN_SIZE);
            }

            uint8 version = uint8(encoded[0]);
            if (version != 1) revert InvalidEncodingVersion(version);

            // sourceChainSelector (8 bytes, big endian).
            message.sourceChainSelector = uint64(bytes8(encoded[1:9]));

            // destChainSelector (8 bytes, big endian).
            message.destChainSelector = uint64(bytes8(encoded[9:17]));

            // messageNumber (8 bytes, big endian).
            message.messageNumber = uint64(bytes8(encoded[17:25]));

            // executionGasLimit (4 bytes, big endian).
            message.executionGasLimit = uint32(bytes4(encoded[25:29]));

            // ccipReceiveGasLimit (4 bytes, big endian).
            message.ccipReceiveGasLimit = uint32(bytes4(encoded[29:33]));

            // finality (4 bytes, big endian).
            message.finality = bytes4(encoded[33:37]);

            message.ccvAndExecutorHash = bytes32(encoded[37:69]);

            // onRampAddressLength and onRampAddress.
            uint256 offset = 69;
            if (offset >= encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.MESSAGE_ONRAMP_ADDRESS_LENGTH);
            }
            uint8 onRampAddressLength = uint8(encoded[offset++]);
            if (offset + onRampAddressLength > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.MESSAGE_ONRAMP_ADDRESS_CONTENT);
            }

            message.onRampAddress = encoded[offset:offset + onRampAddressLength];
            offset += onRampAddressLength;

            // offRampAddressLength and offRampAddress.
            if (offset >= encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.MESSAGE_OFFRAMP_ADDRESS_LENGTH);
            }
            uint8 offRampAddressLength = uint8(encoded[offset++]);
            if (offset + offRampAddressLength > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.MESSAGE_OFFRAMP_ADDRESS_CONTENT);
            }

            message.offRampAddress = encoded[offset:offset + offRampAddressLength];
            offset += offRampAddressLength;

            // senderLength and sender.
            if (offset >= encoded.length) revert InvalidDataLength(EncodingErrorLocation.MESSAGE_SENDER_LENGTH);
            uint8 senderLength = uint8(encoded[offset++]);
            if (offset + senderLength > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.MESSAGE_SENDER_CONTENT);
            }

            message.sender = encoded[offset:offset + senderLength];
            offset += senderLength;

            // receiverLength and receiver.
            if (offset >= encoded.length) revert InvalidDataLength(EncodingErrorLocation.MESSAGE_RECEIVER_LENGTH);
            uint8 receiverLength = uint8(encoded[offset++]);
            if (offset + receiverLength > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.MESSAGE_RECEIVER_CONTENT);
            }

            message.receiver = encoded[offset:offset + receiverLength];
            offset += receiverLength;

            // destBlobLength and destBlob.
            if (offset + 2 > encoded.length) revert InvalidDataLength(EncodingErrorLocation.MESSAGE_DEST_BLOB_LENGTH);
            uint16 destBlobLength = uint16(bytes2(encoded[offset:offset + 2]));
            offset += 2;
            if (offset + destBlobLength > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.MESSAGE_DEST_BLOB_CONTENT);
            }

            message.destBlob = encoded[offset:offset + destBlobLength];
            offset += destBlobLength;

            // tokenTransferLength and tokenTransfer.
            if (offset + 2 > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.MESSAGE_TOKEN_TRANSFER_LENGTH);
            }
            uint16 tokenTransferLength = uint16(bytes2(encoded[offset:offset + 2]));
            offset += 2;

            // Decode token transfer, which is either 0 or 1.
            if (tokenTransferLength == 0) {
                message.tokenTransfer = new TokenTransferV1[](0);
            } else {
                message.tokenTransfer = new TokenTransferV1[](1);
                uint256 expectedEnd = offset + tokenTransferLength;
                (message.tokenTransfer[0], offset) = _decodeTokenTransferV1(encoded, offset);
                if (offset != expectedEnd) {
                    revert InvalidDataLength(EncodingErrorLocation.MESSAGE_TOKEN_TRANSFER_CONTENT);
                }
            }

            // dataLength and data.
            if (offset + 2 > encoded.length) revert InvalidDataLength(EncodingErrorLocation.MESSAGE_DATA_LENGTH);
            uint16 dataLength = uint16(bytes2(encoded[offset:offset + 2]));
            offset += 2;
            if (offset + dataLength > encoded.length) {
                revert InvalidDataLength(EncodingErrorLocation.MESSAGE_DATA_CONTENT);
            }

            message.data = encoded[offset:offset + dataLength];
            offset += dataLength;

            // Ensure we've consumed all bytes.
            if (offset != encoded.length) revert InvalidDataLength(EncodingErrorLocation.MESSAGE_FINAL_OFFSET);
        }
        return message;
    }
}
