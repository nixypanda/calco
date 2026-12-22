"""External UI contract: literal localization keys must exist in the catalog.

This is a source-level audit, not a constructor test. It scans production
Swift sources for user-visible literal localization-key references and checks
that every key has a translated English entry in the single ``.xcstrings``
catalog. It deliberately ignores:

  * interpolated strings (``Text("\\(value)")``),
  * accessibility identifiers / SF Symbol names / IDs (they are not passed to
    a localized-text initializer), and
  * ordinary English prose used directly as a label ("Log Food", "Done").

Plural catalog entries (``variations.plural.one`` / ``.other``) count as
translated English values, not as missing strings.

Run with: python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py'
"""

from __future__ import annotations

import json
import os
import re
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
IOS_ROOT = os.path.dirname(SCRIPTS_DIR)
CATALOG = os.path.join(IOS_ROOT, "Resources", "Localizable.xcstrings")

EXCLUDED_DIRS = {".build", "build", "scripts", "Resources", "Tests", "UITests"}

# Dotted identifiers only: "foodDetail.log.section". Spaces, interpolation
# markers and prose are rejected, so English literals are not treated as keys.
KEY_RE = re.compile(r"^[A-Za-z][A-Za-z0-9]*(?:\.[A-Za-z0-9_]+)+$")

STRING_LOCALIZED_RE = re.compile(r'\bString\(\s*localized:\s*"([^"]*)"', re.DOTALL)
BARE_LOCALIZED_RE = re.compile(r'(?<!String\()\blocalized:\s*"([^"]*)"', re.DOTALL)
TEXT_LABEL_RE = re.compile(r'\b(?:Text|Button)\(\s*"([^"]*)"', re.DOTALL)
BLOCK_COMMENT_RE = re.compile(r"/\*.*?\*/", re.DOTALL)
LINE_COMMENT_RE = re.compile(r"//[^\n]*")


def production_swift_files() -> list[str]:
    """Production Swift sources only; no tests, harnesses or build outputs."""
    found: list[str] = []
    for root, dirs, files in os.walk(IOS_ROOT):
        dirs[:] = [d for d in dirs if d not in EXCLUDED_DIRS and not d.startswith(".")]
        for name in files:
            if name.endswith(".swift"):
                found.append(os.path.join(root, name))
    return sorted(found)


def referenced_keys() -> dict[str, list[str]]:
    """Map each literal localization key to the source locations using it."""
    refs: dict[str, list[str]] = {}
    for path in production_swift_files():
        with open(path, encoding="utf-8") as handle:
            source = handle.read()
        source = BLOCK_COMMENT_RE.sub("", source)
        source = LINE_COMMENT_RE.sub("", source)
        for pattern in (STRING_LOCALIZED_RE, BARE_LOCALIZED_RE, TEXT_LABEL_RE):
            for match in pattern.finditer(source):
                candidate = match.group(1)
                if "\\(" in candidate or not KEY_RE.fullmatch(candidate):
                    continue
                line = source.count("\n", 0, match.start()) + 1
                refs.setdefault(candidate, []).append(
                    f"{os.path.relpath(path, IOS_ROOT)}:{line}"
                )
    return refs


def english_values(entry: dict) -> list[str]:
    """Translated English values from a catalog entry, including plurals."""
    en = (entry.get("localizations") or {}).get("en") or {}
    values: list[str] = []

    def add(unit: dict | None) -> None:
        if (
            isinstance(unit, dict)
            and unit.get("state") == "translated"
            and isinstance(unit.get("value"), str)
            and unit["value"].strip()
        ):
            values.append(unit["value"])

    add(en.get("stringUnit"))
    for plural in (en.get("variations") or {}).values():
        if isinstance(plural, dict):
            for case in plural.values():
                if isinstance(case, dict):
                    add(case.get("stringUnit"))
    return values


class LocalizationCatalogContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        with open(CATALOG, encoding="utf-8") as handle:
            cls.catalog = json.load(handle)
        cls.strings = cls.catalog["strings"]
        cls.refs = referenced_keys()

    def test_every_referenced_literal_key_is_translated_in_english(self):
        missing = sorted(k for k in self.refs if k not in self.strings)
        untranslated = sorted(
            k
            for k, entry in self.strings.items()
            if k in self.refs and not english_values(entry)
        )
        self.assertEqual(missing, [], "keys referenced but absent from catalog")
        self.assertEqual(untranslated, [], "keys without a translated English value")

    def test_single_english_catalog(self):
        languages = {
            lang
            for entry in self.strings.values()
            for lang in (entry.get("localizations") or {})
        }
        self.assertEqual(languages, {"en"})
        self.assertEqual(self.catalog.get("sourceLanguage"), "en")

    def test_plural_english_entries_are_accepted(self):
        # Guard the plural shape so a future plural fix is not misread as a
        # missing translation by the contract above.
        plural_keys = [
            key
            for key, entry in self.strings.items()
            if (entry.get("localizations") or {}).get("en", {}).get("variations")
        ]
        self.assertTrue(plural_keys)
        for key in plural_keys:
            with self.subTest(key=key):
                self.assertTrue(english_values(self.strings[key]))

    def test_custom_food_creation_menu_keys_are_in_sync(self):
        # library.add.custom stays a Swift accessibility identifier only.
        for removed in (
            "search.adHoc.title",
            "search.adHoc.description",
            "library.add.custom",
        ):
            with self.subTest(removed=removed):
                self.assertNotIn(removed, self.strings)
                self.assertNotIn(removed, self.refs)
        for key in (
            "library.createWithAI",
            "barcode.notFound.adHoc.title",
            "barcode.notFound.adHoc.description",
            "barcode.notFound.enterManually",
            "foodCreation.manually",
            "foodCreation.usingAI",
            "foodCreation.customFoodLogTitle",
            "foodCreation.customFoodTitle",
            "search.add",
        ):
            with self.subTest(key=key):
                self.assertIn(key, self.strings)
                self.assertTrue(english_values(self.strings[key]))
                self.assertIn(key, self.refs)
        self.assertTrue(
            any(
                ref.startswith("Page/Food/FoodSearch.swift:")
                for ref in self.refs["library.createWithAI"]
            ),
            "library.createWithAI must remain referenced by the Search barcode fallback.",
        )


if __name__ == "__main__":
    unittest.main()
