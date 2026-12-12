import pathlib
import re
from types import SimpleNamespace

_ROOT = pathlib.Path(__file__).resolve().parents[2]
_SOURCE = _ROOT / "src" / "product_defaults.zig"
_DECLARATION = re.compile(r'^pub const (\w+)(?:: \w+)? = (?:"([^"\\]*)"|(\d+));$', re.MULTILINE)
_TRIGGER = re.compile(r'\.provider = "(\w+)", \.tokens = (\d+)')
_STEP = re.compile(r'\.model = "([^"\\]+)", \.tokens = (\d+)')
_ROW = re.compile(r'\.id = "((?:[^"\\]|\\.)*)", \.context_window = (null|\d+), (?:\.output_limit = \d+, )?'
                  r'\.efforts = \.init\(\.\{([^}]*)\}\), \.openai_listed = (true|false)')
EFFORTS = ("none", "low", "medium", "high", "xhigh", "max")


def _load():
    source = _SOURCE.read_text()
    values = {}
    for name, text, number in _DECLARATION.findall(source):
        values[name] = text if number == "" else int(number)
    triggers = source.split("pub const provider_compaction_triggers", 1)[1].split("};", 1)[0]
    values["provider_compaction_triggers"] = {provider: int(tokens) for provider, tokens in _TRIGGER.findall(triggers)}
    steps = source.split("pub const price_steps", 1)[1].split("};", 1)[0]
    values["price_steps"] = {model: int(tokens) for model, tokens in _STEP.findall(steps)}
    withheld = re.findall(r'^const default_tools = without\(tools, "(\w+)"\);$', source, re.MULTILINE)
    values["tools"] = ",".join(name for name in BUILT_IN_TOOLS if name not in withheld)
    declared = set(re.findall(r"^pub const (\w+)", source, re.MULTILINE))
    assert set(values) == declared, f"{_SOURCE}: teach this reader {sorted(declared - set(values))}"
    return SimpleNamespace(**values)


def _catalog():
    source = (_ROOT / "src/model_catalog_snapshot.zig").read_text()

    def ids(name):
        block = source.split(f"pub const {name} = ", 1)
        assert len(block) == 2, f"src/model_catalog_snapshot.zig: teach this reader where {name} went"
        return set(re.findall(r'"((?:[^"\\]|\\.)*)"', block[1].split("};", 1)[0]))

    supported, unsupported, non_chat = ids("image_supported_ids"), ids("image_unsupported_ids"), ids("non_chat_ids")
    rows = {}
    for model, window, efforts, listed in _ROW.findall(source):
        marked = set(re.findall(r"\.(\w+) = true", efforts))
        rows[model] = SimpleNamespace(context_window=None if window == "null" else int(window),
                                      efforts=tuple(effort for effort in EFFORTS if effort in marked),
                                      openai_listed=listed == "true",
                                      image=True if model in supported else False if model in unsupported else None,
                                      chat=model not in non_chat)
    assert rows, "src/model_catalog_snapshot.zig lists no models"
    return rows


def _built_in_tools():
    catalog = (_ROOT / "src" / "built_in_tool.zig").read_text()
    declaration = re.search(r"pub const BuiltInTool = enum(?:\(\w+\))? \{([^}]+)\};", catalog)
    assert declaration, "built-in tool catalog missing"
    return tuple(field.split("=", 1)[0].strip() for field in declaration[1].split(",") if field.strip())


BUILT_IN_TOOLS = _built_in_tools()
DEFAULTS = _load()
CATALOG = _catalog()


def context_window(model):
    row = CATALOG.get(model)
    return row.context_window if row and row.context_window else DEFAULTS.unlisted_context_window


def compaction_trigger(provider, model):
    model_trigger = context_window(model) * DEFAULTS.compaction_trigger_percent // 100
    provider_trigger = DEFAULTS.provider_compaction_triggers.get(provider, model_trigger)
    step = DEFAULTS.price_steps.get(model)
    step_trigger = step * DEFAULTS.compaction_trigger_percent // 100 if step else model_trigger
    return min(provider_trigger, model_trigger, step_trigger)


def start_effort(model, saved=None):
    row = CATALOG.get(model)
    for effort in (saved, DEFAULTS.reasoning_effort):
        if effort is not None and (row is None or effort in row.efforts):
            return effort
    return row.efforts[0] if row.efforts else None


def models_where(test):
    found = sorted((model for model in CATALOG if CATALOG[model].chat and test(model)),
                   key=lambda model: (not CATALOG[model].openai_listed, not model.startswith("gpt-"), model))
    assert found, "src/model_catalog_snapshot.zig lists no chat model with the facts this test needs"
    return found


def chat_model(*, image=None, listed=(), unlisted=(), effortless=False, min_window=0):
    def fits(model):
        row = CATALOG[model]
        return ((image is None or row.image is image) and set(listed) <= set(row.efforts)
                and not set(unlisted) & set(row.efforts) and not (effortless and row.efforts)
                and context_window(model) >= min_window)
    return models_where(fits)[0]


def text_only_model():
    return chat_model(image=False, effortless=True, min_window=DEFAULTS.unlisted_context_window)


def trigger_differs_model(provider, other):
    return models_where(lambda model: DEFAULTS.reasoning_effort in CATALOG[model].efforts
                        and compaction_trigger(provider, model) != compaction_trigger(other, model))[0]
