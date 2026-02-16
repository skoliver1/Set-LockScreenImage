# Set-LockScreenImage

A PowerShell 7 script that sets the Windows lock screen to an image of your choosing — either a specific file, or a randomly selected one from a folder of wallpapers.

## The Problem This Solves

If you have a collection of desktop wallpapers and want to reuse them as your lock screen image, Windows will happily display any of them — but it scales the image to fill the screen. When an image's aspect ratio doesn't closely match your monitor, the result is an uncomfortably zoomed-in crop, with much of the image cut off.

This script solves that by reading the actual pixel dimensions of each image in your folder and only considering ones whose width and height fall within a configurable tolerance of your primary screen's resolution. The result is a randomly rotating lock screen that always looks like it belongs there.

---

## Features

- **Set a specific image** directly by path
- **Random selection** from a folder, filtered to images that fit your screen
- **Binary header parsing** — reads image dimensions directly from each file's format header (JPEG, PNG, GIF, WebP), without loading the image, requiring codecs, or relying on filename conventions
- **Parallel scanning** via `ForEach-Object -Parallel` for fast filtering of large wallpaper libraries
- **Configurable tolerance** — expressed as a whole-number percentage (e.g. `10` = ±10%)
- **`-WhatIf` support** — preview which image would be selected without actually changing the lock screen
- **`-Recurse` switch** — opt in to scanning subfolders
- **WinRT-based application** — uses the official `Windows.System.UserProfile.LockScreen` API

Supported formats: `.jpg` / `.jpeg`, `.png`, `.gif`, `.webp`

---

## Requirements

- **PowerShell 7.0 or later** (required for `ForEach-Object -Parallel`)
- Windows 10 or Windows 11

---

## Parameters

| Parameter        | Mode      | Required | Default | Description |
|------------------|-----------|----------|---------|-------------|
| `-Image`         | Image     | Yes*     | —       | Path to a specific image file. Accepts absolute or relative paths. |
| `-BasePath`      | BasePath  | Yes*     | —       | Folder to scan for candidate images. |
| `-Tolerance`     | Both      | No       | `10`    | How closely an image's dimensions must match the screen, as a percentage. `10` = ±10%. Valid range: `1`–`100`. |
| `-ThrottleLimit` | Both      | No       | `8`     | Maximum number of parallel threads used when scanning images. Valid range: `1`–`64`. |
| `-Recurse`       | BasePath  | No       | off     | When present, subfolders are included in the scan. |
| `-WhatIf`        | BasePath  | No       | —       | Reports which image would be chosen without applying it. |

\* `-Image` and `-BasePath` are mutually exclusive; exactly one must be provided.

---

## Usage

### Set a specific image

```powershell
.\Set-LockScreenImage.ps1 -Image "C:\Wallpapers\forest.jpg"
```

Relative paths resolve relative to the script's own directory:

```powershell
.\Set-LockScreenImage.ps1 -Image "wallpapers\forest.jpg"
```

---

### Randomly select from a folder

```powershell
.\Set-LockScreenImage.ps1 -BasePath "C:\Wallpapers"
```

The script detects your primary screen's resolution, reads the pixel dimensions of every supported image file in the folder, and picks a random one that fits within the default ±10% tolerance.

---

### Include subfolders

```powershell
.\Set-LockScreenImage.ps1 -BasePath "C:\Wallpapers" -Recurse
```

---

### Adjust the tolerance

Tighten to ±5% for a stricter aspect ratio match:

```powershell
.\Set-LockScreenImage.ps1 -BasePath "C:\Wallpapers" -Tolerance 5
```

Loosen to ±25% to draw from a broader range of images:

```powershell
.\Set-LockScreenImage.ps1 -BasePath "C:\Wallpapers" -Tolerance 25
```

---

### Preview without applying

See which image would be chosen — and how many candidates were found — without touching the lock screen:

```powershell
.\Set-LockScreenImage.ps1 -BasePath "C:\Wallpapers" -WhatIf
```

Example output:
```
What if: would set lock screen to 'C:\Wallpapers\mountains.jpg'
  Screen resolution : 1920 x 1080
  Tolerance         : 10%  (W: 1728-2112  H: 972-1188)
  Eligible images   : 47
```

---

## How It Works

1. **Resolution detection** — the primary screen's dimensions are read via `System.Windows.Forms.Screen`.
2. **File enumeration** — `Get-ChildItem` collects all files with supported extensions. With `-Recurse`, subfolders are included.
3. **Parallel dimension reading** — each file's binary header is parsed directly using `ForEach-Object -Parallel`. No image decoding, no external tools, no codec dependencies. Supported formats and how their dimensions are located:
   - **JPEG** — scans forward through segment markers until an SOF (Start of Frame) marker is found
   - **PNG** — reads the IHDR chunk at byte offset 16 (always the first chunk)
   - **GIF** — reads the two little-endian words at bytes 6–9 of the logical screen descriptor
   - **WebP** — detects the chunk FourCC (`VP8`, `VP8L`, or `VP8X`) and parses accordingly
4. **Filtering** — images whose width and height fall within the tolerance range are kept; others are discarded. Files that can't be parsed are skipped with a warning.
5. **Random selection** — one matching image is chosen with `Get-Random`.
6. **Temp file copy** — the selected image is copied to a temporary path, as required by the WinRT API.
7. **WinRT lock screen call** — `Windows.System.UserProfile.LockScreen.SetImageFileAsync()` is invoked via a reflected `AsTask` bridge (necessary to drive async WinRT operations from PowerShell).
8. **Cleanup** — the temporary file is deleted in a `finally` block regardless of success or failure.

---

## Automation with Task Scheduler

This script pairs well with Windows Task Scheduler for hands-free rotation. A few trigger ideas:

- At logon
- On a daily schedule (e.g. 8:00 AM)
- On workstation lock

Example action configuration:

```
Program:   pwsh.exe
Arguments: -ExecutionPolicy Bypass -File "C:\Scripts\Set-LockScreenImage.ps1" -BasePath "C:\Wallpapers" -Recurse
```

---

## Error Handling

The script exits with code `1` and writes a descriptive error if:

- The specified image file is not found or has an unsupported extension
- The `-BasePath` folder does not exist
- No images pass the resolution filter (the error includes the screen resolution, tolerance bounds, and folder path)
- The WinRT async bridge methods cannot be located

Files that cannot be parsed during a folder scan are skipped individually with a warning, so a single corrupt file won't abort the entire run.

---

## License

MIT — free to use, modify, and distribute.
