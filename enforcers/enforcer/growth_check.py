"""Project-specific growth check (omitted from the public copy).

In the private deployment this module judged, in real time, whether an agent's new code duplicated something the
project's reference library already provides. It was written against one private project's file layout and rules,
so the public copy ships only this interface stub. The functions mirror the names the enforcer imports and do
nothing: every check passes.
"""
from __future__ import annotations


class RepoSize:
    """Placeholder for the live repo-size tracker."""
    def __init__(self, *a, **k): pass
    def __getattr__(self, name): return lambda *a, **k: None


def _in_project(path: str) -> bool: return False
def check(*a, **k): return {"verdict": "pass"}
def confirm(*a, **k): return {"verdict": "pass"}
def ask_model(*a, **k): return None
def claim_from_flag(*a, **k): return None
def quote_unit(*a, **k): return ""
def with_dispute(*a, **k): return a[0] if a else None
def get(*a, **k): return None
