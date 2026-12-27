import pathlib
import re
from functools import cache
from types import SimpleNamespace

_ROOT = pathlib.Path(__file__).resolve().parents[2]
_SOURCE = _ROOT / "src" / "product_defaults.zig"
_DECLARATION = re.compile(r'^pub const (\w+)(?:: \w+)? = (?:"([^"\\]*)"|(\d+));$', re.MULTILINE)
_TRIGGER = re.compile(r'\.provider = "(\w+)", \.tokens = (\d+)')
_STEP = re.compile(r'\.model = "([^"\\]+)", \.tokens = (\d+)')
_IDENTIFIER = r'"((?:[^"\\]|\\.)+)"'
_ROW = re.compile(r'\.model = \.\{ \.provider = ' + _IDENTIFIER + r', \.id = ' + _IDENTIFIER
                  + r', \.context_window = (null|\d+), \.output_limit = (null|\d+), '
                  r'\.efforts = \.init\(\.\{([^}]*)\}\) \}, \.image = \.(supported|unsupported|unknown), \.chat = (true|false)')
EFFORTS = ("none", "low", "medium", "high", "xhigh", "max")


def _load():
    source = _SOURCE.read_text()
    values = {}
    for name, text, number in _DECLARATION.findall(source):
        values[name] = text if number == "" else int(number)
    triggers = source.split("pub const provider_compaction_triggers", 1)[1].split("};", 1)[0]
    values["provider_compaction_triggers"] = {provider: int(tokens) for provider, tokens in _TRIGGER.findall(triggers)}
    for name in ("price_steps", "codex_plan_windows"):
        steps = source.split(f"pub const {name}", 1)[1].split("};", 1)[0]
        values[name] = {model: int(tokens) for model, tokens in _STEP.findall(steps)}
    withheld = re.findall(r'^const default_tools = without\(tools, "(\w+)"\);$', source, re.MULTILINE)
    values["tools"] = ",".join(name for name in BUILT_IN_TOOLS if name not in withheld)
    declared = set(re.findall(r"^pub const (\w+)", source, re.MULTILINE))
    assert set(values) == declared, f"{_SOURCE}: teach this reader {sorted(declared - set(values))}"
    return SimpleNamespace(**values)


@cache
def catalog_for(provider):
    if provider is None:
        return {}
    source = (_ROOT / "src/model_catalog_snapshot.zig").read_text()
    rows = {}
    for match in _ROW.finditer(source):
        owner, model, window, output, efforts, image, chat = match.groups()
        if re.sub(r"\\(.)", r"\1", owner) != provider:
            continue
        model = re.sub(r"\\(.)", r"\1", model)
        assert model not in rows, f"duplicate catalog entry for {provider!r}, {model!r}"
        marked = set(re.findall(r"\.(\w+) = true", efforts))
        rows[model] = SimpleNamespace(provider=provider,
                                      context_window=None if window == "null" else int(window),
                                      output_limit=None if output == "null" else int(output),
                                      efforts=tuple(effort for effort in EFFORTS if effort in marked),
                                      image={"supported": True, "unsupported": False, "unknown": None}[image],
                                      chat=chat == "true")
    return rows


def _built_in_tools():
    catalog = (_ROOT / "src" / "built_in_tool.zig").read_text()
    declaration = re.search(r"pub const BuiltInTool = enum(?:\(\w+\))? \{([^}]+)\};", catalog)
    assert declaration, "built-in tool catalog missing"
    return tuple(field.split("=", 1)[0].strip() for field in declaration[1].split(",") if field.strip())


BUILT_IN_TOOLS = _built_in_tools()
DEFAULTS = _load()
DEFAULT_CATALOG_PROVIDER = "openai"
CATALOG = catalog_for(DEFAULT_CATALOG_PROVIDER)


def context_window(model, *, catalog_provider=DEFAULT_CATALOG_PROVIDER):
    row = catalog_for(catalog_provider).get(model)
    return row.context_window if row and row.context_window is not None else DEFAULTS.unlisted_context_window


def compaction_trigger(provider, model, *, catalog_provider=DEFAULT_CATALOG_PROVIDER):
    model_trigger = context_window(model, catalog_provider=catalog_provider) * DEFAULTS.compaction_trigger_percent // 100
    if provider in ("codex", "chatgpt") and model in DEFAULTS.codex_plan_windows:
        return min(model_trigger, DEFAULTS.codex_plan_windows[model] * DEFAULTS.compaction_trigger_percent // 100)
    provider_trigger = DEFAULTS.provider_compaction_triggers.get(provider, model_trigger)
    step = DEFAULTS.price_steps.get(model)
    step_trigger = step * DEFAULTS.compaction_trigger_percent // 100 if step else model_trigger
    return min(provider_trigger, model_trigger, step_trigger)


def codex_wait_configuration(workspace) -> dict:
    return {"workspace": str(workspace), "connection": "codex", "model": "gpt-6-sol", "tools": ["bash"],
            "permissionMode": "ask", "compactAt": compaction_trigger("codex", "gpt-6-sol"), "effort": "medium"}


def start_effort(model, saved=None, *, catalog_provider=DEFAULT_CATALOG_PROVIDER):
    row = catalog_for(catalog_provider).get(model)
    for effort in (saved, DEFAULTS.reasoning_effort):
        if effort is not None and (row is None or effort in row.efforts):
            return effort
    return row.efforts[0] if row.efforts else None


def models_where(test, *, catalog_provider=DEFAULT_CATALOG_PROVIDER):
    rows = catalog_for(catalog_provider)
    found = sorted((model for model, row in rows.items() if row.chat and test(model)),
                   key=lambda model: (not model.startswith("gpt-"), model))
    assert found, f"src/model_catalog_snapshot.zig lists no matching chat model for {catalog_provider!r}"
    return found


def chat_model(*, catalog_provider=DEFAULT_CATALOG_PROVIDER, image=None, listed=(), unlisted=(), effortless=False, min_window=0):
    rows = catalog_for(catalog_provider)

    def fits(model):
        row = rows[model]
        return ((image is None or row.image is image) and set(listed) <= set(row.efforts)
                and not set(unlisted) & set(row.efforts) and not (effortless and row.efforts)
                and context_window(model, catalog_provider=catalog_provider) >= min_window)
    return models_where(fits, catalog_provider=catalog_provider)[0]


def text_only_model(*, catalog_provider):
    return chat_model(catalog_provider=catalog_provider, image=False, effortless=True, min_window=DEFAULTS.unlisted_context_window)


def trigger_differs_model(provider, other, *, catalog_provider=DEFAULT_CATALOG_PROVIDER):
    rows = catalog_for(catalog_provider)

    def differs(model):
        return (DEFAULTS.reasoning_effort in rows[model].efforts
                and compaction_trigger(provider, model, catalog_provider=catalog_provider)
                != compaction_trigger(other, model, catalog_provider=catalog_provider))
    return models_where(differs, catalog_provider=catalog_provider)[0]
