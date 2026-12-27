from datetime import datetime, timezone

REPO = "DivyanshGolyan/rui"


def instant(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone(timezone.utc)


def utc(value):
    return instant(value).isoformat().replace("+00:00", "Z") if value else None
