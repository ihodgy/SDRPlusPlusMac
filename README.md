# SDR++ for macOS (Native SwiftUI)

A native macOS **SwiftUI + Accelerate/vDSP + CoreAudio + Network.framework** implementation of [SDR++](https://github.com/AlexandreRouma/SDRPlusPlus).

## Running the App

- **Pre-built Application Bundle**: Open `build/SDR++.app` (double-click in Finder or run `open "build/SDR++.app"`).
- **From Xcode**: Open `Package.swift` in Xcode and run the `SDRPlusPlus` scheme.
- **From Terminal**:
  ```bash
  ./build_app.sh
  open build/SDR++.app
  ```
- **Run Unit Tests**:
  ```bash
  swift test
  ```

## Quick Start (No Hardware Required)

1. Launch **SDR++** and click the **Play** button (or press `⌘R`).
2. By default, **Signal Generator (Demo)** is active and tuned to `99.500 MHz` (WFM Stereo with 19 kHz pilot).
3. Open **Frequency Manager** in the sidebar and click any preloaded demo station:
   - **99.500 MHz (WFM Stereo)** — Broadcast FM with 19 kHz pilot lock & stereo chords
   - **99.900 MHz (AM)** — Modulated AM test carrier
   - **100.050 MHz (CW)** — Morse code beacon (`CQ DE SDRPP K`)
   - **100.150 MHz (USB)** — Upper sideband signal
   - **100.300 MHz (WFM)** — Second FM station
   - **100.700 MHz (NFM + 100.0 Hz PL)** — Narrowband FM repeater with live 100.0 Hz CTCSS tone

## Hardware & Network Sources

- **RTL-SDR (USB)**: Automatically loads `librtlsdr.dylib` if installed via `brew install librtlsdr`.
- **RTL-TCP**: Connect to any `rtl_tcp` server over TCP (frequency, sample rate, manual gain, PPM, RTL AGC, direct sampling, offset tuning, bias tee).
- **File (WAV IQ)**: Play 16-bit PCM or 32-bit Float stereo IQ `.wav` recordings (auto-detects center frequency from SDR++/HDSDR/SDR# filenames).
- **Network (TCP/UDP)**: Stream raw Int8 / Int16 / Float32 IQ data.
- **Audio Input (I/Q)**: Capture stereo CoreAudio input as baseband I/Q.

## Implemented SDR++ Features

- **DSP & Signal Path (`SDRPlusPlusCore`)**:
  - Apple `Accelerate`/`vDSP` complex radix-2 FFT (`1024`–`131072` bins, Rectangular / Blackman / Nuttall windows, smoothing, peak hold, SNR estimation)
  - Power decimation (`1x`–`64x`), IQ inversion, DC blocking, custom frequency offsets
  - Multi-VFO receiver architecture with all 8 SDR++ analog demodulators (`NFM`, `WFM` Stereo with 19 kHz PLL, `AM`, `DSB`, `USB`, `LSB`, `CW`, `RAW`)
  - Power Squelch, 50-tone CTCSS Squelch & Decoder, Noise Blanker, 300 Hz High-Pass, De-emphasis (`22µs`, `50µs`, `75µs`)
- **Modules & Resources**:
  - All 14 SDR++ Colormaps, 22 Band Plans, and 5 Themes bundled directly from `SDRPlusPlus-master/root/res/`
  - WAV Recorder (Baseband IQ & Audio, Int16 / Float32, SDR++ filename templates)
  - Frequency Manager (bookmark lists, waterfall overlay labels, persistent JSON storage)
  - Frequency Scanner & Hamlib `rigctld`-compatible RigCtl TCP Server
