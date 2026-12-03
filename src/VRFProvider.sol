// (c) 2024, Ava Labs, Inc. All rights reserved.
// SPDX-License-Identifier: LicenseRef-AvaLabsProprietary

// This code is licensed under a custom license.
// See the file LICENSE for licensing terms.

pragma solidity 0.8.25;

import {IVRFProvider} from "./interfaces/IVRFProvider.sol";
import {VRFRequestInfo, VRFResponseInfo} from "./interfaces/IVRF.sol";
import {IVRFProxyRegistry} from "./interfaces/IVRFProxyRegistry.sol";
import {VRFV2PlusWrapperConsumerBase} from "@chainlink/contracts/src/v0.8/vrf/dev/VRFV2PlusWrapperConsumerBase.sol";
import {VRFV2PlusClient} from "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";
import {TeleporterMessageInput, TeleporterFeeInfo} from "@teleporter/ITeleporterMessenger.sol";
import {TeleporterRegistryOwnableApp} from "@teleporter/registry/TeleporterRegistryOwnableApp.sol";

/// @custom:security-contact security.alerts@nima.enterprises
contract VRFProvider is IVRFProvider, VRFV2PlusWrapperConsumerBase, TeleporterRegistryOwnableApp {
    /// @inheritdoc IVRFProvider
    IVRFProxyRegistry public immutable vrfProxyRegistry;
    /// @inheritdoc IVRFProvider
    uint256 public balance;
    /// @inheritdoc IVRFProvider
    mapping(address account => bool isAllowedToDeposit) public authorizedFunders;
    /**
     * @dev Double mapping tracking the proxy spendings data - a part of the allowance system.
     */
    mapping(bytes32 blockchainID => mapping(address proxy => ProxySpendings proxySpendings)) public proxySpendings;
    /**
     * @dev Tracks response information, manual response bridging support.
     */
    mapping(uint256 chainlinkVRFRequestID => VRFResponseInfo response) public cachedResponses;
    /**
     * @dev Tracks the request information by the Chainlink VRF request ID.
     */
    mapping(uint256 chainlinkVRFRequestID => InternalRequestInfo requestInfo) internal _requests;

    /// @inheritdoc IVRFProvider
    uint32 public constant TELEPORTER_CALLBACK_GAS_LIMIT_BASE = 300_000;
    uint32 public constant TELEPORTER_CALLBACK_GAS_LIMIT_PER_WORD = 5_000;
    uint32 public constant TELEPORTER_RECEIVE_MESSAGE_GAS_OVERHEAD = 300_000;

    constructor(address teleporterRegistryAddress_, address vrfProxyRegistry_, address vrfV2PlusWrapper_)
        TeleporterRegistryOwnableApp(teleporterRegistryAddress_, msg.sender, 1)
        VRFV2PlusWrapperConsumerBase(vrfV2PlusWrapper_)
    {
        if (vrfProxyRegistry_ == address(0)) revert VRFProxyRegistryAddressIsZero();
        vrfProxyRegistry = IVRFProxyRegistry(vrfProxyRegistry_);
    }

    /// @inheritdoc IVRFProvider
    function addFunders(address[] calldata funders) external onlyOwner {
        uint256 length = funders.length;
        for (uint256 i; i < length; ++i) {
            address funder = funders[i];
            if (!authorizedFunders[funder] && funder != address(0)) {
                authorizedFunders[funder] = true;
                emit FunderAdded(funder);
            }
        }
    }

    /// @inheritdoc IVRFProvider
    function removeFunders(address[] calldata funders) external onlyOwner {
        uint256 length = funders.length;
        for (uint256 i; i < length; ++i) {
            address funder = funders[i];
            if (authorizedFunders[funder] && funder != address(0)) {
                delete authorizedFunders[funder];
                emit FunderRemoved(funder);
            }
        }
    }

    /// @inheritdoc IVRFProvider
    function deposit(uint256 amount) external {
        if (!authorizedFunders[msg.sender] && msg.sender != owner()) revert NotAnAuthorizedFunder();
        unchecked {
            balance += amount;
        }
        i_linkToken.transferFrom(msg.sender, address(this), amount);
        emit Deposit(msg.sender, amount);
    }

    /// @inheritdoc IVRFProvider
    function withdraw(uint256 amount) external onlyOwner {
        if (balance < amount) revert InsufficientBalance();
        unchecked {
            balance -= amount;
        }
        i_linkToken.transfer(msg.sender, amount);
        emit Withdraw(amount);
    }

    /**
     * @dev Function to manually bridge a response that took place when teleporter was paused.
     * @param chainlinkVRFRequestID is an ID of a chainlink VRF request.
     */
    function bridgeResponse(uint256 chainlinkVRFRequestID) external {
        // Check if the reponse for the requested vrf request is cached
        VRFResponseInfo memory response = cachedResponses[chainlinkVRFRequestID];
        if (response.requestID == 0) revert RequestNotCached();

        InternalRequestInfo memory requestInfo = _requests[chainlinkVRFRequestID];

        _getTeleporterMessenger()
            .sendCrossChainMessage(
                TeleporterMessageInput({
                    destinationBlockchainID: requestInfo.sourceBlockchainID,
                    destinationAddress: requestInfo.originSenderAddress,
                    feeInfo: TeleporterFeeInfo({feeTokenAddress: address(0), amount: 0}),
                    requiredGasLimit: requestInfo.messageCallbackGasLimit + TELEPORTER_RECEIVE_MESSAGE_GAS_OVERHEAD,
                    allowedRelayerAddresses: new address[](0),
                    message: abi.encode(response)
                })
            );

        delete cachedResponses[chainlinkVRFRequestID];
    }

    /**
     * @dev Fulfills the VRF request identified by the given request ID with the randomWords provided. Called from
     * VRFConsumerBaseV2, where authentication occurs requiring that the random words must be provided by the
     * VRFCoordinator contract, which verifies the randomness proof.
     *
     * When random value requests are fulfilled, their corresponding VRFProxy request is looked up,
     * and the resulting random values with relevant information are sent back to the VRFProxy via Teleporter message.
     */
    // Need to provide an implementation of fulfillRandomWords (without a leading "_") for VRFConsumerBaseV2
    // solhint-disable-next-line
    function fulfillRandomWords(uint256 chainlinkVRFRequestID, uint256[] memory randomWords) internal override {
        // Look up the corresponding VRFProxy request info for this chainlinkVRFRequestID to know
        // the correct data to include in the response.
        InternalRequestInfo memory requestInfo = _requests[chainlinkVRFRequestID];
        if (requestInfo.proxyRequestID == 0) revert InvalidChainlinkVRFRequestID();

        emit VRFRequestFulfilled(requestInfo.proxyRequestID, chainlinkVRFRequestID, uint32(randomWords.length));

        // Send the result back to the VRFProxy via Teleporter message.
        VRFResponseInfo memory response = VRFResponseInfo({
            requestID: requestInfo.proxyRequestID,
            randomWords: randomWords,
            callbackGasLimit: requestInfo.messageCallbackGasLimit
        });

        // Check teleported status (if it is paused or not) before executing the cross chain message
        // If teleporter is paused, the response can be manually bridged.
        if (isTeleporterAddressPaused(address(_getTeleporterMessenger()))) {
            // Store the response
            cachedResponses[chainlinkVRFRequestID] = response;
            emit ResponseCached(chainlinkVRFRequestID);
        } else {
            _getTeleporterMessenger()
                .sendCrossChainMessage(
                    TeleporterMessageInput({
                        destinationBlockchainID: requestInfo.sourceBlockchainID,
                        destinationAddress: requestInfo.originSenderAddress,
                        feeInfo: TeleporterFeeInfo({feeTokenAddress: address(0), amount: 0}),
                        requiredGasLimit: requestInfo.messageCallbackGasLimit + TELEPORTER_RECEIVE_MESSAGE_GAS_OVERHEAD,
                        allowedRelayerAddresses: new address[](0),
                        message: abi.encode(response)
                    })
                );
        }
    }

    /**
     * @dev Called when a Teleporter message is delivered to this VRFProvider. Verifies the sender of the message
     * is the partner VRFProxy, and then passes the random value request on the Chainlink VRF Coordinator.
     * @param sourceBlockchainID - The blockchain ID where the message originated. The only allowed sender is
     * the vrfProxyBlockchainID.
     * @param originSenderAddress - The address of the message sender on the source blockchain. The only allowed sender
     * is the vrfProxyAddress.
     * @param message - The raw Teleporter message payload. Expected to be an ABI encoded VRFRequestInfo instance.
     */
    function _receiveTeleporterMessage(bytes32 sourceBlockchainID, address originSenderAddress, bytes memory message)
        internal
        override
    {
        // Check if origin sender is an approved proxy.
        if (!vrfProxyRegistry.isApprovedProxy(sourceBlockchainID, originSenderAddress)) {
            revert InvalidCallerOrSourceChainID();
        }
        // Retrieve proxy spendings data.
        ProxySpendings storage proxySpendings_ = proxySpendings[sourceBlockchainID][originSenderAddress];

        // Decode the request.
        (VRFRequestInfo memory request) = abi.decode(message, (VRFRequestInfo));
        // gas opt
        uint256 proxyRequestID = request.requestID;
        uint32 numWords = request.numWords;
        if (proxyRequestID == 0) revert InvalidProxyRequestID();

        uint32 callbackGasLimit =
            TELEPORTER_CALLBACK_GAS_LIMIT_BASE + (TELEPORTER_CALLBACK_GAS_LIMIT_PER_WORD * numWords);

        uint256 requestPrice = i_vrfV2PlusWrapper.calculateRequestPrice(callbackGasLimit, numWords);

        // Retrieve proxy allowance value from the registry.
        uint256 allowance = vrfProxyRegistry.getProxyAllowance(sourceBlockchainID, originSenderAddress);
        // Determine the current day.
        uint256 day = block.timestamp / 1 days;
        // Once a new day approaches the spendings are reset.
        if (proxySpendings_.day < day) {
            proxySpendings_.day = day;
            proxySpendings_.spendings = requestPrice;
        } else {
            proxySpendings_.spendings += requestPrice;
        }
        // If allowance is reached - revert.
        if (proxySpendings_.spendings > allowance) {
            revert AllowanceLimitReached(sourceBlockchainID, originSenderAddress, day);
        }

        // Ensure that stakeholder has enough balance
        if (requestPrice > balance) revert InsufficientBalance();
        unchecked {
            balance -= requestPrice;
        }

        emit Payment(sourceBlockchainID, originSenderAddress, proxyRequestID, requestPrice);

        // Pass the request on the Chainlink VRF coordinator
        (uint256 chainlinkVRFRequestID,) = requestRandomness(
            callbackGasLimit,
            request.minimumRequestConfirmations,
            numWords,
            VRFV2PlusClient._argsToBytes(VRFV2PlusClient.ExtraArgsV1({nativePayment: false}))
        );

        // solhint-disable-next-line
        emit VRFRequestReceived(
            sourceBlockchainID, originSenderAddress, proxyRequestID, chainlinkVRFRequestID, numWords, request.consumer
        );

        // Store the request data.
        _requests[chainlinkVRFRequestID] = InternalRequestInfo({
            sourceBlockchainID: sourceBlockchainID,
            originSenderAddress: originSenderAddress,
            messageCallbackGasLimit: request.callbackGasLimit,
            proxyRequestID: proxyRequestID
        });
    }
}
