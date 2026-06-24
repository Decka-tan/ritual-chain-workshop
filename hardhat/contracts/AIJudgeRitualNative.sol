// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PrecompileConsumer} from "./utils/PrecompileConsumer.sol";

/// @title  AIJudgeRitualNative — bounty judge where plaintext answers never land on-chain
/// @notice Advanced-track sketch. Each submission is an ECIES blob encrypted to a TEE
///         executor's public key. The `judgeAll` call hands the batch of ciphertexts to
///         precompile 0x0802 as `encryptedSecrets`; the enclave decrypts internally and
///         emits only a ranking. The chain only ever sees ciphertext + ranking.
///
///         See ADVANCED.md for the architecture, trust model, and end-to-end flow.
contract AIJudgeRitualNative is PrecompileConsumer {
    uint256 public constant MAX_SUBMISSIONS    = 10;
    uint256 public constant MAX_CIPHER_LENGTH  = 4_096;

    uint256 public nextBountyId = 1;

    struct EncryptedSubmission {
        address submitter;
        bytes   cipher;      // ECIES(executorPubkey, plaintextAnswer || bountyId-tag)
        address executor;    // TEE address answers are bound to
        uint256 timestamp;
    }

    struct Bounty {
        address owner;
        string  title;
        string  rubric;
        uint256 reward;
        uint256 deadline;
        bool    judged;
        bool    finalized;
        bytes   aiReview;        // ranking JSON only, NEVER plaintext answers
        uint256 winnerIndex;
        EncryptedSubmission[] submissions;
    }

    struct ConvoHistory {
        string storageType;
        string path;
        string secretsName;
    }

    mapping(uint256 => Bounty) private bounties;

    event BountyCreated(uint256 indexed bountyId, address indexed owner, uint256 reward, uint256 deadline);
    event EncryptedAnswerSubmitted(uint256 indexed bountyId, uint256 indexed index, address indexed submitter, address executor);
    event RankingReceived(uint256 indexed bountyId, bytes ranking);
    event WinnerFinalized(uint256 indexed bountyId, uint256 indexed winnerIndex, address indexed winner, uint256 reward);

    modifier onlyOwner(uint256 bountyId) {
        require(msg.sender == bounties[bountyId].owner, "not bounty owner");
        _;
    }

    modifier bountyExists(uint256 bountyId) {
        require(bounties[bountyId].owner != address(0), "bounty not found");
        _;
    }

    function createBounty(string calldata title, string calldata rubric, uint256 deadline)
        external
        payable
        returns (uint256 bountyId)
    {
        require(msg.value > 0, "reward required");
        require(deadline > block.timestamp, "deadline in past");

        bountyId = nextBountyId++;
        Bounty storage b = bounties[bountyId];
        b.owner       = msg.sender;
        b.title       = title;
        b.rubric      = rubric;
        b.reward      = msg.value;
        b.deadline    = deadline;
        b.winnerIndex = type(uint256).max;

        emit BountyCreated(bountyId, msg.sender, msg.value, deadline);
    }

    /// @notice Submit an ECIES-encrypted answer. Plaintext stays on the submitter's machine
    ///         and only the ciphertext lands on-chain.
    /// @param  cipher    ECIES blob encrypted to `executor`'s registered public key
    /// @param  executor  TEE address (from TEEServiceRegistry capability=1) the cipher targets
    function submitEncryptedAnswer(uint256 bountyId, bytes calldata cipher, address executor)
        external
        bountyExists(bountyId)
    {
        Bounty storage b = bounties[bountyId];
        require(block.timestamp < b.deadline,             "submissions closed");
        require(!b.judged,                                "already judged");
        require(b.submissions.length < MAX_SUBMISSIONS,   "too many submissions");
        require(cipher.length > 0 && cipher.length <= MAX_CIPHER_LENGTH, "cipher length");
        require(executor != address(0),                   "executor required");

        b.submissions.push(EncryptedSubmission({
            submitter: msg.sender,
            cipher:    cipher,
            executor:  executor,
            timestamp: block.timestamp
        }));

        emit EncryptedAnswerSubmitted(bountyId, b.submissions.length - 1, msg.sender, executor);
    }

    /// @notice Batch-judge all encrypted submissions inside the TEE.
    /// @dev    `llmInput` is built off-chain and must:
    ///         - target the SAME executor every ciphertext was encrypted to
    ///         - place every ciphertext into the `encryptedSecrets` field
    ///         - include a `responseFormatData` JSON schema constraining output to
    ///           `{rankings: uint[], scores: uint[]}` — no free-form plaintext
    ///         The contract verifies the precompile envelope and only stores the
    ///         ranking. Plaintext answers never appear in the chain-visible output.
    function judgeAll(uint256 bountyId, bytes calldata llmInput)
        external
        bountyExists(bountyId)
        onlyOwner(bountyId)
    {
        Bounty storage b = bounties[bountyId];
        require(block.timestamp >= b.deadline, "still in submission");
        require(!b.judged,    "already judged");
        require(!b.finalized, "already finalized");
        require(b.submissions.length > 0, "no submissions");

        bytes memory output = _executePrecompile(LLM_INFERENCE_PRECOMPILE, llmInput);

        (
            bool hasError,
            bytes memory completionData,
            ,
            string memory errorMessage,
        ) = abi.decode(output, (bool, bytes, bytes, string, ConvoHistory));
        require(!hasError, errorMessage);

        b.judged   = true;
        b.aiReview = completionData;

        emit RankingReceived(bountyId, completionData);
    }

    /// @notice Owner picks the winner from the ranking JSON in `aiReview` and pays them.
    ///         The winner's plaintext answer remains private — only the owner can request
    ///         it off-chain via a separate DKMS-mediated reveal flow (out of scope).
    function finalizeWinner(uint256 bountyId, uint256 winnerIndex)
        external
        bountyExists(bountyId)
        onlyOwner(bountyId)
    {
        Bounty storage b = bounties[bountyId];
        require(b.judged,    "not judged yet");
        require(!b.finalized,"already finalized");
        require(winnerIndex < b.submissions.length, "invalid index");

        b.finalized   = true;
        b.winnerIndex = winnerIndex;

        address winner = b.submissions[winnerIndex].submitter;
        uint256 reward = b.reward;
        b.reward = 0;

        (bool ok, ) = payable(winner).call{value: reward}("");
        require(ok, "payment failed");

        emit WinnerFinalized(bountyId, winnerIndex, winner, reward);
    }

    // ─────────────────────────────────────────── views ──

    function getBounty(uint256 bountyId)
        external
        view
        bountyExists(bountyId)
        returns (
            address owner,
            string memory title,
            string memory rubric,
            uint256 reward,
            uint256 deadline,
            bool    judged,
            bool    finalized,
            uint256 submissionCount,
            uint256 winnerIndex,
            bytes memory aiReview
        )
    {
        Bounty storage b = bounties[bountyId];
        return (
            b.owner, b.title, b.rubric, b.reward, b.deadline,
            b.judged, b.finalized, b.submissions.length, b.winnerIndex, b.aiReview
        );
    }

    function getEncryptedSubmission(uint256 bountyId, uint256 index)
        external
        view
        bountyExists(bountyId)
        returns (address submitter, bytes memory cipher, address executor)
    {
        Bounty storage b = bounties[bountyId];
        require(index < b.submissions.length, "invalid index");
        EncryptedSubmission storage s = b.submissions[index];
        return (s.submitter, s.cipher, s.executor);
    }
}
