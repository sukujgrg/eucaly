## eucaly Remote Control

Control **eucaly** (macOS presentation app) from Bitfocus Companion over your local network or localhost.

### Setup in eucaly

1. Open **eucaly** and go to **Settings → Remote Control**.
2. Turn **Enable Remote Control** on.
3. Choose a **Bind Mode**:
   - **This Mac Only** (`127.0.0.1`) — use when Companion runs on the same Mac as eucaly.
   - **Local Network** — use when Companion runs on another machine on your trusted local network. This also advertises eucaly via Bonjour (`_eucaly-control._tcp`).
4. Note the **Port** (default: `49417`).
5. Copy the **API Bearer Token** if authentication is enabled (required in Local Network mode).

### Configuration in Companion

- **Discovered eucaly Instance (Bonjour):** Select your eucaly instance if running in Local Network mode on the same subnet.
- **Host / IP Address & Port:** Used when not selecting a Bonjour device (default `127.0.0.1` and `49417`).
- **API Bearer Token:** Paste the token from eucaly's Remote Control settings.

### Notes

- **Preview vs Current:** Rotating the Preview or Playlist dial only cues Preview. Use the dedicated **LOAD PREVIEW** button to send Preview to Current.
- **Multi-workspace:** Presets, actions, feedbacks, and variables are generated dynamically for each workspace discovered in eucaly, using each workspace's badge color on status tiles.
