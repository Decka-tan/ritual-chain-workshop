# Advanced Track — Ritual-Native Hidden Submissions

The required track makes answers *temporarily* hidden via commit-reveal. After the reveal phase they're public on-chain forever. For confidential bounties — proprietary code, sensitive analysis, IP-bearing answers — the answer must stay hidden **even after the AI judges it**. This is the gap Ritual's TEE-backed precompile closes.

## TL;DR

> Encrypt each answer to the TEE executor's public key off-chain, store ciphertext on-chain, hand the batch of ciphertexts to `0x0802` as `encryptedSecrets`, let the enclave decrypt + judge + emit only a ranking. Plaintext never leaves the TEE.

## Where plaintext exists

| Location | Plaintext present? |
|---|---|
| Participant's local machine before encryption | yes (their device only) |
| Network transit (HTTPS to a relayer / RPC) | no (TLS) |
| Contract storage (`Bounty.submissions[i].cipher`) | **no — ciphertext only** |
| Transaction calldata for `submitEncryptedAnswer` | **no — ciphertext only** |
| Mempool / block body | **no — ciphertext only** |
| Inside the TEE during `judgeAll` execution | yes (enclave memory, attested) |
| `aiReview` returned by precompile, written to `Bounty.aiReview` | **no — only ranking + scores** |
| Frontend display | yes — but only the *winner's* answer is unsealed to the bounty owner via a separate `revealToOwner` flow, never to spectators |

The on-chain footprint of an answer is **bytes of ciphertext + a destination TEE address**. Indistinguishable from random.

## Storage layout (contract)

```solidity
struct EncryptedSubmission {
    address submitter;
    bytes   cipher;       // ECIES(executorPubkey, plaintextAnswer)
    address executor;     // TEE address answers are bound to
    uint256 timestamp;
    uint8   status;       // 0=Pending, 1=Judged, 2=DisputedReveal
}
```

`cipher` shape (ECIES with secp256k1, per `ritual-dapp-llm` skill conventions):
- 65 bytes ephemeral public key
- 16 bytes IV
- variable AES-256-GCM ciphertext
- 16 bytes auth tag

## What the LLM sees

`judgeAll` builds the 30-field precompile request with:

| ABI field | Value |
|---|---|
| `executor` | the registry-picked TEE address (must match the one ciphertexts were encrypted to) |
| `encryptedSecrets` | `[cipher_0, cipher_1, …, cipher_N]` — one ECIES blob per revealed submission |
| `secretSignatures` | optional, signed by the submitter to prove the cipher is theirs |
| `messagesJson` | rubric + a system instruction: "Score each answer 0–100 against the rubric, return JSON `{rankings: [...], scores: [...]}`. Do not echo plaintext." |
| `convoHistory` | `('', '', '')` empty StorageRef — judging is stateless per bounty |
| `responseFormatData` | JSON schema enforcing the ranking-only output shape |

Inside the TEE, the executor:

1. ECIES-decrypts every entry in `encryptedSecrets` using its private key (attested in `TEEServiceRegistry`).
2. Substitutes them into the prompt as `<answer index="0">…</answer>` blocks.
3. Runs GLM-4.7-FP8 inference on the assembled prompt.
4. Returns only the **JSON ranking + scores** as the on-chain output.

The contract decodes that output and stores it as `aiReview`. The actual answers are never serialized into the chain-visible response.

## Contract sketch — `AIJudgeRitualNative.sol`

See [hardhat/contracts/AIJudgeRitualNative.sol](hardhat/contracts/AIJudgeRitualNative.sol). Key surface:

```solidity
// Phase 1 — bind to the current TEE executor at submission time.
function submitEncryptedAnswer(uint256 bountyId, bytes calldata cipher, address executor) external;

// Phase 2 — owner triggers batch judging. llmInput already contains all ciphertexts
// in encryptedSecrets and the rubric in messagesJson.
function judgeAll(uint256 bountyId, bytes calldata llmInput) external onlyOwner(bountyId);

// Phase 3 — owner picks the winner from the ranking JSON, pays them. Winner stays anonymous
// on-chain (their plaintext was never persisted).
function finalizeWinner(uint256 bountyId, uint256 winnerIndex) external onlyOwner(bountyId);

// Optional Phase 4 — winner reveals to the bounty owner only (off-chain), via DKMS
// precompile 0x081B with the owner's pubkey as recipient.
```

## Trust model

| Assumption | Why it holds |
|---|---|
| TEE executor pubkey from `TEEServiceRegistry` is genuine | Registered by attested enclaves with on-chain proofs (`teeType`, `certPubKeyHash`). Bounty contract calls `getServicesByCapability(1, true)` and pins one valid entry. |
| Executor decrypts honestly | TEE attestation: code+model are measured, the registered pubkey only signs/decrypts if the enclave runs the registered workload. Compromise requires breaking the hardware enclave. |
| LLM doesn't echo plaintext in output | Enforced two ways: (a) `responseFormatData` JSON schema rejects free-form fields, (b) post-decode the contract validates the output structure and reverts on unexpected fields. |
| No replay of one bounty's ciphertexts into another | `bountyId` is part of the encrypted payload (HMAC'd inside the cipher); the TEE rejects on bountyId mismatch before judging. |

## Why this is more than commit-reveal

Commit-reveal moves the *time of disclosure* from "during competition" to "after deadline". TEE-native moves the *fact of disclosure* itself off-chain — the answer is never written to any block. Combined with the precompile's stateless `convoHistory = ('','','')` mode, even the executor's own conversation history isn't persisted.

The price you pay: ciphertexts are bigger than commitments (~300–1000 bytes vs 32 bytes), and judging fails fast if the registered TEE rotates between commit and judge (need a `migrateCipher` flow for production — out of scope here).

## Operational notes from the Siggy implementation

This design reuses the same primitives I shipped end-to-end for the Siggy Discord bot's `/ask-siggy` command ([`Decka-tan/siggy-bot` lib/ritual-llm.ts](https://github.com/Decka-tan/siggy-bot/blob/main/lib/ritual-llm.ts)):

- TEEServiceRegistry executor selection (capability=1)
- 30-field precompile request encoding (skill `ritual-dapp-llm`)
- Receipt extraction via `spcCalls[0].output` (not `PrecompileCalled` events — gotcha encountered live)
- RitualWallet deposit/escrow management

Measured costs on Ritual testnet (chain 1979):
- Sovereign-agent shell-out path: ~0.32 RITUAL/call (full CLI agent + OpenAI)
- Direct precompile path: ~0.0002 RITUAL/call (GLM-4.7-FP8 in TEE, no external LLM)

The 1,500–2,000× cost reduction is what makes batch judging of many submissions economically realistic.
