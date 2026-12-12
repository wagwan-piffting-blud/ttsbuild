#!/usr/bin/env python3
"""Checks an engine's --ttsvoice commands against PROTOCOL.md.

usage: conformance.py [--voices DIR]... [--max-voices N | --all] [--timeout S]
                      [--keep DIR] -- <command...>

<command...> runs the engine: a path, or a runner and a path
(wine dist/x.exe, qemu-arm-static -cpu cortex-a7 dist/x).
"""

import argparse
import json
import os
import queue
import re
import struct
import subprocess
import sys
import tempfile
import threading
import time

TEXT = "Hello, this is a test of the system voice."
TEXT_UTF8 = "Café, déjà vu: naïve résumés at 42 °C."
ID_RE = re.compile(r"[A-Za-z0-9._-]{1,64}")
ENGINE_RE = re.compile(r"[a-z0-9-]+")
GENDERS = {"male", "female", "neutral"}
AGES = {"child", "teen", "adult", "senior"}


class Fail(Exception):
    pass


class Checker:
    def __init__(self, cmd, voices_dirs, timeout):
        self.cmd = cmd
        self.extra = [a for d in voices_dirs for a in ("--voices", d)]
        self.timeout = timeout
        self.failed = 0

    def run(self, args, text=b""):
        t = time.monotonic()
        p = subprocess.run(self.cmd + ["--ttsvoice"] + args, input=text,
                           capture_output=True, timeout=self.timeout)
        return p.returncode, p.stdout, p.stderr.decode("utf-8", "replace").strip(), time.monotonic() - t

    def check(self, name, fn):
        t = time.monotonic()
        try:
            note = fn()
            print(f"ok    {name} ({time.monotonic() - t:.1f} s){': ' + note if note else ''}")
            return True
        except Fail as e:
            print(f"FAIL  {name}: {e}")
        except subprocess.TimeoutExpired:
            print(f"FAIL  {name}: no answer in {self.timeout} s")
        except Exception as e:
            print(f"FAIL  {name}: {type(e).__name__}: {e}")
        self.failed += 1
        return False


def require(cond, msg):
    if not cond:
        raise Fail(msg)


def is_abs(p):
    return p.startswith("/") or re.match(r"^[A-Za-z]:[\\/]", p) is not None


def samples(pcm):
    return struct.unpack(f"<{len(pcm) // 2}h", pcm[: len(pcm) // 2 * 2])


def peak(pcm):
    return max((abs(s) for s in samples(pcm)), default=0)


def parse_wav(b):
    require(len(b) >= 12 and b[:4] == b"RIFF" and b[8:12] == b"WAVE", "not a RIFF WAVE")
    require(struct.unpack("<I", b[4:8])[0] == len(b) - 8, "RIFF size does not match the file")
    pos, fmt, data = 12, None, None
    while pos + 8 <= len(b):
        cid, size = b[pos:pos + 4], struct.unpack("<I", b[pos + 4:pos + 8])[0]
        body = b[pos + 8:pos + 8 + size]
        require(len(body) == size, f"chunk {cid!r} runs past the end")
        if cid == b"fmt ":
            fmt = struct.unpack("<HHIIHH", body[:16])
        elif cid == b"data":
            data = body
        pos += 8 + size + (size & 1)
    require(fmt is not None and data is not None, "no fmt or data chunk")
    tag, channels, rate, _, _, bits = fmt
    require((tag, channels, bits) == (1, 1, 16), f"format {tag}, {channels} channels, {bits} bits; want 1, 1, 16")
    return rate, data


def check_voices_doc(doc):
    require(doc.get("protocol") == 1, "protocol is not 1")
    require(isinstance(doc.get("engine"), str) and ENGINE_RE.fullmatch(doc["engine"]), "bad engine")
    for k in ("product", "version", "vendor"):
        require(isinstance(doc.get(k), str) and doc[k], f"missing {k}")
    vs = doc.get("voices")
    require(isinstance(vs, list), "voices is not a list")
    ids, names = set(), set()
    seen_discovered = False
    for v in vs:
        vid = v.get("id")
        require(isinstance(vid, str) and ID_RE.fullmatch(vid), f"bad id {vid!r}")
        require(vid not in ids, f"id {vid} twice")
        ids.add(vid)
        require(isinstance(v.get("name"), str) and v["name"], f"{vid}: no name")
        require(v["name"] not in names, f"name {v['name']} twice")
        names.add(v["name"])
        require(isinstance(v.get("lang"), str) and re.fullmatch(r"[A-Za-z]{2,3}(-[A-Za-z0-9]{1,8})*", v["lang"]),
                f"{vid}: bad lang {v.get('lang')!r}")
        require(v.get("gender") in GENDERS, f"{vid}: bad gender {v.get('gender')!r}")
        require(v.get("age") in AGES, f"{vid}: bad age {v.get('age')!r}")
        sr = v.get("sample_rate")
        require(isinstance(sr, int) and 8000 <= sr <= 96000, f"{vid}: bad sample_rate {sr!r}")
        src = v.get("source")
        require(src == "built-in" or (isinstance(src, str) and is_abs(src)), f"{vid}: bad source {src!r}")
        if src != "built-in":
            seen_discovered = True
        require(not (seen_discovered and src == "built-in"), f"{vid}: built-in voice after a discovered one")


class Server:
    def __init__(self, ck):
        self.log = tempfile.TemporaryFile()
        self.p = subprocess.Popen(ck.cmd + ["--ttsvoice", "serve"] + ck.extra,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log)
        self.q = queue.Queue()
        self.timeout = ck.timeout
        threading.Thread(target=self.reader, daemon=True).start()

    def reader(self):
        out = self.p.stdout
        try:
            while True:
                head = out.read(5)
                if len(head) < 5:
                    self.q.put(("eof", bytes(head)))
                    return
                kind, n = chr(head[0]), struct.unpack("<I", head[1:])[0]
                body = out.read(n)
                if len(body) < n:
                    self.q.put(("eof", b""))
                    return
                self.q.put((kind, body))
        except Exception as e:
            self.q.put(("eof", str(e).encode()))

    def frame(self):
        try:
            return self.q.get(timeout=self.timeout)
        except queue.Empty:
            raise Fail(f"no frame in {self.timeout} s")

    def send(self, line, text=b""):
        self.p.stdin.write(line.encode() + text)
        self.p.stdin.flush()

    def speak(self, vid, rate, pitch, volume, text):
        b = text.encode("utf-8")
        self.send(f"speak {vid} {rate} {pitch} {volume} {len(b)}\n", b)
        kind, body = self.frame()
        if kind == "X":
            return None, body.decode("utf-8", "replace")
        require(kind == "F" and len(body) == 4, f"first frame {kind!r} ({len(body)} bytes), want F")
        sr = struct.unpack("<I", body)[0]
        pcm = bytearray()
        while True:
            kind, body = self.frame()
            if kind == "A":
                require(len(body) > 0 and len(body) % 2 == 0, f"A frame of {len(body)} bytes")
                pcm += body
            elif kind == "E":
                require(len(body) == 0, "E frame with a payload")
                return (sr, bytes(pcm)), None
            elif kind == "X":
                raise Fail(f"X after audio: {body.decode('utf-8', 'replace')}")
            else:
                raise Fail(f"frame {kind!r} inside a reply{self.stderr_tail()}")

    def stderr_tail(self):
        self.log.seek(0)
        t = self.log.read().decode("utf-8", "replace").strip()
        return f"; stderr: {t[-400:]}" if t else ""

    def quit(self):
        self.send("quit\n")
        rc = self.p.wait(timeout=self.timeout)
        require(rc == 0, f"quit exited {rc}")


def main():
    ap = argparse.ArgumentParser(description="Check an engine against ttsvoice/PROTOCOL.md.")
    ap.add_argument("--voices", action="append", default=[], help="passed to every command")
    ap.add_argument("--max-voices", type=int, default=3, help="voices to speak with (default 3)")
    ap.add_argument("--all", action="store_true", help="speak with every voice")
    ap.add_argument("--timeout", type=float, default=120.0, help="seconds per command (default 120)")
    ap.add_argument("--keep", help="write each voice's WAV here")
    ap.add_argument("cmd", nargs=argparse.REMAINDER)
    a = ap.parse_args()
    cmd = a.cmd[1:] if a.cmd[:1] == ["--"] else a.cmd
    if not cmd:
        ap.error("give the engine command after --")

    if os.path.basename(cmd[0]).startswith("wine"):
        for c in (["wineserver", "-p"], [cmd[0], "cmd", "/c", "exit"]):
            subprocess.run(c, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    ck = Checker(cmd, a.voices, a.timeout)
    doc = {}

    def voices():
        nonlocal doc
        rc, out, err, secs = ck.run(["voices"] + ck.extra)
        require(rc == 0, f"exit {rc}: {err}")
        require(out.endswith(b"\n"), "output does not end with a newline")
        doc = json.loads(out.decode("utf-8"))
        check_voices_doc(doc)
        ids = [v["id"] for v in doc["voices"]]
        return f"{doc['engine']} {doc['version']}: {len(ids)} voices ({', '.join(ids[:12])}{', ...' if len(ids) > 12 else ''})"

    if not ck.check("voices", voices):
        sys.exit(1)
    vs = doc["voices"]
    if not vs:
        print("no voices: nothing more to check")
        sys.exit(1 if ck.failed else 0)

    def usage():
        rc, _, _, _ = ck.run(["no-such-command"])
        require(rc == 2, f"exit {rc}, want 2")

    def unknown_voice():
        rc, out, _, _ = ck.run(["speak", "--voice", "no-such-voice-0"] + ck.extra, TEXT.encode())
        require(rc == 1, f"exit {rc}, want 1")
        require(not out, "wrote audio anyway")

    ck.check("usage error exits 2", usage)
    ck.check("unknown voice exits 1", unknown_voice)

    picked = vs if a.all else vs[: max(1, a.max_voices)]
    spoken = {}
    for v in picked:
        vid, sr = v["id"], v["sample_rate"]

        def raw(vid=vid, sr=sr):
            rc, out, err, _ = ck.run(["speak", "--voice", vid] + ck.extra, TEXT.encode())
            require(rc == 0, f"exit {rc}: {err}")
            require(len(out) % 2 == 0, "odd byte count")
            secs = len(out) / 2 / sr
            require(secs >= 0.5, f"{secs:.2f} s of audio for a sentence")
            require(peak(out) > 0, "all silence")
            spoken[vid] = out
            return f"{secs:.2f} s, peak {peak(out)}"

        def wav(vid=vid, sr=sr):
            rc, out, err, _ = ck.run(["speak", "--voice", vid, "--wav"] + ck.extra, TEXT.encode())
            require(rc == 0, f"exit {rc}: {err}")
            rate, data = parse_wav(out)
            require(rate == sr, f"WAV says {rate} Hz, voices says {sr}")
            if vid in spoken:
                require(data == spoken[vid], "WAV data differs from the raw samples")
            if a.keep:
                os.makedirs(a.keep, exist_ok=True)
                with open(os.path.join(a.keep, f"{vid}.wav"), "wb") as f:
                    f.write(out)

        def utf8(vid=vid):
            rc, out, err, _ = ck.run(["speak", "--voice", vid] + ck.extra, TEXT_UTF8.encode())
            require(rc == 0, f"exit {rc}: {err}")
            require(len(out) > 0, "no audio")

        ck.check(f"speak {vid}", raw)
        ck.check(f"speak {vid} --wav", wav)
        ck.check(f"speak {vid} UTF-8", utf8)

    v0 = vs[0]

    def empty():
        rc, out, err, _ = ck.run(["speak", "--voice", v0["id"]] + ck.extra, b" \n")
        require(rc == 0, f"exit {rc}: {err}")
        require(out == b"", f"{len(out)} bytes for blank text")
        rc, out, err, _ = ck.run(["speak", "--voice", v0["id"], "--wav"] + ck.extra, b"")
        require(rc == 0, f"--wav: exit {rc}: {err}")
        require(parse_wav(out)[1] == b"", "--wav: data for blank text")

    def rate():
        n = {}
        for r in (-10, 0, 10):
            rc, out, err, _ = ck.run(["speak", "--voice", v0["id"], "--rate", str(r)] + ck.extra, TEXT.encode())
            require(rc == 0, f"--rate {r}: exit {rc}: {err}")
            n[r] = len(out)
        require(n[10] < 0.8 * n[0], f"--rate 10 is {n[10] / n[0]:.2f} of rate 0's length")
        require(n[-10] > 1.2 * n[0], f"--rate -10 is {n[-10] / n[0]:.2f} of rate 0's length")
        return f"lengths {n[-10] / n[0]:.2f} / 1 / {n[10] / n[0]:.2f}"

    def volume():
        p = {}
        for vol in (0, 50, 100):
            rc, out, err, _ = ck.run(["speak", "--voice", v0["id"], "--volume", str(vol)] + ck.extra, TEXT.encode())
            require(rc == 0, f"--volume {vol}: exit {rc}: {err}")
            p[vol] = peak(out)
        require(p[100] > 0, "silent at 100")
        require(p[0] <= 0.01 * p[100], f"--volume 0 peaks at {p[0]} of {p[100]}")
        require(0.35 <= p[50] / p[100] <= 0.65, f"--volume 50 peaks at {p[50] / p[100]:.2f} of 100's")
        return f"peaks {p[0]} / {p[50]} / {p[100]}"

    ck.check("blank text", empty)
    ck.check("rate", rate)
    ck.check("volume", volume)

    def serve():
        s = Server(ck)
        try:
            notes = []
            for v in picked:
                got, err = s.speak(v["id"], 0, 0, 100, TEXT)
                require(got is not None, f"{v['id']}: X {err}{s.stderr_tail()}")
                sr, pcm = got
                require(sr == v["sample_rate"], f"{v['id']}: F says {sr} Hz, voices says {v['sample_rate']}")
                if v["id"] in spoken:
                    require(pcm == spoken[v["id"]], f"{v['id']}: samples differ from speak's")
                notes.append(v["id"])
            got, err = s.speak("no-such-voice-0", 0, 0, 100, TEXT)
            require(got is None and err, "unknown voice: no X")
            got, err = s.speak(v0["id"], 0, 0, 100, "")
            require(got is not None and got[1] == b"", f"blank text: {err or 'audio'}")
            got, err = s.speak(v0["id"], 5, 0, 100, TEXT_UTF8)
            require(got is not None and got[1], f"UTF-8 at rate 5: {err or 'no audio'}")
            got, err = s.speak(v0["id"], 0, 0, 100, TEXT)
            require(got is not None and (v0["id"] not in spoken or got[1] == spoken[v0["id"]]),
                    "the same request again gives other samples")
            s.quit()
            return f"{len(notes)} voices, an error, blank text, UTF-8, a repeat"
        finally:
            if s.p.poll() is None:
                s.p.kill()

    ck.check("serve", serve)

    print("all passed" if not ck.failed else f"{ck.failed} failed")
    sys.exit(1 if ck.failed else 0)


if __name__ == "__main__":
    main()
