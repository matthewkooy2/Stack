"""The Jac and Rust backends serve the same prep catalog, so a question exists on both or neither."""
import ast
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
REQUIRED = ('id', 'track', 'topic', 'title', 'minutes', 'prompt', 'languages', 'hints')


def jac_problems():
    # PROBLEMS is a plain literal; read it without the Jac runtime.
    source = (ROOT / 'agents/prep.jac').read_text()
    start = source.index('PROBLEMS = [') + len('PROBLEMS = ')
    end = source.index('\n    ];\n', start) + len('\n    ]')
    return ast.literal_eval(source[start:end])


def library_ids():
    ids = set()
    def walk(value):
        if isinstance(value, dict):
            if isinstance(value.get('id'), str):
                ids.add(value['id'])
            for item in value.values():
                walk(item)
        elif isinstance(value, list):
            for item in value:
                walk(item)
    walk(json.loads((ROOT / 'agents/data/practice_questions.json').read_text()))
    return ids


class PrepCatalogTests(unittest.TestCase):
    def test_jac_and_rust_catalogs_match(self):
        rust = json.loads((ROOT / 'backend-rust/src/career/prep_catalog.json').read_text())
        # catalog() strips the private code tests; everything else is served as written.
        public = [{k: v for k, v in p.items() if k != 'tests'} for p in jac_problems()]
        self.assertEqual([p['id'] for p in public], [p['id'] for p in rust])
        for jac, served in zip(public, rust):
            self.assertEqual(jac, served, jac['id'])

    def test_ids_are_unique_and_do_not_shadow_the_practice_library(self):
        ids = [p['id'] for p in jac_problems()]
        self.assertEqual(len(ids), len(set(ids)))
        # prep.rs looks up both lists by id, so a shared id would hide the library question.
        self.assertFalse(set(ids) & library_ids())

    def test_behavioral_questions_are_complete(self):
        behavioral = [p for p in jac_problems() if p['track'] == 'Behavioral']
        self.assertGreaterEqual(len(behavioral), 13)
        for p in behavioral:
            self.assertEqual(set(REQUIRED) - set(p), set(), p['id'])
            self.assertEqual(p['languages'], [], p['id'])
            self.assertTrue(p['prompt'].strip() and p['hints'], p['id'])


if __name__ == '__main__':
    unittest.main()
