"""Thin aggregator re-exporting all MetaFS Skill Evaluation Bench scenarios."""

from __future__ import annotations

from common import PORT_RANGE, ScenarioContext, ScenarioSpec
from scenarios_l1 import L1_SCENARIOS
from scenarios_l2 import L2_SCENARIOS
from scenarios_open import OPEN_SCENARIOS

SCENARIOS: list[ScenarioSpec] = [*L1_SCENARIOS, *L2_SCENARIOS, *OPEN_SCENARIOS]
SCENARIO_MAP: dict[str, ScenarioSpec] = {s.id: s for s in SCENARIOS}

__all__ = ["PORT_RANGE", "ScenarioContext", "ScenarioSpec", "SCENARIOS", "SCENARIO_MAP"]
