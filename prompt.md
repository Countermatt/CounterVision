# Task: Develop a Robust Kick-Only Detection Feature for Electronic Music

## Role

Act as an expert in digital signal processing (DSP), real-time audio analysis and music technology software development.

## Objective

Develop a real-time audio detection feature that reliably detects **kick drum hits**, while avoiding false detections caused by continuous basslines, bass notes and other low-frequency elements.

The feature must be specifically optimised for electronic music genres such as:

- Psytrance
- Mentalcore
- Tekno
- Hard Techno
- Hardcore

In these genres, the bassline can be continuous, repetitive and heavily overlapping with the kick in the frequency domain. A simple low-frequency energy threshold is therefore insufficient.

The goal is to detect the **transient characteristics of the kick**, rather than simply detecting the presence of low-frequency energy.

---

## 1. Audio processing pipeline

Implement a detection pipeline using the following stages:

### A. Audio input

- Support real-time audio input.
- Process audio in small buffers to minimise latency.
- Support mono or stereo input.
- If necessary, convert stereo input to mono for detection while preserving the original audio stream.

### B. Low-frequency filtering

Apply a band-pass filter to isolate the frequencies primarily associated with kick drums.

Initial parameters to test:

- Lower cutoff: 35 Hz
- Upper cutoff: 120 Hz

Make these parameters configurable.

The filtering stage should reduce interference from higher-frequency percussion, synths and other elements while retaining the kick's relevant low-frequency characteristics.

Do not rely on filtering alone to detect kicks.

### C. Energy envelope calculation

Calculate the amplitude envelope of the filtered audio using an appropriate technique, such as:

- RMS
- Rectification followed by smoothing
- An efficient envelope follower

The implementation must be suitable for real-time processing.

### D. Transient detection using energy derivatives

Calculate the rate of change of the low-frequency energy envelope.

For example:

\[
E_t = \operatorname{RMS}(x_{\text{filtered}})
\]

Then calculate the positive energy derivative:

\[
D_t = \max(0, E_t - E_{t-1})
\]

Use this signal to identify sudden increases in low-frequency energy.

The detector should prioritise rapid energy increases rather than sustained energy.

Implement suitable smoothing and differentiation techniques to avoid unstable detection caused by noise or minor fluctuations.

### E. Low-frequency spectral flux

Implement spectral flux to identify sudden changes in low-frequency spectral energy.

For example:

\[
SF_t = \sum_k \max(0, X_t(k)-X_{t-1}(k))
\]

Restrict or weight spectral analysis toward the low-frequency region relevant to kick detection.

Explore an implementation that combines:

- Low-frequency spectral flux
- Energy-envelope derivative
- Low-frequency amplitude envelope

The spectral flux should help distinguish transient kick attacks from continuous bass energy.

### F. Adaptive thresholding

Implement an adaptive threshold rather than relying on a fixed detection threshold.

Explore approaches such as:

- Rolling mean and standard deviation
- Rolling median and Median Absolute Deviation (MAD)
- Adaptive thresholding based on recent signal statistics

The threshold must adapt to changes in:

- Overall volume
- Track dynamics
- Kick intensity
- Bassline intensity

Avoid thresholds that become excessively sensitive during quiet passages or insensitive during louder passages.

### G. Detection decision logic

Combine the detection signals into a kick-detection decision.

The detection logic should consider:

- Low-frequency energy increase
- Energy derivative
- Low-frequency spectral flux
- Adaptive threshold
- Peak characteristics
- Minimum time interval between detections

Do not trigger a detection based solely on sustained bass energy.

The algorithm should be configurable, allowing the weighting and thresholds of the individual features to be adjusted.

### H. Refractory period and duplicate suppression

Implement a configurable refractory period to avoid multiple detections from the same kick.

Initial range to test:

- 120–220 ms

The detector should avoid retriggering during the decay or oscillation of the same kick.

The refractory period should be configurable and ideally not be the only mechanism used to suppress duplicate detections.

### I. Output

Each detected kick should produce a structured event containing, where appropriate:

- Timestamp
- Detection confidence
- Kick intensity
- Relevant feature values
- Detection latency

The feature should expose a discrete kick trigger suitable for downstream applications such as:

- Visual effects
- Lighting
- MIDI
- OSC
- Animation
- Audio-reactive systems

Additionally, expose a continuous kick-intensity value between 0 and 1, if feasible.

---

## 2. Performance requirements

Prioritise:

- Low latency
- Real-time performance
- CPU efficiency
- Robustness
- Minimal false positives
- Minimal false negatives

The feature must be capable of processing audio continuously without blocking the main application thread or causing audio glitches.

Avoid unnecessary allocations within the real-time processing loop.

---

## 3. Evaluation and testing

Develop a systematic evaluation procedure.

Test the algorithm on a diverse dataset containing:

- Psytrance with rolling basslines
- Mentalcore
- Hard techno
- Tekno
- Tracks with sustained sub-bass
- Tracks with syncopated bass
- Tracks with kick distortion
- Tracks with layered kicks
- Tracks with quiet kicks
- Tracks with strong bass but no kick
- Breakdowns and transitions
- Tracks with irregular kick patterns

### Evaluation metrics

Measure:

- Precision
- Recall
- F1-score
- False positive rate
- False negatives
- Average detection latency
- Detection latency distribution

Use manually annotated kick timestamps as ground truth.

Define a configurable tolerance window for matching detected events to annotated kicks.

### Testing methodology

Perform comparative testing between:

1. Low-frequency amplitude threshold detection
2. Energy derivative detection
3. Low-frequency spectral flux detection
4. Combined adaptive detector

Use the results to determine which approach offers the best balance between precision, recall and latency.

---

## 4. Visualisation and debugging

Implement a debugging interface or visualisation, if the existing architecture allows it.

Display:

- Original audio waveform
- Filtered low-frequency waveform
- Energy envelope
- Energy derivative
- Low-frequency spectral flux
- Adaptive threshold
- Detected kick timestamps

Allow the user to see why a particular event was detected.

This visualisation is particularly important for identifying false positives caused by continuous basslines.

---

## 5. Configuration

Expose configurable parameters, including:

- Low-frequency filter cutoff
- Filter type and order
- Envelope smoothing
- Energy derivative smoothing
- Spectral flux parameters
- FFT size
- Hop size
- Adaptive threshold parameters
- Refractory period
- Detection sensitivity
- Feature weighting

Provide sensible defaults optimised for psytrance and Mentalcore.

---

## 6. Development approach

Before implementing the feature:

1. Analyse the existing architecture.
2. Identify the appropriate integration point.
3. Evaluate the existing audio-processing infrastructure.
4. Propose the implementation architecture.
5. Explain the DSP techniques and trade-offs.
6. Identify potential latency and performance issues.

Then implement the feature following the project's existing coding conventions and architecture.

Do not unnecessarily rewrite existing components.

Include appropriate unit tests, integration tests and documentation.

---

## 7. Expected deliverables

- Complete implementation
- Modular DSP components
- Configurable detection parameters
- Unit tests
- Integration tests
- Performance measurements
- Evaluation results
- Documentation
- Visualisation or debugging tools, where supported

## Final objective

Develop a robust real-time kick detector that detects actual kick drum attacks in dense electronic music, particularly psytrance and Mentalcore, while significantly reducing false triggers caused by continuous basslines.

The algorithm must prioritise **kick transient detection over bass-energy detection** and provide a balance between detection accuracy, latency and computational efficiency.
