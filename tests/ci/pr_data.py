from datetime import datetime, timezone

REPO = "DivyanshGolyan/rui"


def parse_time(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def instant(value):
    return parse_time(value).astimezone(timezone.utc)


def format_utc(value: datetime):
    return value.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")


def utc(value):
    return format_utc(parse_time(value)) if value else None
