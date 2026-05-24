# macOS Continuous Screen Recorder

A resilient, background-friendly screen recording pipeline for macOS. This project captures multi-monitor setups at a low framerate (1 frame every 5 seconds / 0.2 FPS) and encodes them into hardware-accelerated HEVC (H.265) video. It is designed to run continuously as a background service, automatically organizing recordings by day and recovering from any crashes.

## 🚀 Features

- **Multi-Monitor Support:** Automatically detects internal and external displays, stitching them together into a single, unified canvas.
- **Hardware Acceleration:** Utilizes macOS `ScreenCaptureKit` natively via Swift and `hevc_videotoolbox` via FFmpeg for extremely low CPU usage.
- **Resilient Architecture:** A Node.js supervisor process monitors the pipeline. If the capture script or FFmpeg hangs or crashes, the supervisor safely tears down and restarts the pipeline with progressive backoff.
- **Auto-Organization:** Recordings are automatically saved to `~/Recordings/YYYY-MM-DD/` with chunked filenames (`work_recording_partXXX.mp4`).
- **Watchdog Monitoring:** Automatically detects stalled encodings (no file growth for 12 minutes) and self-heals.
- **Dynamic Display Reconciliation:** Adapts on the fly if you plug or unplug monitors while the script is running.

---

## 📋 Prerequisites

Before running this project, ensure you have the following installed on your Mac:

1.  **macOS 12.3 or later** (Required for Apple's `ScreenCaptureKit` API).
2.  **Xcode Command Line Tools** (Provides the `swift` compiler).
    ```bash
    xcode-select --install
    ```
3.  **Node.js** (For the supervisor script).
4.  **FFmpeg** (Required for video encoding).
    ```bash
    brew install ffmpeg
    ```
5.  **PM2** (Recommended, for running the service in the background).
    ```bash
    npm install -g pm2
    ```

---

## 🛠️ Installation & Usage

1.  **Clone the repository** and navigate to the project folder.
2.  **Make scripts executable:**
    ```bash
    chmod +x capture.swift index.js
    ```
3.  **Start the background service:**
    Using PM2, simply run the ecosystem configuration file:
    ```bash
    pm2 start ecosystem.config.js
    ```
4.  **Check the status and logs:**
    ```bash
    pm2 status
    pm2 logs capture
    ```

### Stopping the Service

To cleanly stop the recorder and ensure the final MP4 file is finalized properly without corruption:

```bash
pm2 stop capture

```

---

## 🏗️ How It Works (Architecture)

This project splits the workload across three main components to ensure maximum stability:

1. **`capture.swift`:** A native Swift script that hooks into macOS's `ScreenCaptureKit`. It manages display layouts, captures frames, composites them onto a black canvas, and streams JPEG data directly to standard output (`stdout`).
2. **`index.js`:** The Node.js supervisor. It orchestrates the pipeline, binding the `stdout` of the Swift script to the `stdin` of FFmpeg. It handles daily folder creation, logging, crash recovery, and watchdog timeouts.
3. **FFmpeg:** Reads the piped JPEG images (`image2pipe`) and encodes them into a highly compressed, fragmented MP4 using Apple's VideoToolbox.

---

## 📂 Output Structure

Videos and logs are stored in your home directory under `Recordings`, organized by date:

```text
~/Recordings/
└── 2026-05-24/
    ├── capture.log
    ├── ffmpeg.log
    ├── supervisor.log
    ├── work_recording_part001.mp4
    └── work_recording_part002.mp4

```

_Note: A new video "part" is created every time the pipeline is restarted or recovers from a disruption (like waking the Mac from sleep)._
