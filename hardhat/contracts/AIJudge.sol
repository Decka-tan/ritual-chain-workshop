// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PrecompileConsumer} from "./utils/PrecompileConsumer.sol";

interface IRitualWallet {
    function deposit(uint256 lockDuration) external payable;
    function depositFor(address user, uint256 lockDuration) external payable;
    function withdraw(uint256 amount) external;
    function balanceOf(address) external view returns (uint256);
    function lockUntil(address) external view returns (uint256);
}

/// @title  AIJudge — commit-reveal bounty judged by an on-chain LLM (Ritual precompile 0x0802)
/// @notice Required-track refactor: answers are never visible during the submission window.
///         Only a binding commitment is stored on-chain; the plaintext answer + salt are
///         revealed after the deadline, the contract verifies the commitment, and only then
///         the answer is eligible for AI judging.
contract AIJudge is PrecompileConsumer {
    uint256 public constant MAX_SUBMISSIONS    = 10;
    uint256 public constant MAX_ANSWER_LENGTH  = 2_000;
    /// @notice Window after `deadline` during which committers may reveal. Past this,
    ///         unrevealed commitments are dropped and judging may proceed.
    uint256 public constant REVEAL_WINDOW      = 1 days;

    uint256 public nextBountyId = 1;

    IRitualWallet public wallet =
        IRitualWallet(0x532F0dF0896F353d8C3DD8cc134e8129DA2a3948);

    struct Submission {
        address submitter;
        bytes32 commitment;
        string  answer;      // empty until revealed
        bool    revealed;    // only revealed=true answers are eligible
    }

    struct Bounty {
        address owner;
        string  title;
        string  rubric;
        uint256 reward;
        uint256 deadline;        // end of commit phase / start of reveal phase
        bool    judged;
        bool    finalized;
        bytes   aiReview;
        uint256 winnerIndex;
        Submission[] submissions;
        mapping(address => uint256) submissionIndexOfPlusOne;
    }

    /// @dev `ConvoHistory` mirrors the StorageRef tuple emitted by precompile 0x0802.
    struct ConvoHistory {
        string storageType;
        string path;
        string secretsName;
    }

    mapping(uint256 => Bounty) private bounties;

    // ─────────────────────────────────────────── events ──

    event BountyCreated(
        uint256 indexed bountyId,
        address indexed owner,
        string  title,
        uint256 reward,
        uint256 deadline
    );
    event CommitmentSubmitted(
        uint256 indexed bountyId,
        uint256 indexed submissionIndex,
        address indexed submitter,
        bytes32 commitment
    );
    event AnswerRevealed(
        uint256 indexed bountyId,
        uint256 indexed submissionIndex,
        address indexed submitter
    );
    event AllAnswersJudged(uint256 indexed bountyId, bytes aiReview, uint256 eligibleCount);
    event WinnerFinalized(
        uint256 indexed bountyId,
        uint256 indexed winnerIndex,
        address indexed winner,
        uint256 reward
    );

    // ─────────────────────────────────────────── modifiers ──

    modifier onlyOwner(uint256 bountyId) {
        require(msg.sender == bounties[bountyId].owner, "not bounty owner");
        _;
    }

    modifier bountyExists(uint256 bountyId) {
        require(bounties[bountyId].owner != address(0), "bounty not found");
        _;
    }

    // ─────────────────────────────────────────── lifecycle ──

    function createBounty(
        string calldata title,
        string calldata rubric,
        uint256 deadline
    ) external payable returns (uint256 bountyId) {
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

        emit BountyCreated(bountyId, msg.sender, title, msg.value, deadline);
    }

    /// @notice Phase 1 — commit. Stores only a hash; nothing about the answer is observable.
    /// @dev    The expected preimage is keccak256(abi.encode(answer, salt, msg.sender, bountyId))
    ///         — `msg.sender` is included so a third party cannot reuse another participant's
    ///         revealed answer under their own address, and `bountyId` prevents cross-bounty replay.
    function submitCommitment(uint256 bountyId, bytes32 commitment)
        external
        bountyExists(bountyId)
    {
        Bounty storage b = bounties[bountyId];
        require(block.timestamp <  b.deadline,                "commit phase closed");
        require(b.submissions.length < MAX_SUBMISSIONS,       "too many submissions");
        require(commitment != bytes32(0),                     "empty commitment");
        require(b.submissionIndexOfPlusOne[msg.sender] == 0,  "already committed");

        b.submissions.push(Submission({
            submitter:  msg.sender,
            commitment: commitment,
            answer:     "",
            revealed:   false
        }));
        b.submissionIndexOfPlusOne[msg.sender] = b.submissions.length; // 1-indexed sentinel

        emit CommitmentSubmitted(bountyId, b.submissions.length - 1, msg.sender, commitment);
    }

    /// @notice Phase 2 — reveal. Verifies the commitment and stores the answer for judging.
    function revealAnswer(uint256 bountyId, string calldata answer, bytes32 salt)
        external
        bountyExists(bountyId)
    {
        Bounty storage b = bounties[bountyId];
        require(block.timestamp >= b.deadline,                       "reveal not open");
        require(block.timestamp <  b.deadline + REVEAL_WINDOW,       "reveal window closed");
        require(bytes(answer).length > 0,                            "empty answer");
        require(bytes(answer).length <= MAX_ANSWER_LENGTH,           "answer too long");

        uint256 plusOne = b.submissionIndexOfPlusOne[msg.sender];
        require(plusOne != 0, "no commitment");
        uint256 idx = plusOne - 1;
        Submission storage s = b.submissions[idx];
        require(!s.revealed, "already revealed");

        bytes32 expected = keccak256(abi.encode(answer, salt, msg.sender, bountyId));
        require(expected == s.commitment, "commitment mismatch");

        s.answer   = answer;
        s.revealed = true;

        emit AnswerRevealed(bountyId, idx, msg.sender);
    }

    /// @notice Phase 3 — judge all revealed answers via Ritual LLM precompile.
    /// @dev    `llmInput` is the ABI-encoded 30-field tuple per ritual-dapp-llm SKILL.md.
    ///         The frontend / off-chain script builds it with the rubric + revealed answers
    ///         (obtainable via `getSubmission` after the reveal window closes) and submits here.
    function judgeAll(uint256 bountyId, bytes calldata llmInput)
        external
        bountyExists(bountyId)
        onlyOwner(bountyId)
    {
        Bounty storage b = bounties[bountyId];
        require(block.timestamp >= b.deadline + REVEAL_WINDOW, "reveal still open");
        require(!b.judged,    "already judged");
        require(!b.finalized, "already finalized");

        uint256 eligible = _countRevealed(b);
        require(eligible > 0, "no revealed answers");

        bytes memory output = _executePrecompile(LLM_INFERENCE_PRECOMPILE, llmInput);

        (
            bool hasError,
            bytes memory completionData,
            ,
            string memory errorMessage,
        ) = abi.decode(output, (bool, bytes, bytes, string, ConvoHistory));
        require(!hasError, errorMessage);

        b.judged    = true;
        b.aiReview  = completionData;

        emit AllAnswersJudged(bountyId, completionData, eligible);
    }

    function finalizeWinner(uint256 bountyId, uint256 winnerIndex)
        external
        bountyExists(bountyId)
        onlyOwner(bountyId)
    {
        Bounty storage b = bounties[bountyId];
        require(b.judged,    "not judged yet");
        require(!b.finalized,"already finalized");
        require(winnerIndex < b.submissions.length, "invalid index");
        require(b.submissions[winnerIndex].revealed, "winner did not reveal");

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

    function getSubmission(uint256 bountyId, uint256 index)
        external
        view
        bountyExists(bountyId)
        returns (address submitter, bytes32 commitment, string memory answer, bool revealed)
    {
        Bounty storage b = bounties[bountyId];
        require(index < b.submissions.length, "invalid index");
        Submission storage s = b.submissions[index];
        return (s.submitter, s.commitment, s.answer, s.revealed);
    }

    function commitmentPreimage(uint256 bountyId, string calldata answer, bytes32 salt, address submitter)
        external
        pure
        returns (bytes32)
    {
        // Helper for clients — exposes the exact preimage layout the contract verifies.
        return keccak256(abi.encode(answer, salt, submitter, bountyId));
    }

    // ─────────────────────────────────────────── internal ──

    function _countRevealed(Bounty storage b) internal view returns (uint256 n) {
        uint256 len = b.submissions.length;
        for (uint256 i = 0; i < len; i++) {
            if (b.submissions[i].revealed) n++;
        }
    }
}
