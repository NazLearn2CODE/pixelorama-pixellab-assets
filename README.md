# PixelLab Assets — an extension for Pixelorama

Use your pixellab.ai library from inside Pixelorama.

Pull your PixelLab characters and objects into Pixelorama, edit them like any
other project, then save your edits back to the same cloud asset. Free to
use. No subscription needed from Pixelorama — this is a community extension.

Built for Pixelorama **v1.2.4-stable** (other 1.x versions may work, but only
v1.2.4 is tested).

## What you need

1. [Pixelorama](https://github.com/Orama-Interactive/Pixelorama) v1.2.4 or newer.
2. A [pixellab.ai](https://pixellab.ai) account (free tier is fine).
3. Your pixellab.ai secret key: on pixellab.ai, open **account** and copy it.

## Install (about a minute)

1. Download `PixelLabAssets.pck` from
   [Releases](../../releases) — no need to unzip it.
2. Open Pixelorama. Go to **Edit → Preferences → Extensions** and click
   **Add Extension**. Pick the `PixelLabAssets.pck` file you downloaded.
3. Turn on the **PixelLab Assets** checkbox in the same list.

You now have a new item at the bottom of the **Project** menu:
**PixelLab Assets**. Below it is **Drive clips**, which is optional (see
[Drive clips](#drive-clips-v130-optional)).

## How to use

- **Find things fast (v1.2.0):** every list is sorted A→Z, and the **Search**
  box above the list filters whatever you are looking at as you type —
  assets, the states of an asset, or the animations inside a state. Letters
  must appear in order, gaps allowed, exactly like Pixelorama's own search
  (`wlk` finds `walk — south`). Going **< Back** brings back the filter you
  typed on that screen.
- **Keyboard doesn't appear on Android (v1.2.1):** some tablets (seen on a
  One UI 8 / Android 16 Samsung) occasionally swallow the keyboard request
  the moment you tap a text box. The extension now checks that the keyboard
  really appeared, asks again, and resets it once; if it still fails, the
  status line tells you what to do (tap the keyboard icon in the bottom bar
  and pick your keyboard again).
- **Pull an asset:** open **Project → PixelLab Assets**, paste your secret
  key, click **Save key**, then **Refresh**. Pick an asset and click
  **Pull as Aseprite (tagged)** — it opens as its own project with all
  frames and animation tags.
- **Save your edits:** after editing, open the dialog again and click
  **Save all back**. Every animation — and every rotation direction — goes
  back to the exact cloud asset you pulled it from. PixelLab's own servers
  report how many pixels changed.
- **Made a mistake?** Click **Undo last save**. The extension keeps the
  pixels your save replaced and puts them back exactly.
- **Keep a copy in the cloud without overwriting:** click **Publish tag as
  GIF (gallery)** — the animation lands in your pixellab.ai gallery.
- **Upload one frame:** **Upload frame (max 256px)** adds the current frame
  to your PixelLab library as a new object.

Your pixellab.ai secret key is stored on your device only. It is sent to
`api.pixellab.ai` and nowhere else.

## Drive clips (v1.3.0, optional)

On Android, Pixelorama's file picker shows only files on the device, not
Google Drive. **Project → Drive clips** lists the `.pxo` files of one Google
Drive folder. Tap a clip, draw, and use the normal **Save**: the clip goes back
into the same Drive file. Wait for "Sent to Drive" before you turn the device off.

- **No network?** The edit stays on the device and is sent later, also after a
  restart.
- **Did the file on Drive change meanwhile?** It is not overwritten. Your edit
  goes beside it as a new file, and a message tells you.
- **Use Save, not Save As.** A copy saved under another name or place is not sent.
- **For programs that read the clips:** the project's User data is kept, and the
  finished picture of every frame is always in the file.

You need your own Google Cloud key once:

1. In a Google Cloud project with the Google Drive API turned on, create an OAuth
   client of type **TVs and Limited Input devices**.
2. Make a text file `drive-setup.json` with your own values:
   `{"client_id": "...", "client_secret": "...", "folder_id": "..."}`.
   The folder id is the last part of the folder's address in the browser.
3. Copy it to the device. In **Drive clips** tap **Load setup file**, pick it, tap
   **Sign in** and enter the code on Google's page. Then delete the file.

The extension asks Google only for the `drive.file` permission. It can see only
files that were made through the same Google Cloud project, so the program that
puts the clips into the folder must use a key of that project too. The key and
the sign-in are stored unencrypted in Pixelorama's own data folder and are sent
only to Google. **Sign out** forgets the sign-in on this device. To end it at
Google as well, use your Google account's page for connected apps; that also ends
the sign-in of other programs that use the same Google Cloud project.

## Stays loaded (v1.3.1)

Pixelorama switches plug-ins off when the app did not close properly, and on
Android that includes the system ending the app. From v1.3.1 the extension
takes itself off that list as soon as it has loaded.

## About AI (transparency)

This extension was **built with AI coding agents**, working under Naz's
direction and testing. Every feature was verified by actually running it
against the real pixellab.ai service — including tests where the extension
pushes a 1-pixel change to a real cloud asset, confirms the change, then
undoes it and checks the cloud asset is back to being **byte-for-byte
identical**. The source code is included in this repository, so anyone can
read exactly what it does: it talks to the pixellab.ai API, renders your
frames, and uploads pixels. If you set up Drive clips, it also talks to Google
Drive. Nothing else.

## Source and license

- Source: the `PixelLabAssets/` folder in this repository (MIT license).
- Questions or problems: open an issue here, or see the original proposal at
  [Orama-Interactive/Pixelorama#1674](https://github.com/Orama-Interactive/Pixelorama/issues/1674).

## Not included

- Generation features (creating NEW art with AI) are not part of this
  extension. It only moves YOUR pixels between Pixelorama and your own
  pixellab.ai library.
