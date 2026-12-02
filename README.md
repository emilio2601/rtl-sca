# rtl-sca

A command-line tool to detect, demodulate, and play back FM broadcast **subcarriers**
(SCA) from an RTL-SDR or Airspy HF+. Written in Zig.

FM broadcast MPX contains the audible stereo program from 0–53 kHz and may also carry
narrowband audio subcarriers at **67 kHz** or **92 kHz** for services such as radio
reading and background music. `rtl-sca` scans the MPX, demodulates the main program or
a selected FM/AM subcarrier, and plays or records the result.

## What it does

- **`scan`** surveys a station's MPX baseband — pilot, subcarrier slots, modulation
  (FM / AM-DSB / data), bandwidth, and SNR.
- **`play`** demodulates a chosen subcarrier and plays it live out the speakers.
- **`rec`** writes the demodulated audio to a WAV.

## Requirements

- **Zig 0.16+** — macOS: `brew install zig`.
- **librtlsdr** — required to build (the program links against it).
  - macOS: `brew install librtlsdr`
  - Debian / Raspberry Pi OS: `apt install librtlsdr-dev` (or build from source)
  - Found on the default search path on Linux; via `brew --prefix` on macOS.
- libc. Live playback uses [miniaudio](https://miniaud.io), fetched through
  `build.zig.zon`. macOS also links CoreAudio and AudioToolbox.
- For **Airspy HF+ USB input**, install `airspyhf` (Homebrew) or `libairspyhf-dev`
  (Debian / Raspberry Pi OS). Native builds enable HF+ support when `pkg-config`
  finds `libairspyhf`. Use `-Dairspyhf=true` or `false` to override detection.
- An **RTL-SDR or Airspy HF+** for local live input. For a remote radio, run
  `rtl_tcp` for RTL-SDR or `hfp_tcp -b 16` for HF+ on its host and pass `--remote`.

## Build

```sh
zig build              # builds zig-out/bin/rtl-sca
zig build test         # runs unit tests
zig build run -- scan 89.9M
```

## Usage

```
rtl-sca <command> <input> [flags]
```

`<input>` is a frequency (`89.9M`, `89900000`) or an IQ file path. Frequency input detects the attached USB receiver family. If both RTL-SDR and Airspy HF+
are connected, use `--device 0` for RTL-SDR or `--airspyhf` for HF+.
With two HF+ receivers, `--device 1` selects the second one. Add `--airspyhf` if RTL-SDRs are also connected.
With `--remote`, the server greeting selects the defaults. Both 8-bit and 16-bit `hfp_tcp` streams use 768 kS/s and automatic gain. Live commands run
until Ctrl-C. For `rec`, Ctrl-C finalizes the WAV.

```sh
rtl-sca scan 89.9M                                      # survey a station's MPX for subcarriers
rtl-sca play 89.9M --sub 67k                            # demodulate the 67 kHz SCA live
rtl-sca rec  89.9M --sub 67k -o out.wav                 # record the SCA to a WAV
rtl-sca play 89.9M --sub 0                              # main mono program (a quick front-end check)
rtl-sca play 104.3M --airspyhf --sub 67k                # select HF+ on a host with both families
rtl-sca scan capture.cu8                                # survey a recorded IQ file
rtl-sca play 89.9M --remote raspberrypi.local --sub 67k # drive a remote radio over rtl_tcp
```

| flag | meaning | default |
|------|---------|---------|
| `--sub HZ` | subcarrier center (`67k`, `92k`, …); `0` = main channel | `67k` |
| `--bw HZ` | main audio bandwidth or subcarrier slot width | `15k` with `--sub 0`, otherwise `8k` |
| `--mod MODE` | `fm` \| `am-env` \| `am-coherent` | `fm` |
| `--deemph TAU` | de-emphasis time constant (`150us`, `75us`, `off`, …) | `75us` with `--sub 0`, otherwise `150us` |
| `--airspyhf` | select local Airspy HF+ when both families are attached | auto-detect |
| `--device N` | zero-based receiver index within the selected family | first receiver |
| `--serial HEX` | select an HF+ directly by hexadecimal serial number | first available |
| `--remote H[:PORT]` | tune over `rtl_tcp` or 8/16-bit `hfp_tcp` (IP or hostname) | — |
| `--gain DB` \| `auto` | tuner gain in dB, or `auto` for AGC (radio only) | `auto` for HF+, `0` for RTL-SDR |
| `--scan-seconds N` | `scan` integration window (longer catches fading SCAs) | `4` |
| `--deviation HZ` | peak FM deviation used to scale `--sub 0` (`5k` for narrowband FM) | `75k` |
| `-o FILE` | output WAV path (`rec`); `-` streams to stdout | — |
| `-v`, `-vv` | diagnostics to stderr | off |

Run `rtl-sca` with no command for the full flag list. See [GUIDE.md](GUIDE.md) for the
full usage reference and operating notes.

## Project layout

- `src/main.zig` — entry point; wires the CLI to the pipeline.
- `src/cli.zig` — argument and subcommand parsing.
- [`GUIDE.md`](GUIDE.md) — full usage reference and operating notes.
- [`SPEC.md`](SPEC.md) — signal-chain reference and original design notes (Carson
  bandwidth, de-emphasis, the rate chain).
- `CLAUDE.md` — conventions for working in this repo (incl. Zig 0.16 notes).

## License

MIT — see [LICENSE](LICENSE).
