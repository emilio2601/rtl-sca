# rtl-sca guide

Full usage and operating notes. See the [README](README.md) for a quick start and
[`SPEC.md`](SPEC.md) for signal-chain background. Run `rtl-sca` with no command for
the flag list.

## Commands

- **`scan <input>`** prints one row per detected MPX component, including the main
  program, stereo components, RDS, and audio SCAs. The table goes to **stdout** after
  about four seconds. Use `--scan-seconds 20` or longer for intermittent or fading
  signals.

  Reading the table:

  - **Strength (SNR)** is relative to the local noise floor and varies with reception.
  - A strong **`0 kHz main program`** row without a 19 kHz pilot indicates a mono
    station.
  - The **19 kHz pilot** indicates stereo transmission. The **38 kHz L−R** row measures
    current stereo content and may fall to the noise floor during mono programming.

  ```
  $ rtl-sca scan 89.9M
  slot      mod       bw         snr     guess
    0 kHz  -        ~15.0 kHz    16 dB  main program (L+R)
   19 kHz  tone     ~ 0.0 kHz    30 dB  stereo pilot
   38 kHz  am_dsb   ~30.0 kHz     8 dB  stereo subcarrier (L−R)
   57 kHz  data     ~ 3.1 kHz    12 dB  data subcarrier (RDS)
   67 kHz  fm       ~ 0.9 kHz    31 dB  audio SCA
  ```

- **`play <input> --sub HZ`** demodulates one subcarrier through the default audio
  device. It runs until Ctrl-C.
- **`rec <input> --sub HZ -o FILE`** writes the same output to a 16-bit mono WAV.
  Ctrl-C finalizes the file.

## Sources

`<input>` is a frequency or an IQ file path:

- **Local USB** detects the receiver family for frequency inputs such as `rtl-sca scan 104.3M`.
  With only RTL-SDRs, it uses device 0. With only Airspy HF+ receivers, it opens the first available HF+.
  With both families connected, select an RTL-SDR with `--device N` or an HF+ with `--airspyhf`.
  `--device 1` selects the second HF+ on an HF+-only host. With both families present,
  use `--airspyhf --device 1` for the second HF+. Indices follow USB enumeration order,
  which can change on reconnect. Use `--serial HEX` for a stable HF+ selection. Run the
  command on the host with the USB device attached and available for exclusive use.
  The HF+ uses receiver-controlled gain and its own oscillator calibration.
- **`rtl_tcp` server**: add `--remote host[:port]` to a frequency input. The port
  defaults to `1234`; hostnames use OS resolution. Start the server with
  `rtl_tcp -a 0.0.0.0 -f <freq> -s 1024000`. `rtl_tcp` accepts one client at a time.
- **Airspy HF+ over TCP**. Run `hfp_tcp -b 16` on the receiver host. For example,
  `rtl-sca play 104.3M --remote pi4 --sub 0` detects the server and selects
  768 kS/s and automatic gain. Set `--rate` or `--gain` to override either default.
- **Recorded IQ file**: pass a path such as `capture.cu8` or `capture.cs16`.
  `--source PATH` forces file interpretation when a path looks like a frequency.

Radio-only flags (`--airspyhf`, `--serial`, `--gain`, `--ppm`, `--device`, `--remote`) are an error with a file
source.

## Subcarriers & bandwidth

- **`--sub HZ`** sets the subcarrier center. Common SCAs sit at **67 kHz** and **92 kHz**;
  the 57 kHz slot is RDS (data), the 38 kHz slot is the stereo L−R. `--sub 0` selects
  the **main program channel**.
- **`--bw HZ`** sets the recovered bandwidth. Its meaning depends on the channel:

  - For a **subcarrier**, `--bw` is the **slot width** (±bw/2 around the slot). So
    `--bw 8k` at 67 kHz isolates an 8 kHz-wide slot and recovers **~4 kHz of audio**.
    A DSB-SC L−R signal occupying ±15 kHz needs
    `--bw 30k`.
  - For the **main channel** (`--sub 0`), `--bw` is the **audio width** directly
    and defaults to 15 kHz.
  - The `play`/`rec` startup line prints the recovered audio bandwidth
    (`slot 8 kHz (audio ≤4.0 kHz)`).
- **Main channel (`--sub 0`)** recovers mono L+R audio without a second demodulation
  stage. Use it to verify reception before decoding a weak subcarrier:
  `--sub 0`. Stereo decoding is out of scope.

## Demodulation

- **`--mod MODE`** selects the demodulator (default `fm`):

  - `fm`: narrowband FM for most audio SCAs and the main channel.
  - `am-env`: envelope AM for a carrier-present AM subcarrier.
  - `am-coherent`: synchronous AM via a Costas loop for **suppressed-carrier
    DSB-SC** (the 38 kHz L−R, some SCAs). See the lock notes below.
- **`--deemph TAU`** sets the de-emphasis time constant. It accepts any number with
  an optional `us` suffix, or `off`. The default is **`75us`** for the main channel and **`150us`**
  for subcarriers. Use **`50us`** for European broadcast FM.

## Output

- **`--audio-rate HZ`** sets the output sample rate. Live `play` defaults to the audio
  device's native rate; `rec` and file input default to 48 kHz.
- **`--rate HZ`** sets the IQ rate. The default is `768k` for the HF+ and `1.024M` for RTL-SDR or recording input. An HF+ rate must be supported by both the receiver and the DSP.
- **`-o FILE`** sets the `rec` output path. **`-o -`** streams a WAV with an
  unknown-length header to stdout.
- **Streams:** diagnostics go to **stderr**. The `scan` table and `rec -o -` WAV go to
  **stdout**.

  ```sh
  rtl-sca scan 89.9M > slots.txt
  rtl-sca rec 89.9M --sub 67k -o - | aplay
  ```

## Diagnostics (`-v` / `-vv`)

`play` and `rec` write a one-line startup summary to stderr.

`-v` adds, at exit:

- a **health** line with DSP speed, USB sample drops, and audio underruns;
- a **signal** line with front-end level and clipping, Costas lock and carrier offset
  Δf for `am-coherent`, and output level and clipping.

In `scan`, `-v` also prints the rate plan and per-slot classifier metrics.

`-vv` logs the health and signal lines about every two seconds. Signal values cover
the current interval. For example, `queues: IQ 0 ms, audio 275 ms` shows the
duration of unread IQ and decoded audio waiting to play on the client. An empty TCP queue is normal between arrivals.
`underruns` counts playback gaps since startup, once per interruption. The remote
server does not report its USB ring or drops. The exit summary includes cumulative
TCP IQ bytes, the longest block read, and playback catch-up skips and their duration.

When a new underrun occurs, the next verbose status report adds a `gaps` line.
Its counts break down the same playback gaps by timing at the first short audio
callback. `TCP input late` means the Mac was still waiting to fill an IQ block.
`local processing late` means IQ had arrived but decoding that block was behind.
Both require the stage to exceed the block's real-time duration by at least 25%
and 2 ms. The input timing includes the sender, network and client scheduling.
`early audio callback` means the device asked for more audio in less than half
the previous buffer's duration, more than 2 ms early. Overlapping or inconclusive
timing goes under `unclear`. The exit summary repeats the totals.

Remote playback starts with 80 ms of audio. An underrun raises the refill target
to 160 ms, then 250 ms on another gap. Each ten seconds of uninterrupted playback
lowers the refill target by one step. Audio plays at its normal rate. When more
than 500 ms of decoded audio is queued during live remote playback, the player skips
to the current target with a 5 ms crossfade. These skips have their own counter.
Recordings preserve every received sample past the tune-in window. Local playback
uses a fixed 50 ms target.

**Reading the signal line:**

- **input clip %** indicates front-end overload. High values mean the gain is too high;
  near-zero clipping with a low level means the gain is too low. Input *dBFS* pins at
  `0.0` when any sample rails, so use **clip %** to assess overload.
- **output clip %** should remain near zero. Sustained clipping indicates
  over-deviation or front-end overload.
- **lock / Δf** (`am-coherent`): a locked signal approaches `lock` 1 and `Δf` 0 Hz.
  `lock` near 0 with a large `Δf` indicates that the loop is searching.

## Operating notes

### Gain & overload

RTL-SDR gain defaults to **0 dB**. Increase `--gain DB` for weak subcarriers. For an
overloaded station, reduce it until `-v` reports input clipping near zero. Input dBFS
pins at `0.0` when any sample rails, so use **input clip %** to judge overload.
`--gain auto` enables the RTL tuner's AGC, which can pump with signal level and make
readings inconsistent.

### Output level

Output gain is based on the configured main-channel deviation; subcarrier gain remains
fixed. The WAV/audio clamp handles rare over-deviation. Voice and music may have RMS
levels about 13 dB below their peaks, which is normal.

Main-channel scaling defaults to **±75 kHz broadcast FM deviation**. A 5 kHz signal is
about 24 dB quieter at that setting. For narrowband FM such as NOAA weather radio, use
**`--deviation 5k`**. This flag applies only to `--sub 0`; SCA scaling is unchanged.

### Tune-in transient

rtl-sca drops the first 0.3 seconds of live input while the tuner PLL and gain settle.
Measured input clipping falls from 60% to zero over about 180 ms. Later overload
remains audible and appears in **input clip %**.

### Stereo L−R (am-coherent)

The 38 kHz L−R DSB-SC signal disappears during mono content, leaving the Costas loop
without a lock target (`lock` near 0, `Δf` wanders). With stereo content and no
front-end overload, typical readings are `lock` ~0.7 and `Δf` ~0 Hz. The blind Costas
loop works best on strong signals with continuous stereo content.

### rtl_tcp behavior

`rtl_tcp` accepts **one client at a time** and streams a fresh connection at real time.
If the client stalls, the server buffers an effectively unbounded backlog. After `rec`
resumes, it may process that backlog at about 5× real time; `play` remains paced by the
audio device. A disconnect finalizes the recording and exits successfully.

### Error messages

Runtime errors include the operation and relevant identifier:
`connection refused: pi4:1234`, `could not resolve host: pi4`, `input file not found:
capture.cu8`, `lost the rtl_tcp stream from pi4:1234`.
