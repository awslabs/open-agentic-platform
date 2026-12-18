"""Compare the text a test sent with the input Bifrost recorded for it (pure, no cluster)."""


def record_text(record):
    """Message contents of one Bifrost log record's input_history, as a list of strings."""
    out = []
    for message in (record.get("input_history") or []):
        content = message.get("content") if isinstance(message, dict) else None
        if isinstance(content, list):
            content = "".join(p.get("text", "") for p in content if isinstance(p, dict))
        if isinstance(content, str):
            out.append(content)
    return out


def check_marker_input(sent, marker, records):
    """Return (ok, reason): exactly one record carries the marker and holds `sent` byte for byte."""
    carrying = [r for r in records if any(marker in t for t in record_text(r))]
    if not carrying:
        return False, f"no Bifrost record carries marker {marker}"
    if len(carrying) > 1:
        return False, f"{len(carrying)} Bifrost records carry marker {marker}, expected exactly one"
    if sent not in record_text(carrying[0]):
        return False, f"Bifrost input for marker {marker} differs from the sent text: {record_text(carrying[0])!r}"
    return True, "ok"
