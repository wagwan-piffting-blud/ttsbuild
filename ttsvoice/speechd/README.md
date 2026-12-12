# speech-dispatcher front end

`ttsvoice-speechd.py` (Python 3.8+, standard library only) makes any ttsvoice
engine's voices speech-dispatcher voices, through `sd_generic`. It runs
`<exe> --ttsvoice voices` and writes the module `<engine>-generic`:

- `GenericExecuteSynth` pipes the text into
  `<exe> --ttsvoice speak --voice $VOICE --rate $RATE --pitch $PITCH --volume $VOLUME --wav`
  and the WAV into `$PLAY_COMMAND` (paplay, aplay or `pw-play -`, whichever
  the audio output in use names; each reads stdin).
- speechd's -100..100 become rate and pitch -10..10 and volume 0..100,
  as integers (`Generic*Multiply`, `Generic*Add`, `Generic*ForceInteger`).
- One `AddVoice` per voice, filed under its base language in lower case
  (`en`, `fr`), with `MALE1`..`MALE3`, `FEMALE1`..`FEMALE3`, `CHILD_MALE` or
  `CHILD_FEMALE`. speechd lowercases the language a client sets (`fr-ca`)
  but defaults to `en-US`, and sd_generic matches a language exactly or by
  the part before the dash, so the base language is the one key every
  request finds. `GenericLanguage` marks each as UTF-8, and `DefaultVoice`
  is the engine's first voice.

The text cannot reach the shell as anything but text: `$DATA` sits in
single quotes, and sd_generic writes each `'` in it as `'\''`. The paths the
module names are single-quoted for bash and escaped for dotconf, and a path
with a `$` or a control character is refused rather than written.

```sh
ttsvoice-speechd.py config  [--voices DIR]... [--play CMD] EXE
ttsvoice-speechd.py install (--system | --user | --conf-dir DIR) [--voices DIR]... [--play CMD] EXE
ttsvoice-speechd.py uninstall (--system | --user | --conf-dir DIR) (--engine NAME | EXE)
```

`install` writes `<conf>/modules/<engine>-generic.conf`, `<conf>` being
`/etc/speech-dispatcher`, `~/.config/speech-dispatcher` or `DIR`. While a
speechd.conf has no `AddModule` line (Debian's has none) speech-dispatcher
loads every `*-generic.conf` in those folders by itself, and an `AddModule`
line would stop that for every other module; so `install` adds
`AddModule "<engine>-generic" "sd_generic" "<engine>-generic.conf"` only to
a speechd.conf that already lists its modules. Run it again after adding or
removing voices. `--play` replaces `$PLAY_COMMAND`, for tests.

## In an engine's packages

**.deb**, in the GUI's `tauri.conf.json` (paths relative to it; here for
`gui/` beside the `ttsbuild` submodule, and Ceps's productName):

```json
"linux": {
    "deb": {
        "recommends": ["python3"],
        "files": {
            "/usr/lib/Ceps/ttsvoice-speechd.py": "../ttsbuild/ttsvoice/speechd/ttsvoice-speechd.py"
        },
        "postInstallScript": "../ttsbuild/ttsvoice/speechd/deb/postinst",
        "preRemoveScript": "../ttsbuild/ttsvoice/speechd/deb/prerm"
    }
}
```

`deb/postinst` and `deb/prerm` are the same for every engine: they take the
package's executable (its file in `/usr/bin`) and its copy of
`ttsvoice-speechd.py` from `dpkg-query -L "$DPKG_MAINTSCRIPT_PACKAGE"`, run
`install --system` on configure and `uninstall --system` on remove, and
never fail the package.

**AppImage and standalone CLI**, per user:

```sh
python3 ttsvoice-speechd.py install --user ~/Applications/Ceps-voiceless_1.0.0_amd64.AppImage
python3 ttsvoice-speechd.py install --user ~/bin/cep6-linux-amd64
```

The module names the AppImage itself, which mounts on every sentence; it
needs `libfuse2` on the host.
