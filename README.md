# LiveTranslate

A small Mac app that listens to the sound of a call (Teams, Meet, anything the Mac plays) and shows a running
English translation in a floating window. People speak Russian, you read English.

Everything runs on your Mac. No audio and no text is sent anywhere: there is no cloud API, no account, and the
app opens no network connection. The only download is the one-time install (models from Hugging Face).

## Requirements

- Mac with Apple Silicon, macOS 14.2 or newer
- About 2 GB of free disk space and 16 GB of RAM
- [Homebrew](https://brew.sh)
- Apple's developer tools: Xcode, or the Command Line Tools (`xcode-select --install`)

No audio driver (BlackHole, Loopback) is needed.

## Install

Open Terminal and run:

```bash
git clone https://github.com/ibro-makhmudov/live-translate.git && cd live-translate && ./install.sh
```

To update later: `git pull && ./install.sh` in that folder.

It installs `whisper-cpp` with Homebrew, downloads two speech models and a voice detector (about 1.6 GB),
builds the app and copies it to `~/Applications/LiveTranslate.app`. Running it again is safe; finished
downloads are not repeated.

## Run

```bash
open ~/Applications/LiveTranslate.app
```

or double-click LiveTranslate in `~/Applications`.

**First start:** macOS asks whether LiveTranslate may record system audio. Click **Allow**. If you miss the
prompt, or the window says "Only silence is arriving", turn it on by hand: System Settings > Privacy &
Security > Screen & System Audio Recording > System Audio Recording Only > LiveTranslate, then start the app
again. The app asks for audio only, not for screen recording.

A dark window appears at the bottom of the screen and stays above other windows, including full-screen ones.

- White text is a finished phrase. Grey text ending in "…" is a first guess for the phrase being spoken; it is
  replaced when the phrase ends.
- Drag the window anywhere; drag its edges to resize.
- The speech-bubble icon in the menu bar has the controls: Pause, model, spoken language, microphone, text
  size, the transcript file and Quit.

The app hears what the Mac plays, whatever the volume, also when the speakers are muted or you wear
headphones. Your own voice is not translated unless you turn on "Also translate my microphone" (macOS then
asks for microphone access). With loudspeakers the microphone also picks up the call, so use that option with
headphones.

## Transcript

Every finished phrase is appended with a time stamp to a text file in `~/Documents/LiveTranslate/`, one file
per start. Meeting content ends up in those files: delete them when you no longer need them.

## Speed and quality

Measured on a MacBook with M4 and 16 GB, Russian speech, December 2026:

| Model | Phrase finished to text on screen | Notes |
|---|---|---|
| medium (default) | 1.2 s on a quiet Mac; 1.0 to 3.4 s (median 1.3 s) live from a YouTube talk in Chrome with a dev stack running | fluent; sometimes wrong on names, numbers' units and negations |
| large-v3 | 2 s on a quiet Mac, 4 to 7 s on a busy one | clearly better on terms, numbers and negations; falls behind when the Mac is busy |

The grey first guess appears earlier, usually 1.5 to 2.5 s after someone starts a sentence. A phrase is cut at
a pause, or after 8 seconds when nobody pauses.

Switch models in the menu. The choice is remembered.

## Known limits

- **It is a rough guide, not a record.** Expect a wrong word in many lines and a wrong meaning now and then
  (a dropped "not", "15 seconds" for "15 minutes"). Team jargon borrowed from English ("апрув", "дейли") and
  people's names come out wrong. Ask before acting on anything important.
- **Uzbek is poor.** The Uzbek setting produces English that follows the topic at best and is often invented.
  Russian and Uzbek cannot be mixed automatically; you pick one in the menu.
- **Only English output.** Whisper translates into English and nothing else.
- **No speaker names.** The app does not know who is speaking.
- **Overlapping speech and loud background music** reduce quality.
- **A sentence without pauses** is cut after 8 seconds, which can split it in an awkward place.
- **After every rebuild** (`./install.sh` again) macOS asks for the audio permission once more, because the
  app is signed locally.
- Tested with browser audio (YouTube in Chrome). Teams and Meet use the same system audio path, but a real
  call has not been measured yet.
- Mac only. There is no Windows version.

## Options

The app accepts options after `--args`, for example a larger font and Uzbek:

```bash
open ~/Applications/LiveTranslate.app --args --font-size 24 --lang uz
```

| Option | Meaning |
|---|---|
| `--model medium\|large\|<path>` | model for this start |
| `--lang ru\|uz\|<code>` | spoken language (default `ru`) |
| `--mic` | also translate the microphone |
| `--no-partials` | show finished phrases only |
| `--greedy` | slightly faster, slightly worse decoding |
| `--transcript-dir <dir>` | where transcripts go |
| `--font-size <pt>` | text size |
| `--file <audio file>` | translate a file at real-time speed instead of system audio (for testing) |
| `--headless` | no window, print phrases to the terminal (with `--file`) |

## Troubleshooting

- **Nothing appears.** Check that sound is really playing, then check the permission (see "First start").
  The log is at `~/Library/Logs/LiveTranslate/live-translate.log`; the menu has "Show log file".
- **"Model file is missing".** Run `./install.sh` again.
- **Text falls behind.** Pick "Model: fast (medium)" in the menu and close heavy apps.

## Uninstall

```bash
rm -rf ~/Applications/LiveTranslate.app ~/Library/Application\ Support/LiveTranslate ~/Library/Logs/LiveTranslate
```

Transcripts in `~/Documents/LiveTranslate` are yours to keep or delete. `brew uninstall whisper-cpp` removes
the speech engine.

## How it works

1. A Core Audio process tap (macOS 14.2+) captures everything the Mac plays except the app itself.
2. The Silero voice detector cuts the stream into phrases at pauses. Audio without speech is dropped here,
   which keeps Whisper from inventing text during silence or music.
3. [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (Metal GPU) translates each phrase to English.
   `large-v3-turbo` is not offered: it was trained without translation data and answers in Russian.
4. The text goes to the window and to the transcript file.

Source: `Sources/LiveTranslate`. Build only: `scripts/build.sh`.
