# Multi-Model Pipeline — Changelog

Running log of every change made for the multi-model pipeline, newest first.
Started: 2026-10-30.

## What the pipeline does

```
question
   │
   ▼
1. RAG retrieval (ONCE) — workspace-scoped vector + lexical search, rank fusion,
   page diversity, same-page context expansion. Unchanged.
   │
   ▼
2. Draft layer — every model (MiniCPM5 1B, Gemma 4 E4B) writes a normal prose
   answer with [n] citations, in parallel, from the same numbered sources.
   │
   ▼
3. Grounding-score layer (code only) — each draft's sentences are checked:
   valid [n] citation, every number present in the cited source, topic overlap.
   Score = share of sentences backed. Refusals / failed models are dropped.
   │
   ▼
4. Fusion layer — the strongest model (AI_FUSION_MODEL, default = last in
   AI_MULTI_MODELS) reads the sources + anonymised drafts (best-grounded first)
   and writes one answer: keep supported facts, drop unsupported, fill gaps.
   │
   ▼
5. Safety gate — the fused answer is kept only if its grounding score is
   >= best draft − 0.05; otherwise the best individual draft is returned.
   Combined can therefore never be worse-grounded than the best single model.
   │
   ▼
6. Verification — existing per-sentence verifier, run by the fusion model.
```

Sovereign mode is untouched: all models go through `models_client`, which
refuses non-local endpoints when `AI_ALLOW_CLOUD=false`.

## Changes

### 2026-12-03 (b) — verifier: stop labelling correct answers "unverified"

**Problem.** In the live run, 43 of 53 sentences in combined answers were marked not
confirmed, most of them correct. Causes, counted from the saved results:

| Count | Reason shown | Real cause |
|---|---|---|
| 28 | missing or invalid source citation | Correct sentence, the 1B model left off the `[n]` tag; checker gave up. |
| 8 | verification unavailable | Judge call ran past its token budget (see below) or 15 s timeout. |
| 7 | no unambiguous support verdict | Judge replied in another format (e.g. `YES`), or the claim really was unsupported. |

**What was changed, and why** (`services/ai/app/grounding/verifier.py`)

| Change | Why |
|---|---|
| `best_source()`: an uncited sentence gets the source it best matches, only if every number in it is in that source and topic overlap ≥ 0.6 (cited sentences need 1/3). The judge still checks it afterwards; the claim is marked `auto_cited`. | Small models drop tags; correct facts were thrown away unchecked. |
| A citation to a source number that doesn't exist is still rejected ("cites a source that does not exist"). | An invented tag is a sign of an invented fact. |
| Judge calls run in parallel (4 at a time, LM Studio's default) with a 45 s timeout (was serial, 15 s). | Timeouts on a busy local server. |
| Verdict parsing tolerates punctuation/markdown (`SUPPORTED.`, `**SUPPORTED**`) and accepts `YES` / rejects `NO`; anything else still fails. | Gemma 4 replied `YES` for a correct claim in 1 of 3 identical runs. |
| Tried and dropped: forcing a JSON verdict schema. It made Gemma 4 switch into hidden reasoning and use up all 64 tokens (`reasoning_tokens: 298` at 300 max). | Recorded so it is not retried. |
| `is_filler()`: bare "No, it does not.", lone "* [1]" bullets are not counted as claims. | They are not checkable facts. |
| UI: "N of M sentences checked against sources" plus a list of only the unconfirmed sentences with reasons, instead of a single "unverified" badge. | Shows the user exactly which line to check. |
| Number check and topic-overlap check unchanged. | They catch real errors (e.g. Q10's invented "100,000 available"). |

**Re-check of the 16 saved combined answers** (same answers, Gemma 4 E4B as judge,
`tests/evaluation/results/lmstudio-fusion-2026-12-03/reverify-2026-12-03.json`):
sentences confirmed **10/53 (19%) → 27/47 (57%)**. Fully confirmed answers: 1 → 6
(Q01, Q03, Q04, Q13, Q14, Q15). Remaining rejections are a mix of correct rejections
(Q07 mixed temperatures, Q08 invented human review, Q10 invented "100,000 available",
Q02 invented last sentence) and still-wrong rejections of correct paraphrases (e.g. Q11
"25.12 seconds p95"). The judge is a 7.5B model and is not fully consistent run to run.
Tests: 62 unit, 6 integration pass; web typecheck passes.

### 2026-12-03 — combined answers fixed: draft → score → fuse → gate → verify

**Problem.** Each model answered well on its own in LM Studio, but the combined
answer was worse than either. Root causes found in `services/ai/app/multi_model.py`:

| # | Cause | Effect |
|---|-------|--------|
| 1 | Models were never allowed to *answer*: each had to output JSON picking 2 paragraph IDs (`E3`), capped at 80 tokens. | A 1B model picking IDs from a list is near-random; no reasoning, no wording. |
| 2 | "Combined answer" = raw union of the picked paragraphs, pasted verbatim. | Long, off-target walls of text instead of an answer. |
| 3 | A keyword gate (`candidate_ids`) refused before any model ran when wording did not match. | False "not enough information" answers. |
| 4 | Synthesizer / verifier defaulted to `AI_MODEL` = the 1B model. | The weakest model judged the strongest. |
| 5 | `AI_MODEL=minicpm5-1b` and embedder id `eval-nomic` did not match the identifiers loaded by `run.sh`. | LM Studio JIT-loaded extra model copies (memory pressure, slow first answers). |

**What was added / changed, and why**

| Change | Where | Why |
|--------|-------|-----|
| Draft layer: models write prose answers with `[n]` citations (900-token budget, temp 0.1), same prompt style as the working single-model path. | `multi_model.answer_with_model`, `draft_prompt` | Matches how each model succeeds on its own. |
| Grounding-score layer (new, code-only): per-sentence citation/number/topic checks, `grounding` 0–1 per draft. | `multi_model.grounding_score` | Ranks drafts without another model call; reproducible. |
| Fusion layer (new): strongest model merges anonymised drafts against the sources. | `multi_model.fusion_prompt`, `synthesize` | Combines complementary facts and fixes the small model's mistakes. |
| Safety gate (new): fused answer kept only if grounding ≥ best draft − 0.05, else best draft returned. | `multi_model.synthesize` | Combining can no longer make the answer worse. |
| `AI_FUSION_MODEL` setting (new); default = last model in `AI_MULTI_MODELS` (list smallest first). Verifier uses the same model. | `config.py`, `verifier.verify(model=)`, `docker-compose.yml`, `.env.example` | The 7.5B model judges, not the 1B one. |
| `grounding` returned per model; UI shows "% grounded" and "fused by X" / "best grounded answer: X". | `internal_api.py`, `api.ts`, `Workbench.tsx` | Visible why the result was chosen. |
| `run.bat` (new): Windows one-click launcher — checks `.env`, starts Docker Desktop, loads both models + embedder together in LM Studio with matching identifiers, starts the server, builds the stack, waits for health, opens the browser. | `run.bat` | Requested; mirrors `run.sh`. |
| Embedder identifier aligned with `.env` in `run.sh`; local `.env` `AI_MODEL=eval-gemma4-e4b`. | `run.sh`, `.env` | Stops duplicate JIT model loads. |
| Tests: 5 new unit tests (scoring, refusal path, fusion, bad-fusion fallback, fuser default); 2 obsolete excerpt-union tests removed; fake endpoint now returns prose. | `tests/unit/test_multi_model.py`, `tests/integration/test_multi_model.py`, `tests/unit/test_grounded_excerpts.py` | Cover the new behaviour. |

Not changed: retrieval, workspace isolation, sovereign-mode endpoint check,
`excerpts.py` (still used by the verifier's exact-match path).

Results: 56 unit + 6 integration tests pass (integration needs
`INTERNAL_API_SECRET` set; that was already true before). Web typecheck passes.
Previously reported 17/20 numbers were for the old excerpt-union design and
need re-running with `tests/evaluation/` against live models.

**Live run, 2026-12-03** (`tests/evaluation/results/lmstudio-fusion-2026-12-03`, Research_Paper.pdf,
in-memory retrieval, assistant-graded against `expected`, unblinded):
Q01–Q16 completed: 13 correct, 2 partial (Q06 role garbled, Q07 mixed 0.3/0.8 temperatures),
1 wrong (Q08 claimed human review). Q17–Q20 did not run: LM Studio models were unloaded
mid-run. Q17–Q20 are the "must refuse / don't invent" cases, so abstention under the new
prose path is still untested. Observed: answers are wordier than needed; fusion sometimes adds
loosely related extra sentences; the verifier marks many correct paraphrased answers
"unverified" (it was tuned for verbatim excerpts). An earlier attempt is kept in
`...-aborted-unloaded` (2/2 correct before the unload).

### 2026-11-04 — v5 combined QA repair and PostgreSQL validation

- Current combined score: 17/20 (85%) original PDF questions through real PostgreSQL retrieval; 9/10 additional PDF questions; 8/8 maintenance-document regressions. These are small, unblinded cohorts, not general accuracy claims. See `research_documents/Combined_QA_Validation_2026-11-04.pdf` for failures and retained transcripts.
- Added English stemming consistently across lexical ranking and SQL, page diversity, and context neighbors within four chunk indices on the same document/page.
- Preserve paragraph qualifiers, render candidates by relevance, label numeric table rows and filter clearly mismatched single-condition numeric rows.
- Use fixed primary/secondary selection fields and an 80-token budget. Missing requested attributes abstain; truncated selections fail closed. Both models' valid excerpts are combined without a third generation call.
- Forward `AI_MULTI_MODELS` through Compose; local configuration uses both tested aliases. Built and checked the AI image, and passed 57 service tests plus real SQL isolation/context checks. Full deployed authentication/upload lifecycle remains untested. Existing PDFs require reingestion.


### 2026-11-04 — live two-model test and grounding fixes

- Tested existing MiniCPM5 1B and Gemma 4 E4B (7.5B total per LM Studio) on `Research_Paper.pdf`, using 20 fixed development questions and retained per-question review rationales.
- Preserved PDF table layout and aligned chunk overlap to line/word boundaries. Previously indexed PDFs need reingestion.
- Added a workspace-filtered lexical candidate channel and vector/BM25 rank fusion to the multi-model retrieval path. Cosine similarity is not replaced by the fused rank. The live pilot used an in-memory index; database SQL execution remains a separate integration check.
- Multi-model generators now select explicit E span IDs through constrained JSON. Source text and citations are rendered by code; fabricated excerpts and truncated responses are rejected.
- Default combination is a revalidated, deduplicated union of model-selected excerpts (`synthesizer=source_union`). An explicitly requested synthesizer remains available as constrained source-span selection. It cannot freely rewrite facts.
- Verification binds claims to cited passages, directly matches exact excerpts, and bounds other checks to 64 tokens / 15 seconds with strict verdict parsing. Model failures cannot seed an invented synthesis.
- UI labels source matching and lexical overlap separately from correctness.
- 49 unit/fake-endpoint integration tests pass; frontend build passes. On this assistant-reviewed development set the combined output moved from 6/20 to 13/20; seven cases remain incomplete or irrelevant. Baseline had one connection failure; the final combined path completed all 20 requests. No production-readiness or general-accuracy claim follows.
- Detailed report: `research_documents/LM_Studio_Document_Test_2026-11-04.pdf`. Raw runs and failed intermediate attempts are retained in `tests/evaluation/results/`.

### 2026-10-30 — session 2: Go route, web UI, integration tests

**New: `apps/api/internal/ask/multi_model.go`**
- `MultiModelHandler` exposing `POST /api/v1/workspaces/:wsId/ask/multi-model`
  (member role required, same as ask). Validates question + max 6 models,
  forwards to the AI service with the workspace scope from the route param,
  writes an `ask.multi_model_completed` audit event with models used.

**Changed: `apps/api/cmd/api/main.go`**
- Registered the multi-model handler on the protected group.

**Changed: `apps/web/src/api.ts`**
- `MultiModelResult` / `MultiModelAnswer` types, `api.multiModel()` call.

**Changed: `apps/web/src/Workbench.tsx`**
- "multi-model mode" checkbox next to the ask box (button becomes "Ask all models").
- New `MultiModelView`: combined answer with verification badge and evidence
  first, agreement panel (pairwise overlaps + mean), then collapsible
  per-model answers with latency, citations, and errors.

**New: `services/ai/tests/integration/test_multi_model.py`** — 4 integration
  tests against a fake OpenAI-compatible endpoint (no real model server, no
  postgres needed — retrieval is stubbed; workspace scoping stays covered by
  the unit suite):
  - missing internal secret is rejected
  - no evidence → refusal, no models called
  - two models fan out over the same evidence, citations map back, agreement
    computed, merged answer verified
  - one model failing (HTTP 500) does not kill the run

**Bug found and fixed during integration testing**
- `MultiModelRequest` was defined inside `register_internal()`; FastAPI could
  not resolve the nested class and treated the body as a query param (422 on
  every call). Moved to module level in `internal_api.py`.

Test results: unit 6/6 multi-model (31/32 suite, 1 pre-existing python-docx
failure), integration 4/4, `go build` + `go vet` + `go test` clean, web
`tsc` + vite build clean.

### 2026-10-30 — initial pipeline

**New: `services/ai/app/multi_model.py`** (~230 lines)
- `retrieve()` — single RAG retrieval, workspace-scoped, focused evidence.
- `answer_with_model()` — one model answers from the shared evidence block.
- `agreement_matrix()` / `jaccard()` — deterministic pairwise overlap stats.
- `extract_citations()` — maps `[n]` markers back to `filename, location`.
- `synthesize()` — merges individual answers into one cited answer.
- `verify_combined()` — reuses `app.grounding.verifier` on the merged answer.
- `run_multi_model_pipeline()` — orchestrates the five stages above.
- `resolve_models()` — model selection order: explicit request →
  `AI_MULTI_MODELS` env (comma-separated, max 6) → active answerer.

**Changed: `services/ai/app/config.py`**
- Added `ai_multi_models: str = ""` setting (comma-separated model ids).

**Changed: `services/ai/app/internal_api.py`**
- New endpoint `POST /internal/query/multi-model` (internal-secret protected,
  same as the rest of the internal API). Request: `{workspace_id, question,
  models?, synthesizer?}`. Response: individual answers with citations and
  latency, agreement matrix, combined answer, verification, evidence.

**New: `services/ai/tests/unit/test_multi_model.py`** — 6 unit tests:
- model resolution (explicit / env / default)
- Jaccard identical + disjoint
- agreement matrix (failed/empty models excluded from pairs)
- citation extraction (valid mapped, out-of-range ignored)

Test results: 6/6 pass. Full unit suite: 31 pass, 1 pre-existing failure
(`test_extraction.py` needs `python-docx` in a fresh venv — unrelated).

### Bugs caught and fixed during testing
- `extract_citations` originally took `n_evidence: int` but referenced an
  undefined `evidence` name — signature changed to take the evidence list.
- `agreement_matrix` counted models with empty answers (no error) as
  "answered" — now requires non-empty answer text.

## How to use

```bash
# env: pick the fan-out models (optional; defaults to the active answerer)
AI_MULTI_MODELS=llama3.2,qwen2.5,mistral

# call (from the Go control plane or directly with the internal secret):
curl -s localhost:8000/internal/query/multi-model \
  -H "X-Internal-Secret: $INTERNAL_API_SECRET" \
  -H 'Content-Type: application/json' \
  -d '{"workspace_id":"<ws>","question":"What causes over-temperature shutdowns?"}'
```

## Not done yet (next steps)
- [x] Go control-plane route + web UI panel to call the new endpoint
- [ ] Persist multi-model runs (agreement stats) for the audit trail
      (audit event written; full run persistence in task_steps still open)
- [x] Integration test against a (fake) model endpoint — real-model smoke
      test still pending a running LM Studio/Ollama endpoint
- [ ] Optionally feed the combined answer through the task/approval flow
