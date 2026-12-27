from dataclasses import dataclass
import html
import json
import re
import sys
from typing import Literal

from pr_data import format_utc, instant, parse_time, utc

CODEX = "chatgpt-codex-connector[bot]"
MAINTAINERS = ("OWNER", "MEMBER", "COLLABORATOR")
SUMMARY = re.compile(r"<!--\s*codex-review-state:v1(?=\s|-->|\Z)")
INTERIM = re.compile(r"\A<!--\s*interim-review-state:v1(?=\s|-->|\Z)")
REASONS = "### Reasons"
WITHOUT_PART = "### Without this part"


@dataclass(frozen=True)
class Verdict:
    head: str
    findings: bool
    base: str | None = None
    response: Literal["fixed", "answered"] | None = None

    @property
    def clean(self):
        return not self.findings and self.response != "answered"


@dataclass(frozen=True, kw_only=True)
class Outcome(Verdict):
    source: Literal["review", "summary", "interim"]
    when: str
    body: str = ""
    url: str | None = None


@dataclass(frozen=True)
class Receipt:
    head: str | None
    when: str
    source = "receipt"
    clean = True


def interim_marker(verdict: Verdict):
    state = {"commit_sha": verdict.head, "has_unresolved_findings": verdict.findings,
             "fixed": verdict.response == "fixed", "base": verdict.base}
    if verdict.response == "answered":
        state.update(answered=True, no_race=True)
    return f"<!-- interim-review-state:v1 {json.dumps(state)} -->"


def code_review_time(body):
    row = next((line for line in body.splitlines() if "**Code Review**" in line), "")
    match = re.search(r'datetime="([^"]+)"', row)
    if not match:
        raise ValueError("no Code Review completion time")
    return match[1]


def warning(message):
    print(f"warning: {message}", file=sys.stderr)


def _marker_state(body, source):
    pattern = SUMMARY if source == "summary" else INTERIM
    opening = pattern.search(body)
    if not opening:
        return None
    end = body.find("-->", opening.end())
    if end == -1:
        raise ValueError("unterminated marker")
    encoded = body[opening.end():end].strip()
    try:
        state = json.loads(html.unescape(encoded))
        if source == "summary":
            state = state["code_review"]
        if not isinstance(state, dict):
            raise TypeError("not an object")
    except (ValueError, KeyError, TypeError) as error:
        raise ValueError(f"unparsable state ({error})") from error
    fields = ("commit_sha", "has_unresolved_findings")
    if source == "summary":
        fields += ("status",)
    missing = [field for field in fields if field not in state]
    if missing:
        raise ValueError(f"missing {', '.join(missing)}")
    return state


def _interim_response(state, body):
    fixed, answered = state.get("fixed", False), state.get("answered", False)
    if type(fixed) is not bool or type(answered) is not bool:
        raise ValueError("fixed and answered must be booleans")
    if fixed and answered:
        raise ValueError("a review cannot be both fixed and answered")
    if (fixed or answered) and state["has_unresolved_findings"] is not False:
        raise ValueError("a fix or answer must have no unresolved findings")
    if answered:
        reasons = body.partition(REASONS)[2].rpartition("\n---\n")[0].strip()
        if state.get("no_race") is not True or not reasons:
            raise ValueError("an answer needs written reasons and the --no-race statement")
        return "answered"
    if "no_race" in state:
        raise ValueError("no_race requires an answer")
    return "fixed" if fixed else None


def _marker_outcome(row, number, source: Literal["summary", "interim"], warn) -> Outcome | None:
    body = row.get("body") or ""
    try:
        state = _marker_state(body, source)
        if state is None:
            return None
        if source == "summary":
            base = response = None
            timestamp = code_review_time(body)
        else:
            response = _interim_response(state, body)
            base = state.get("base")
            if base is not None and not isinstance(base, str):
                raise ValueError("base must be a string")
            timestamp = row.get("created_at")
            if not isinstance(timestamp, str) or not timestamp:
                raise ValueError("missing posting time")
        parsed = parse_time(timestamp)
        if parsed.tzinfo is None:
            raise ValueError("timestamp needs a UTC offset")
        when = format_utc(parsed)
        status = state.get("status", "completed")
        if status is not None and not isinstance(status, str):
            raise ValueError("status must be a string or null")
        if status != "completed":
            return None
        head, findings = state["commit_sha"], state["has_unresolved_findings"]
        if not isinstance(head, str) or not head:
            raise ValueError("commit_sha must be a nonempty string")
        if type(findings) is not bool:
            raise ValueError("has_unresolved_findings must be a boolean")
        return Outcome(head, findings, base, response, when=when, source=source, body=body, url=row.get("html_url"))
    except (ValueError, OverflowError) as error:
        warn(f"PR #{number}: ignoring malformed {source} marker in {row.get('html_url') or 'a comment'}: {error}")
        return None


def interim_review(row, number, warn=warning) -> Outcome | None:
    if row.get("author_association") in MAINTAINERS:
        return _marker_outcome(row, number, "interim", warn)
    return None


def review_outcomes(comments, reviews, number, warn=warning) -> list[Outcome | Receipt]:
    result = []
    for row in reviews:
        if row["user"]["login"] == CODEX and row.get("submitted_at") and row["state"] != "PENDING":
            result.append(Outcome(row["commit_id"], findings=True, when=utc(row["submitted_at"]), source="review"))
    for row in comments:
        if row["user"]["login"] == CODEX:
            body = row.get("body") or ""
            if "<!-- codex-review-receipt:v1 -->" in body:
                match = re.search(r"\*\*Reviewed commit:\*\*\s*`([0-9a-f]+)`", body)
                result.append(Receipt(match[1] if match else None, utc(row["created_at"])))
            if summary := _marker_outcome(row, number, "summary", warn):
                result.append(summary)
        if interim := interim_review(row, number, warn):
            result.append(interim)
    return sorted(result, key=lambda outcome: instant(outcome.when))
