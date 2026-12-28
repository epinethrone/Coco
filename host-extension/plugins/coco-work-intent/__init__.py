"""Coco Work Intent plugin for Hermes Agent.

Provides the ``declare_work_intent`` tool and emits session-scoped, replayable
``plugin.coco-work-intent.work.intent`` frames so clients receive stable
agent-authored task titles, prospective plans, and phase updates without any
auxiliary LLM inference.
"""

from .tools import register

__all__ = ["register"]
