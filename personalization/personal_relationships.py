"""Typed relationships between personal contexts.

Models the owner's world as a small typed graph: each :class:`Relationship`
is either evidence-backed (``inferred=False``, carrying ``evidence_refs``)
or an inferred possibility (``inferred=True``, marked with an inferred
relation type and no evidence). Traversal is limited to two verified edges
so a relevant change can be connected to a dependent project without
speculative long-range personalization.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Tuple

# Evidence-backed relationship types.
RELATIONSHIP_TYPES = (
    "USES",
    "OWNS",
    "WORKS_ON",
    "DEPENDS_ON",
    "LOCATED_IN",
    "INTERESTED_IN",
    "CONSIDERING",
    "WAITING_FOR",
    "BLOCKED_BY",
    "ALTERNATIVE_TO",
    "RECOMMENDED_FOR",
    "ELIGIBLE_FOR_REVIEW",
    "AFFECTED_BY",
    "SUPERSEDED_BY",
    "RESOLVED_BY",
)

# Article-driven evidence relation: an update changes a capability/entity.
CHANGES = "CHANGES"

# Inferred relationship types (possibilities, never facts).
MAY_AFFECT = "MAY_AFFECT"
INFERRED_TYPES = (MAY_AFFECT,)

# Relations where the source depends on / is engaged with the target
# (A -> B means A relies on or cares about B).
DEPENDENCY_RELATIONS = frozenset((
    "DEPENDS_ON", "USES", "WORKS_ON", "WAITING_FOR", "BLOCKED_BY",
    "INTERESTED_IN", "CONSIDERING",
))

# Relations where the source changes or affects the target.
CHANGE_RELATIONS = frozenset(("CHANGES", "AFFECTED_BY", "SUPERSEDED_BY"))


@dataclass(frozen=True)
class Relationship:
    """A typed edge between two nodes (context subjects or entities).

    ``inferred`` is True only for possibilities derived by traversal;
    evidence-backed edges are ``inferred=False`` and carry ``evidence_refs``.
    """
    source: str
    relation: str
    target: str
    evidence_refs: Tuple = ()
    inferred: bool = False

    @property
    def verified(self):
        return not self.inferred


# Context kind -> the relationship the owner holds toward the subject.
_KIND_RELATION = {
    "project": "WORKS_ON",
    "interest": "INTERESTED_IN",
    "goal": "CONSIDERING",
    "problem": "BLOCKED_BY",
    "preference": "USES",
    "commitment": "WAITING_FOR",
    "decision": "USES",
}


def _owner_relation(context):
    # A rejected option is explicitly not "used" by the owner.
    if context.state == "rejected":
        return None
    return _KIND_RELATION.get(context.kind)


def derive_relationships(contexts, *, owner="owner"):
    """Derive evidence-backed relationships from personal-context records.

    Each context yields the owner's relationship to its subject; a project
    additionally yields ``DEPENDS_ON`` edges to its associated entities.
    """
    rels = []
    for ctx in contexts:
        relation = _owner_relation(ctx)
        if relation is not None:
            rels.append(Relationship(
                owner, relation, ctx.subject,
                evidence_refs=ctx.evidence_refs))
        if ctx.kind == "project":
            for entity in ctx.entities:
                rels.append(Relationship(
                    ctx.subject, "DEPENDS_ON", entity,
                    evidence_refs=ctx.evidence_refs))
    return tuple(rels)


def infer_may_affect(relationships, *, max_edges=2):
    """Infer ``MAY_AFFECT`` edges from two verified edges sharing a node.

    For a dependency edge ``A -> B`` (A depends on B) and a change edge
    ``C -> B`` (C changes B), infer ``C -[MAY_AFFECT]-> A``. Only two verified
    edges are traversed; longer chains are never followed, to avoid
    speculative personalization. Inferred edges carry no evidence and are
    marked ``inferred=True``.
    """
    if max_edges < 2:
        return ()
    dependents = {}
    changers = {}
    for rel in relationships:
        if rel.inferred:
            continue
        if rel.relation in DEPENDENCY_RELATIONS:
            dependents.setdefault(rel.target, []).append(rel.source)
        elif rel.relation in CHANGE_RELATIONS:
            changers.setdefault(rel.target, []).append(rel.source)
    inferred = []
    for shared in dependents.keys() & changers.keys():
        for dependent in dependents[shared]:
            for changer in changers[shared]:
                inferred.append(Relationship(
                    changer, MAY_AFFECT, dependent, inferred=True))
    return tuple(inferred)
