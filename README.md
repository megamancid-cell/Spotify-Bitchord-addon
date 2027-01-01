# BitChordAddon

Zero-dependency companion Objective-C tweak adding BitChord HTTP addon support wired directly to `spotifyglass.dylib`'s in-app mini-player (`SGRMiniPlayer`) and `SGNowPlayingStore`.

## Build with GitHub Actions

1. Create a new GitHub repository and upload/push all files from this folder (including the hidden `.github/workflows/build-dylib.yml` file).
2. Open the **Actions** tab on GitHub. The **Build BitChordAddon.dylib** workflow runs automatically on push (or click **Run workflow**).
3. When it finishes, open the run and download the **BitChordAddon-dylib** artifact, then unzip it to get `BitChordAddon.dylib`.

## Inject with Flarestore

1. Inject **`spotifyglass.dylib` first**, then **`BitChordAddon.dylib` second**.
2. Disable **Weak Inject** for `BitChordAddon.dylib`.
3. Re-sign and install the `.ipa`.

## Notes

- Inside Spotify, tap the floating **BC** pill to add your BitChord addon manifest URL (keep BitChord Addon Auth v1 set to **Off** or **Log-only** to avoid HTTP 401).
- **Check addons on track change** is off by default; turn it on to auto-resolve tracks into the background `AVPlayer` wired to `SGRMiniPlayer`.
- Tap **Stop Addon Playback** from the BC sheet anytime to stop addon playback.
