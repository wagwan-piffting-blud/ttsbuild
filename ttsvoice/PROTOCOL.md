# ttsvoice: one engine, three system speech APIs

Every engine's CLI and GUI executables answer `--ttsvoice` as their first
argument. The shared front ends in this folder drive an engine through it and
nothing else, so none of them links engine code:

| Front end                                         | Platform  | Folder     | Uses           |
|---------------------------------------------------|-----------|------------|----------------|
| SAPI 5 TTS engine DLL, x86 and x64                | Windows   | `sapi/`    | `serve`        |
| AVSpeechSynthesisProviderAudioUnit app extension  | macOS 13+ | `macos/`   | `serve`        |
| speech-dispatcher `sd_generic` module             | Linux     | `speechd/` | `speak --wav`  |

`conformance.py` checks an engine against this document:

    python3 -I ttsvoice/conformance.py -- dist/dectalk-linux-amd64
    python3 -I ttsvoice/conformance.py -- wine dist/dectalk-windows-x86.exe
    python3 -I ttsvoice/conformance.py -- qemu-arm-static -cpu cortex-a7 dist/dectalk-linux-armv7

## Invocation

`argv[1]` is exactly `--ttsvoice` and `argv[2]` is the command: `voices`,
`speak` or `serve`. Anything else is a usage error: a message on stderr, exit 2.

Every command takes `--voices <dir>`, repeatable: folders searched for voices
before the engine's own default places. A front end passes the same folders
to every command, so a voice id found by `voices` resolves in `speak` and
`serve`.

The GUI checks for `--ttsvoice` before it starts any window or webview, as it
already does for `--render`, and on Windows opens no console.

## voices

    <exe> --ttsvoice voices [--voices <dir>]...

Writes one JSON object, UTF-8, followed by a newline, and exits 0. An empty
`voices` list is not an error.

```json
{
    "protocol": 1,
    "engine": "dectalk",
    "product": "DECTalk",
    "version": "2026.12.10",
    "vendor": "wagwan-piffting-blud",
    "voices": [
        {
            "id": "paul",
            "name": "Paul",
            "lang": "en-US",
            "gender": "male",
            "age": "adult",
            "sample_rate": 11025,
            "source": "built-in"
        }
    ]
}
```

| Field          | Meaning                                                                                       |
|----------------|-----------------------------------------------------------------------------------------------|
| `protocol`     | `1`                                                                                           |
| `engine`       | The CLI's base name, `[a-z0-9-]+`. Front ends build registry keys, bundle ids and module names from it. |
| `product`      | The GUI's `productName`                                                                       |
| `version`      | Free text                                                                                     |
| `vendor`       | Free text; SAPI shows it as the voice's Vendor                                                 |
| `id`           | `[A-Za-z0-9._-]{1,64}`, unique in the list, and the same on every run for the same voice files and `--voices` folders |
| `name`         | Display name, unique in the list                                                              |
| `lang`         | BCP 47 tag                                                                                    |
| `gender`       | `male`, `female` or `neutral`                                                                 |
| `age`          | `child`, `teen`, `adult` or `senior`                                                          |
| `sample_rate`  | Hz, 8000 to 96000: what `speak` and `serve` produce for this voice                            |
| `source`       | `built-in`, or the absolute path of the folder the voice's files were found in                |

Built-in voices come first, then discovered ones. The first voice is the
engine's default. A voice found in several folders, the same files each time,
may be listed once; its id then names no folder, so it stays valid if one
copy moves.

## speak

    <exe> --ttsvoice speak --voice <id> [--rate R] [--pitch P] [--volume V] [--wav] [--voices <dir>]...

Reads UTF-8 text from stdin to EOF. Writes 16-bit little-endian mono PCM at
the voice's `sample_rate` to stdout, or with `--wav` a RIFF WAVE file (PCM
format 1, 16-bit, mono) whose sizes match its data. Exit 0 on success; on
failure a message on stderr and exit 1; exit 2 for bad usage. Empty or
all-whitespace text writes no samples (a WAV with no data) and exits 0.

## serve

    <exe> --ttsvoice serve [--voices <dir>]...

Runs until stdin reaches EOF or a `quit` line, then exits 0.

A request is one ASCII header line, then exactly `nbytes` bytes of UTF-8 text:

    speak <id> <rate> <pitch> <volume> <nbytes>\n

The reply is a sequence of frames, `[kind: u8][len: u32 LE][len bytes]`:

| Kind | Length    | Payload                                                       |
|------|-----------|---------------------------------------------------------------|
| `F`  | 4         | `u32 LE` sample rate; the first frame of a successful reply   |
| `A`  | even, > 0 | 16-bit little-endian mono PCM; zero or more                   |
| `E`  | 0         | The request is finished                                       |
| `X`  | any       | UTF-8 error message; the request is finished, with no `E`     |

- stdout carries frames only; logs and warnings go to stderr. Flush after `E` and `X`.
- After `X` the server reads the next request. A header it cannot parse ends the
  stream: `X`, then exit 1.
- A fault inside the engine may end the server without an `X` (stdout reaches
  EOF). A front end treats that as an error for the request in flight and
  starts a new server for the next one.
- Each request names its voice. The server keeps the last voice open and opens
  another only when a request names a different one.
- An engine that renders incrementally sends `A` frames as the audio is made.
  One that renders a whole utterance at once sends it in frames of at most 64 KiB.
- The samples of a `serve` reply equal those of `speak` for the same voice,
  parameters and text.

## Parameters

All three are integers. Out-of-range values are clamped, never an error. An engine whose speed or
pitch range is narrower than the scale clamps at its own limits.

| Name     | Range        | Default | Meaning                                                                    |
|----------|--------------|---------|----------------------------------------------------------------------------|
| `rate`   | -10 to 10    | 0       | Speed times 3^(rate/10) of the voice's normal speed (SAPI's scale)          |
| `pitch`  | -10 to 10    | 0       | Base pitch times 2^(pitch/20); an engine without pitch control ignores it  |
| `volume` | 0 to 100     | 100     | Gain volume/100 on the samples, or the engine's own exactly equivalent control |

Text is plain. The front ends strip SAPI XML and SSML before sending it.
Whether an engine honors its own inline syntax (DECtalk `[:np]`, Loquendo
`\` tags) is the engine's choice; its README says which.
