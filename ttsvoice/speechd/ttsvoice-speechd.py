#!/usr/bin/env python3
"""speech-dispatcher voices for any ttsvoice engine, through sd_generic.

    ttsvoice-speechd.py config  [--voices DIR]... [--play CMD] EXE
    ttsvoice-speechd.py install (--system | --user | --conf-dir DIR) [--voices DIR]... [--play CMD] EXE
    ttsvoice-speechd.py uninstall (--system | --user | --conf-dir DIR) (--engine NAME | EXE)

EXE is the engine's CLI or GUI executable (an AppImage too). `config` prints
the module config made from `EXE --ttsvoice voices`; `install` writes it as
<conf>/modules/<engine>-generic.conf, where <conf> is /etc/speech-dispatcher
(--system), ~/.config/speech-dispatcher (--user) or DIR, and registers the
module; `uninstall` takes both away again. Run `install` again after adding
or removing voices.

speech-dispatcher loads every *-generic.conf in those modules folders by
itself while its speechd.conf has no AddModule line (Debian's has none), and
an AddModule line would end that for every other module. So an AddModule line
is added only to a speechd.conf that already lists its modules. For --user,
when ~/.config/speech-dispatcher/speechd.conf does not exist and the system's
lists its modules, the system's is copied there first, as spd-conf does.

--play replaces $PLAY_COMMAND (sd_generic's player for the audio output in
use, reading the WAV from stdin), for example with a command that keeps the
WAV instead of playing it.
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

ENGINE_RE = re.compile(r"[a-z0-9-]+")
ID_RE = re.compile(r"[A-Za-z0-9._-]{1,64}")
LANG_RE = re.compile(r"[A-Za-z]{2,3}(-[A-Za-z0-9]{1,8})*")
ADDMODULE_RE = re.compile(r"^\s*AddModule\s", re.IGNORECASE)
# dotconf (speechd's config parser) reads at most this many bytes per value
DOTCONF_MAX = 4000
MARK = "# ttsvoice-speechd"


class Fail(Exception):
    pass


def shell_quote(s):
    """s as one bash word: single quotes, which nothing inside can end."""
    return "'" + s.replace("'", "'\\''") + "'"


def dotconf_str(s):
    """s as a double-quoted dotconf value. dotconf takes a backslash before
    any character as that character, and expands ${NAME} even when escaped,
    which plain() rules out beforehand."""
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def plain(what, s):
    """Refuse what would be read as something else on its way to bash:
    `$` (dotconf's ${NAME}, sd_generic's $DATA, $VOICE, ...) and control
    characters (dotconf is line based)."""
    if "$" in s or any(ord(c) < 0x20 or ord(c) == 0x7F for c in s):
        raise Fail(f"{what} {s!r} has a $ or a control character, which cannot pass through speechd's config")
    return s


def run_voices(exe, voices_dirs):
    cmd = [exe, "--ttsvoice", "voices"]
    for d in voices_dirs:
        cmd += ["--voices", d]
    try:
        p = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise Fail(f"cannot run {exe}: {e}")
    if p.returncode != 0:
        raise Fail(f"{exe} --ttsvoice voices exited {p.returncode}: {p.stderr.decode('utf-8', 'replace').strip()}")
    try:
        doc = json.loads(p.stdout.decode("utf-8"))
    except ValueError as e:
        raise Fail(f"{exe} --ttsvoice voices did not write JSON: {e}")
    if doc.get("protocol") != 1:
        raise Fail(f"{exe} speaks ttsvoice protocol {doc.get('protocol')!r}, not 1")
    engine = doc.get("engine")
    if not isinstance(engine, str) or not ENGINE_RE.fullmatch(engine):
        raise Fail(f"{exe} gave a bad engine name {engine!r}")
    good = []
    for v in doc.get("voices") or []:
        vid, lang = v.get("id"), v.get("lang")
        if not (isinstance(vid, str) and ID_RE.fullmatch(vid) and isinstance(lang, str) and LANG_RE.fullmatch(lang)):
            print(f"skipping voice {vid!r}: bad id or language {lang!r}", file=sys.stderr)
            continue
        good.append(v)
    doc["voices"] = good
    return doc


def speechd_lang(tag):
    """The key a voice is filed under: its base language, lowercased. speechd
    lowercases the language a client sets (fr-ca) but defaults to en-US, and
    sd_generic matches either exactly or, failing that, by the part before
    the dash, so only the base language matches every form of a request."""
    return tag.split("-")[0].lower()


def slots(voices):
    """(language, symbolic name, id) per voice. sd_generic has three adult
    slots per gender and one child slot per gender for each language, and
    registers no voice without one: later voices reuse the last slot, and
    are listed first so the first three keep theirs."""
    used = {}
    first, rest = [], []
    for v in voices:
        lang = speechd_lang(v["lang"])
        female = v.get("gender") == "female"
        if v.get("age") == "child":
            names = ["CHILD_FEMALE"] if female else ["CHILD_MALE"]
        else:
            names = ["FEMALE1", "FEMALE2", "FEMALE3"] if female else ["MALE1", "MALE2", "MALE3"]
        key = (lang, names[0])
        n = used.get(key, 0)
        used[key] = n + 1
        if n < len(names):
            first.append((lang, names[n], v["id"]))
        else:
            rest.append((lang, names[-1], v["id"]))
    return rest + first


def module_config(doc, exe, voices_dirs, play):
    engine, vs = doc["engine"], doc["voices"]
    if not vs:
        raise Fail(f"{exe} lists no voices")
    args = " ".join(f"--voices {shell_quote(plain('voices folder', d))}" for d in voices_dirs)
    player = plain("--play", play) if play is not None else "$PLAY_COMMAND"
    # $DATA stays in single quotes: sd_generic writes each ' in the text as
    # '\'' and nothing else is special there, so no text leaves the quotes.
    synth = (f"printf %s '$DATA' | {shell_quote(plain('executable', exe))} --ttsvoice speak"
             f" --voice '$VOICE' --rate $RATE --pitch $PITCH --volume $VOLUME --wav"
             f"{' ' + args if args else ''} | {player}")
    if len(synth.encode("utf-8")) > DOTCONF_MAX:
        raise Fail("the command is too long for speechd's config; use shorter paths")
    langs = []
    for v in vs:
        if speechd_lang(v["lang"]) not in langs:
            langs.append(speechd_lang(v["lang"]))
    name = f"{engine}-generic"
    out = [
        f"# {name}: {doc.get('product', engine)} {doc.get('version', '')} voices for speech-dispatcher's sd_generic.",
        f"# Written by ttsvoice-speechd.py from {exe} --ttsvoice voices on {time.strftime('%Y-%m-%d')};",
        "# run it again after adding or removing voices rather than editing this.",
        f'# Loaded by itself, or with: AddModule "{name}" "sd_generic" "{name}.conf"',
        "",
        f"GenericExecuteSynth {dotconf_str(synth)}",
        "",
        # speechd runs `type <this>` through a shell to see that it exists
        f"GenericCmdDependency {dotconf_str(shell_quote(exe))}",
        "",
        "# speechd's -100..100 to the protocol's rate and pitch -10..10, volume 0..100",
        "GenericRateAdd 0",
        "GenericRateMultiply 10",
        "GenericRateForceInteger 1",
        "GenericPitchAdd 0",
        "GenericPitchMultiply 10",
        "GenericPitchForceInteger 1",
        "GenericVolumeAdd 50",
        "GenericVolumeMultiply 50",
        "GenericVolumeForceInteger 1",
        "",
        "# the engine reads UTF-8; text in a language listed here is not recoded to Latin-1",
    ]
    out += [f'GenericLanguage "{lang}" "{lang}" "utf-8"' for lang in langs]
    out.append("")
    out += [f'AddVoice "{lang}" "{sym}" "{vid}"' for lang, sym, vid in slots(vs)]
    out += ["", f'DefaultVoice "{vs[0]["id"]}"', ""]
    return name, "\n".join(out)


def conf_dirs(a):
    """(the speechd config folder to write in, the one speechd falls back to
    when that has no speechd.conf, or None)."""
    if a.system:
        return "/etc/speech-dispatcher", None
    if a.user:
        base = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
        return os.path.join(base, "speech-dispatcher"), "/etc/speech-dispatcher"
    return os.path.abspath(a.conf_dir), None


def write_atomic(path, text):
    d = os.path.dirname(path)
    os.makedirs(d, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".ttsvoice-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def read_lines(path):
    with open(path, encoding="utf-8", errors="surrogateescape") as f:
        return f.read().splitlines()


def addmodule_line(name):
    return f'AddModule "{name}" "sd_generic" "{name}.conf"  {MARK}'


def register(conf, fallback, name):
    speechd = os.path.join(conf, "speechd.conf")
    have = os.path.isfile(speechd)
    source = speechd if have else (os.path.join(fallback, "speechd.conf") if fallback else None)
    lines = read_lines(source) if source and os.path.isfile(source) else []
    listed = [l for l in lines if ADDMODULE_RE.match(l)]
    if not listed:
        return f"speech-dispatcher finds {name} by itself ({source or speechd} has no AddModule line)"
    if any(re.match(rf'^\s*AddModule\s+"?{re.escape(name)}"?\s', l, re.IGNORECASE) for l in listed):
        return f"{speechd} already has AddModule {name}"
    if not have:
        os.makedirs(conf, exist_ok=True)
        shutil.copyfile(source, speechd)
        print(f"copied {source} to {speechd}: it lists its modules, so {name} has to be listed too",
              file=sys.stderr)
        lines = read_lines(speechd)
    # after the last AddModule line, so a DefaultModule further down still names a loaded module
    at = max(i for i, l in enumerate(lines) if ADDMODULE_RE.match(l)) + 1
    lines.insert(at, addmodule_line(name))
    write_atomic(speechd, "\n".join(lines) + "\n")
    return f"added AddModule {name} to {speechd}"


def unregister(conf, name):
    speechd = os.path.join(conf, "speechd.conf")
    if not os.path.isfile(speechd):
        return
    lines = read_lines(speechd)
    kept = [l for l in lines if l.strip() != addmodule_line(name)]
    if len(kept) != len(lines):
        write_atomic(speechd, "\n".join(kept) + "\n")
        print(f"removed AddModule {name} from {speechd}")


def module_path(conf, name):
    return os.path.join(conf, "modules", f"{name}.conf")


def executable(path):
    exe = os.path.abspath(path)
    if not (os.path.isfile(exe) and os.access(exe, os.X_OK)):
        raise Fail(f"{exe} is not an executable file")
    return exe


def main():
    ap = argparse.ArgumentParser(description="speech-dispatcher voices for a ttsvoice engine (sd_generic).")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for c in ("config", "install", "uninstall"):
        p = sub.add_parser(c)
        if c != "config":
            where = p.add_mutually_exclusive_group(required=True)
            where.add_argument("--system", action="store_true", help="/etc/speech-dispatcher")
            where.add_argument("--user", action="store_true", help="~/.config/speech-dispatcher")
            where.add_argument("--conf-dir", help="this speechd config folder (speech-dispatcher -C)")
        if c == "uninstall":
            p.add_argument("--engine", help="the engine's name, when EXE is gone")
            p.add_argument("exe", nargs="?")
        else:
            p.add_argument("--voices", action="append", default=[], help="passed to every engine command")
            p.add_argument("--play", help="the player command instead of $PLAY_COMMAND")
            p.add_argument("exe")
    a = ap.parse_args()

    try:
        if a.cmd == "uninstall":
            if a.engine:
                engine = a.engine
            elif a.exe:
                engine = run_voices(executable(a.exe), [])["engine"]
            else:
                raise Fail("give EXE or --engine")
            if not ENGINE_RE.fullmatch(engine):
                raise Fail(f"bad engine name {engine!r}")
            conf, _ = conf_dirs(a)
            name = f"{engine}-generic"
            unregister(conf, name)
            path = module_path(conf, name)
            if os.path.exists(path):
                os.unlink(path)
                print(f"removed {path}")
            return 0

        exe = executable(a.exe)
        dirs = [os.path.abspath(d) for d in a.voices]
        if a.cmd == "install" and a.system and not os.path.isdir("/etc/speech-dispatcher"):
            print("speech-dispatcher is not installed: nothing to do")
            return 0
        doc = run_voices(exe, dirs)
        if a.cmd == "config":
            sys.stdout.write(module_config(doc, exe, dirs, a.play)[1])
            return 0

        conf, fallback = conf_dirs(a)
        name = f"{doc['engine']}-generic"
        path = module_path(conf, name)
        if not doc["voices"]:
            # sd_generic will not start without a voice
            if os.path.exists(path):
                os.unlink(path)
            unregister(conf, name)
            print(f"{exe} lists no voices: {name} not installed")
            return 0
        _, text = module_config(doc, exe, dirs, a.play)
        write_atomic(path, text)
        print(f"wrote {path}: {len(doc['voices'])} voices ({', '.join(v['id'] for v in doc['voices'])})")
        print(register(conf, fallback, name))
        return 0
    except Fail as e:
        print(f"ttsvoice-speechd: {e}", file=sys.stderr)
        return 1
    except OSError as e:
        print(f"ttsvoice-speechd: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
