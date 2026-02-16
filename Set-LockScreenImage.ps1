<#
2026.02.15
    - read image dimensions by parsing the binary headers
    - choose images within a % tolerance (whole numbers [e.g. 10 = 10%]) larger/smaller than the primary screen dimensions
    - scan image dimensions in parallel (ForEach-Object -Parallel, requires PS 7+)
    - added -WhatIf support (BasePath only): reports the chosen image without applying it
    - added -Recurse switch (BasePath only): subdirectories are only scanned when specified
#>

#requires -Version 7.0

[CmdletBinding(DefaultParameterSetName = 'BasePath', SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Image')]
    [string]$Image,

    [Parameter(Mandatory = $true, ParameterSetName = 'BasePath')]
    [string]$BasePath,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 100)]
    [double]$Tolerance = 10,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 64)]
    [int]$ThrottleLimit = 8,

    [Parameter(Mandatory = $false, ParameterSetName = 'BasePath')]
    [switch]$Recurse
)

$allowedExtensions = @( # add any desired extensions
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.gif'
)

#region Dimension reading

function Get-ImageDimensions {
    <#
    .SYNOPSIS
        Returns a hashtable with Width and Height by parsing the image file's binary header.
    .NOTES
        Reads only the minimum bytes needed from each format's header - no image decoding,
        no external tools, no codec dependencies. Supports JPEG, PNG, GIF, and WebP.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath
    )

    $ext = [System.IO.Path]::GetExtension($FilePath).ToLower()

    $fs = [System.IO.File]::OpenRead($FilePath)
    try {
        $br = [System.IO.BinaryReader]::new($fs)
        try {
            switch ($ext) {

                { $_ -in '.jpg', '.jpeg' } {
                    # Scan forward through JPEG markers until an SOF marker is found.
                    # The spec allows any number of 0xFF fill/pad bytes before a marker byte,
                    # so after the initial 0xFF we keep consuming 0xFF until we get a non-FF byte.
                    # Standalone markers (RST0-7=D0-D7, SOI=D8, EOI=D9) carry no length word.
                    # All multi-byte reads use explicit [int] casts before shifting to prevent
                    # sign-extension and overflow errors when the high byte is >= 0x80.
                    $null = $br.ReadBytes(2)   # skip SOI (FF D8)
                    while ($fs.Position -lt $fs.Length - 1) {
                        # Seek to next 0xFF
                        $b = $br.ReadByte()
                        if ($b -ne 0xFF) { throw "Invalid JPEG marker (expected 0xFF, got 0x$("{0:X2}" -f $b))" }
                        # Consume any padding 0xFF bytes
                        do { $marker = $br.ReadByte() } while ($marker -eq 0xFF)
                        # Standalone markers have no length or payload
                        if ($marker -ge 0xD0 -and $marker -le 0xD9) { continue }
                        $segLen = ([int]$br.ReadByte() -shl 8) -bor [int]$br.ReadByte()
                        # SOF markers that carry dimensions (exclude DHT=C4, DAC=CC, JPG=C8)
                        if ($marker -ge 0xC0 -and $marker -le 0xCF -and
                            $marker -ne 0xC4 -and $marker -ne 0xC8 -and $marker -ne 0xCC) {
                            $null = $br.ReadByte()  # precision
                            $h = ([int]$br.ReadByte() -shl 8) -bor [int]$br.ReadByte()
                            $w = ([int]$br.ReadByte() -shl 8) -bor [int]$br.ReadByte()
                            return @{ Width = $w; Height = $h }
                        }
                        # Skip payload (segLen includes its own 2 bytes)
                        $null = $br.ReadBytes($segLen - 2)
                    }
                    throw "No SOF marker found in JPEG"
                }

                '.png' {
                    # PNG: 8-byte signature, then IHDR chunk: 4-byte length, 4-byte "IHDR",
                    # 4-byte width (BE), 4-byte height (BE)
                    $null = $br.ReadBytes(16)  # skip signature + chunk length + "IHDR"
                    $wBytes = $br.ReadBytes(4)
                    $hBytes = $br.ReadBytes(4)
                    $w = [int](($wBytes[0] -shl 24) -bor ($wBytes[1] -shl 16) -bor ($wBytes[2] -shl 8) -bor $wBytes[3])
                    $h = [int](($hBytes[0] -shl 24) -bor ($hBytes[1] -shl 16) -bor ($hBytes[2] -shl 8) -bor $hBytes[3])
                    return @{ Width = $w; Height = $h }
                }

                '.gif' {
                    # GIF: 6-byte header ("GIF87a" or "GIF89a"), then 2-byte LE width, 2-byte LE height
                    $null = $br.ReadBytes(6)
                    $w = [int]([uint16](($br.ReadByte()) -bor ($br.ReadByte() -shl 8)))
                    $h = [int]([uint16](($br.ReadByte()) -bor ($br.ReadByte() -shl 8)))
                    return @{ Width = $w; Height = $h }
                }

                '.webp' {
                    # WebP: "RIFF" [4-byte LE file size] "WEBP" [4-byte chunk FourCC] ...
                    # VP8  (lossy):  FourCC="VP8 ", skip 10 bytes, then 2-byte LE w (mask &0x3FFF), 2-byte LE h (mask &0x3FFF)
                    # VP8L (lossless): FourCC="VP8L", 1-byte signature 0x2F, then 28-bit packed: w-1 in bits 0-13, h-1 in bits 14-27
                    # VP8X (extended): FourCC="VP8X", skip 10 bytes, 3-byte LE canvas_w-1, 3-byte LE canvas_h-1
                    $null = $br.ReadBytes(12)  # "RIFF" + size + "WEBP"
                    $fourCC = [System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4))
                    switch ($fourCC.TrimEnd()) {
                        'VP8' {
                            $null = $br.ReadBytes(10)  # chunk size + frame tag + start code + skip bytes
                            $w = [int]([uint16]($br.ReadByte() -bor ($br.ReadByte() -shl 8)) -band 0x3FFF)
                            $h = [int]([uint16]($br.ReadByte() -bor ($br.ReadByte() -shl 8)) -band 0x3FFF)
                            return @{ Width = $w; Height = $h }
                        }
                        'VP8L' {
                            $null = $br.ReadBytes(5)   # chunk size + signature byte 0x2F
                            $b = $br.ReadBytes(4)
                            $bits = [uint32]($b[0] -bor ($b[1] -shl 8) -bor ($b[2] -shl 16) -bor ($b[3] -shl 24))
                            $w = [int](($bits -band 0x3FFF) + 1)
                            $h = [int]((($bits -shr 14) -band 0x3FFF) + 1)
                            return @{ Width = $w; Height = $h }
                        }
                        'VP8X' {
                            $null = $br.ReadBytes(8)   # chunk size + flags + reserved
                            $wb = $br.ReadBytes(3)
                            $hb = $br.ReadBytes(3)
                            $w = [int](($wb[0] -bor ($wb[1] -shl 8) -bor ($wb[2] -shl 16)) + 1)
                            $h = [int](($hb[0] -bor ($hb[1] -shl 8) -bor ($hb[2] -shl 16)) + 1)
                            return @{ Width = $w; Height = $h }
                        }
                        default { throw "Unknown WebP chunk FourCC: '$fourCC'" }
                    }
                }

                default { throw "Unsupported extension for header parsing: '$ext'" }
            }
        }
        finally {
            $br.Dispose()
        }
    }
    finally {
        $fs.Dispose()
    }
}

#endregion

#region Screen / resolution helpers

function Get-PrimaryScreenResolution {
    Add-Type -AssemblyName System.Windows.Forms
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen
    @{
        Width  = [int]$screen.Bounds.Width
        Height = [int]$screen.Bounds.Height
    }
}

#endregion

#region Path / validation helpers

function Resolve-ImagePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ImageValue
    )

    if ([System.IO.Path]::IsPathRooted($ImageValue)) {
        $resolved = $ImageValue
    }
    else {
        $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
        $resolved = Join-Path $scriptDir $ImageValue
    }

    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        throw "Image file not found: $resolved"
    }

    $ext = [System.IO.Path]::GetExtension($resolved).ToLower()
    if ($allowedExtensions -notcontains $ext) {
        throw "Unsupported image extension '$ext'. Allowed: $($allowedExtensions -join ', ')"
    }

    $resolved
}

function Get-ImagesMatchingResolutionFromBasePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string[]]$Extensions,

        [Parameter(Mandatory = $true)]
        [double]$TolerancePercent,

        [Parameter(Mandatory = $true)]
        [int]$ThrottleLimit,

        [Parameter(Mandatory = $false)]
        [switch]$Recurse
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "BasePath is not a valid folder: $Path"
    }

    $screen = Get-PrimaryScreenResolution

    $t         = $TolerancePercent / 100
    $minWidth  = [math]::Floor($screen.Width   * (1 - $t))
    $maxWidth  = [math]::Ceiling($screen.Width  * (1 + $t))
    $minHeight = [math]::Floor($screen.Height  * (1 - $t))
    $maxHeight = [math]::Ceiling($screen.Height * (1 + $t))

    # Collect candidate files (extension filter only) before entering parallel block.
    # Get-ChildItem is fast; the slow part is opening each file to read its header.
    $gciParams = @{ LiteralPath = $Path; File = $true }
    if ($Recurse) { $gciParams['Recurse'] = $true }
    $candidates = Get-ChildItem @gciParams |
        Where-Object { $Extensions -contains $_.Extension.ToLower() }

    # Thread-safe bag for results. We store the full path string rather than
    # FileInfo objects because those are not safe to share across runspaces.
    $matchedPaths = [System.Collections.Concurrent.ConcurrentBag[string]]::new()

    # Capture everything the parallel scriptblock needs via $using:
    # Functions are not visible inside -Parallel runspaces, so dimension-reading
    # logic is inlined directly in the scriptblock.
    $candidates | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
        $filePath  = $_.FullName
        $bag       = $using:matchedPaths
        $minWidth  = $using:minWidth
        $maxWidth  = $using:maxWidth
        $minHeight = $using:minHeight
        $maxHeight = $using:maxHeight

        try {
            # --- Dimension reading (inlined; functions are not available inside -Parallel) ---
            $ext2 = [System.IO.Path]::GetExtension($filePath).ToLower()
            $fs2  = [System.IO.File]::OpenRead($filePath)
            try {
                $br2 = [System.IO.BinaryReader]::new($fs2)
                try {
                    switch ($ext2) {
                        { $_ -in '.jpg', '.jpeg' } {
                            $null = $br2.ReadBytes(2)
                            while ($fs2.Position -lt $fs2.Length - 1) {
                                $b2 = $br2.ReadByte()
                                if ($b2 -ne 0xFF) { throw "Invalid JPEG marker (expected 0xFF, got 0x$("{0:X2}" -f $b2))" }
                                do { $marker = $br2.ReadByte() } while ($marker -eq 0xFF)
                                if ($marker -ge 0xD0 -and $marker -le 0xD9) { continue }
                                $segLen = ([int]$br2.ReadByte() -shl 8) -bor [int]$br2.ReadByte()
                                if ($marker -ge 0xC0 -and $marker -le 0xCF -and
                                    $marker -ne 0xC4 -and $marker -ne 0xC8 -and $marker -ne 0xCC) {
                                    $null = $br2.ReadByte()
                                    $h = ([int]$br2.ReadByte() -shl 8) -bor [int]$br2.ReadByte()
                                    $w = ([int]$br2.ReadByte() -shl 8) -bor [int]$br2.ReadByte()
                                    break
                                }
                                $null = $br2.ReadBytes($segLen - 2)
                            }
                        }
                        '.png' {
                            $null = $br2.ReadBytes(16)
                            $wBytes = $br2.ReadBytes(4); $hBytes = $br2.ReadBytes(4)
                            $w = [int](($wBytes[0] -shl 24) -bor ($wBytes[1] -shl 16) -bor ($wBytes[2] -shl 8) -bor $wBytes[3])
                            $h = [int](($hBytes[0] -shl 24) -bor ($hBytes[1] -shl 16) -bor ($hBytes[2] -shl 8) -bor $hBytes[3])
                        }
                        '.gif' {
                            $null = $br2.ReadBytes(6)
                            $w = [int]([uint16]($br2.ReadByte() -bor ($br2.ReadByte() -shl 8)))
                            $h = [int]([uint16]($br2.ReadByte() -bor ($br2.ReadByte() -shl 8)))
                        }
                        '.webp' {
                            $null = $br2.ReadBytes(12)
                            $fourCC = [System.Text.Encoding]::ASCII.GetString($br2.ReadBytes(4))
                            switch ($fourCC.TrimEnd()) {
                                'VP8' {
                                    $null = $br2.ReadBytes(10)
                                    $w = [int]([uint16]($br2.ReadByte() -bor ($br2.ReadByte() -shl 8)) -band 0x3FFF)
                                    $h = [int]([uint16]($br2.ReadByte() -bor ($br2.ReadByte() -shl 8)) -band 0x3FFF)
                                }
                                'VP8L' {
                                    $null = $br2.ReadBytes(5)
                                    $b2 = $br2.ReadBytes(4)
                                    $bits = [uint32]($b2[0] -bor ($b2[1] -shl 8) -bor ($b2[2] -shl 16) -bor ($b2[3] -shl 24))
                                    $w = [int](($bits -band 0x3FFF) + 1)
                                    $h = [int]((($bits -shr 14) -band 0x3FFF) + 1)
                                }
                                'VP8X' {
                                    $null = $br2.ReadBytes(8)
                                    $wb2 = $br2.ReadBytes(3); $hb2 = $br2.ReadBytes(3)
                                    $w = [int](($wb2[0] -bor ($wb2[1] -shl 8) -bor ($wb2[2] -shl 16)) + 1)
                                    $h = [int](($hb2[0] -bor ($hb2[1] -shl 8) -bor ($hb2[2] -shl 16)) + 1)
                                }
                                default { throw "Unknown WebP chunk: '$fourCC'" }
                            }
                        }
                        default { throw "Unsupported extension: '$ext2'" }
                    }
                }
                finally { $br2.Dispose() }
            }
            finally { $fs2.Dispose() }
            # --- End dimension reading ---

            if ($w -ge $minWidth -and $w -le $maxWidth -and $h -ge $minHeight -and $h -le $maxHeight) {
                $bag.Add($filePath)
            }
        }
        catch {
            # Write-Warning is safe from parallel runspaces in PS 7
            Write-Warning "Skipping '$filePath': could not read dimensions - $_"
        }
    }

    @{
        Screen   = $screen
        Bounds   = @{ MinWidth = $minWidth; MaxWidth = $maxWidth; MinHeight = $minHeight; MaxHeight = $maxHeight }
        Matching = @($matchedPaths)   # snapshot to a plain array before returning
    }
}

#endregion

#region WinRT lock-screen helpers

function Get-WinRtAsTaskMethods {
    $type = [System.WindowsRuntimeSystemExtensions]

    $generic = $type.GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and
        $_.IsGenericMethodDefinition -and
        $_.GetParameters().Count -eq 1 -and
        $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
    } | Select-Object -First 1

    $nonGeneric = $type.GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and
        -not $_.IsGenericMethod -and
        $_.GetParameters().Count -eq 1
    } | Select-Object -First 1

    if (-not $generic -or -not $nonGeneric) {
        throw "Could not locate WinRT AsTask() methods. Ensure System.Runtime.WindowsRuntime is available."
    }

    @{
        Generic    = $generic
        NonGeneric = $nonGeneric
    }
}

function Await-WinRt {
    param(
        [Parameter(Mandatory = $true)]
        $WinRtAsyncOperation,

        [Parameter(Mandatory = $true)]
        [Type]$ResultType,

        [Parameter(Mandatory = $true)]
        [System.Reflection.MethodInfo]$AsTaskGeneric
    )

    $asTask  = $AsTaskGeneric.MakeGenericMethod($ResultType)
    $netTask = $asTask.Invoke($null, @($WinRtAsyncOperation))
    $null    = $netTask.Wait(-1)
    $netTask.Result
}

function Await-WinRtAction {
    param(
        [Parameter(Mandatory = $true)]
        $WinRtAsyncAction,

        [Parameter(Mandatory = $true)]
        [System.Reflection.MethodInfo]$AsTaskNonGeneric
    )

    $netTask = $AsTaskNonGeneric.Invoke($null, @($WinRtAsyncAction))
    $null    = $netTask.Wait(-1)
}

function Set-LockScreenImageWinRt {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ImagePath
    )

    Add-Type -AssemblyName System.Runtime.WindowsRuntime

    [Windows.System.UserProfile.LockScreen, Windows.System.UserProfile, ContentType = WindowsRuntime] | Out-Null
    [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime] | Out-Null

    $asTask = Get-WinRtAsTaskMethods

    $storageFile = Await-WinRt -WinRtAsyncOperation ([Windows.Storage.StorageFile]::GetFileFromPathAsync($ImagePath)) -ResultType ([Windows.Storage.StorageFile]) -AsTaskGeneric $asTask.Generic

    Await-WinRtAction -WinRtAsyncAction ([Windows.System.UserProfile.LockScreen]::SetImageFileAsync($storageFile)) -AsTaskNonGeneric $asTask.NonGeneric
}

#endregion

try {
    # -WhatIf is only meaningful for BasePath (where a random image is chosen).
    # Warn and ignore it when -Image is supplied - the caller named the file explicitly.
    if ($WhatIfPreference -and $PSCmdlet.ParameterSetName -eq 'Image') {
        Write-Warning "-WhatIf has no effect when -Image is specified directly."
    }

    $selectedImagePath = $null

    if ($PSCmdlet.ParameterSetName -eq 'Image') {
        $selectedImagePath = Resolve-ImagePath -ImageValue $Image
    }
    else {
        $result = Get-ImagesMatchingResolutionFromBasePath -Path $BasePath -Extensions $allowedExtensions -TolerancePercent $Tolerance -ThrottleLimit $ThrottleLimit -Recurse:$Recurse

        if ($result.Matching.Count -lt 1) {
            $s = $result.Screen
            $b = $result.Bounds
            throw "No matching images found in '$BasePath'. Screen ${($s.Width)}x${($s.Height)}; allowed range W:${($b.MinWidth)}-${($b.MaxWidth)} H:${($b.MinHeight)}-${($b.MaxHeight)}; tolerance=${Tolerance}%."
        }

        $selectedImagePath = Get-Random -InputObject $result.Matching

        # -WhatIf: report what would be chosen without touching the lock screen.
        if ($WhatIfPreference) {
            $s = $result.Screen
            $b = $result.Bounds
            Write-Host "What if: would set lock screen to '$selectedImagePath'"
            Write-Host "  Screen resolution : $($s.Width) x $($s.Height)"
            Write-Host "  Tolerance         : $($Tolerance)%  (W: $($b.MinWidth)-$($b.MaxWidth)  H: $($b.MinHeight)-$($b.MaxHeight))"
            Write-Host "  Eligible images   : $($result.Matching.Count)"
            return
        }
    }

    $tempDir  = [System.IO.Path]::GetTempPath()
    $tempFile = Join-Path $tempDir "$([guid]::NewGuid())$([System.IO.Path]::GetExtension($selectedImagePath))"
    Copy-Item -LiteralPath $selectedImagePath -Destination $tempFile -Force

    try {
        Set-LockScreenImageWinRt -ImagePath $tempFile
    }
    finally {
        Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
    }

    Write-Host "Lock screen image set to: $selectedImagePath"
}
catch {
    Write-Error $_
    exit 1
}
