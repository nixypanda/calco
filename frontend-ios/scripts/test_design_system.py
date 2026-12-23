"""Source-level regression guards for the native design system."""

from __future__ import annotations

import os
import re
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
IOS_ROOT = os.path.dirname(SCRIPTS_DIR)
HOST_DIRS = ("App", "Component", "Page", "View")
UI_DIR = os.path.join(IOS_ROOT, "Ui")
DESIGN_DIRS = (*HOST_DIRS, "Ui", "Shared", "Widget")

STRING_RE = re.compile(r'"(?:\\.|[^"\\\n])*"')
BLOCK_COMMENT_RE = re.compile(r"/\*.*?\*/", re.DOTALL)
LINE_COMMENT_RE = re.compile(r"//[^\n]*")
OBJECT_RE = re.compile(r"(?ms)^\t\t([0-9A-F]{24})(?: /\*.*?\*/)? = \{\n(.*?)^\t\t\};")

# Every status colour goes through Notice/ContentState and the status tokens.
STATUS_COLOUR_ALLOWLIST: dict[str, int] = {}

UI_TYPES_BY_FILE = {
    "UiAction": ["UiAction"],
    "ContentState": ["ContentState"],
    "Notice": ["Notice"],
    "PinnedActionBar": ["PinnedActionBar", "PinnedActionLabel"],
    "NutritionSummaryRow": ["NutritionSummaryRow"],
    "MacroSummary": ["MacroSummary"],
    "MacroBar": ["MacroBarStyle"],
    "AdaptiveWidth": ["adaptiveContentWidth", "centeredContentWidth"],
    "Sidebar": ["SidebarSplit", "sidebarListStyle", "sidebarSelection"],
    "TwoPane": ["TwoPane"],
    "Numerals": ["numeral", "HeroNumeral", "SecondaryNumeral"],
    "Ringo": ["RingoView"],
}

SINGLE_HOST_EXCEPTIONS = {"SecondaryNumeral"}

# Ringo draws in its own canvas units, not in layout points.
GEOMETRY_EXEMPT = {"Ui/Ringo.swift"}
FIXED_FONT_EXEMPT = {"Ui/Ringo.swift", "Ui/Numerals.swift"}

GEOMETRY_ARGUMENT_RE = re.compile(
    r"\b(?:\w*[sS]pacing|\w*[pP]adding|\w*[cC]ornerRadius|cornerSize"
    r"|(?:top|bottom)(?:Leading|Trailing)Radius|gap|minLength)\s*(?::|=(?!=))"
)
DECLARATION_RE = re.compile(r"\b(?:let|var)\s+$")
RADIUS_RE = re.compile(
    r"\b(?P<declaration>(?:let|var)\s+)?(?P<name>\w*[rR]adius)\b"
    r"(?:(?:\s*:\s*\w+)?\s*=(?!=)|\s*:\s*\w+\s*(?=\{))"
)
NAMED_RADII = {"barRadius", "lineRadius", "ringRadius", "faceRadius"}
PROPORTION_RE = re.compile(
    r"(?<![\w.])(?!Spacing\b|CornerRadius\b|[\d.])[\w.]*[\w)]\s*(?:/\s*[\d.]+|\*\s*0?\.\d+)"
    r"(?![\w.])|\)\s*(?:/\s*[\d.]+|\*\s*0?\.\d+)(?![\w.])"
    r"|(?<![\w.])0?\.\d+\s*\*\s*(?!Spacing\b|CornerRadius\b)[A-Za-z_(]"
)
GEOMETRY_CALL_RE = re.compile(
    r"(?:\.(?:padding|safeAreaPadding|contentMargins|listRowSpacing|listRowInsets"
    r"|listSectionSpacing|lineSpacing|offset|cornerRadius)|\bEdgeInsets)\s*\("
)
BARE_STACK_RE = re.compile(
    r"\b(?:Lazy)?[HV]Stack\s*(?:\((?![^()]*\bspacing\s*:)[^()]*\)\s*)?\{"
)
# Zero is allowed: it means "no gap", not a step on the scale.
NONZERO_NUMBER_RE = re.compile(r"(?<![\w.])(?=[\d.]*[1-9])\d[\d.]*")
ANIMATION_CALL_RE = re.compile(
    r"(?:\.(?:linear|ease(?:In|Out|InOut)|(?:interactive|interpolating)?[sS]pring"
    r"|snappy|smooth|bouncy|timingCurve)|\bUIView\.(?:animate|transition)"
    r"|\bUIViewPropertyAnimator)\s*\("
)
DURATION_ARGUMENT_RE = re.compile(r"\b(?:duration|withDuration|response)\s*:")
FONT_SIZE_RE = re.compile(r"\.system\(\s*size\s*:|\bsystemFont\(\s*ofSize\s*:")
CUSTOM_FONT_RE = re.compile(r"\.custom\(")
TERNARY_RE = re.compile(r"\s+\?\s")
CONDITION_RE = re.compile(r"\b(?:if|guard|while|switch)\b[^{}]*\{|\bcase\b[^:{}]*:")
SPEC_TOKENS = {
    "Spacing": {"xxs": 2, "xs": 4, "s": 8, "m": 12, "l": 16, "xl": 20, "xxl": 24},
    "CornerRadius": {
        "small": 8,
        "control": 12,
        "card": 16,
        "plateSmall": 20,
        "plateLarge": 28,
        "pill": 999,
    },
    "Motion": {
        "color": 0.16,
        "standard": 0.18,
        "surface": 0.22,
        "progress": 0.25,
        "shimmer": 1.2,
    },
}
FIXED_FONT_RE = re.compile(r"\.system\(\s*size\s*:|\.custom\(")


def argument_end(source: str, start: int, stop_at_comma: bool) -> int:
    depth = 0
    for index in range(start, len(source)):
        character = source[index]
        if character in "([{":
            depth += 1
        elif character in ")]}":
            if depth == 0:
                return index
            depth -= 1
        elif character == "," and depth == 0 and stop_at_comma:
            return index
    return len(source)


def declaration_end(source: str, start: int, limit: int) -> int:
    line_end = source.find("\n", start)
    if line_end == -1:
        return limit
    body = source.find("{", start, line_end)
    if body == -1:
        return min(limit, line_end)
    return argument_end(source, body + 1, stop_at_comma=False)


def without_conditions(source: str) -> str:
    """Blank what only chooses between values, so its numbers do not count."""
    spans = [match.span() for match in CONDITION_RE.finditer(source)]
    for question in TERNARY_RE.finditer(source):
        depth = 0
        start = question.start()
        while start > 0:
            character = source[start - 1]
            if character in ")]}":
                depth += 1
            elif character in "([{":
                if depth == 0:
                    break
                depth -= 1
            elif character in ",:\n" and depth == 0:
                break
            start -= 1
        spans.append((start, question.start()))
    for start, end in spans:
        source = source[:start] + " " * (end - start) + source[end:]
    return source


def has_raw_number(source: str, start: int, end: int) -> bool:
    return bool(NONZERO_NUMBER_RE.search(without_conditions(source[start:end])))


def has_raw_length(source: str, start: int, end: int) -> bool:
    """A share of a calculated size, such as `height / 2`, is not a raw length."""
    shares = PROPORTION_RE.sub(
        lambda match: re.sub(r"(?<![\w.])[\d.]+", " ", match.group()),
        source[start:end],
    )
    return has_raw_number(shares, 0, len(shares))


def raw_radii(source: str) -> list[re.Match[str]]:
    failures = []
    for match in RADIUS_RE.finditer(source):
        if match["name"] in NAMED_RADII:
            continue
        end = argument_end(source, match.end(), stop_at_comma=True)
        if match["declaration"]:
            end = declaration_end(source, match.end(), end)
        if has_raw_length(source, match.end(), end):
            failures.append(match)
    return failures


def raw_geometry(source: str) -> list[re.Match[str]]:
    failures = list(BARE_STACK_RE.finditer(source)) + raw_radii(source)
    for pattern, stop_at_comma in (
        (GEOMETRY_ARGUMENT_RE, True),
        (GEOMETRY_CALL_RE, False),
    ):
        for match in pattern.finditer(source):
            end = argument_end(source, match.end(), stop_at_comma)
            if match.group().endswith("=") or DECLARATION_RE.search(
                source, 0, match.start()
            ):
                end = declaration_end(source, match.end(), end)
            if has_raw_length(source, match.end(), end):
                failures.append(match)
    return failures


def raw_durations(source: str) -> list[re.Match[str]]:
    failures = []
    for call in ANIMATION_CALL_RE.finditer(source):
        call_end = argument_end(source, call.end(), stop_at_comma=False)
        for match in DURATION_ARGUMENT_RE.finditer(source, call.end(), call_end):
            end = argument_end(source, match.end(), stop_at_comma=True)
            if has_raw_number(source, match.end(), end):
                failures.append(match)
    return failures


def raw_fonts(source: str) -> list[re.Match[str]]:
    return list(CUSTOM_FONT_RE.finditer(source)) + [
        match
        for match in FONT_SIZE_RE.finditer(source)
        if has_raw_number(
            source, match.end(), argument_end(source, match.end(), stop_at_comma=True)
        )
    ]


def declared_tokens(source: str) -> dict[str, dict[str, str]]:
    return {
        name: {
            token: value.strip()
            for token, value in re.findall(
                r"static let (\w+)[^=]*=(.*?)(?=\bstatic\b|\Z)", body, re.DOTALL
            )
        }
        for name, body in re.findall(r"enum (\w+)[^{]*\{([^}]*)\}", source)
    }


def swift_files(directory: str) -> list[str]:
    found: list[str] = []
    if not os.path.isdir(directory):
        return found
    for root, _, files in os.walk(directory):
        found.extend(
            os.path.join(root, name) for name in files if name.endswith(".swift")
        )
    return sorted(found)


def hosts() -> list[str]:
    return sorted(
        path
        for name in HOST_DIRS
        for path in swift_files(os.path.join(IOS_ROOT, name))
    )


def design_sources() -> list[tuple[str, str]]:
    return [
        (path, source_code(path))
        for name in DESIGN_DIRS
        for path in swift_files(os.path.join(IOS_ROOT, name))
        if os.path.relpath(path, IOS_ROOT) not in GEOMETRY_EXEMPT
    ]


def source_code(path: str) -> str:
    with open(path, encoding="utf-8") as handle:
        source = handle.read()
    # Mask string contents before comment removal, so URL slashes aren't comments.
    source = STRING_RE.sub(lambda match: " " * len(match.group()), source)
    source = BLOCK_COMMENT_RE.sub(
        lambda match: "\n" * match.group().count("\n"), source
    )
    return LINE_COMMENT_RE.sub("", source)


def location(path: str, source: str, match: re.Match[str], token: str) -> str:
    line = source.count("\n", 0, match.start()) + 1
    return f"{os.path.relpath(path, IOS_ROOT)}:{line}: {token}"


SAVE_IDS = (
    "library.editor.save",
    "settings.goals.save",
    "settings.slots.save",
    "diary.editor.save",
)
BARCODE_CONTROL_IDS = (
    "search.barcode.scanButton",
    "search.barcode.cancelButton",
    "search.barcode.lookupButton",
)
SWIFT_TOKEN_RE = re.compile(
    r'//[^\n]*|/\*|\s+|#*"""[\s\S]*?"""#*|#*"(?:\\.|[^"\\])*"#*'
    r"|[A-Za-z_][A-Za-z_0-9]*|.",
    re.DOTALL,
)


class SwiftSource:
    """Small lexical scope scanner, not a Swift type checker.

    Keep strings as single tokens (including quoted braces), discard comments,
    and follow local property/function references without swallowing modifiers
    after a Form's closing brace.
    """

    def __init__(self, source: str, path: str = "<snippet>"):
        self.source, self.path = source, path
        self.tokens: list[str] = []
        self.offsets: list[int] = []
        cursor = 0
        while cursor < len(source):
            match = SWIFT_TOKEN_RE.match(source, cursor)
            token = match.group()
            cursor = match.end()
            if token == "/*":
                depth = 1
                while depth and cursor < len(source):
                    if source.startswith("/*", cursor):
                        depth += 1
                        cursor += 2
                    elif source.startswith("*/", cursor):
                        depth -= 1
                        cursor += 2
                    else:
                        cursor += 1
                continue
            if token.isspace() or token.startswith("//"):
                continue
            self.tokens.append(token)
            self.offsets.append(match.start())
        self.pairs: dict[int, int] = {}
        stack = []
        for index, token in enumerate(self.tokens):
            if token in ("{", "("):
                stack.append(index)
            elif token in ("}", ")") and stack:
                opening = stack.pop()
                if (self.tokens[opening], token) in (("{", "}"), ("(", ")")):
                    self.pairs[opening] = index
        self.helpers: dict[str, list[tuple[int, int]]] = {}
        for index, token in enumerate(self.tokens[:-1]):
            if token not in ("var", "func"):
                continue
            name = self.tokens[index + 1]
            opening = index + 2
            while opening < len(self.tokens) and self.tokens[opening] not in ("{", "=", "}"):
                if self.tokens[opening] == "(" and opening in self.pairs:
                    opening = self.pairs[opening]
                opening += 1
            if opening in self.pairs and self.tokens[opening] == "{":
                self.helpers.setdefault(name, []).append((opening + 1, self.pairs[opening]))

    def diagnostic(self, index: int, action: str) -> str:
        line = self.source.count("\n", 0, self.offsets[index]) + 1
        return f"{self.path}:{line}: {action}"

    def closures(self, name: str) -> list[tuple[int, int, int]]:
        found = []
        for index, token in enumerate(self.tokens):
            if token != name:
                continue
            opening = index + 1
            if opening in self.pairs and self.tokens[opening] == "(":
                opening = self.pairs[opening] + 1
            if opening in self.pairs and self.tokens[opening] == "{":
                found.append((index, opening + 1, self.pairs[opening]))
        return found

    def reachable(self, start: int, end: int) -> set[int]:
        indices = set(range(start, end))
        pending = [(start, end)]
        visited = {(start, end)}
        while pending:
            lower, upper = pending.pop()
            for index in range(lower, upper):
                # Member accesses aren't references to local view helpers.
                if index > lower and self.tokens[index - 1] == ".":
                    continue
                for scope in self.helpers.get(self.tokens[index], []):
                    if scope not in visited:
                        visited.add(scope)
                        indices.update(range(*scope))
                        pending.append(scope)
        return indices

    def identifiers(self, identifier: str) -> list[int]:
        return [
            index
            for index, token in enumerate(self.tokens)
            if token == f'"{identifier}"'
            and self.tokens[max(0, index - 2):index] == ["accessibilityIdentifier", "("]
        ]

    def button_ranges(self) -> list[tuple[int, int]]:
        ranges: list[tuple[int, int]] = []
        for start, token in enumerate(self.tokens):
            if token != "Button":
                continue
            end = start + 1
            if self.tokens[end:end + 1] == ["("] and end in self.pairs:
                end = self.pairs[end] + 1
            if self.tokens[end:end + 1] == ["{"] and end in self.pairs:
                end = self.pairs[end] + 1
            if self.tokens[end:end + 3] == ["label", ":", "{"] and end + 2 in self.pairs:
                end = self.pairs[end + 2] + 1
            while self.tokens[end:end + 1] == ["."] and self.tokens[end + 2:end + 3] == ["("]:
                if end + 2 not in self.pairs:
                    break
                end = self.pairs[end + 2] + 1
            ranges.append((start, end))
        return ranges

    def button_tokens(self) -> set[int]:
        return {
            index
            for start, end in self.button_ranges()
            for index in range(start, end)
        }


def save_placement_failures(sources: list[SwiftSource], identifiers=SAVE_IDS) -> list[str]:
    failures = []
    for identifier in identifiers:
        occurrences = [(source, index) for source in sources for index in source.identifiers(identifier)]
        if len(occurrences) != 1:
            sites = ", ".join(source.diagnostic(index, identifier) for source, index in occurrences)
            failures.append(f"{sites or '<app>:1: ' + identifier}: expected one Save, found {len(occurrences)}")
        for source, index in occurrences:
            valid_toolbar = False
            for call, start, end in source.closures("ToolbarItem"):
                header = source.tokens[call:start - 1]
                if any(header[i:i + 4] == ["placement", ":", ".", "confirmationAction"]
                       for i in range(len(header))):
                    reachable = source.reachable(start, end)
                    if index in reachable and index in source.button_tokens():
                        valid_toolbar = True
            if not valid_toolbar:
                failures.append(source.diagnostic(index, f"{identifier} is not a confirmation toolbar Button"))
        for source in sources:
            identifier_indices = source.identifiers(identifier)
            for _, start, end in source.closures("Form"):
                reachable = source.reachable(start, end)
                for index in reachable:
                    token = source.tokens[index]
                    is_action = token in ("submit", "saveGoals", "savePreferences", "save")
                    if index in identifier_indices or (
                        identifier_indices and is_action
                        and source.tokens[max(0, index - 3):index] == ["send", "(", "."]
                    ):
                        failures.append(source.diagnostic(index, f"{identifier}: Save action in Form/helper"))
    return failures


def barcode_control_failures(sources: list[SwiftSource]) -> list[str]:
    # Counts literal sites, not accessibilityIdentifier calls, because the
    # identifiers flow through the shared barcodeButton helper.
    failures: list[str] = []
    for identifier in BARCODE_CONTROL_IDS:
        sites = [
            source.diagnostic(index, identifier)
            for source in sources
            for index, token in enumerate(source.tokens)
            if token == f'"{identifier}"'
        ]
        if len(sites) != 1:
            failures.append(
                f"{', '.join(sites) or '<app>:1: ' + identifier}: "
                f"expected one {identifier}, found {len(sites)}",
            )
    return failures


def _is_destructive(tokens: list[str], start: int, end: int) -> bool:
    return any(
        tokens[index:index + 4] == ["role", ":", ".", "destructive"]
        for index in range(start, end - 3)
    )


def _has_call(tokens: list[str], start: int, end: int, name: str, argument: str) -> bool:
    """True for `name(.argument)`, for example `.buttonStyle(.bordered)`."""
    return any(
        tokens[index] == name
        and tokens[index + 1:index + 5] == ["(", ".", argument, ")"]
        for index in range(start, end - 4)
    )


def _has_full_width_frame(tokens: list[str], start: int, end: int) -> bool:
    return any(
        tokens[index:index + 6] == ["frame", "(", "maxWidth", ":", ".", "infinity"]
        for index in range(start, end - 5)
    )


def _button_label_range(source: SwiftSource, start: int, end: int) -> tuple[int, int] | None:
    for index in range(start, end - 2):
        if source.tokens[index:index + 3] == ["label", ":", "{"]:
            closing = source.pairs.get(index + 2)
            if closing is not None and closing < end:
                return index + 3, closing
    # `Button(role:action:)` puts the label in a trailing closure after its
    # parenthesized argument list. Fall back to that closure when no literal
    # `label:` exists.
    arguments = start + 1
    if source.tokens[arguments:arguments + 1] == ["("] and arguments in source.pairs:
        trailing = source.pairs[arguments] + 1
        if source.tokens[trailing:trailing + 1] == ["{"] and trailing in source.pairs:
            closing = source.pairs[trailing]
            if closing < end:
                return trailing + 1, closing
    return None


def _context_menu_bodies(source: SwiftSource) -> list[tuple[int, int]]:
    bodies: list[tuple[int, int]] = []
    for index, token in enumerate(source.tokens):
        if token != "contextMenu":
            continue
        opening = index + 1
        if source.tokens[opening:opening + 1] == ["("] and opening in source.pairs:
            closing = source.pairs[opening]
            for position in range(opening + 1, closing - 2):
                if source.tokens[position:position + 3] == ["menuItems", ":", "{"]:
                    body = position + 2
                    if body in source.pairs:
                        bodies.append((body + 1, source.pairs[body]))
                    break
            continue
        if source.tokens[opening:opening + 1] == ["{"] and opening in source.pairs:
            bodies.append((opening + 1, source.pairs[opening]))
    return bodies


def _menu_range(source: SwiftSource, start: int) -> tuple[int, int] | None:
    opening = start + 1
    if source.tokens[opening:opening + 1] == ["("] and opening in source.pairs:
        end = source.pairs[opening] + 1
    elif source.tokens[opening:opening + 1] == ["{"] and opening in source.pairs:
        end = source.pairs[opening] + 1
    else:
        return None
    if source.tokens[end:end + 1] == ["{"] and end in source.pairs:
        end = source.pairs[end] + 1
    if source.tokens[end:end + 3] == ["label", ":", "{"] and end + 2 in source.pairs:
        end = source.pairs[end + 2] + 1
    return start, end


def _modifier_calls(
    source: SwiftSource,
    start: int,
    limit: int,
) -> list[tuple[int, int, int]]:
    """Named `.modifier(args)` calls starting at token `start`."""
    calls: list[tuple[int, int, int]] = []
    index = start
    while index < limit and source.tokens[index] == ".":
        name = index + 1
        opening = index + 2
        if (
            opening >= limit
            or source.tokens[opening:opening + 1] != ["("]
            or opening not in source.pairs
        ):
            break
        closing = source.pairs[opening]
        calls.append((name, opening, closing))
        index = closing + 1
    return calls


def _toolbar_menus(
    source: SwiftSource,
    placement: str,
) -> list[tuple[int, int, list[tuple[int, int, int]], int, int]]:
    """Primary-action toolbar Menus with modifier calls and body bounds."""
    menus: list[tuple[int, int, list[tuple[int, int, int]], int, int]] = []
    for call, start, end in source.closures("ToolbarItem"):
        header = source.tokens[call:start - 1]
        if not any(
            header[index:index + 4] == ["placement", ":", ".", placement]
            for index in range(len(header) - 3)
        ):
            continue
        for index in range(start, end):
            if source.tokens[index] != "Menu":
                continue
            menu = _menu_range(source, index)
            if menu is None:
                continue
            menu_start, menu_end = menu
            opening = index + 1
            if source.tokens[opening:opening + 1] == ["("] and opening in source.pairs:
                opening = source.pairs[opening] + 1
            if (
                source.tokens[opening:opening + 1] != ["{"]
                or opening not in source.pairs
            ):
                continue
            body_close = source.pairs[opening]
            if body_close >= end:
                continue
            menus.append((
                menu_start,
                menu_end,
                _modifier_calls(source, menu_end, end),
                opening + 1,
                body_close,
            ))
    return menus


def _modifier_identifier_matches(
    source: SwiftSource,
    call: tuple[int, int, int],
    identifier: str,
) -> bool:
    name, opening, closing = call
    return (
        source.tokens[name] == "accessibilityIdentifier"
        and source.tokens[opening + 1:closing] == [f'"{identifier}"']
    )


def _modifier_label_matches(
    source: SwiftSource,
    call: tuple[int, int, int],
    localization_key: str,
) -> bool:
    name, opening, closing = call
    if source.tokens[name] != "accessibilityLabel":
        return False
    expected = ["String", "(", "localized", ":", f'"{localization_key}"', ")"]
    arguments = source.tokens[opening + 1:closing]
    return any(
        arguments[index:index + len(expected)] == expected
        for index in range(len(arguments) - len(expected) + 1)
    )


def _menu_sections(
    source: SwiftSource,
    body_start: int,
    body_end: int,
) -> list[tuple[int, int, tuple[int, int] | None]]:
    """Menu Section bodies with optional trailing header token ranges."""
    sections: list[tuple[int, int, tuple[int, int] | None]] = []
    for index in range(body_start, body_end):
        if source.tokens[index] != "Section":
            continue
        opening = index + 1
        if (
            source.tokens[opening:opening + 1] != ["{"]
            or opening not in source.pairs
        ):
            continue
        closing = source.pairs[opening]
        if closing >= body_end:
            continue
        header: tuple[int, int] | None = None
        after = closing + 1
        if (
            source.tokens[after:after + 3] == ["header", ":", "{"]
            and after + 2 in source.pairs
            and source.pairs[after + 2] < body_end
        ):
            header = (after + 3, source.pairs[after + 2])
        sections.append((opening + 1, closing, header))
    return sections


def creation_menu_failures(search: SwiftSource, library: SwiftSource) -> list[str]:
    failures: list[str] = []
    targets = (
        (
            search,
            "search.add",
            "search.add",
            "foodCreation.customFoodLogTitle",
            ("search.adHoc.enterManually", "search.adHoc.createWithAI"),
        ),
        (
            library,
            "library.add",
            "library.add",
            "foodCreation.customFoodTitle",
            ("library.add.custom", "library.createWithAI"),
        ),
    )
    for source, trigger, trigger_key, header_key, action_ids in targets:
        menus = _toolbar_menus(source, "primaryAction")
        menu: tuple[int, int, list[tuple[int, int, int]], int, int] | None = None
        for candidate in menus:
            if any(
                _modifier_identifier_matches(source, call, trigger)
                for call in candidate[2]
            ):
                menu = candidate
                break
        trigger_sites = source.identifiers(trigger)
        if len(trigger_sites) != 1:
            failures.append(
                f"{source.path}:1: {trigger}: expected one identifier site, "
                f"found {len(trigger_sites)}"
            )
        header_sections: list[tuple[int, int]] = []
        if menu is None:
            failures.append(
                f"{source.path}:1: {trigger}: no primaryAction toolbar Menu "
                "attaches it as a trigger modifier"
            )
        else:
            calls = menu[2]
            if not any(
                _modifier_label_matches(source, call, trigger_key)
                for call in calls
            ):
                failures.append(
                    f"{source.path}:1: {trigger}: Menu trigger is missing "
                    f'accessibilityLabel(String(localized: "{trigger_key}"))'
                )
            sections = _menu_sections(source, menu[3], menu[4])
            header_sections = [
                (section_start, section_end)
                for section_start, section_end, header in sections
                if header is not None
                and f'"{header_key}"' in source.tokens[header[0]:header[1]]
            ]
            if not header_sections:
                failures.append(
                    f"{source.path}:1: {trigger}: Menu Section is missing header "
                    f"{header_key}"
                )
        buttons = source.button_ranges()
        for identifier in action_ids:
            sites = source.identifiers(identifier)
            if len(sites) != 1:
                failures.append(
                    f"{source.path}:1: {identifier}: expected one identifier site, "
                    f"found {len(sites)}"
                )
                continue
            if menu is None:
                continue
            site = sites[0]
            if not any(
                section_start <= button_start
                and button_end <= section_end
                and button_start < site < button_end
                for section_start, section_end in header_sections
                for button_start, button_end in buttons
            ):
                failures.append(
                    source.diagnostic(
                        site,
                        f"{identifier} is not attached to a Button inside the "
                        f"{header_key} Section",
                    )
                )
    return failures


def destructive_button_failures(sources: list[SwiftSource]) -> list[str]:
    # Known blind spots: a red/tinted containing view (for example `.tint(.red)`
    # on a parent), `Color.red`, `.red.opacity(...)`, and qualified
    # `ButtonRole.destructive` are exact-token misses. A parent `.buttonStyle`
    # is outside the Button range (accepted by test-plan correction 5).
    failures: list[str] = []
    for source in sources:
        tokens = source.tokens
        for start, end in source.button_ranges():
            if not _is_destructive(tokens, start, end):
                continue
            if (
                _has_call(tokens, start, end, "buttonStyle", "borderedProminent")
                or _has_call(tokens, start, end, "buttonStyle", "bordered")
            ):
                failures.append(
                    source.diagnostic(start, "destructive button uses a bordered/filled style"),
                )
                continue
            label = _button_label_range(source, start, end)
            if label is None:
                continue
            has_manual_red = any(
                _has_call(tokens, start, end, name, "red")
                for name in ("foregroundStyle", "foregroundColor", "tint")
            )
            if (
                not _has_call(tokens, start, end, "buttonStyle", "borderless")
                and _has_full_width_frame(tokens, *label)
                and has_manual_red
            ):
                failures.append(
                    source.diagnostic(
                        start, "destructive button uses a full-width custom-red row",
                    ),
                )
    return failures


def diary_move_submenu_failures(sources: list[SwiftSource]) -> list[str]:
    # Known blind spot: a `.contextMenu { content }` body factored into a helper
    # is not expanded, so a Menu built in that helper is not scanned.
    failures: list[str] = []
    for source in sources:
        for start, end in _context_menu_bodies(source):
            for index in range(start, end):
                if source.tokens[index] != "Menu":
                    continue
                menu = _menu_range(source, index)
                if menu is None:
                    continue
                _, menu_end = menu
                if any(
                    source.tokens[position] == '"diary.row.moveTo"'
                    for position in range(index, menu_end)
                ):
                    failures.append(
                        source.diagnostic(index, "nested Move menu in context menu"),
                    )
    return failures


def settings_root_failures(source: SwiftSource) -> list[str]:
    # Adaptive layouts host the root list in exactly two NavigationStacks
    # (compact stack and split sidebar); every host must stay Save-free,
    # and the root marker itself must appear exactly once.
    root_indexes = source.identifiers("settings.root")
    if len(root_indexes) != 1:
        return [
            f"{source.path}:1: settings.root: expected one root marker, "
            f"found {len(root_indexes)}"
        ]
    hosts = []
    for _, start, end in source.closures("NavigationStack"):
        reachable = source.reachable(start, end)
        if any(index in reachable for index in root_indexes):
            hosts.append(reachable)
    if len(hosts) != 2:
        return [
            f"{source.path}:1: settings.root: expected two NavigationStack root hosts, "
            f"found {len(hosts)}"
        ]
    failures = []
    for reachable in hosts:
        for index in sorted(reachable):
            token = source.tokens[index]
            if re.fullmatch(r"save(?:[A-Z_]\w*)?|submit", token) or (
                token.startswith('"') and (token.strip('"') == "Save" or token.strip('"').endswith(".save"))
            ):
                failures.append(source.diagnostic(index, f"settings.root: Save action {token}"))
    return failures


FORBIDDEN_ACCESSIBILITY_MODIFIERS = (
    "accessibilityIdentifier",
    "accessibilityLabel",
    "accessibilityElement",
    "focusable",
    "focusEffect",
    "onTapGesture",
    "gesture",
)


def ringo_view_span(source: SwiftSource) -> tuple[int, int] | None:
    """Token range inside `struct RingoView { ... }`, or None."""
    tokens = source.tokens
    for index in range(len(tokens) - 1):
        if tokens[index:index + 2] != ["struct", "RingoView"]:
            continue
        opening = index + 2
        while opening < len(tokens) and tokens[opening] != "{":
            opening += 1
        if opening in source.pairs:
            return opening + 1, source.pairs[opening]
    return None


def ringo_accessibility_failures(source: SwiftSource) -> list[str]:
    """Ringo is decorative: hidden once, and never focusable or interactive."""
    span = ringo_view_span(source)
    if span is None:
        return [f"{source.path}:1: RingoView struct not found"]
    start, end = span
    tokens = source.tokens
    failures: list[str] = []
    hidden = 0
    for index in range(start, end - 3):
        if tokens[index] != "." or tokens[index + 2:index + 3] != ["("]:
            continue
        name = tokens[index + 1]
        if name == "accessibilityHidden":
            argument = tokens[index + 3]
            if argument == "true":
                hidden += 1
            else:
                failures.append(source.diagnostic(index, f"RingoView uses .accessibilityHidden({argument})"))
        elif name in FORBIDDEN_ACCESSIBILITY_MODIFIERS:
            failures.append(source.diagnostic(index, f"RingoView uses .{name}("))
    if hidden != 1:
        failures.append(f"{source.path}:1: RingoView has {hidden} .accessibilityHidden(true); requires 1")
    return failures


class DesignSystemRegressionTests(unittest.TestCase):
    def test_editor_save_actions_are_toolbar_only(self):
        sources = []
        for path in hosts():
            with open(path, encoding="utf-8") as handle:
                sources.append(SwiftSource(handle.read(), os.path.relpath(path, IOS_ROOT)))
        failures = save_placement_failures(sources)
        self.assertEqual(failures, [], "\n".join(failures))

    def test_destructive_buttons_are_not_filled_or_custom_red(self):
        sources = []
        for path in hosts():
            with open(path, encoding="utf-8") as handle:
                sources.append(SwiftSource(handle.read(), os.path.relpath(path, IOS_ROOT)))
        failures = destructive_button_failures(sources)
        self.assertEqual(failures, [], "\n".join(failures))

    def test_diary_context_menu_has_no_nested_move_menu(self):
        sources = []
        for path in hosts():
            with open(path, encoding="utf-8") as handle:
                sources.append(SwiftSource(handle.read(), os.path.relpath(path, IOS_ROOT)))
        failures = diary_move_submenu_failures(sources)
        self.assertEqual(failures, [], "\n".join(failures))

    def test_barcode_controls_have_one_identifier_each(self):
        sources = []
        for path in hosts():
            with open(path, encoding="utf-8") as handle:
                sources.append(SwiftSource(handle.read(), os.path.relpath(path, IOS_ROOT)))
        failures = barcode_control_failures(sources)
        self.assertEqual(failures, [], "\n".join(failures))

    def test_food_search_identifiers_have_one_site_each(self):
        # The browse empties pass their identifier through emptyState(...), so
        # SwiftSource.identifiers (direct accessibilityIdentifier calls) would
        # miss them. Count both forms, but not the matching localization keys.
        path = os.path.join(IOS_ROOT, "Page", "Food", "FoodSearch.swift")
        with open(path, encoding="utf-8") as handle:
            source = SwiftSource(handle.read(), "Page/Food/FoodSearch.swift")
        for identifier in (
            "search.empty",
            "search.myFoods.empty",
            "search.myMeals.empty",
            "search.add",
            "search.adHoc.enterManually",
            "search.adHoc.createWithAI",
        ):
            with self.subTest(identifier=identifier):
                sites = [
                    index
                    for index, token in enumerate(source.tokens)
                    if token == f'"{identifier}"'
                    and source.tokens[max(0, index - 2):index]
                    in (["accessibilityIdentifier", "("], ["identifier", ":"])
                ]
                self.assertEqual(
                    len(sites),
                    1,
                    f"Page/Food/FoodSearch.swift: {identifier} has {len(sites)} "
                    "identifier site(s); expected one",
                )
        legacy_sites = [
            index
            for index, token in enumerate(source.tokens)
            if token == '"search.adHoc"'
            and source.tokens[max(0, index - 2):index]
            in (["accessibilityIdentifier", "("], ["identifier", ":"])
        ]
        self.assertEqual(
            legacy_sites,
            [],
            "Page/Food/FoodSearch.swift: the retired search.adHoc container identifier returned",
        )

    def test_create_menus_have_required_toolbar_identifiers(self):
        with open(
            os.path.join(IOS_ROOT, "Page", "Food", "FoodSearch.swift"),
            encoding="utf-8",
        ) as handle:
            search = SwiftSource(handle.read(), "Page/Food/FoodSearch.swift")
        with open(
            os.path.join(IOS_ROOT, "Page", "Library.swift"),
            encoding="utf-8",
        ) as handle:
            library = SwiftSource(handle.read(), "Page/Library.swift")
        failures = creation_menu_failures(search, library)
        self.assertEqual(failures, [], "\n".join(failures))

    def test_settings_root_has_no_save_action(self):
        path = os.path.join(IOS_ROOT, "App", "SettingsTab.swift")
        with open(path, encoding="utf-8") as handle:
            failures = settings_root_failures(SwiftSource(handle.read(), "App/SettingsTab.swift"))
        self.assertEqual(failures, [], "\n".join(failures))

    def test_save_placement_scanner_detects_helper_form_button(self):
        toolbar = '''
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button("Save") { store.send(.submit) }
                    .accessibilityIdentifier("library.editor.save")
            } }
        '''
        helper = '''
            var body: some View { Form { editorContent } TOOLBAR }
            var editorContent: some View { nestedContent }
            func nestedContent() -> some View {
                Button("Save") { store.send(.submit) }
                    .accessibilityIdentifier("library.editor.save")
            }
        '''
        for modifier in ("", toolbar):
            with self.subTest(duplicate=bool(modifier)):
                failures = save_placement_failures(
                    [SwiftSource(helper.replace("TOOLBAR", modifier))], (SAVE_IDS[0],)
                )
                self.assertTrue(any("Form/helper" in failure for failure in failures), failures)
                self.assertTrue(any("<snippet>:" in failure for failure in failures), failures)

    def test_save_placement_scanner_accepts_toolbar_and_ignores_comments_and_strings(self):
        valid = r'''
            var body: some View {
                Form { Text("quoted } { // text and \"library.editor.save\"") }
                // .accessibilityIdentifier("library.editor.save") {
                /* nested /* } */ .accessibilityIdentifier("library.editor.save") */
                .toolbar { ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { store.send(.submit) }
                        .accessibilityIdentifier("library.editor.save")
                } }
            }
        '''
        self.assertEqual(save_placement_failures([SwiftSource(valid)], (SAVE_IDS[0],)), [])
        variants = (
            valid.replace('Button("Save")', 'Text("Save")'),
            valid.replace('Button("Save") { store.send(.submit) }', 'Button("Other") {} \n Text("Save")'),
            valid.replace('.accessibilityIdentifier("library.editor.save")', ""),
            valid + valid,
            valid.replace(".confirmationAction", ".bottomBar"),
        )
        for variant in variants:
            with self.subTest(source=variant):
                self.assertTrue(save_placement_failures([SwiftSource(variant)], (SAVE_IDS[0],)))

    def test_destructive_scanner_old_log_editor_shape_fails(self):
        source = '''
            Button(role: .destructive) {
                focusedField = nil
                store.send(.deleteRequested)
            } label: {
                Text(String(localized: "diary.editor.delete"))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .tint(.red)
            .disabled(store.isBusy)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("diary.editor.delete")
        '''
        failures = destructive_button_failures([SwiftSource(source)])
        self.assertEqual(
            failures,
            ["<snippet>:2: destructive button uses a full-width custom-red row"],
        )

    def test_destructive_scanner_old_meal_failed_shape_fails(self):
        source = '''
            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                Text(String(localized: "meals.detail.delete"))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .disabled(store.isDeleting)
            .accessibilityIdentifier("meals.detail.delete")
        '''
        failures = destructive_button_failures([SwiftSource(source)])
        self.assertEqual(
            failures,
            ["<snippet>:2: destructive button uses a bordered/filled style"],
        )

    def test_destructive_scanner_bordered_prominent_fails(self):
        source = '''
            Button(role: .destructive) {
                store.send(.delete)
            } label: {
                Text("Delete")
            }
            .buttonStyle(.borderedProminent)
        '''
        failures = destructive_button_failures([SwiftSource(source)])
        self.assertEqual(
            failures,
            ["<snippet>:2: destructive button uses a bordered/filled style"],
        )

    def test_destructive_scanner_borderless_icon_passes(self):
        source = '''
            Button(role: .destructive) {
                store.send(.delete)
            } label: {
                Image(systemName: "trash")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .tint(.red)
            .accessibilityLabel("Delete")
            .accessibilityIdentifier("row.delete")
        '''
        self.assertEqual(destructive_button_failures([SwiftSource(source)]), [])

    def test_destructive_scanner_borderless_exemption_is_conditional(self):
        bordered = '''
            Button(role: .destructive) {
                store.send(.delete)
            } label: {
                Text("Delete")
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderless)
        '''
        self.assertEqual(destructive_button_failures([SwiftSource(bordered)]), [])
        failures = destructive_button_failures(
            [SwiftSource(bordered.replace(".buttonStyle(.borderless)", ""))],
        )
        self.assertEqual(
            failures,
            ["<snippet>:2: destructive button uses a full-width custom-red row"],
        )

    def test_button_ranges_do_not_merge_adjacent_buttons(self):
        source = SwiftSource(
            '''
            Button(role: .destructive) {
                store.send(.delete)
            } label: {
                Text("Delete")
            }
            Button("Save") { store.send(.save) }
                .buttonStyle(.bordered)
            ''',
        )
        ranges = source.button_ranges()
        self.assertEqual(len(ranges), 2, ranges)
        (first_start, first_end), (second_start, second_end) = ranges
        self.assertEqual(source.tokens[first_start], "Button")
        self.assertEqual(source.tokens[second_start], "Button")
        self.assertEqual(first_end, second_start)
        self.assertEqual(source.tokens[first_end - 1], "}")
        self.assertEqual(
            source.tokens[second_end - 6:second_end],
            [".", "buttonStyle", "(", ".", "bordered", ")"],
        )
        self.assertEqual(destructive_button_failures([source]), [])

    def test_destructive_scanner_standard_trailing_label_fails(self):
        source = '''
            Button(role: .destructive) {
                store.send(.delete)
            } label: {
                Text("Delete")
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity)
            }
        '''
        failures = destructive_button_failures([SwiftSource(source)])
        self.assertEqual(
            failures,
            ["<snippet>:2: destructive button uses a full-width custom-red row"],
        )

    def test_destructive_scanner_action_trailing_label_fails(self):
        source = '''
            Button(role: .destructive, action: {
                store.send(.delete)
            }) {
                Text("Delete")
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity)
            }
        '''
        failures = destructive_button_failures([SwiftSource(source)])
        self.assertEqual(
            failures,
            ["<snippet>:2: destructive button uses a full-width custom-red row"],
        )

    def test_move_menu_scanner_string_localized_fails(self):
        source = '''
            .contextMenu {
                Menu(String(localized: "diary.row.moveTo")) {
                    Button("Lunch") { store.send(.move(slot: .lunch)) }
                }
            }
        '''
        failures = diary_move_submenu_failures([SwiftSource(source)])
        self.assertEqual(
            failures,
            ["<snippet>:3: nested Move menu in context menu"],
        )

    def test_move_menu_scanner_literal_key_fails(self):
        source = '''
            .contextMenu {
                Menu("diary.row.moveTo") {
                    Button("Lunch") { store.send(.move(slot: .lunch)) }
                }
            }
        '''
        failures = diary_move_submenu_failures([SwiftSource(source)])
        self.assertEqual(
            failures,
            ["<snippet>:3: nested Move menu in context menu"],
        )

    def test_move_menu_scanner_other_menu_passes(self):
        source = '''
            .contextMenu {
                Menu(String(localized: "Sort")) {
                    Button("Name") { store.send(.sortByName) }
                }
            }
        '''
        self.assertEqual(diary_move_submenu_failures([SwiftSource(source)]), [])

    def test_move_menu_scanner_flat_section_passes(self):
        source = '''
            .contextMenu {
                Section(String(localized: "diary.row.moveTo")) {
                    Button("Move to Lunch") { store.send(.move(slot: .lunch)) }
                }
            }
        '''
        self.assertEqual(diary_move_submenu_failures([SwiftSource(source)]), [])

    def test_move_menu_scanner_trailing_label_fails(self):
        source = '''
            .contextMenu {
                Menu {
                    Button("Lunch") { store.send(.move(slot: .lunch)) }
                } label: {
                    Text(String(localized: "diary.row.moveTo"))
                }
            }
        '''
        failures = diary_move_submenu_failures([SwiftSource(source)])
        self.assertEqual(
            failures,
            ["<snippet>:3: nested Move menu in context menu"],
        )

    def test_move_menu_scanner_trailing_label_other_menu_passes(self):
        source = '''
            .contextMenu {
                Menu {
                    Button("Name") { store.send(.sortByName) }
                } label: {
                    Text(String(localized: "Sort"))
                }
            }
        '''
        self.assertEqual(diary_move_submenu_failures([SwiftSource(source)]), [])

    def test_move_menu_scanner_context_menu_menu_items_fails(self):
        source = '''
            .contextMenu(menuItems: {
                Menu(String(localized: "diary.row.moveTo")) {
                    Button("Lunch") { store.send(.move(slot: .lunch)) }
                }
            })
        '''
        failures = diary_move_submenu_failures([SwiftSource(source)])
        self.assertEqual(
            failures,
            ["<snippet>:3: nested Move menu in context menu"],
        )

    def test_settings_root_scanner_accepts_two_hosts_and_destination_save(self):
        valid = '''
            var body: some View {
                Group {
                    NavigationStack { rootView() } destination: { child in
                        Button("Save") { store.send(.saveGoals) }
                            .accessibilityIdentifier("settings.goals.save")
                    }
                    NavigationSplitView {
                        NavigationStack { rootView() }
                    } detail: {
                        NavigationStack { Text("Empty") } destination: { child in
                            Text("Detail")
                        }
                    }
                }
            }
            func rootView() -> some View {
                List { Text("Daily Goals") }.accessibilityIdentifier("settings.root")
            }
        '''
        self.assertEqual(settings_root_failures(SwiftSource(valid)), [])

    def test_settings_root_scanner_rejects_save_reachable_from_second_host(self):
        valid = '''
            var body: some View {
                Group {
                    NavigationStack { rootView() }
                    NavigationStack { rootView() }
                }
            }
            func rootView() -> some View {
                List { rows }.accessibilityIdentifier("settings.root")
            }
            var rows: some View { Text("Daily Goals") }
        '''
        dirty = valid.replace(
            'Text("Daily Goals")', 'Button("Save") { store.send(.saveGoals) }',
        )
        failures = settings_root_failures(SwiftSource(dirty))
        self.assertTrue(any("Save action" in failure for failure in failures))

    def test_settings_root_scanner_rejects_single_host_and_bad_marker(self):
        single = '''
            var body: some View {
                NavigationStack { root }
            }
            var root: some View {
                List { Text("Daily Goals") }.accessibilityIdentifier("settings.root")
            }
        '''
        failures = settings_root_failures(SwiftSource(single))
        self.assertEqual(len(failures), 1)
        self.assertIn("expected two NavigationStack root hosts, found 1", failures[0])
        two_hosts_bad_marker = single.replace(
            "NavigationStack { root }",
            "NavigationStack { root }\n                NavigationStack { root }",
        ).replace('"settings.root"', '"wrong.root"')
        for variant in (two_hosts_bad_marker, ""):
            with self.subTest(source=variant):
                self.assertTrue(settings_root_failures(SwiftSource(variant)))

    def test_settings_root_scanner_rejects_duplicate_marker_and_three_hosts(self):
        duplicate_marker = '''
            var body: some View {
                Group {
                    NavigationStack { rootView() }
                    NavigationStack { rootView() }
                }
            }
            func rootView() -> some View {
                List {
                    Text("Daily Goals").accessibilityIdentifier("settings.root")
                    Text("Meal Slots").accessibilityIdentifier("settings.root")
                }
            }
        '''
        failures = settings_root_failures(SwiftSource(duplicate_marker))
        self.assertEqual(len(failures), 1)
        self.assertIn("expected one root marker, found 2", failures[0])

        three_hosts = '''
            var body: some View {
                Group {
                    NavigationStack { rootView() }
                    NavigationStack { rootView() }
                    NavigationStack { rootView() }
                }
            }
            func rootView() -> some View {
                List { Text("Daily Goals") }.accessibilityIdentifier("settings.root")
            }
        '''
        failures = settings_root_failures(SwiftSource(three_hosts))
        self.assertEqual(len(failures), 1)
        self.assertIn("expected two NavigationStack root hosts, found 3", failures[0])

    def test_empty_states_use_content_state(self):
        pattern = re.compile(r"\bContentUnavailableView\b")
        failures = []
        for path in hosts():
            source = source_code(path)
            failures.extend(
                location(path, source, match, match.group())
                for match in pattern.finditer(source)
            )
        self.assertEqual(failures, [], "\n".join(failures))

    def test_retired_helpers_stay_deleted(self):
        failures = []
        patterns = (
            re.compile(r"\bBriefCapsuleProgressStyle\b"),
            re.compile(r"\bnoticeRow\s*\("),
            re.compile(r"\badHocSection\b"),
        )
        for path in hosts() + swift_files(UI_DIR):
            source = source_code(path)
            for pattern in patterns:
                failures.extend(
                    location(path, source, match, match.group())
                    for match in pattern.finditer(source)
                )
        barcode = os.path.join(IOS_ROOT, "Component", "BarcodeScan.swift")
        if os.path.exists(barcode):
            source = source_code(barcode)
            for match in re.finditer(r"\bstruct\s+Content\b", source):
                failures.append(location(barcode, source, match, "struct Content"))
        self.assertEqual(failures, [], "\n".join(failures))

    def test_status_colours_come_from_notice(self):
        pattern = re.compile(
            r"\.foreground(?:Style|Color)\(\s*(?:Color)?\."
            r"(?:red|green|orange)\s*\)"
        )
        failures = []
        for path in hosts():
            relpath = os.path.relpath(path, IOS_ROOT)
            source = source_code(path)
            matches = list(pattern.finditer(source))
            allowed = STATUS_COLOUR_ALLOWLIST.get(relpath, 0)
            for match in matches[allowed:]:
                failures.append(location(path, source, match, match.group()))
            if len(matches) != allowed and allowed:
                failures.append(
                    f"{relpath}:1: expected {allowed} status-colour match(es), "
                    f"found {len(matches)}"
                )
        self.assertEqual(failures, [], "\n".join(failures))

    def test_ui_status_colours_use_tokens(self):
        # Ui primitives (Notice, ContentState) are the token readers: they
        # must not fall back to raw system status colours.
        pattern = re.compile(
            r"\.foreground(?:Style|Color)\(\s*(?:Color)?\."
            r"(?:red|green|orange)\s*\)"
        )
        failures = []
        for path in swift_files(UI_DIR):
            source = source_code(path)
            failures.extend(
                location(path, source, match, match.group())
                for match in pattern.finditer(source)
            )
        self.assertEqual(failures, [], "\n".join(failures))

    def test_layout_uses_geometry_tokens(self):
        failures = [
            location(path, source, match, match.group())
            for path, source in design_sources()
            for match in raw_geometry(source)
        ]
        self.assertEqual(
            failures,
            [],
            "use Spacing/CornerRadius from Shared/Geometry.swift:\n"
            + "\n".join(failures),
        )

    def test_animations_use_motion_tokens(self):
        failures = [
            location(path, source, match, match.group())
            for path, source in design_sources()
            for match in raw_durations(source)
        ]
        self.assertEqual(
            failures,
            [],
            "use Motion or a named constant beside the animation:\n"
            + "\n".join(failures),
        )

    def test_fonts_use_named_sizes(self):
        failures = [
            location(path, source, match, match.group())
            for path, source in design_sources()
            for match in raw_fonts(source)
        ]
        self.assertEqual(
            failures,
            [],
            "use a text style, a numeral or a named size beside the component:\n"
            + "\n".join(failures),
        )

    def test_tokens_have_the_family_values(self):
        for file, names in (
            ("Geometry.swift", ("Spacing", "CornerRadius")),
            ("Motion.swift", ("Motion",)),
        ):
            declared = declared_tokens(
                source_code(os.path.join(IOS_ROOT, "Shared", file))
            )
            for name in names:
                self.assertTrue(declared[name], name)
                for token, value in declared[name].items():
                    self.assertEqual(
                        value, str(SPEC_TOKENS[name].get(token)), f"{name}.{token}"
                    )

    def test_token_values_are_read_whole(self):
        self.assertEqual(
            declared_tokens(
                "enum Spacing {\n"
                "    static let xs: CGFloat = 4\n"
                "    static let s: CGFloat = 8 + 2\n"
                "    static let m: CGFloat = 12\n        * 2\n"
                "}"
            ),
            {"Spacing": {"xs": "4", "s": "8 + 2", "m": "12\n        * 2"}},
        )

    def test_design_scan_covers_app_and_widget(self):
        scanned = {os.path.relpath(path, IOS_ROOT) for path, _ in design_sources()}
        for expected in ("Page/Diary/DiaryDay.swift", "Widget/DaySummaryContent.swift"):
            self.assertIn(expected, scanned)

    def test_motion_scanner_separates_raw_durations_from_tokens(self):
        for raw in (
            "withAnimation(.easeOut(duration: 0.2)) {",
            ".animation(reduceMotion ? nil : .linear(duration: 1), value: x)",
            ".spring(response: 0.28, dampingFraction: PagerMotion.damping)",
            "UIView.animate(withDuration: 0.3) {",
            "UIView.transition(with: view, duration: 0.3, options: []) {",
        ):
            self.assertTrue(raw_durations(raw), raw)
        for allowed in (
            ".easeInOut(duration: Motion.standard)",
            ".spring(response: PagerMotion.settleResponse, dampingFraction: 0.9)",
            "breathe(time, duration: 4.5)",
            ".easeOut(duration: count > 3 ? Motion.standard : Motion.progress)",
            "UIView.animate(withDuration: Motion.standard) {",
        ):
            self.assertEqual(raw_durations(allowed), [], allowed)

    def test_font_scanner_separates_raw_sizes_from_names(self):
        for raw in (
            ".font(.system(size: 13))",
            ".font(.system(size: 12.5 * unit, weight: .bold))",
            ".font(.system(size: min(countdownSize, 96), design: .rounded))",
            ".font(.custom(name, size: size))",
            "UIFont.systemFont(ofSize: 15)",
        ):
            self.assertTrue(raw_fonts(raw), raw)
        for allowed in (
            ".font(.system(size: countdownSize, weight: .bold))",
            ".font(.system(size: Self.headlineSize * unit))",
            ".font(.system(.body, design: .rounded))",
            ".font(.headline)",
        ):
            self.assertEqual(raw_fonts(allowed), [], allowed)

    def test_geometry_scanner_separates_raw_values_from_tokens(self):
        for raw in (
            "VStack(spacing: 8) {",
            "Grid(horizontalSpacing: 12, verticalSpacing: 0) {",
            "Spacer(minLength: 0.5)",
            "RoundedRectangle(cornerRadius: 16, style: .continuous)",
            ".padding(10)",
            ".padding(.horizontal, -6)",
            ".padding([.top, .leading], 4)",
            "EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 0)",
            "EdgeInsets(top: 0.5, leading: 0, bottom: 0, trailing: 0)",
            "HStack(spacing: compact ? 10 : Spacing.s) {",
            ".padding(.top, Spacing.s + 2)",
            ".padding(.init(top: 10, leading: 0, bottom: 0, trailing: 0))",
            ".contentMargins(.top, 10, for: .scrollContent)",
            ".listRowSpacing(10)",
            ".cornerRadius(10)",
            "VStack(alignment: .leading) {",
            "VStack {",
            "static let rowSpacing: CGFloat = 4",
            "let gap: CGFloat = 3",
            "var cornerRadius: CGFloat {\n    isThumb ? 12 : 28\n}",
            "PinnedActionBar(verticalPadding: 10) {",
            ".padding(14 * unit)",
            "HStack {",
            "HStack(alignment: .firstTextBaseline) {",
            "LazyVStack(alignment: .leading, pinnedViews: .sectionHeaders) {",
            "LazyHStack {",
            "UnevenRoundedRectangle(topLeadingRadius: 14, bottomLeadingRadius: 0)",
            ".clipShape(.rect(topLeadingRadius: Spacing.s, topTrailingRadius: 10))",
            "RoundedRectangle(cornerSize: CGSize(width: 10, height: 10))",
            ".listRowInsets(.init(top: 6, leading: 0, bottom: 6, trailing: 0))",
            ".offset(y: -6)",
            ".lineSpacing(3)",
            ".offset(y: 10)",
            ".offset(y: height / 2 - 6)",
            ".offset(y: 10 / 2)",
            ".padding(Spacing.m * 0.5)",
            ".padding(Spacing.m / 2)",
            "let radius = size >= 120 ? 30 : 18",
            "var thumbRadius: CGFloat = 10",
            "var radius: CGFloat { isThumb ? 10 : 30 }",
            "func plate(radius: CGFloat = 10, size: CGFloat) {",
            "layer.cornerRadius = 10",
            "HStack(spacing: count > 3 ? 10 : Spacing.s) {",
            "var gap: CGFloat {\n    if count > 3 { return 5 }\n    return Spacing.s\n}",
        ):
            self.assertTrue(raw_geometry(raw), raw)
        for allowed in (
            "VStack(spacing: 0) {",
            "VStack(spacing: Spacing.s) {",
            "Spacer(minLength: 0)",
            ".padding()",
            ".padding(.horizontal)",
            ".padding(.horizontal, -Spacing.s)",
            "RoundedRectangle(cornerRadius: radius)",
            "EdgeInsets(top: 0, leading: Spacing.m, bottom: 0, trailing: 0)",
            "var cornerRadius: CGFloat\nfunc path(in rect: CGRect) { rect.width / 2 }",
            "HStack(alignment: .top, spacing: Spacing.s) {",
            "LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {",
            "UnevenRoundedRectangle(topLeadingRadius: CornerRadius.card)",
            ".offset(x: pagerOffset)",
            ".offset(y: height / 2)",
            ".offset(y: -(rect.height + inset) / 2)",
            ".offset(x: width * 0.5)",
            ".offset(x: 0.5 * width)",
            "let radius = size >= 120 ? CornerRadius.plateLarge : CornerRadius.plateSmall",
            "let radius = min(size.width, size.height) / 2 - lineWidth / 2",
            "func plate(radius: CGFloat = CornerRadius.small, size: CGFloat = 40) {",
            "private static let barRadius: CGFloat = 4",
            ".shadow(radius: 3)",
            "layer.cornerRadius = CornerRadius.card",
            "HStack(spacing: count > 3 ? Spacing.m : Spacing.s) {",
            ".padding(.top, max(width, 3) > 600 ? Spacing.m : 0)",
            "var gap: CGFloat {\n    if count > 3 { return Spacing.m }\n    return Spacing.s\n}",
            "var gap: CGFloat {\n    switch count {\n    case 1: Spacing.s\n    default: 0\n    }\n}",
        ):
            self.assertEqual(raw_geometry(allowed), [], allowed)

    def test_text_uses_scalable_fonts(self):
        failures = []
        for path in hosts() + swift_files(UI_DIR):
            if os.path.relpath(path, IOS_ROOT) in FIXED_FONT_EXEMPT:
                continue
            source = source_code(path)
            failures.extend(
                location(path, source, match, match.group())
                for match in FIXED_FONT_RE.finditer(source)
            )
        self.assertEqual(failures, [], "\n".join(failures))

    def test_ui_primitives_are_reused(self):
        failures = []
        ui_paths = swift_files(UI_DIR)
        actual_stems = {os.path.splitext(os.path.basename(path))[0] for path in ui_paths}
        for stem in sorted(actual_stems - UI_TYPES_BY_FILE.keys()):
            path = os.path.join(UI_DIR, stem + ".swift")
            failures.append(f"{os.path.relpath(path, IOS_ROOT)}:1: unmapped Ui file")

        host_sources = [(path, source_code(path)) for path in hosts()]
        for stem, type_names in UI_TYPES_BY_FILE.items():
            for name in type_names:
                suffix = r"\s*(?:\(|\{)" if name in {"PinnedActionBar", "SidebarSplit"} else r"\s*\("
                pattern = re.compile(rf"\b{re.escape(name)}{suffix}")
                host_files: set[str] = set()
                call_sites = 0
                for path, source in host_sources:
                    declaration = re.compile(
                        rf"\b(?:struct|enum|class|extension|func)\s+{re.escape(name)}\b"
                    )
                    for match in pattern.finditer(source):
                        line_start = source.rfind("\n", 0, match.start()) + 1
                        line_end = source.find("\n", match.start())
                        if line_end < 0:
                            line_end = len(source)
                        if declaration.search(source[line_start:line_end]):
                            continue
                        host_files.add(path)
                        call_sites += 1
                if name in SINGLE_HOST_EXCEPTIONS:
                    continue
                required = 2
                actual = call_sites if name == "MacroBarStyle" else len(host_files)
                if actual < required:
                    failures.append(
                        f"Ui/{stem}.swift:1: {name}() used {actual} time(s); "
                        f"requires {required}"
                    )
        self.assertEqual(failures, [], "\n".join(failures))

    def test_ui_is_generic(self):
        patterns = (
            re.compile(r"\bString\s*\(\s*localized\s*:"),
            re.compile(r"\bimport\s+ComposableArchitecture\b"),
            re.compile(r"\bStoreOf\b"),
            re.compile(r"\bDiaryMacroKind\b"),
        )
        failures = []
        for path in swift_files(UI_DIR):
            source = source_code(path)
            for pattern in patterns:
                failures.extend(
                    location(path, source, match, match.group())
                    for match in pattern.finditer(source)
                )
        self.assertEqual(failures, [], "\n".join(failures))

    def test_ringo_is_decorative_for_accessibility(self):
        path = os.path.join(UI_DIR, "Ringo.swift")
        with open(path, encoding="utf-8") as handle:
            failures = ringo_accessibility_failures(SwiftSource(handle.read(), "Ui/Ringo.swift"))
        self.assertEqual(failures, [], "\n".join(failures))

    def test_ringo_accessibility_scanner_detects_duplicates_and_forbidden_modifiers(self):
        valid = '''
            struct RingoView: View {
                var body: some View {
                    Group { content }
                        .accessibilityHidden(true)
                }
            }
        '''
        self.assertEqual(ringo_accessibility_failures(SwiftSource(valid)), [])

        duplicate = valid.replace(
            ".accessibilityHidden(true)",
            ".accessibilityHidden(true).accessibilityHidden(true)",
        )
        self.assertTrue(
            any("has 2" in failure for failure in ringo_accessibility_failures(SwiftSource(duplicate))),
        )

        missing = valid.replace(".accessibilityHidden(true)", "")
        self.assertTrue(
            any("has 0" in failure for failure in ringo_accessibility_failures(SwiftSource(missing))),
        )

        for forbidden in ("accessibilityLabel", "accessibilityIdentifier", "focusable", "onTapGesture"):
            with self.subTest(forbidden=forbidden):
                labelled = valid.replace(
                    ".accessibilityHidden(true)",
                    f'.accessibilityHidden(true).{forbidden}("Ringo")',
                )
                self.assertTrue(
                    any(
                        forbidden in failure
                        for failure in ringo_accessibility_failures(SwiftSource(labelled))
                    ),
                )

        # Modifier names inside strings or comments are not modifiers.
        in_string = valid.replace("content", 'Text("accessibilityLabel(.gesture()")')
        self.assertEqual(ringo_accessibility_failures(SwiftSource(in_string)), [])
        no_struct = ringo_accessibility_failures(SwiftSource("struct Other: View {}"))
        self.assertTrue(any("not found" in failure for failure in no_struct))

    def test_ui_group_is_app_only(self):
        project = os.path.join(IOS_ROOT, "CalCo.xcodeproj", "project.pbxproj")
        with open(project, encoding="utf-8") as handle:
            text = handle.read()
        objects = list(OBJECT_RE.finditer(text))
        ui_groups = [
            match
            for match in objects
            if "isa = PBXFileSystemSynchronizedRootGroup;" in match.group(2)
            and re.search(r"(?m)^\s*path = Ui;\s*$", match.group(2))
        ]
        self.assertEqual(len(ui_groups), 1, "expected exactly one Ui synchronized group")
        ui_id = ui_groups[0].group(1)

        main_match = re.search(r"\bmainGroup\s*=\s*([0-9A-F]{24})\s*;", text)
        self.assertIsNotNone(main_match, "mainGroup reference not found")
        main_id = main_match.group(1)
        main_objects = [match for match in objects if match.group(1) == main_id]
        self.assertEqual(len(main_objects), 1, "main PBXGroup object not found")
        main_body = main_objects[0].group(2)
        children = re.search(r"\bchildren\s*=\s*\((.*?)\);", main_body, re.DOTALL)
        self.assertIsNotNone(children, "main PBXGroup children list not found")
        self.assertIn(ui_id, children.group(1), f"{ui_id}: absent from main group children")

        found_targets: dict[str, str] = {}
        for match in objects:
            body = match.group(2)
            if "isa = PBXNativeTarget;" not in body:
                continue
            name_match = re.search(r"(?m)^\s*name = ([^;]+);", body)
            if name_match:
                found_targets[name_match.group(1).strip('"')] = body
        for target_name in ("CalCo", "CalCoTests", "CalCoUITests"):
            self.assertIn(target_name, found_targets, f"target {target_name} not found")
        app_groups = re.search(
            r"\bfileSystemSynchronizedGroups\s*=\s*\((.*?)\);",
            found_targets["CalCo"],
            re.DOTALL,
        )
        self.assertIsNotNone(app_groups, "CalCo synchronized groups list not found")
        self.assertIn(ui_id, app_groups.group(1), f"{ui_id}: absent from CalCo target")
        for target_name in ("CalCoTests", "CalCoUITests"):
            groups = re.search(
                r"\bfileSystemSynchronizedGroups\s*=\s*\((.*?)\);",
                found_targets[target_name],
                re.DOTALL,
            )
            self.assertIsNotNone(
                groups, f"{target_name} synchronized groups list not found"
            )
            self.assertNotIn(
                ui_id, groups.group(1), f"{ui_id}: present in {target_name}"
            )


if __name__ == "__main__":
    unittest.main()
