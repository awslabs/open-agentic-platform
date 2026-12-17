"""Offline checks for bifrost_input.check_marker_input (no cluster needed)."""
from bifrost_input import check_marker_input

SENT = "What is the capital of France? (reference abc123)"


def rec(*contents):
    return {"input_history": [{"role": "user", "content": c} for c in contents]}


def test_matching_record_passes():
    assert check_marker_input(SENT, "abc123", [rec("other"), rec(SENT)]) == (True, "ok")


def test_unrelated_completion_fails():
    ok, why = check_marker_input(SENT, "abc123", [rec("Reply with the single word: ok")])
    assert not ok and "no Bifrost record" in why


def test_no_records_fails():
    assert not check_marker_input(SENT, "abc123", [])[0]


def test_altered_text_fails():
    ok, why = check_marker_input(SENT, "abc123", [rec(SENT.replace("France", "{COUNTRY}"))])
    assert not ok and "differs" in why


def test_two_records_with_the_marker_fail():
    ok, why = check_marker_input(SENT, "abc123", [rec(SENT), rec(SENT)])
    assert not ok and "expected exactly one" in why
