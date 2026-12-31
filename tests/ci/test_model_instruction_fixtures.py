import ast
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/integration"))
import model_fixture


class ModelInstructionFixtureTest(unittest.TestCase):
    def test_all_models_get_only_the_session_frame_and_literal_caller_instructions(self):
        baseline = 'Caller rules {} "quoted"\n雪'
        frame = ("You are Rui.\nThis Session's ID is k7m2qx.\n\n"
                 "Always end with a non-empty final answer. Continue the current task after context compaction.\n\n"
                 "Session instructions:\n")
        for model in ("gpt-6-luna", "gpt-6.1-terra", "gpt-6.1-sol", "gpt-6-astra", "gpt-6.2-sol",
                      "gpt-6.2-astra", "gpt-6.3-astra", "openai/gpt-6-luna", "unknown-model"):
            with self.subTest(model=model):
                prompt = model_fixture.model_instructions(baseline, store="/ignored", session="k7m2qx", model=model)
                self.assertEqual(prompt, frame + baseline)
                self.assertEqual(model_fixture.instructions_session(prompt), "k7m2qx")
                self.assertEqual(model_fixture.model_instructions(store=None, session="k7m2qx", model=model), frame)

    def test_prompt_requires_a_model_and_a_valid_session_id(self):
        with self.assertRaises(TypeError):
            model_fixture.model_instructions(store=None, session="k7m2qx")
        for session in ("", "12345i", "1234567", "12345\n"):
            with self.subTest(session=session), self.assertRaises(AssertionError):
                model_fixture.model_instructions(store=None, session=session, model="example")

    def test_every_python_caller_supplies_its_model(self):
        for path in (ROOT / "tests/integration").glob("*.py"):
            tree = ast.parse(path.read_text())
            local = {node.name for node in tree.body if isinstance(node, ast.FunctionDef)}
            for node in ast.walk(tree):
                if not isinstance(node, ast.Call):
                    continue
                function = node.func
                direct = isinstance(function, ast.Name) and function.id == "model_instructions" and function.id not in local
                qualified = isinstance(function, ast.Attribute) and function.attr == "model_instructions"
                if direct or qualified:
                    with self.subTest(path=path.name, line=node.lineno):
                        self.assertIn("model", [keyword.arg for keyword in node.keywords])
