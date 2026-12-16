# CV Studio Recorder

macOS menu-bar app (no Dock icon) that records an interview as **stereo audio**:

- **Left channel:** system audio (the interviewer), captured with ScreenCaptureKit
- **Right channel:** the default microphone (you), captured with AVAudioEngine

When you stop, the app uploads the recording to CV Studio and opens the review page in your browser.

## Build

```sh
swift build                 # compile only
./scripts/build-app.sh      # produces "build/CV Studio Recorder.app"
cp -R "build/CV Studio Recorder.app" /Applications/
```

Requires macOS 13+. You need the `.app` bundle (not `swift run`) for the URL scheme, the icon and the permission prompts.
The bundle is ad-hoc signed by default, so macOS may ask for permissions again after each rebuild.
Set `SIGN_IDENTITY` to sign with a stable identity.

Permissions: **Microphone** and **Screen & System Audio Recording**. macOS needs a relaunch after you grant screen recording.

## Integration

| | |
|---|---|
| `GET  http://127.0.0.1:48921/health` | `{"status":"ok"}` |
| `POST http://127.0.0.1:48921/record` | body `{"company","jobId","importUrl"}` (any Content-Type) → starts recording. `409` if busy |
| `cvstudio-recorder://start?company=…&jobId=…&importUrl=…` | opens the app and pre-fills the target |

On **Stop & Analyze**, the app POSTs `multipart/form-data` to `importUrl` (default `http://localhost:3333/api/interview-review/import`).
The fields are `audio` (stereo AAC `.m4a`), `company`, `jobId` and `stereoChannels=left-interviewer`.
The app then opens `redirectUrl` from the JSON response, resolved against the origin of `importUrl`.

Security: browser requests are accepted only from loopback origins, and `importUrl` must point to localhost.
Without these checks, any website could start a recording and send the audio somewhere else.

Recordings are stored in `~/Library/Application Support/CV Studio Recorder/Recordings/`.
A recording stays there until it uploads successfully, and **Retry Upload** survives restarts.
