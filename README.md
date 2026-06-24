# Privacy-Preserving AI Bounty Judge

A Ritual workshop submission. Reworks the starter `AIJudge` so submissions are **hidden during the competition window**, eliminating the "copy-and-improve" attack on the original public-storage design.

- **Required track** — commit-reveal in plain Solidity ([`hardhat/contracts/AIJudge.sol`](hardhat/contracts/AIJudge.sol)). Runs on any EVM chain; uses Ritual's LLM precompile (`0x0802`) for batch judging on Ritual chain 1979.
- **Advanced track** — Ritual-native hidden submissions where plaintext never lands on-chain. See [ADVANCED.md](ADVANCED.md) and [`hardhat/contracts/AIJudgeRitualNative.sol`](hardhat/contracts/AIJudgeRitualNative.sol).

---

## Why the starter was unsafe

```solidity
function submitAnswer(uint256 bountyId, string calldata answer) external {
    bounty.submissions.push(Submission({ submitter: msg.sender, answer: answer }));
}
```

`answer` is plaintext in storage. Anyone watching the `AnswerSubmitted` event can pull the full text and submit a refined version themselves before the deadline. The "secret bounty" leaks by design.

---

## Required track — Commit-Reveal

### Lifecycle

```
                ┌─ createBounty(title, rubric, deadline) ─┐
                │                                          ▼
[Open]──────────►[Commit phase, until deadline]
                │
                │  submitCommitment(bountyId, bytes32 commitment)
                │       commitment = keccak256(abi.encode(answer, salt, msg.sender, bountyId))
                ▼
                [Reveal phase, deadline → deadline + 1 day]
                │
                │  revealAnswer(bountyId, answer, salt)
                │       contract recomputes commitment, must match
                ▼
                [Judging, after reveal window]
                │
                │  judgeAll(bountyId, llmInput)            ← only owner; precompile 0x0802
                ▼
                [Finalized]
                │
                │  finalizeWinner(bountyId, winnerIndex)   ← only owner; pays winner
```

### Why the commitment includes `msg.sender` and `bountyId`

The naive preimage `keccak256(answer, salt)` lets a watcher front-run reveals: copy someone's revealed `(answer, salt)`, re-submit the same hash from your own address before they reveal, and then reveal under your address.

Binding `msg.sender` into the preimage means **a commitment is only revealable by the address that produced it**. Binding `bountyId` prevents cross-bounty replay of a known-good `(answer, salt)` pair.

### Required functions

| Function | Phase | Caller |
|---|---|---|
| `createBounty(title, rubric, deadline)` payable | Open | anyone (becomes bounty owner) |
| `submitCommitment(bountyId, commitment)` | Commit | participant |
| `revealAnswer(bountyId, answer, salt)` | Reveal | original committer |
| `judgeAll(bountyId, llmInput)` | Judging | bounty owner |
| `finalizeWinner(bountyId, winnerIndex)` | Finalize | bounty owner |

Helper: `commitmentPreimage(bountyId, answer, salt, submitter)` exposes the exact `keccak256(abi.encode(...))` shape clients must hash.

### Public vs hidden surface

| Data | Where | Visible? |
|---|---|---|
| `commitment` (bytes32) | on-chain during commit phase | yes — but reveals nothing about the answer |
| Plaintext answer | on-chain after reveal | yes — everyone has already committed, so copy-attack window is closed |
| Salt | on-chain after reveal | yes — useless without the matching commitment |
| Rubric / reward / deadline | on-chain | yes (defines fairness) |
| AI ranking | on-chain (`aiReview` bytes) | yes (auditable) |

---

## Test plan

`hardhat/test/AIJudge.spec.ts` covers:

| Category | Case |
|---|---|
| **Golden** | 3 committers → all reveal → owner judges → owner finalizes → winner paid ~1 ETH |
| **Commit guards** | empty commitment / double-commit same address / commit after deadline |
| **Reveal guards** | reveal before deadline / wrong salt / front-runner trying to claim another's revealed answer / no prior commitment |
| **Judge guards** | judge while reveal window still open / non-owner judging |

The precompile call is stubbed via `hardhat_setCode` so the test runs against a local EDR network — the contract logic is what's under test, not Ritual's TEE.

Run:

```bash
cd hardhat && pnpm install && pnpm hardhat test
```

---

## Architecture note

The chain is the **commitment registry** + **judging trigger**, not the answer store. State machine is enforced by `block.timestamp` checkpoints (`deadline`, `deadline + REVEAL_WINDOW`), which gives every participant the same deterministic window without trusting the bounty owner. The owner can only *trigger* the LLM call and *finalize* against an already-judged set — they cannot withhold a reveal, add a late submission, or replace the AI verdict.

The LLM call goes through Ritual's TEE-backed `0x0802` precompile so the rubric+answers run inside an attested execution environment; the `(simmedInput, actualOutput)` envelope unwrapped by `PrecompileConsumer._executePrecompile` is what the contract decodes. The required-track contract still leaks plaintext post-reveal — this is acceptable for most bounties (the verdict needs to be auditable) but not for confidential ones. That's the gap the advanced track closes.

---

## Reflection

> *"What should be public, what should stay hidden, and what should be decided by AI versus by a human in a bounty system?"*

The **rubric, reward, deadline, and final winner ranking** must be public — they are the contract of the bounty, and provenance only works if anyone can audit "did the AI judge against the stated rubric?". The **answers themselves should stay hidden during the competition window** so participants compete on their own merits, not on copy-and-improve; whether they stay hidden *after* judging depends on whether the bounty's product is the answer (publish it for community benefit) or the intellectual property (keep it private — that's the advanced track). The **AI should decide ranking and per-answer scoring** because it scales linearly with submissions, applies the rubric uniformly, and produces an auditable artifact on-chain; humans introduce bias and don't scale to hundreds of submissions. The **human bounty owner should retain three powers**: setting the rubric (the AI cannot self-define fairness), overriding the AI verdict when the AI itself flags low confidence, and resolving disputes when participants challenge a result. Concretely in this contract, the owner's `finalizeWinner(winnerIndex)` is a deliberate manual step *after* `judgeAll` — the AI's `aiReview` blob is advisory data the owner reads before committing to a winner on-chain. This split keeps the bulk of decisions automated and provable while leaving an escape hatch for the edge cases AI judging will inevitably get wrong.

---

## Repo layout

```
hardhat/
  contracts/
    AIJudge.sol                 ← required: commit-reveal
    AIJudgeRitualNative.sol     ← advanced: TEE-encrypted submissions
    utils/PrecompileConsumer.sol
  test/AIJudge.spec.ts          ← unit + behavioural tests
  ignition/                     ← deployment modules (hardhat-ignition)
  hardhat.config.ts             ← networks: ritual (1979), sepolia, edr-simulated
web/                            ← Next.js frontend scaffold (unused this submission)
ADVANCED.md                     ← architecture deep-dive on the TEE-native track
PLAN_BOUNTY_JUDGE.md            ← working notes
```
