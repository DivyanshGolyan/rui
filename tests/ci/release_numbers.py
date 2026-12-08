import fnmatch
import os
import re
import subprocess

SCHEMA = "src/store/schema.zig"
STEPS_OWNER = "src/store/migrations.zig"
SCHEMA_SOURCES = (SCHEMA, STEPS_OWNER, "src/store/catalog.zig")
STEPS = re.compile(r"^pub const steps = \[_\]Step\{", re.MULTILINE)
BASELINE = re.compile(r"^pub const baseline: u32 = (\d+);$", re.MULTILINE)
# Before the steps moved to migrations.zig, schema.zig declared the number and numbered each step by hand.
EARLIER_VERSION = re.compile(r"^pub const schema_version: u32 = (\d+);$", re.MULTILINE)
EARLIER_MIGRATIONS = re.compile(r"^pub const migrations = \[_\]Migration\{", re.MULTILINE)
EARLIER_FROM = re.compile(r"\.from\s*=\s*(\d+),?")
MIGRATION_INPUTS = ("src/store/migration_*", "src/store/mysql_dialect_check.zig", "src/store/testing.zig",
                    "src/store/mysql_testing.zig")


def git(root, *args):
    result = subprocess.run(["git", "-C", str(root), *args], text=True, capture_output=True)
    if result.returncode:
        raise AssertionError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout


def released_tag(root):
    tags = [tag for tag in git(root, "tag", "--list", "v0.*", "--sort=-v:refname").split()
            if re.fullmatch(r"v0\.\d+\.\d+", tag)]
    return tags[0] if tags else None


def main_base(root):
    if subprocess.run(["git", "-C", str(root), "rev-parse", "--verify", "-q", "origin/main"],
                      capture_output=True).returncode:
        return None
    return git(root, "merge-base", "HEAD", "origin/main").strip()


def stack_bases(root):
    """The commits a PR's own changes start from: every merge base with the PR it stacks on (CI's
    GITHUB_BASE_REF, or locally the newest of its commits another remote branch holds), else main's merge base.
    A stack that merged main on both levels has several merge bases."""
    base_ref = os.environ.get("GITHUB_BASE_REF")
    if base_ref and base_ref != "main" and subprocess.run(
            ["git", "-C", str(root), "rev-parse", "--verify", "-q", f"origin/{base_ref}"], capture_output=True).returncode == 0:
        return git(root, "merge-base", "--all", "HEAD", f"origin/{base_ref}").split()
    main = main_base(root)
    if main is None:
        return []
    own = subprocess.run(["git", "-C", str(root), "rev-parse", "--abbrev-ref", "HEAD"], capture_output=True,
                         text=True).stdout.strip()
    for commit in git(root, "rev-list", "-50", f"{main}..HEAD").split():
        holders = git(root, "branch", "-r", "--contains", commit, "--format=%(refname:short)").split()
        if any(ref not in (f"origin/{own}", "origin/HEAD", "origin") for ref in holders):
            return [main, commit]
    return [main]


def has_file(root, revision, path):
    return subprocess.run(["git", "-C", str(root), "cat-file", "-e", f"{revision}:{path}"],
                          capture_output=True).returncode == 0


def format_source(root, revision=None):
    """The text that declares the Store format at `revision` (the working tree when None): migrations.zig, or
    schema.zig at a revision from before the steps moved there."""
    for path in (STEPS_OWNER, SCHEMA, "src/store.zig"):
        if revision is None and (root / path).exists():
            return (root / path).read_text()
        if revision is not None and has_file(root, revision, path):
            return git(root, "show", f"{revision}:{path}")
    raise AssertionError(f"{revision or 'the working tree'} has neither {STEPS_OWNER} nor {SCHEMA}")


def schema_version(source):
    """The Store format `source` (format_source's text) reaches: one step per format past the baseline."""
    if STEPS.search(source):
        return int(BASELINE.search(source)[1]) + len(migration_steps(source))
    match = EARLIER_VERSION.search(source)
    if match is None:
        raise AssertionError(f"the Store source declares neither migration steps nor a schema_version")
    return int(match[1])


def migration_steps(source):
    """Each step's text without layout or comments, keyed by the format it moves a Store from."""
    if match := STEPS.search(source):
        baseline = int(BASELINE.search(source)[1])
        return {baseline + position: text for position, text in enumerate(step_texts(source, match.end()))}
    if match := EARLIER_MIGRATIONS.search(source):
        return {int(EARLIER_FROM.search(text)[1]): EARLIER_FROM.sub("", text, count=1)
                for text in step_texts(source, match.end())}
    return {}


def step_texts(source, position):
    texts, depth, entry = [], 0, []
    while True:
        char = source[position]
        if char == '"':
            end = position + 1
            while source[end] != '"':
                end += 2 if source[end] == "\\" else 1
            entry.append(source[position:end + 1])
            position = end + 1
            continue
        if source.startswith("//", position):
            position = source.index("\n", position)
            continue
        if char == "{":
            depth += 1
        elif char == "}":
            if depth == 0:
                return texts
            depth -= 1
        if depth > 0 or char == "}":
            if not char.isspace():
                entry.append(char)
        if char == "}" and depth == 0:
            texts.append("".join(entry).removesuffix(","))
            entry = []
        position += 1


ZIG_TOKEN = re.compile(r"""
    (?P<multi>\\\\[^\n]*)
  | (?P<gap>[^\S\n]+|\n)
  | (?P<comment>//[^\n]*)
  | (?P<str>"(?:[^"\\\n]|\\.)*")
  | (?P<chr>'(?:[^'\\\n]|\\.)*')
  | (?P<word>[A-Za-z0-9_]+)
  | (?P<other>.)
""", re.VERBOSE | re.MULTILINE)


def zig_code(source):
    return [match[0] for match in ZIG_TOKEN.finditer(source) if match.lastgroup not in ("gap", "comment")]


def code_changed(before, after):
    if before == after:
        return False
    if before is None or after is None:
        return True
    return zig_code(before) != zig_code(after)


def touches_mysql_migration(paths, contents):
    if any(fnmatch.fnmatchcase(path, pattern) for path in paths for pattern in MIGRATION_INPUTS):
        return True
    sources = [path for path in SCHEMA_SOURCES if path in paths]
    if not sources:
        return False
    return any(path not in contents or code_changed(*contents[path]) for path in sources)


# MySQL migration SQL, not the SQLite text beside it. A search of CHECK_CLAUSE by a needle with a quote character
# never matches on MySQL 8.4, which stores each literal with a charset introducer (_utf8mb4'provider') and escapes its
# quotes, so the generated DDL is NULL and PREPARE refuses it with 1064. PR CI runs SQLite only, so this reached Promote.
ZIG_STRING = re.compile(r'"(?:[^"\\]|\\.)*"')
ZIG_ESCAPES = {"n": "\n", "t": "\t", '"': '"', "\\": "\\"}
SQL_TOKEN = re.compile(r"""
    (?P<str>'(?:[^'\\]|\\.|'')*')
  | (?P<ident>`(?:[^`]|``)*`|[A-Za-z_][A-Za-z0-9_$.]*)
  | (?P<op><>|!=|<=|>=|=|<|>)
  | (?P<punct>[(),])
  | (?P<other>\S)
""", re.VERBOSE | re.DOTALL)
SEARCH_HAYSTACK = {"LOCATE": 1, "INSTR": 0, "POSITION": 1}
CHECK_SEARCH_CALLS = set(SEARCH_HAYSTACK)
CHECK_SEARCH_OPERATORS = {"LIKE", "REGEXP", "RLIKE", "="}
# A backtick is a legitimate identifier quote: MySQL 8.4 writes column names in CHECK_CLAUSE with backticks.
QUOTES = set("'\"")


def zig_string_value(literal):
    return re.sub(r"\\(.)", lambda match: ZIG_ESCAPES.get(match[1], match[1]), literal[1:-1])


def sql_tokens(sql):
    tokens = []
    for match in SQL_TOKEN.finditer(sql):
        kind = match.lastgroup
        if kind == "str":
            tokens.append(("str", re.sub(r"''|\\(.)", lambda m: "'" if m[1] is None else m[1], match[0][1:-1])))
        elif kind in ("ident", "op", "punct"):
            tokens.append((kind, match[0]))
    return tokens


def is_check_clause(token):
    return token[0] == "ident" and token[1].rsplit(".", 1)[-1].strip("`").upper() == "CHECK_CLAUSE"


def is_word(token, words):
    return token[0] == "ident" and token[1].upper() in words


def is_operator(token):
    return token[0] in ("ident", "op") and token[1].upper() in CHECK_SEARCH_OPERATORS


def open_of(tokens, position):
    depth = 0
    for index in range(position - 1, -1, -1):
        if tokens[index] == ("punct", ")"):
            depth += 1
        elif tokens[index] == ("punct", "("):
            if depth == 0:
                return index
            depth -= 1
    return None


def close_of(tokens, open_):
    depth = 0
    for index in range(open_, len(tokens)):
        if tokens[index] == ("punct", "("):
            depth += 1
        elif tokens[index] == ("punct", ")"):
            depth -= 1
            if depth == 0:
                return index
    return None


def operator_needles(tokens, first, last):
    needles = []
    after = last + 1
    if after < len(tokens) and is_word(tokens[after], {"NOT"}):
        after += 1
    if after + 1 < len(tokens) and is_operator(tokens[after]) and tokens[after + 1][0] == "str":
        needles.append(tokens[after + 1][1])
    before = first - 1
    if before >= 0 and is_operator(tokens[before]):
        operand = before - 1
        if operand >= 0 and is_word(tokens[operand], {"NOT"}):
            operand -= 1
        if operand >= 0 and tokens[operand][0] == "str":
            needles.append(tokens[operand][1])
    return needles


def search_call_needles(tokens, open_):
    name = tokens[open_ - 1][1].upper()
    close = close_of(tokens, open_)
    parts, current, depth = [], [], 0
    for index in range(open_ + 1, close):
        token = tokens[index]
        if token == ("punct", "("):
            depth += 1
        elif token == ("punct", ")"):
            depth -= 1
        separator = token == ("punct", ",") or (name == "POSITION" and is_word(token, {"IN"}))
        if depth == 0 and separator:
            parts.append(current)
            current = []
        else:
            current.append(index)
    parts.append(current)
    haystack = SEARCH_HAYSTACK[name]
    holding = [number for number, part in enumerate(parts)
               if any(is_check_clause(tokens[index]) for index in part)]
    if len(parts) <= haystack or holding != [haystack]:
        return []
    return [tokens[part[0]][1] for number, part in enumerate(parts)
            if number != haystack and len(part) == 1 and tokens[part[0]][0] == "str"]


def search_needles(tokens, index):
    needles = []
    first = last = index
    while True:
        needles += operator_needles(tokens, first, last)
        open_ = open_of(tokens, first)
        before, after = tokens[first - 1] if first > 0 else None, tokens[last + 1] if last + 1 < len(tokens) else None
        whole_argument = before is not None and (before == ("punct", "(") or before == ("punct", ",")
                                                 or is_word(before, {"IN"})) \
            and after is not None and (after == ("punct", ")") or after == ("punct", ","))
        if open_ is None or not whole_argument or open_ == 0 or tokens[open_ - 1][0] != "ident":
            return needles
        if tokens[open_ - 1][1].upper() in CHECK_SEARCH_CALLS:
            return needles + search_call_needles(tokens, open_)
        first, last = open_ - 1, close_of(tokens, open_)


def quoted_check_needles(sql):
    tokens = sql_tokens(sql)
    return [needle for index, token in enumerate(tokens) if is_check_clause(token)
            for needle in search_needles(tokens, index) if QUOTES & set(needle)]


def check_clause_lint(steps):
    failures = {}
    for start, text in steps.items():
        if ".mysql=&.{" not in text:
            continue
        body = text[text.index(".mysql=&.{") + len(".mysql=&.{"):]
        for literal in ZIG_STRING.findall(body):
            needles = quoted_check_needles(zig_string_value(literal))
            if needles:
                failures.setdefault(start, []).extend(needles)
    return failures


def check_clause_message(start, needle):
    return (f"the MySQL step from {start} searches CHECK_CLAUSE for {needle!r}, which contains a ' or \" quote: MySQL 8.4 "
            "stores a CHECK literal with a charset introducer (_utf8mb4'...') and escapes its quotes, so this search never "
            "matches, the generated DDL is NULL and PREPARE fails with 1064. Fix: search a needle without ' or \" characters, "
            "a bare identifier token only the target CHECK contains, e.g. LOCATE('loaded_tools',cc.CHECK_CLAUSE)")
