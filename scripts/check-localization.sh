#!/usr/bin/env bash
# Checks the Ukrainian localization. Prints every problem and exits 1 if there is any.
#   - Every key the code uses is in the string tables and translated into Ukrainian:
#       package: each loc("…") literal in Packages/HostdeckKit/Sources must be in the target's
#                en.lproj and uk.lproj (Localizable.strings or .stringsdict);
#       app:     each key the Swift compiler extracted from App/ (*.stringsdata of the Debug build,
#                SWIFT_EMIT_LOC_STRINGS = YES in project.yml) must be in App/<table>.xcstrings.
#   - Every entry has a non-empty Ukrainian text with the same format specifiers as the English one;
#     every catalog entry's uk state is "translated"; Ukrainian plurals have one, few, many and other.
#     A uk text equal to the English one is an error unless it has no Latin letters or is a path or
#     in SAME_IN_UKRAINIAN (brand, protocol names, OK, ...).
#   - No Cyrillic letters in App/, Packages/HostdeckKit/{Sources,Tests}, scripts/, docker/, project.yml
#     outside *.xcstrings and uk.lproj.
# Usage: scripts/check-localization.sh [--no-build]
#   The Debug build (xcodegen + xcodebuild into DerivedData/l10n-check, unsigned) keeps the app's stringsdata
#   current; --no-build reuses the last one.
set -euo pipefail
cd "$(dirname "$0")/.."
# Its own derived data and no signing: works without a Team ID and leaves the signed Debug app alone.
L10N_DD="$PWD/DerivedData/l10n-check"

if [ "${1:-}" != "--no-build" ]; then
    log=$(mktemp -t check-localization)
    if ! { xcodegen -q && xcodebuild -project Hostdeck.xcodeproj -scheme Hostdeck -configuration Debug \
            -derivedDataPath "$L10N_DD" CODE_SIGNING_ALLOWED=NO build -skipPackagePluginValidation -quiet; } >"$log" 2>&1; then
        tail -n 40 "$log"
        echo "check-localization: the Debug build failed (log: $log)" >&2
        exit 1
    fi
    rm -f "$log"
fi

exec python3 -I - "$PWD" "$L10N_DD" <<'PY'
import glob, json, os, plistlib, re, subprocess, sys

root = sys.argv[1]
derived_data = sys.argv[2]
problems = []
UK_PLURAL_FORMS = ("one", "few", "many", "other")


def problem(text):
    problems.append(text)


def rel(path):
    return os.path.relpath(os.path.realpath(path), os.path.realpath(root))


# Format specifiers: %@, %lld, %1$@, %.1f, ... and %#@name@ (plural variables); %% is not one.
SPEC = re.compile(r"%(?:(\d+)\$)?(#@\w+@|[-+ #0']*\d*(?:\.\d+)?(?:hh|h|ll|l|q|L|z|t|j)?[@dDiuUxXoOfFeEgGaAcCsSp]|%)")


def specifiers(text):
    """Argument position -> conversion, e.g. {1: "lld", 2: "@"}."""
    result, next_position = {}, 1
    for match in SPEC.finditer(text):
        position, conversion = match.groups()
        if conversion == "%":
            continue
        conversion = re.sub(r"^[-+ #0']*\d*(?:\.\d+)?", "", conversion) if not conversion.startswith("#@") else conversion
        if position:
            result[int(position)] = conversion
        else:
            result[next_position] = conversion
            next_position += 1
    return result


# Texts that stay the same in Ukrainian; any other uk text equal to the English one with Latin letters
# in it (format specifiers aside) is taken for English copied over. Paths (/…, ~/…) stay as they are too.
SAME_IN_UKRAINIAN = {"Hostdeck", "OK", "SFTP", "FTP", "FTPS", "SSH", "example.com", "⌘T", "SSH Config"}
LATIN = re.compile("[A-Za-z]")


def check_text(where, key, english, ukrainian):
    if not ukrainian or not ukrainian.strip():
        problem(f"{where}: no Ukrainian text for “{key}”")
    elif specifiers(english) != specifiers(ukrainian):
        problem(f"{where}: “{key}”: the Ukrainian text “{ukrainian}” has other format specifiers than “{english}”")
    elif (ukrainian == english and LATIN.search(SPEC.sub("", ukrainian))
          and ukrainian not in SAME_IN_UKRAINIAN and not ukrainian.startswith(("/", "~/"))):
        problem(f"{where}: “{key}”: the Ukrainian text is the English one — translate it or add it to SAME_IN_UKRAINIAN")


def read_plist(path):
    """A .strings or .stringsdict file as a dict (plutil reads both formats)."""
    data = subprocess.run(["plutil", "-convert", "xml1", "-o", "-", path], capture_output=True, check=True).stdout
    return plistlib.loads(data)


# ---- Package: string tables and loc("…") calls ---------------------------------------------------------

def load_tables(target, language):
    """(strings, stringsdict) of a package target's language, or None when the .lproj is missing."""
    folder = f"{root}/Packages/HostdeckKit/Sources/{target}/Resources/{language}.lproj"
    if not os.path.isdir(folder):
        return None
    strings_path, plurals_path = f"{folder}/Localizable.strings", f"{folder}/Localizable.stringsdict"
    strings = read_plist(strings_path) if os.path.exists(strings_path) else {}
    plurals = read_plist(plurals_path) if os.path.exists(plurals_path) else {}
    return strings, plurals


def plural_forms(entry):
    """The variables of a .stringsdict entry: name -> {form: text}."""
    return {name: rule for name, rule in entry.items()
            if isinstance(rule, dict) and rule.get("NSStringFormatSpecTypeKey") == "NSStringPluralRuleType"}


def check_package_tables(target, english, ukrainian):
    where = f"{target} uk.lproj"
    en_strings, en_plurals = english
    uk_strings, uk_plurals = ukrainian
    for key, text in en_strings.items():
        if key not in uk_strings:
            problem(f"{where}: missing “{key}”")
        else:
            check_text(where, key, text, uk_strings[key])
    for key in uk_strings.keys() - en_strings.keys():
        problem(f"{where}: “{key}” is not in en.lproj")
    for key, entry in en_plurals.items():
        if key not in uk_plurals:
            problem(f"{where}: missing plural “{key}”")
            continue
        uk_entry = uk_plurals[key]
        # The words around the number are translated; what is filled in must be the same.
        if specifiers(uk_entry.get("NSStringLocalizedFormatKey", "")) != specifiers(entry.get("NSStringLocalizedFormatKey", "")):
            problem(f"{where}: plural “{key}” fills in other values than in en.lproj")
        for name, rule in plural_forms(entry).items():
            uk_rule = plural_forms(uk_entry).get(name, {})
            for form in UK_PLURAL_FORMS:
                check_text(f"{where} plural “{key}” [{form}]", key, rule.get("other", ""), uk_rule.get(form))
    for key in uk_plurals.keys() - en_plurals.keys():
        problem(f"{where}: plural “{key}” is not in en.lproj")


LOC_CALL = re.compile(r"(?<![\w.])loc\(\s*")


def parse_literal(source, start):
    """Parses the Swift string literal at source[start] (a "); returns (segments, end) where segments are
    text pieces (str) and interpolations (None), or (None, start) for a literal this scan cannot read."""
    if source.startswith('"""', start):
        return None, start
    escapes = {'"': '"', "\\": "\\", "n": "\n", "t": "\t", "r": "\r", "0": "\0", "'": "'"}
    segments, text, i = [], "", start + 1
    while i < len(source):
        char = source[i]
        if char == '"':
            segments.append(text)
            return segments, i + 1
        if char == "\n":
            return None, start
        if char != "\\":
            text += char
            i += 1
            continue
        nxt = source[i + 1]
        if nxt == "(":
            segments.append(text)
            segments.append(None)
            text, i = "", skip_interpolation(source, i + 2)
            if i < 0:
                return None, start
        elif nxt == "u":
            close = source.index("}", i)
            text += chr(int(source[i + 3:close], 16))
            i = close + 1
        elif nxt in escapes:
            text += escapes[nxt]
            i += 2
        else:
            return None, start
    return None, start


def skip_interpolation(source, i):
    """Index just after the ")" closing an interpolation whose body starts at i; -1 if unreadable."""
    depth = 1
    while i < len(source):
        char = source[i]
        if char == '"':
            segments, i = parse_literal(source, i)
            if segments is None:
                return -1
            continue
        if char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return -1


def candidate_keys(segments):
    """The keys a String.LocalizationValue literal can produce: an interpolated Int is %lld, anything
    else %@ (the scan does not know the types, so every combination is tried); a literal % is %%."""
    keys = [""]
    for segment in segments:
        if segment is None:
            keys = [key + spec for key in keys for spec in ("%lld", "%@")]
        else:
            keys = [key + segment.replace("%", "%%") for key in keys]
    return keys


def check_package():
    sources = f"{root}/Packages/HostdeckKit/Sources"
    for target in sorted(os.listdir(sources)):
        swift_files = sorted(glob.glob(f"{sources}/{target}/**/*.swift", recursive=True))
        english, ukrainian = load_tables(target, "en"), load_tables(target, "uk")
        calls = []
        for path in swift_files:
            source = open(path, encoding="utf-8").read()
            for match in LOC_CALL.finditer(source):
                if source[max(0, match.start() - 5):match.start()] == "func ":
                    continue
                line = source.count("\n", 0, match.start()) + 1
                segments = None
                if source.startswith('"', match.end()):
                    segments, _ = parse_literal(source, match.end())
                if segments is None:
                    problem(f"{rel(path)}:{line}: loc() takes something this check cannot read — pass a plain string literal")
                else:
                    calls.append((f"{rel(path)}:{line}", candidate_keys(segments)))
        if not calls:
            continue
        for language, tables in (("en", english), ("uk", ukrainian)):
            if tables is None:
                problem(f"{target}: no {language}.lproj, though its code calls loc()")
                continue
            known = tables[0].keys() | tables[1].keys()
            for where, keys in calls:
                if not any(key in known for key in keys):
                    problem(f"{where}: “{keys[-1]}” is not in {target}/Resources/{language}.lproj")
        if english is not None and ukrainian is not None:
            check_package_tables(target, english, ukrainian)


# ---- App: compiler-extracted keys and the string catalogs ----------------------------------------------

def app_keys():
    """table -> {key: "file:line"} from the newest .stringsdata of each App/ source file."""
    newest = {}
    pattern = f"{derived_data}/Build/Intermediates.noindex/Hostdeck.build/Debug/Hostdeck.build/Objects-normal/*/*.stringsdata"
    for path in glob.glob(pattern):
        data = json.load(open(path, encoding="utf-8"))
        source = os.path.realpath(data.get("source", ""))  # symlinked checkout paths (/tmp) compare equal
        if not source.startswith(f"{os.path.realpath(root)}/App/") or not os.path.exists(source):
            continue  # metadata files and stringsdata of deleted sources
        if source not in newest or os.path.getmtime(path) > os.path.getmtime(newest[source][0]):
            newest[source] = (path, data)
    if not newest:
        problem("no .stringsdata for App/ in DerivedData/l10n-check: build Debug with SWIFT_EMIT_LOC_STRINGS = YES")
    keys = {}
    for source, (_, data) in sorted(newest.items()):
        for table, items in data.get("tables", {}).items():
            for item in items:
                if item["key"]:
                    keys.setdefault(table, {}).setdefault(item["key"], f"{rel(source)}:{item['location']['startingLine']}")
    return keys


def check_catalog_entry(where, key, entry):
    localizations = entry.get("localizations", {})
    english = localizations.get("en", {})
    ukrainian = localizations.get("uk")
    if ukrainian is None:
        problem(f"{where}: “{key}” has no uk translation")
        return
    uk_plural = ukrainian.get("variations", {}).get("plural")
    en_plural = english.get("variations", {}).get("plural", {})
    if uk_plural is not None:
        source = en_plural.get("other", {}).get("stringUnit", {}).get("value", key)
        for form in UK_PLURAL_FORMS:
            unit = uk_plural.get(form, {}).get("stringUnit")
            if unit is None:
                problem(f"{where}: “{key}” has no uk plural form “{form}”")
                continue
            if unit.get("state") != "translated":
                problem(f"{where}: “{key}” uk [{form}] state is “{unit.get('state')}”, not “translated”")
            check_text(f"{where} [{form}]", key, source, unit.get("value"))
        return
    if en_plural:
        problem(f"{where}: “{key}” is a plural in English but not in uk")
        return
    unit = ukrainian.get("stringUnit")
    if unit is None:
        problem(f"{where}: “{key}” has no uk text")
        return
    if unit.get("state") != "translated":
        problem(f"{where}: “{key}” uk state is “{unit.get('state')}”, not “translated”")
    check_text(where, key, english.get("stringUnit", {}).get("value", key), unit.get("value"))


def check_app():
    catalogs = {os.path.basename(path)[:-len(".xcstrings")]: path
                for path in glob.glob(f"{root}/App/**/*.xcstrings", recursive=True)}
    for table, keys in sorted(app_keys().items()):
        if table not in catalogs:
            problem(f"no App/{table}.xcstrings for the keys of table “{table}” (e.g. {next(iter(keys.values()))})")
            continue
        strings = json.load(open(catalogs[table], encoding="utf-8"))["strings"]
        for key, where in sorted(keys.items()):
            if key not in strings:
                problem(f"{where}: “{key}” is not in {rel(catalogs[table])}")
    for path in sorted(catalogs.values()):
        for key, entry in sorted(json.load(open(path, encoding="utf-8"))["strings"].items()):
            if key:  # "" (e.g. Button("")) has nothing to translate
                check_catalog_entry(rel(path), key, entry)


# ---- No Cyrillic outside the translations ---------------------------------------------------------------

CYRILLIC = re.compile(r"[\u0400-\u04ff]")


def check_cyrillic():
    """Tracked and untracked files, not the git-ignored ones (stand keys, certificates)."""
    places = ["App", "Packages/HostdeckKit/Sources", "Packages/HostdeckKit/Tests", "scripts", "docker", "project.yml"]
    listed = subprocess.run(["git", "-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard",
                             "--", *places], capture_output=True, check=True).stdout
    for path in sorted(set(filter(None, listed.decode("utf-8").split("\0")))):
        if path.endswith(".xcstrings") or "/uk.lproj/" in path or not os.path.isfile(f"{root}/{path}"):
            continue
        data = open(f"{root}/{path}", "rb").read()
        if b"\0" in data:  # binary (PNG, ...): random bytes can look like Cyrillic
            continue
        text = data.decode("utf-8", errors="replace")
        for number, line in enumerate(text.splitlines(), 1):
            if CYRILLIC.search(line):
                problem(f"{path}:{number}: Cyrillic outside the translations: {line.strip()[:100]}")


check_package()
check_app()
check_cyrillic()
for text in problems:
    print(text)
if problems:
    print(f"check-localization: {len(problems)} problem(s)")
    sys.exit(1)
print("check-localization: OK")
PY
