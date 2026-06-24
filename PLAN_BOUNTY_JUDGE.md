# Plan — Privacy-Preserving AI Bounty Judge

## Problem with the starter

`AIJudge.submitAnswer(uint256 bountyId, string answer)` writes the plaintext answer into contract storage. Every node can read it, every wallet that watches `AnswerSubmitted` events can read it, every subsequent submitter can copy and improve on previous answers before the deadline. The "secret bounty" is leaking by design.

## Required Track — Commit-Reveal Bounty

Two-phase lifecycle replaces `submitAnswer`:

1. **Commit phase** (`submitCommitment(bountyId, bytes32 commitment)`)
   Only a hash lands on-chain. Nothing about the answer is observable.
2. **Reveal phase** (`revealAnswer(bountyId, string answer, bytes32 salt)`)
   After the submission deadline, participants reveal `(answer, salt)`. The contract verifies `keccak256(abi.encode(answer, salt, msg.sender, bountyId)) == commitment` and only then stores the answer as eligible.

Salt + sender + bountyId in the commitment kill the obvious attacks:
- **rainbow tables on common answers** — salt prevents
- **front-running another participant's reveal** by re-submitting their answer under your address — `msg.sender` in the preimage means their commitment will not match if you reveal it
- **cross-bounty replay** of a known-good answer — `bountyId` in the preimage

Existing `judgeAll` / `finalizeWinner` are kept; `judgeAll` now iterates over the **revealed** answers only.

### State machine

```
[Open]  createBounty
   │
   ▼
[Submission]  submitCommitment (multiple, one per address)
   │  block.timestamp ≥ deadline
   ▼
[Reveal]      revealAnswer (each committer reveals)
   │  block.timestamp ≥ deadline + REVEAL_WINDOW
   ▼
[Judging]     judgeAll
   ▼
[Finalized]   finalizeWinner → reward paid
```

### Public vs hidden surface

| Data | When | Visibility |
|---|---|---|
| `commitment` (bytes32) | Commit phase | Public (purpose: binding) |
| Answer plaintext | Reveal phase | Public on-chain (after deadline; everyone has committed already, so no copy-attack possible) |
| Salt | Reveal phase | Public (only useful with the committed answer) |
| Rubric, reward, deadline | Always | Public |

## Advanced Track — Ritual TEE Hidden Submissions

Commit-reveal makes answers *temporarily* hidden but eventually public. For some bounties (proprietary code, sensitive analysis) the answer should stay private even *after* judging. Ritual's TEE-backed LLM precompile (`0x0802`) lets us do that:

1. **Each participant ECIES-encrypts** their answer to the TEE executor's public key (fetched off-chain from `TEEServiceRegistry`).
2. The contract stores `bytes encryptedAnswer` per submission — opaque ciphertext on-chain.
3. `judgeAll` builds a single LLM precompile request containing **all encrypted answers in `encryptedSecrets`**. The TEE decrypts inside the secure enclave, runs the rubric prompt on the batch, and returns only a ranking (winner index + per-answer scores) as the chain-visible output.
4. Plaintext answers **never leave the TEE**. The chain sees: ciphertexts in, ranking out.

See `ADVANCED.md` + `contracts/AIJudgeRitualNative.sol` (sketch) for the contract.

| Where plaintext exists | On-chain? |
|---|---|
| Submitter's local machine before encryption | n/a, off-chain |
| Encrypted blob in `Bounty.submissions[].cipher` | **No** — only ciphertext |
| Inside TEE during `judgeAll` execution | **No** — TEE memory only |
| AI ranking result | **Yes** — only ranking + scores, not the answers |

## Deliverables

- [x] Refactored `contracts/AIJudge.sol` (commit-reveal)
- [x] `contracts/AIJudgeRitualNative.sol` (advanced sketch)
- [x] `test/AIJudge.spec.ts` covering golden + sad paths
- [x] `README.md` — lifecycle, test plan, architecture, reflection answer
- [x] `ADVANCED.md` — TEE architecture deep-dive

## Reflection question (preview, full version in README)

What should be public, what should stay hidden, who decides?
- **Public:** bounty rubric, reward, deadlines, commitments, AI ranking, winner. These define fairness and provability.
- **Hidden during competition:** the answer itself, so participants can't piggyback.
- **AI decides:** ranking and scoring against the rubric, because it scales linearly with submissions and produces an auditable, deterministic-ish judgment.
- **Human decides:** dispute resolution, rubric design, edge cases the AI flags low confidence on. A human sponsor should be able to override a tied or contested AI ranking before `finalizeWinner`.

(Expanded to 5–8 sentences in README.)
