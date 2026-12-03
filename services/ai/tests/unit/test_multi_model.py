"""Unit tests for the multi-model pipeline (no live model endpoint needed)."""

from app.multi_model import (
    ModelAnswer,
    agreement_matrix,
    extract_citations,
    jaccard,
    resolve_models,
)
from app.config import settings


def test_resolve_models_explicit_wins():
    assert resolve_models(["m1", "m2"]) == ["m1", "m2"]


def test_resolve_models_env_fallback(monkeypatch):
    monkeypatch.setattr(settings, "ai_multi_models", "a, b ,,c")
    assert resolve_models(None) == ["a", "b", "c"]


def test_resolve_models_default_single(monkeypatch):
    monkeypatch.setattr(settings, "ai_multi_models", "")
    assert resolve_models(None) == [settings.ai_model]


def test_jaccard_identical_and_disjoint():
    assert jaccard("the pump overheats", "the pump overheats") == 1.0
    assert jaccard("bearing coolant", "photograph sunset") == 0.0


def test_agreement_matrix_pairs():
    answers = [
        ModelAnswer(model="a", answer="coolant pump bearing failure"),
        ModelAnswer(model="b", answer="coolant pump bearing failure"),
        ModelAnswer(model="c", answer=""),
    ]
    m = agreement_matrix(answers)
    assert m["n_answered"] == 2
    assert len(m["pairs"]) == 1
    assert m["pairs"][0]["overlap"] == 1.0
    assert m["mean_overlap"] == 1.0


def test_extract_citations_maps_to_evidence():
    evidence = [
        {"filename": "manual.md", "location": "page 3"},
        {"filename": "inventory.csv", "location": ""},
    ]
    cites = extract_citations("Bearing is [1] and stock [2]. Fake [7].", evidence)
    assert cites == ["manual.md, page 3", "inventory.csv"]


# --- 2026-12-03 draft -> score -> fuse pipeline ---------------------------------
import pytest

from app import models_client, multi_model
from app.grounding import excerpts

BLOCK = "[1] (manual.pdf, page 1)\nThe coolant limit is 45 degrees.\n\n[2] (manual.pdf, page 2)\nInspect bearings every 30 days."


def test_grounding_score_rewards_supported_and_punishes_invented():
    assert multi_model.grounding_score("The coolant limit is 45 degrees [1].", BLOCK) == 1.0
    assert multi_model.grounding_score("The coolant limit is 90 degrees [1].", BLOCK) == 0.0
    assert multi_model.grounding_score("Bearings every 30 days [7].", BLOCK) == 0.0


@pytest.mark.asyncio
async def test_failed_or_refusing_drafts_never_reach_fusion(monkeypatch):
    async def forbidden(*a, **k):
        raise AssertionError("no fusion call expected")
    monkeypatch.setattr(models_client, "generate", forbidden)
    answer, how = await multi_model.synthesize("big", BLOCK, "q", [
        ModelAnswer(model="a", answer="", error="offline"),
        ModelAnswer(model="b", answer="The sources do not contain this information."),
    ])
    assert answer == excerpts.REFUSAL and how == "refusal"


@pytest.mark.asyncio
async def test_fusion_combines_complementary_drafts(monkeypatch):
    async def fuse(*a, **k):
        return "The coolant limit is 45 degrees [1]. Inspect bearings every 30 days [2]."
    monkeypatch.setattr(models_client, "generate", fuse)
    drafts = [ModelAnswer(model="a", answer="The coolant limit is 45 degrees [1].", grounding=1.0),
              ModelAnswer(model="b", answer="Inspect bearings every 30 days [2].", grounding=1.0)]
    answer, how = await multi_model.synthesize("big", BLOCK, "limits and inspections?", drafts)
    assert how == "fusion:big" and "45" in answer and "30 days" in answer


@pytest.mark.asyncio
async def test_bad_fusion_falls_back_to_best_draft(monkeypatch):
    async def hallucinate(*a, **k):
        return "The coolant limit is 99 degrees [1]."
    monkeypatch.setattr(models_client, "generate", hallucinate)
    drafts = [ModelAnswer(model="small", answer="Limit is 12 [1].", grounding=0.0),
              ModelAnswer(model="big", answer="The coolant limit is 45 degrees [1].", grounding=1.0)]
    answer, how = await multi_model.synthesize("big", BLOCK, "limit?", drafts)
    assert how == "best_draft:big" and "45 degrees" in answer


def test_fusion_model_defaults_to_last_listed(monkeypatch):
    monkeypatch.setattr(settings, "ai_fusion_model", "")
    assert multi_model.fusion_model(["tiny", "big"]) == "big"
    assert multi_model.fusion_model(["tiny", "big"], "chosen") == "chosen"
