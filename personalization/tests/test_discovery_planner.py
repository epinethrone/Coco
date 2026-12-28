"""Tests for personalization.discovery_planner."""
import unittest

from personalization import discovery_planner as dp
from personalization.personal_context import PersonalContext


def ctx(kind, state, subject, *, context_id="c", importance=0.5,
        discovery_policy="allowed"):
    return PersonalContext(
        context_id=context_id, kind=kind, subject=subject, entities=(),
        intent="", desired_outcome="", constraints=(), state=state,
        confidence=1.0, importance=importance, first_observed_at=None,
        last_confirmed_at=None, effective_at=None, expires_at=None,
        evidence_refs=(), sensitivity="personal",
        discovery_policy=discovery_policy)


class DiscoveryPlannerTests(unittest.TestCase):
    def test_active_problem_maps_to_solve_problem(self):
        intent = dp.intention_for(ctx("problem", "blocked", "robot vacuum"))
        self.assertEqual(intent.intention, "solve_problem")
        self.assertEqual(intent.context_ref, "c")
        self.assertIn("robot vacuum", intent.question)
        self.assertEqual(intent.source_types, ("development", "open_source"))
        self.assertEqual(intent.freshness_hours, 48)
        self.assertTrue(intent.queryable)

    def test_resolved_and_rejected_produce_no_intention(self):
        self.assertIsNone(dp.intention_for(ctx("resolution", "resolved", "old thing")))
        self.assertIsNone(dp.intention_for(ctx("preference", "rejected", "rejected thing")))

    def test_unknown_kind_state_produces_no_intention(self):
        self.assertIsNone(dp.intention_for(ctx("preference", "waiting", "x")))

    def test_each_intention_carries_cause_question_and_stop(self):
        intent = dp.intention_for(ctx("decision", "considering", "dental procedure"))
        self.assertEqual(intent.intention, "prepare_decision")
        self.assertTrue(intent.question.endswith("?"))
        self.assertTrue(intent.benefit)
        self.assertTrue(intent.stop)
        self.assertIn("decision", intent.stop)

    def test_local_only_context_is_not_queryable(self):
        intent = dp.intention_for(
            ctx("problem", "active", "private issue", discovery_policy="local_only"))
        self.assertIsNotNone(intent)
        self.assertFalse(intent.queryable)

    def test_plan_orders_by_importance_and_attaches_history(self):
        contexts = [
            ctx("problem", "blocked", "a", context_id="low", importance=0.2),
            ctx("goal", "active", "b", context_id="high", importance=0.9),
        ]
        history = {"high": 123456, "low": None}
        planned = dp.plan_intentions(contexts, history=history)
        self.assertEqual([i.context_ref for i in planned], ["high", "low"])
        self.assertEqual(planned[0].last_searched_ms, 123456)
        self.assertIsNone(planned[1].last_searched_ms)

    def test_plan_explains_cause_via_context_ref(self):
        contexts = [ctx("constraint", "active", "energy use", context_id="ctx:energy")]
        planned = dp.plan_intentions(contexts)
        self.assertEqual(len(planned), 1)
        self.assertEqual(planned[0].intention, "regulatory_change")
        self.assertEqual(planned[0].context_ref, "ctx:energy")

    def test_all_intentions_have_spec(self):
        for name in dp.INTENTIONS:
            self.assertIn(name, dp._INTENTION_SPEC)


if __name__ == "__main__":
    unittest.main()
