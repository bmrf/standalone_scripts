#Requires -Version 5.1
<#
.SYNOPSIS
    Cleans up ONE Jellyfin library folder (movies or TV) on the NAS:
      Movies:  Movie Name (Year)\Movie Name (Year) - 1080p.ext
      TV:      Series Name (Year)\Season 01\Series Name (Year) S01E01.ext
    Also moves low-resolution files and inferior duplicates to "_for_manual_review",
    and deletes OS junk files (.DS_Store, ._*, Thumbs.db, desktop.ini).

.DESCRIPTION
    Run once per library folder, e.g. \\servername\movies, then \\servername\tv shows.

    - Prompts for the folder if -Path isn't given, and checks it is reachable and writable.
    - Detects whether the folder holds movies or TV (folder name, then episode numbering in
      a sample of files) and asks you to confirm. Override with -MediaType Movies|TV.
    - Never enters extras/sample folders, the review folder, hidden/recycle/snapshot folders,
      or (in each mode) the other media type's folders.
    - Movies: title/year/resolution parsed from the filename (falls back to the folder name for
      the year). TV: series from the series folder (or filename), season/episode from SxxEyy or 1x01
      (or Pt/Part/Episode N for miniseries: Season 01, or the season folder's number),
      multi-episode files kept as S01E01-E02, and an episode title kept when the name already
      has one after " - ".
    - Resolution from the filename, or from ffprobe when missing (-ProbeAll probes everything).
    - Moves to <library folder>\_for_manual_review (with an .ignore file so Jellyfin skips it),
      with the reason recorded:
        * files below -MinResolution (default 720p)
        * duplicates (same movie, or same series+season+episode): keeps the highest resolution,
          then the largest file.
      Files whose resolution can't be determined are never moved for being low-resolution.
    - Movies with no release year in the file name or its folder name:
        * resolution known (tag in the name, or read by ffprobe): named with a (YEAR) placeholder,
          e.g. "The Matrix (YEAR)\The Matrix (YEAR) - 1080p.mkv", so they're easy to find and fix;
        * resolution unknown: moved to the review folder (the whole folder when nothing else in it
          is staying).
      -KeepNoYear leaves them all in place and just lists them. When the file name has the year,
      the folder is renamed from it.
    - Organizes into per-movie / per-series + season folders (disable with -NoFolders).
    - Subtitles (.srt/.ass/.ssa/.vtt) sharing the video's base name move with it.
    - Deletes OS junk (.DS_Store, ._*, Thumbs.db, desktop.ini) unless -KeepMacJunk. This is the one change
      -Undo cannot reverse.
    - Folders directly under the library that contain no movie/episode file at all (only sample
      clips, .nfo/.txt files, archives, artwork...) are moved to the review folder as a whole.
    - Removes empty folders: ones that are already empty (or hold only OS junk), and ones
      left empty by the moves. Shown in the preview; -Undo recreates them.
    - Preview + full plan CSV first; nothing changes until you type YES.
    - Logs every change as it happens; -Undo <log.csv> reverses a run.

.EXAMPLE
    .\Clean-JellyfinLibrary.ps1
.EXAMPLE
    .\Clean-JellyfinLibrary.ps1 -Path \\servername\foldername -MediaType TV -ProbeAll
.EXAMPLE
    .\Clean-JellyfinLibrary.ps1 -Undo "$HOME\Documents\jellyfin-cleanup-log-20260927-101500.csv"
#>
[CmdletBinding()]
param(
    # Library folder to clean up. Prompted for if omitted.
    [string]$Path,

    # Auto = detect and confirm.
    [ValidateSet('Auto', 'Movies', 'TV')]
    [string]$MediaType = 'Auto',

    # Folder names (at any depth) that are never scanned or touched.
    [string[]]$ExcludeFolder = @(
        'extras', 'trailers', 'featurettes', 'behind the scenes', 'deleted scenes',
        'interviews', 'scenes', 'shorts', 'clips', 'other', 'sample', 'samples'
    ),

    # Library container folder names. Never renamed/removed; the other type's are skipped.
    [string[]]$MovieFolderNames = @('movies', 'movie', 'films', 'film'),
    [string[]]$TvFolderNames    = @('tv', 'tv shows', 'tvshows', 'shows', 'series'),

    [ValidateSet('480p', '576p', '720p', '1080p', '2160p')]
    [string]$MinResolution = '720p',

    # Created inside the library folder, e.g. \\server\ssd\movies\_for_manual_review.
    [string]$ReviewFolderName = '_for_manual_review',

    # Video-extension files smaller than this are ignored.
    [int]$MinFileSizeMB = 20,

    # Rename in place instead of organizing into movie / series + season folders.
    [switch]$NoFolders,

    # Movies: leave files/folders with no release year in place (just list them) instead of
    # moving them to the review folder.
    [switch]$KeepNoYear,

    # Don't delete OS junk files (.DS_Store, ._*, Thumbs.db, desktop.ini).
    [switch]$KeepMacJunk,

    # Path to ffprobe.exe. If omitted, looks next to this script, then on PATH.
    [string]$FfprobePath,

    # Probe every file with ffprobe instead of trusting resolution tags in filenames.
    [switch]$ProbeAll,

    [int]$PreviewCount = 5,

    [string]$LogDirectory = [Environment]::GetFolderPath('MyDocuments'),

    [string]$Undo,

    # Show the list of options and exit. "--help", "-h" and "/?" also work.
    [switch]$Help
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Show-Usage {
    $name = Split-Path -Path $PSCommandPath -Leaf
    $text = @"

Jellyfin library cleanup - renames, organizes and tidies ONE movie or TV library folder.
Run it once per library folder. Nothing changes until you review the preview and type YES.

USAGE
  .\$name [-Path <folder>] [-MediaType Auto|Movies|TV] [options]
  .\$name -Undo <log.csv>
  .\$name -Help

TARGET
  -Path <folder>            Library folder to clean up, e.g. \\10.1.0.189\ssd\movies
                            Prompted for if omitted (Enter reuses the last path that worked).
  -MediaType <type>         Auto (default): detect and ask you to confirm. Or Movies / TV.

RESOLUTION AND REVIEW
  -MinResolution <res>      Files below this go to the review folder. Default: 720p
                            Values: 480p, 576p, 720p, 1080p, 2160p
  -ProbeAll                 Read every file's real resolution with ffprobe, ignoring
                            resolution tags in filenames. (By default only untagged files.)
  -FfprobePath <file>       Location of ffprobe.exe. Default: next to this script, then PATH.
  -ReviewFolderName <name>  Review folder created inside the target. Default: _for_manual_review
                            Also receives top-level folders that contain no movie/episode file
                            (e.g. only a sample clip and an .nfo).

ORGANIZING AND CLEANUP
  -NoFolders                Rename files in place; don't create movie / series / season folders.
  -KeepNoYear               Movies: leave folders/files with no release year in place (just list
                            them). By default they're named "Title (YEAR)" when the resolution is
                            known, otherwise moved to the review folder.
  -KeepMacJunk              Don't delete .DS_Store, ._*, Thumbs.db and desktop.ini files.
  -MinFileSizeMB <n>        Ignore video files smaller than this. Default: 20

SCANNING
  -ExcludeFolder <names>    Folder names never scanned. Default: extras, trailers, featurettes,
                            behind the scenes, deleted scenes, interviews, scenes, shorts,
                            clips, other, sample, samples
  -MovieFolderNames <names> Names treated as movie libraries. Default: movies, movie, films, film
  -TvFolderNames <names>    Names treated as TV libraries. Default: tv, tv shows, tvshows,
                            shows, series

OUTPUT AND UNDO
  -PreviewCount <n>         Changes shown per section in the preview. Default: 5
  -LogDirectory <folder>    Where plan and change logs go. Default: your Documents folder
  -Undo <log.csv>           Reverse a previous run using its change log.
                            (Deleted OS junk files are not restored.)
  -Help                     Show this list. --help, -h and /? also work.

EXAMPLES
  .\$name
  .\$name -Path \\10.1.0.189\ssd\movies -MinResolution 1080p -ProbeAll
  .\$name -Path \\servername\foldername -MediaType TV -KeepMacJunk
  .\$name -Undo "`$HOME\Documents\jellyfin-cleanup-log-20260927-101500.csv"

For the full description:  Get-Help .\$name -Full

"@
    Write-Host $text
}

# "--help" etc. aren't PowerShell-style switches, so they arrive as the first positional value (-Path).
if ($Help -or ($Path -and ($Path -in @('--help', '-help', '-h', '--h', '/?', '/h', 'help', '?')))) {
    Show-Usage
    return
}

trap {
    Write-Host ''
    Write-Host ("ERROR at line {0}: {1}" -f $_.InvocationInfo.ScriptLineNumber, $_.InvocationInfo.Line.Trim()) -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    break
}

$VideoExtensions     = @('.mkv', '.mp4', '.m4v', '.avi', '.mov', '.wmv', '.ts', '.m2ts', '.webm', '.mpg', '.mpeg')
$SubtitleExtensions  = @('.srt', '.ass', '.ssa', '.vtt')
$ResolutionRank      = @{ '480p' = 1; '576p' = 2; '720p' = 3; '1080p' = 4; '2160p' = 5 }
$MinRank             = $ResolutionRank[$MinResolution]
$ReviewHelperFiles   = @('.ignore', '_review_reasons.csv')
$ContainerNames      = @($MovieFolderNames) + @($TvFolderNames)
$WindowsJunkNames    = @('Thumbs.db', 'desktop.ini', 'ehthumbs.db', 'ehthumbs_vista.db')
$LegacyReviewNames   = @('for_manual_review')   # name used by earlier versions; still never scanned
$MaxYear             = (Get-Date).Year + 1

$ResolutionPattern   = '(?i)(?<![a-z0-9])(2160p|1080p|1080i|720p|576p|480p|4k|uhd)(?![a-z0-9])'
$EpisodePattern      = '(?i)(?<![a-z0-9])s(\d{1,2}) ?e(\d{1,3})(?:-?e(\d{1,3})|-(\d{1,3}))?(?![0-9])'
$AltEpisodePattern   = '(?i)(?<![a-z0-9])(\d{1,2})x(\d{2,3})(?![0-9])'
# Numbering with no season in the name: "Pt.5", "Part 5", "Part.Five", "Episode 5", "Ep-05", "Part 5 of 10",
# "5of10". The season comes from a folder name ("Season 2", "Show.S02", "Series 2"), else Season 01.
$NumberWords         = @{ one = 1; two = 2; three = 3; four = 4; five = 5; six = 6; seven = 7; eight = 8; nine = 9; ten = 10
                          eleven = 11; twelve = 12; thirteen = 13; fourteen = 14; fifteen = 15; sixteen = 16
                          seventeen = 17; eighteen = 18; nineteen = 19; twenty = 20 }
$PartEpisodePattern  = '(?i)(?<![a-z0-9])(?:pt|part|ep|episode)[ -]?(\d{1,3}|' + (@($NumberWords.Keys) -join '|') +
                       ')(?: ?of ?\d{1,3})?(?![a-z0-9])|(?<![a-z0-9])(\d{1,2}) ?of ?\d{1,2}(?![a-z0-9])'
$SeasonTokenPattern  = '(?i)(?<![a-z0-9])(s\d{1,2}( ?e\d{1,3})?|season ?\d+|complete|\d{1,2}x\d{2,3}|(?:pt|part) ?\d{1,3}|\d{1,2} ?of ?\d{1,2})(?![a-z0-9])'
$SeasonFolderPattern = '(?i)^(season ?\d+|specials|s\d{1,2})$'
$ReleaseTagPattern   = '(?i)(?<![a-z0-9])(2160p|1080p|1080i|720p|576p|480p|4k|uhd|web[ -]?dl|webrip|web|bluray|blu[ -]?ray|brrip|bdrip|hdtv|dvdrip|dvdscr|dvd|hdrip|xvid|divx|remux|x264|x265|h ?26[45]|hevc|avc|aac[0-9.]*|e?ac3|ddp?[0-9.]*|dts|atmos|proper|repack|internal|amzn|nf|dsnp|hmax|atvp|hulu|10bit|hdr[0-9]*|dv)(?![a-z0-9])'

$script:DirCache        = @{}
$script:Ffprobe         = $null
$script:JunkFiles       = New-Object System.Collections.Generic.List[object]
$script:DirInfo         = @{}   # folder -> child folders + count of files that will remain
$script:SkipFolderNames = @()
$script:LogFile         = $null

# ========================================================================================
# General helpers
# ========================================================================================

function Move-PathSafe {
    # Literal-path rename/move for files or folders, including case-only renames.
    param([string]$Source, [string]$Destination)

    if ($Source -ceq $Destination) { return }
    $isDir = Test-Path -LiteralPath $Source -PathType Container

    if ($Source -ieq $Destination) {
        $temp = '{0}.tmp-{1}' -f $Source, [guid]::NewGuid().ToString('N').Substring(0, 8)
        if ($isDir) { [IO.Directory]::Move($Source, $temp); [IO.Directory]::Move($temp, $Destination) }
        else        { [IO.File]::Move($Source, $temp);      [IO.File]::Move($temp, $Destination) }
        return
    }

    if (Test-Path -LiteralPath $Destination) { throw "Destination already exists: $Destination" }
    if ($isDir) { [IO.Directory]::Move($Source, $Destination) }
    else        { [IO.File]::Move($Source, $Destination) }
}

function Get-Leaf {
    # Last path segment; returns "ssd" for a share root like \\server\ssd (Split-Path returns "").
    param([string]$PathText)
    return $PathText.TrimEnd('\').Split('\')[-1]
}

function Get-Parent {
    param([string]$PathText)
    $t = $PathText.TrimEnd('\')
    $i = $t.LastIndexOf('\')
    if ($i -le 1) { return $null }
    return $t.Substring(0, $i)
}

function Get-RelativePath {
    param([string]$FullName, [string]$Root)
    if ($FullName.StartsWith("$Root\", [StringComparison]::OrdinalIgnoreCase)) {
        return $FullName.Substring($Root.Length + 1)
    }
    return $FullName
}

function Get-DisplayPath {
    param([string]$FullName, [string]$Root)
    $rel = Get-RelativePath $FullName $Root
    if ($rel -eq $FullName) { return $FullName }
    return ('{0}\{1}' -f (Get-Leaf $Root), $rel)
}

function Format-Size {
    param([long]$Bytes)
    return ('{0:N2} GB' -f ($Bytes / 1GB))
}

function ConvertTo-Spaced {
    # "Movie.Name.2009.1080p" -> "Movie Name 2009 1080p"; keeps dots in "Dr. Strangelove".
    param([string]$Text)
    $spaces     = ([regex]::Matches($Text, ' ')).Count
    $separators = ([regex]::Matches($Text, '[._]')).Count
    if ($separators -gt $spaces) { return ($Text -replace '[._]+', ' ') }
    return ($Text -replace '_+', ' ')
}

function Format-Title {
    # Trim trailing separators/brackets, collapse spaces, title-case all-lowercase names.
    param([string]$Text)
    $t = $Text -replace '[\s\(\[\{\-\.,]+$', ''
    $t = $t -replace '^[\s\-\.,]+', ''
    $t = ($t -replace '\s{2,}', ' ').Trim()
    if ($t -and $t -ceq $t.ToLower()) { $t = (Get-Culture).TextInfo.ToTitleCase($t) }
    return $t
}

function Get-ResolutionTag {
    param([string]$Text)
    $m = [regex]::Match($Text, $ResolutionPattern)
    if (-not $m.Success) { return $null }
    $r = $m.Groups[1].Value.ToLower()
    if ($r -eq '4k' -or $r -eq 'uhd') { $r = '2160p' }
    if ($r -eq '1080i') { $r = '1080p' }
    return $r
}

function Test-MacJunk {
    # OS junk: macOS .DS_Store and AppleDouble files ("._Name", sometimes mangled to ". Name"), and
    # Windows' hidden Thumbs.db / desktop.ini (Explorer creates these on network shares, and they
    # make a folder look empty in Explorer while it isn't). Size caps keep real files safe.
    param($Item)
    if ($Item.Name -eq '.DS_Store' -or $Item.Name -eq '._.DS_Store') { return $true }
    if ($WindowsJunkNames -contains $Item.Name -and $Item.Length -le 64MB) { return $true }
    if (($Item.Name.StartsWith('._') -or $Item.Name.StartsWith('. ')) -and $Item.Length -le 1MB) { return $true }
    return $false
}

function Test-RealVideo {
    # A playable movie/episode file: video extension, not a dot-file, not tiny, not a sample clip.
    param($Item)
    if ($VideoExtensions -notcontains $Item.Extension.ToLower()) { return $false }
    if ($Item.Name.StartsWith('.')) { return $false }
    if ($Item.Length -lt ($MinFileSizeMB * 1MB)) { return $false }
    if ($Item.BaseName -match '(?i)(^|[\s._\-])sample([\s._\-]|$)') { return $false }
    return $true
}

function Test-SkippedFolder {
    param([string]$Name)
    if ($Name.StartsWith('.') -or $Name.StartsWith('#') -or $Name.StartsWith('$')) { return $true }
    if ($Name -ieq $ReviewFolderName -or $LegacyReviewNames -contains $Name) { return $true }
    if ($ExcludeFolder -contains $Name) { return $true }
    if ($script:SkipFolderNames -contains $Name) { return $true }
    return $false
}

function Get-DirectoryFiles {
    param([string]$Directory)
    if (-not $script:DirCache.ContainsKey($Directory)) {
        $script:DirCache[$Directory] = @(Get-ChildItem -LiteralPath $Directory -File -Force -ErrorAction SilentlyContinue)
    }
    return $script:DirCache[$Directory]
}

function Get-VideoFiles {
    # Recursive walk that prunes skipped folders and collects OS junk along the way.
    param([string]$Directory)

    $items = @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction SilentlyContinue)
    $files = @($items | Where-Object { -not $_.PSIsContainer })
    $script:DirCache[$Directory] = $files

    # Files that will still be here after junk deletion (junk only counts as content with -KeepMacJunk).
    $remaining = 0
    foreach ($fi in $files) { if ($KeepMacJunk -or -not (Test-MacJunk $fi)) { $remaining++ } }
    $script:DirInfo[$Directory] = [pscustomobject]@{
        Children   = @($items | Where-Object { $_.PSIsContainer } | ForEach-Object { $_.FullName })
        Remaining  = $remaining
        RealVideos = @($files | Where-Object { Test-RealVideo $_ }).Count
        Names      = @($files | Where-Object { $KeepMacJunk -or -not (Test-MacJunk $_) } | ForEach-Object { $_.Name })
    }

    foreach ($item in $items) {
        if ($item.PSIsContainer) {
            if (Test-SkippedFolder $item.Name) { continue }
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            Get-VideoFiles -Directory $item.FullName
        }
        elseif (Test-MacJunk $item) {
            $script:JunkFiles.Add($item)
        }
        elseif ($VideoExtensions -contains $item.Extension.ToLower()) {
            if ($item.Name.StartsWith('.')) { continue }
            if ($item.Length -lt ($MinFileSizeMB * 1MB)) { continue }
            $item
        }
    }
}

function Get-ReviewDirectory {
    # Inside the library folder (same share, so moves are instant renames). Jellyfin is kept out
    # of it by the .ignore file written there, and this script never scans it.
    param([string]$Root)
    return (Join-Path $Root $ReviewFolderName)
}

function Test-ProtectedDirectory {
    param([string]$Directory, [string]$Root)
    if ($Directory.TrimEnd('\') -ieq $Root) { return $true }
    $leaf = Get-Leaf $Directory
    return ($ContainerNames -contains $leaf -or $leaf -ieq $ReviewFolderName -or $LegacyReviewNames -contains $leaf)
}

function Find-Ffprobe {
    if ($FfprobePath) {
        if (Test-Path -LiteralPath $FfprobePath -PathType Leaf) { return (Resolve-Path -LiteralPath $FfprobePath).Path }
        throw "ffprobe not found at -FfprobePath: $FfprobePath"
    }
    $local = Join-Path $PSScriptRoot 'ffprobe.exe'
    if (Test-Path -LiteralPath $local -PathType Leaf) { return $local }
    $cmd = Get-Command 'ffprobe.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

function Get-VideoResolution {
    # First video stream's dimensions -> label. Width counts too, so 1920x800 is still 1080p.
    param([string]$File)

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $script:Ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of 'csv=p=0:s=x' $File 2>$null
    } finally {
        $ErrorActionPreference = $prevEap
    }

    $m = [regex]::Match(($out -join "`n"), '(\d+)x(\d+)')
    if (-not $m.Success) { return $null }
    $w = [int]$m.Groups[1].Value
    $h = [int]$m.Groups[2].Value

    if     ($w -ge 3200 -or $h -ge 1800) { return '2160p' }
    elseif ($w -ge 1800 -or $h -ge 1000) { return '1080p' }
    elseif ($w -ge 1200 -or $h -ge 700)  { return '720p' }
    elseif ($h -ge 540)                  { return '576p' }
    elseif ($h -gt 0)                    { return '480p' }
    return $null
}

function Get-SubtitleOps {
    param($File, [string]$SourceDir, [string]$TargetDir, [string]$NewBase, [string]$Action)
    foreach ($sub in (Get-DirectoryFiles -Directory $File.DirectoryName)) {
        if ($SubtitleExtensions -notcontains $sub.Extension.ToLower()) { continue }
        if (-not $sub.Name.StartsWith("$($File.BaseName).", [StringComparison]::OrdinalIgnoreCase)) { continue }
        $suffix = $sub.BaseName.Substring($File.BaseName.Length)   # ".en.forced", or ""
        [pscustomobject]@{
            Action      = $Action
            Source      = Join-Path $SourceDir $sub.Name
            Destination = Join-Path $TargetDir ($NewBase + $suffix + $sub.Extension.ToLower())
        }
    }
}

function Get-ListHeading {
    # "Title (3):" when all items are shown, "Title, first 8 of 40:" when the list is cut short.
    param([string]$Title, [int]$Total)
    if ($Total -le $PreviewCount) { return ('{0} ({1}):' -f $Title, $Total) }
    return ('{0}, first {1} of {2}:' -f $Title, $PreviewCount, $Total)
}

function Write-ReportLine {
    # "  Label<padding> : value" with the colon always in the same column.
    param([string]$Label, $Value, [string]$Color)
    $line = '  {0,-36}: {1}' -f $Label, $Value
    if ($Color) { Write-Host $line -ForegroundColor $Color } else { Write-Host $line }
}

function Write-LogRow {
    param($Entry, [string]$Action, [string]$Source, [string]$Destination, [string]$Status, [string]$ErrorText)
    [pscustomobject]@{
        Time = (Get-Date -Format s); Kind = [string]$Entry.Kind; Reason = [string]$Entry.Reason; Action = $Action
        Source = $Source; Destination = $Destination; Status = $Status; Error = $ErrorText
    } | Export-Csv -LiteralPath $script:LogFile -NoTypeInformation -Append
}

# ========================================================================================
# Movie parsing
# ========================================================================================

function Get-MovieInfo {
    # Title / Year / Resolution from a name, or $null if no year is found.
    param([string]$BaseName)

    $s = ConvertTo-Spaced $BaseName
    $resMatch = [regex]::Match($s, $ResolutionPattern)

    # Year = last plausible year not at the very start (e.g. "2001 A Space Odyssey") and before
    # the resolution tag; future years (e.g. "Blade Runner 2049") are ignored.
    $limit = $s.Length
    if ($resMatch.Success) { $limit = $resMatch.Index }
    $yearMatch = $null
    foreach ($m in [regex]::Matches($s, '(?<!\d)(19\d{2}|20\d{2})(?!\d)')) {
        if ($m.Index -gt 0 -and $m.Index -lt $limit -and [int]$m.Value -le $MaxYear) { $yearMatch = $m }
    }
    if (-not $yearMatch) { return $null }

    $title = Format-Title $s.Substring(0, $yearMatch.Index)
    if (-not $title) { return $null }

    [pscustomobject]@{ Title = $title; Year = $yearMatch.Value; Resolution = (Get-ResolutionTag $s) }
}

function Get-NoYearTitle {
    # Title from a name that has no year: drop a "(YEAR)" placeholder and anything from the
    # first release tag on ("American.Hustle.DVDRip.XviD-GRP" -> "American Hustle").
    param([string]$Text)
    $s = ConvertTo-Spaced $Text
    $s = $s -replace '(?i)\(\s*year\s*\)', ' '
    foreach ($m in [regex]::Matches($s, $ReleaseTagPattern)) {
        if ($m.Index -gt 0) { $s = $s.Substring(0, $m.Index); break }
    }
    $s = $s -replace '\[[^\]]*\]', ' '
    return (Format-Title $s)
}

# ========================================================================================
# TV parsing
# ========================================================================================

function Get-EpisodeInfo {
    # Season / episode (/ end episode for multi-episode files) / optional episode title.
    # SeasonHint: season from the file's folder ("Season 02"), used only for Pt/Part/Episode numbering.
    param([string]$BaseName, $SeasonHint = $null)

    $s = ConvertTo-Spaced $BaseName
    $season = $null; $episode = $null; $endEp = $null; $isPart = $false
    $m = [regex]::Match($s, $EpisodePattern)
    if ($m.Success) {
        $season  = [int]$m.Groups[1].Value
        $episode = [int]$m.Groups[2].Value
        if ($m.Groups[3].Success)     { $endEp = [int]$m.Groups[3].Value }
        elseif ($m.Groups[4].Success) { $endEp = [int]$m.Groups[4].Value }
    } else {
        $m = [regex]::Match($s, $AltEpisodePattern)
        if ($m.Success) {
            $season  = [int]$m.Groups[1].Value
            $episode = [int]$m.Groups[2].Value
        } else {
            # Miniseries: "Pt.5" etc. -> season from the folder name, else Season 01.
            $m = [regex]::Match($s, $PartEpisodePattern)
            if (-not $m.Success) { return $null }
            $num = $m.Groups[1].Value
            if (-not $m.Groups[1].Success) { $num = $m.Groups[2].Value }
            if ($NumberWords.ContainsKey($num.ToLower())) { $episode = $NumberWords[$num.ToLower()] }
            else { $episode = [int]$num }
            if ($episode -lt 1) { return $null }
            $isPart = $true
            $season = 1
            if ($null -ne $SeasonHint) { $season = [int]$SeasonHint }
        }
    }
    # Guard against "S01E01-720p" being read as a range.
    if ($null -ne $endEp -and ($endEp -le $episode -or $endEp -gt $episode + 20)) { $endEp = $null }

    # Keep an episode title only when the name already has one after " - ".
    $title = $null
    $rest  = $s.Substring($m.Index + $m.Length)
    $tm = [regex]::Match($rest, '^\s*-\s*(.+)$')
    if ($tm.Success) {
        $t = $tm.Groups[1].Value
        $junk = [regex]::Match($t, $ReleaseTagPattern)
        if ($junk.Success) { $t = $t.Substring(0, $junk.Index) }
        $t = Format-Title $t
        if ($t) { $title = $t }
    }
    # "Ep-01.Undercover": for Pt/Ep numbering, text right after the number (before any release
    # tag) is the episode title. Not for "Pt.5-GROUP" (no space) or "Pt.5.HDTV.XviD" (tags only).
    if (-not $title -and $isPart) {
        $tm = [regex]::Match($rest, '^ +(\S.*)$')
        if ($tm.Success) {
            $t = $tm.Groups[1].Value
            $junk = [regex]::Match($t, $ReleaseTagPattern)
            if ($junk.Success) { $t = $t.Substring(0, $junk.Index) }
            $t = Format-Title $t
            if ($t) { $title = $t }
        }
    }

    [pscustomobject]@{
        Season = $season; Episode = $episode; EndEpisode = $endEp; Title = $title
        Prefix = $s.Substring(0, $m.Index); Resolution = (Get-ResolutionTag $s)
    }
}

function Get-SeriesInfo {
    # Series Title / Year from a folder name or filename prefix, e.g.
    # "Doctor.Who.2005.S01.1080p.WEB" -> Doctor Who / 2005.  Returns $null if nothing usable.
    param([string]$Text)
    if (-not $Text) { return $null }

    $s = ConvertTo-Spaced $Text
    foreach ($m in [regex]::Matches($s, $SeasonTokenPattern)) {
        if ($m.Index -gt 0) { $s = $s.Substring(0, $m.Index); break }
    }
    $r = [regex]::Match($s, $ResolutionPattern)
    if ($r.Success -and $r.Index -gt 0) { $s = $s.Substring(0, $r.Index) }
    # Release tags ("The.Pacific.HDTV.XviD-NoTV" -> "The Pacific").
    $r = [regex]::Match($s, $ReleaseTagPattern)
    if ($r.Success -and $r.Index -gt 0) { $s = $s.Substring(0, $r.Index) }

    $year = $null
    $yearMatch = $null
    foreach ($m in [regex]::Matches($s, '(?<!\d)(19\d{2}|20\d{2})(?!\d)')) {
        if ($m.Index -gt 0 -and [int]$m.Value -le $MaxYear) { $yearMatch = $m }
    }
    if ($yearMatch) {
        $year = $yearMatch.Value
        $s = $s.Substring(0, $yearMatch.Index)
    }

    $title = Format-Title $s
    if (-not $title) { return $null }
    [pscustomobject]@{ Title = $title; Year = $year }
}

# ========================================================================================
# Media type detection
# ========================================================================================

function Get-SampleVideoNames {
    param([string]$Root, [int]$Limit = 300)
    $names = New-Object System.Collections.Generic.List[string]
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Root)
    while ($stack.Count -gt 0 -and $names.Count -lt $Limit) {
        $d = $stack.Pop()
        foreach ($item in @(Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue)) {
            if ($item.PSIsContainer) {
                if (-not (Test-SkippedFolder $item.Name)) { $stack.Push($item.FullName) }
            } elseif ($VideoExtensions -contains $item.Extension.ToLower() -and -not $item.Name.StartsWith('.')) {
                $names.Add($item.BaseName)
                if ($names.Count -ge $Limit) { break }
            }
        }
    }
    return $names.ToArray()
}

function Get-DetectedType {
    param([string]$Root)

    $leaf = Get-Leaf $Root
    if ($TvFolderNames -contains $leaf)    { return [pscustomobject]@{ Type = 'TV';     Why = "folder is named '$leaf'" } }
    if ($MovieFolderNames -contains $leaf) { return [pscustomobject]@{ Type = 'Movies'; Why = "folder is named '$leaf'" } }

    $children = @(Get-ChildItem -LiteralPath $Root -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    $hasTv     = @($children | Where-Object { $TvFolderNames -contains $_ }).Count -gt 0
    $hasMovies = @($children | Where-Object { $MovieFolderNames -contains $_ }).Count -gt 0
    if ($hasTv -and $hasMovies) {
        return [pscustomobject]@{ Type = $null; Why = 'this folder contains both movie and TV folders - consider pointing at one of them instead' }
    }

    Write-Host 'Sampling files to detect the library type...' -ForegroundColor Cyan
    $names = @(Get-SampleVideoNames -Root $Root)
    if ($names.Count -eq 0) { return [pscustomobject]@{ Type = $null; Why = 'no video files found' } }

    $episodes = 0
    foreach ($n in $names) {
        $sp = ConvertTo-Spaced $n
        if ([regex]::IsMatch($sp, $EpisodePattern) -or [regex]::IsMatch($sp, $AltEpisodePattern)) { $episodes++ }
    }
    $pct = [math]::Round(($episodes / $names.Count) * 100)
    $why = "$episodes of $($names.Count) sampled files ($pct%) have episode numbers"
    if ($pct -ge 60) { return [pscustomobject]@{ Type = 'TV';     Why = $why } }
    if ($pct -le 20) { return [pscustomobject]@{ Type = 'Movies'; Why = $why } }
    return [pscustomobject]@{ Type = $null; Why = "$why - looks mixed" }
}

# ========================================================================================
# Undo mode
# ========================================================================================

if ($Undo) {
    if (-not (Test-Path -LiteralPath $Undo)) { throw "Undo log not found: $Undo" }
    $ops = @(Import-Csv -LiteralPath $Undo | Where-Object { $_.Status -eq 'Done' -and $_.Action -ne 'DeleteFile' })
    [array]::Reverse($ops)

    Write-Host "This will reverse $($ops.Count) operation(s) recorded in:" -ForegroundColor Yellow
    Write-Host "  $Undo"
    Write-Host '(Deleted OS junk files are not restored.)'
    if ((Read-Host 'Type YES to proceed') -cne 'YES') { Write-Host 'Cancelled.'; return }

    $failed = 0
    foreach ($op in $ops) {
        try {
            switch ($op.Action) {
                'CreateFolder' {
                    $left = @(Get-ChildItem -LiteralPath $op.Destination -Force -ErrorAction SilentlyContinue |
                              Where-Object { $ReviewHelperFiles -notcontains $_.Name })
                    if ($left.Count -eq 0) { Remove-Item -LiteralPath $op.Destination -Recurse -Force }
                    else { Write-Warning "Left non-empty folder in place: $($op.Destination)" }
                }
                'RemoveEmptyFolder' { [void][IO.Directory]::CreateDirectory($op.Source) }
                default             { Move-PathSafe -Source $op.Destination -Destination $op.Source }
            }
        } catch {
            $failed++
            Write-Warning "Undo failed for '$($op.Destination)': $($_.Exception.Message)"
        }
    }
    Write-Host "Undo complete. $failed failure(s)." -ForegroundColor Green
    return
}

# ========================================================================================
# 1-2. Get and validate the path
# ========================================================================================

Write-Host "`nJellyfin library cleanup" -ForegroundColor Cyan

$isElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

# Remember the last path that worked, so Enter can reuse it next time.
$lastPathFile = Join-Path $LogDirectory 'jellyfin-cleanup-lastpath.txt'
$lastPath = $null
if (Test-Path -LiteralPath $lastPathFile) {
    $lastPath = (Get-Content -LiteralPath $lastPathFile -TotalCount 1 -ErrorAction SilentlyContinue)
    if ($lastPath) { $lastPath = $lastPath.Trim() }
}

while ($true) {
    if (-not $Path) {
        if ($lastPath) {
            $Path = Read-Host "Library folder to clean up - press Enter for [$lastPath], type another path, or Q to quit"
            if (-not $Path.Trim()) { $Path = $lastPath }
        } else {
            $Path = Read-Host 'Library folder to clean up (e.g. \\10.1.0.189\ssd\movies), or Q to quit'
        }
    }
    if ($Path -match '^\s*q\s*$') { return }

    # Strip whitespace, surrounding quotes, invisible characters from pasting, and a trailing backslash.
    $Path = ($Path -replace '[\u200B-\u200D\uFEFF]', '').Trim().Trim('"', "'").Trim().TrimEnd('\')

    if (-not $Path) {
        Write-Warning 'No path was entered. Type or paste the full path (e.g. \\10.1.0.189\ssd\movies), then press Enter.'
        $Path = $null
        continue
    }

    # Get-Item reports the real reason (not found, access denied, network path not found...).
    $problem = $null
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if (-not $item.PSIsContainer) { $problem = 'that is a file, not a folder' }
    } catch {
        $problem = $_.Exception.Message
    }
    if (-not $problem) { break }

    Write-Warning "Can't use '$Path': $problem"
    if ($Path.StartsWith('\\')) {
        Write-Warning 'For a network share, check you are signed in to it, e.g.:  net use \\10.1.0.189\ssd /user:<username>'
        if ($isElevated) {
            Write-Warning 'This PowerShell is running as Administrator. Elevated sessions do not share the network'
            Write-Warning 'sign-ins/mapped drives of your normal session. Run the script from a normal PowerShell window,'
            Write-Warning 'or run the net use command above in this window first.'
        }
    }
    $Path = $null
}
$root = $Path
try { Set-Content -LiteralPath $lastPathFile -Value $root -ErrorAction Stop } catch { }

# Write check, so a permissions problem shows up now rather than halfway through a run.
$probeFile = Join-Path $root ('.jellyfin-cleanup-write-test-{0}.tmp' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    [IO.File]::WriteAllText($probeFile, '')
    Remove-Item -LiteralPath $probeFile -Force
    Write-Host "Path OK (reachable and writable): $root" -ForegroundColor Green
} catch {
    Write-Warning "Can read $root but can't write to it: $($_.Exception.Message)"
    Write-Warning 'The preview will work, but changes will fail. Sign in to the share as a media_admins account.'
    if ((Read-Host 'Continue anyway? (Y/N)') -notmatch '^\s*y') { return }
}

# ========================================================================================
# 3. Movies or TV?
# ========================================================================================

if ($MediaType -eq 'Auto') {
    $det = Get-DetectedType -Root $root
    if ($det.Type) {
        Write-Host ("Detected: {0}  ({1})" -f $det.Type, $det.Why) -ForegroundColor Cyan
        $prompt = 'Press Enter to accept, type M for Movies or T for TV, or Q to quit'
    } else {
        Write-Host ("Could not detect the library type: {0}" -f $det.Why) -ForegroundColor Yellow
        $prompt = 'Type M for Movies or T for TV, or Q to quit'
    }
    while ($true) {
        $a = (Read-Host $prompt).Trim()
        if ($a -match '^q$') { return }
        if ($a -match '^m') { $MediaType = 'Movies'; break }
        if ($a -match '^t') { $MediaType = 'TV'; break }
        if (-not $a -and $det.Type) { $MediaType = $det.Type; break }
    }
}

$isTv = ($MediaType -eq 'TV')
if ($isTv) { $script:SkipFolderNames = $MovieFolderNames; $unit = 'Episode' }
else       { $script:SkipFolderNames = $TvFolderNames;    $unit = 'Movie' }

function ConvertTo-YesNo { param([bool]$Value) if ($Value) { return 'Yes' } return 'No' }

Write-Host "`nRun settings ($MediaType)." -ForegroundColor Cyan
Write-ReportLine 'Library folder' $root
Write-ReportLine 'Mode' $MediaType
Write-ReportLine 'Minimum resolution' $MinResolution
Write-ReportLine 'Organize into folders' (ConvertTo-YesNo (-not $NoFolders))
Write-ReportLine 'Delete OS junk' (ConvertTo-YesNo (-not $KeepMacJunk))
Write-ReportLine 'Probe every file with ffprobe' (ConvertTo-YesNo $ProbeAll)
Write-Host ''

# ========================================================================================
# ffprobe + scan
# ========================================================================================

$script:Ffprobe = Find-Ffprobe
if ($script:Ffprobe) {
    Write-Host "Using ffprobe: $script:Ffprobe" -ForegroundColor Cyan
} else {
    Write-Warning 'ffprobe.exe not found (next to this script, on PATH, or via -FfprobePath).'
    Write-Warning 'Files without a resolution tag in their name are not checked against the minimum'
    Write-Warning 'resolution, and are compared by size only when looking for duplicates.'
    if ((Read-Host 'Continue without resolution detection? (Y/N)') -notmatch '^\s*y') { return }
}

Write-Host "Scanning $root ..." -ForegroundColor Cyan
$videos = New-Object System.Collections.Generic.List[object]
foreach ($file in @(Get-VideoFiles -Directory $root)) {
    if ($file.BaseName -match '(?i)(^|[\s._\-])sample([\s._\-]|$)') { continue }
    if (-not $isTv -and $file.BaseName -match '(?i)(^|[\s._\-])S\d{1,2}E\d{1,3}') { continue }   # stray episodes in a movie library
    $videos.Add($file)
}

# ========================================================================================
# Phase 1: parse names
# ========================================================================================

$items    = New-Object System.Collections.Generic.List[object]
$unparsed = New-Object System.Collections.Generic.List[string]
$unparsedFiles = New-Object System.Collections.Generic.List[object]
$noYearFiles   = New-Object System.Collections.Generic.List[object]   # movies with no year anywhere -> review

if (-not $isTv) {
    foreach ($f in $videos) {
        $info = Get-MovieInfo -BaseName $f.BaseName
        if (-not $info -and -not (Test-ProtectedDirectory $f.DirectoryName $root)) {
            # No year in the filename: try "<folder name> <file name>", e.g. "50 First Dates - (2004)".
            $info = Get-MovieInfo -BaseName ('{0} {1}' -f (Get-Leaf $f.DirectoryName), $f.BaseName)
        }
        $noYear = $false
        if (-not $info) {
            if ($KeepNoYear) {
                $unparsed.Add("$(Get-DisplayPath $f.FullName $root)  (no year)"); $unparsedFiles.Add($f)
                continue
            }
            # Title from the movie's own folder if it has one (usually cleaner), else the file name.
            $title = $null
            if (-not (Test-ProtectedDirectory $f.DirectoryName $root)) { $title = Get-NoYearTitle (Get-Leaf $f.DirectoryName) }
            if (-not $title) { $title = Get-NoYearTitle $f.BaseName }
            if (-not $title) { $noYearFiles.Add($f); continue }
            # Placeholder year; whether it's kept depends on the resolution being known (after ffprobe).
            $info   = [pscustomobject]@{ Title = $title; Year = 'YEAR'; Resolution = (Get-ResolutionTag (ConvertTo-Spaced $f.BaseName)) }
            $noYear = $true
        }

        $items.Add([pscustomobject]@{
            File = $f; Size = [long]$f.Length; Resolution = $info.Resolution; Rank = 0
            Title = $info.Title; Year = $info.Year; FolderName = ('{0} ({1})' -f $info.Title, $info.Year)
            Key = ('{0} ({1})' -f $info.Title, $info.Year).ToLowerInvariant()
            NewBase = ''; ReviewBase = ''; Review = $null; Type = $null; NoYear = $noYear
        })
    }
}
else {
    # If the chosen folder is itself one series (it has "Season N" subfolders), don't nest another.
    $rootIsSeries = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue |
                      Where-Object { $_.Name -match $SeasonFolderPattern }).Count -gt 0
    if ($rootIsSeries) { Write-Host "Treating $root as a single series (it contains season folders)." -ForegroundColor Cyan }

    foreach ($f in $videos) {
        # Season from the nearest folder that names one ("Season 02", "Brooklyn.Nine-Nine.Season.2",
        # "Show.S02.720p", "Series 2", "Specials"); used only when the file name has no season.
        $segments   = (Get-RelativePath $f.FullName $root).Split('\')
        $seasonHint = $null
        for ($i = $segments.Count - 2; $i -ge 0 -and $null -eq $seasonHint; $i--) {
            $seg = ConvertTo-Spaced $segments[$i]
            if ($seg -match '(?i)^\s*specials\s*$') { $seasonHint = 0 }
            elseif ($seg -match '(?i)(?<![a-z0-9])(?:season|series|s) ?(\d{1,2})(?![0-9])') { $seasonHint = [int]$Matches[1] }
        }
        $ep = Get-EpisodeInfo -BaseName $f.BaseName -SeasonHint $seasonHint
        if (-not $ep) { $unparsed.Add("$(Get-DisplayPath $f.FullName $root)  (no SxxEyy / 1x01 / Part N / Ep N episode number)"); $unparsedFiles.Add($f); continue }

        # Series name: the series folder (first folder under the library) is the most reliable
        # source; fall back to the part of the filename before the episode number.
        $seriesText = $null
        if ($rootIsSeries)            { $seriesText = Get-Leaf $root }
        elseif ($segments.Count -ge 2) { $seriesText = $segments[0] }

        $series     = Get-SeriesInfo -Text $seriesText
        $fromFile   = Get-SeriesInfo -Text $ep.Prefix
        if (-not $series) { $series = $fromFile }
        if (-not $series) { $unparsed.Add("$(Get-DisplayPath $f.FullName $root)  (no series name)"); $unparsedFiles.Add($f); continue }
        $year = $series.Year
        if (-not $year -and $fromFile -and $fromFile.Year -and $fromFile.Title -ieq $series.Title) { $year = $fromFile.Year }

        $items.Add([pscustomobject]@{
            File = $f; Size = [long]$f.Length; Resolution = $ep.Resolution; Rank = 0
            SeriesTitle = $series.Title; SeriesYear = $year; SeriesName = ''
            Season = $ep.Season; Episode = $ep.Episode; EndEpisode = $ep.EndEpisode; EpisodeTitle = $ep.Title
            SeriesDir = ''; SeasonDir = ''
            Key = ''; NewBase = ''; ReviewBase = ''; Review = $null; Type = $null
        })
    }

    # One consistent name per series: same title (ignoring case) shares one spelling and year.
    $canon = @{}
    foreach ($it in $items) {
        $k = $it.SeriesTitle.ToLowerInvariant()
        if (-not $canon.ContainsKey($k)) { $canon[$k] = @{ Title = $it.SeriesTitle; Year = $it.SeriesYear } }
        elseif (-not $canon[$k].Year -and $it.SeriesYear) { $canon[$k].Year = $it.SeriesYear }
    }
    foreach ($it in $items) {
        $c = $canon[$it.SeriesTitle.ToLowerInvariant()]
        $name = $c.Title
        if ($c.Year) { $name = '{0} ({1})' -f $c.Title, $c.Year }
        $it.SeriesName = $name

        $code = 'S{0:D2}E{1:D2}' -f $it.Season, $it.Episode
        if ($null -ne $it.EndEpisode) { $code += ('-E{0:D2}' -f $it.EndEpisode) }
        $base = "$name $code"
        if ($it.EpisodeTitle) { $base += " - $($it.EpisodeTitle)" }
        $it.NewBase = $base

        if ($rootIsSeries) { $it.SeriesDir = $root } else { $it.SeriesDir = Join-Path $root $name }
        $it.SeasonDir = Join-Path $it.SeriesDir ('Season {0:D2}' -f $it.Season)
        $it.Key = ('{0}|{1}|{2}' -f $name, $it.Season, $it.Episode).ToLowerInvariant()
    }
}

# ========================================================================================
# Phase 2: resolution (filename tag or ffprobe), final names
# ========================================================================================

$probed      = 0
$probeFailed = New-Object System.Collections.Generic.List[string]
$idx         = 0
foreach ($it in $items) {
    $idx++
    if ($script:Ffprobe -and ($ProbeAll -or -not $it.Resolution)) {
        Write-Progress -Activity 'Reading video resolutions with ffprobe' -Status $it.File.Name `
            -PercentComplete (($idx / $items.Count) * 100)
        $res = Get-VideoResolution -File $it.File.FullName
        if ($res) { $it.Resolution = $res; $probed++ }
        else      { $probeFailed.Add((Get-DisplayPath $it.File.FullName $root)) }
    }
    if ($it.Resolution -and $ResolutionRank.ContainsKey($it.Resolution)) { $it.Rank = $ResolutionRank[$it.Resolution] }

    if (-not $isTv) {
        $it.NewBase = $it.FolderName
        if ($it.Resolution) { $it.NewBase = '{0} - {1}' -f $it.FolderName, $it.Resolution }
        $it.ReviewBase = $it.NewBase
    } else {
        $it.ReviewBase = $it.NewBase
        if ($it.Resolution) { $it.ReviewBase = '{0} [{1}]' -f $it.NewBase, $it.Resolution }
    }
}
Write-Progress -Activity 'Reading video resolutions with ffprobe' -Completed

# Movies with no year: keep the "(YEAR)" placeholder name only if the resolution is known
# (from the name or ffprobe); otherwise send them to review.
$placeholderCount = 0
if (-not $isTv) {
    foreach ($it in @($items | Where-Object { $_.NoYear })) {
        if ($it.Resolution) { $placeholderCount++ }
        else { [void]$items.Remove($it); $noYearFiles.Add($it.File) }
    }
}

# ========================================================================================
# Phase 3: decide what goes to review
# ========================================================================================

# Movies with no year in the file or folder name: review candidates in their own right
# (kept out of $items, so they're never matched as duplicates or counted as unknown resolution).
$noYearItems = New-Object System.Collections.Generic.List[object]
foreach ($f in $noYearFiles) {
    $noYearItems.Add([pscustomobject]@{
        File = $f; Size = [long]$f.Length; Resolution = $null; Rank = 0
        Key = ''; NewBase = ''; ReviewBase = $f.BaseName
        Review = 'no release year in the file or folder name - add "(Year)" to the folder name to keep it'
        Type = 'NoYear'
    })
}

foreach ($it in $items) {
    if ($it.Rank -gt 0 -and $it.Rank -lt $MinRank) {
        $it.Review = "below $MinResolution ($($it.Resolution))"
        $it.Type   = 'LowRes'
    }
}

foreach ($g in @($items | Where-Object { -not $_.Review } | Group-Object -Property Key)) {
    if ($g.Count -lt 2) { continue }
    $members  = @($g.Group)
    $allKnown = (@($members | Where-Object { $_.Rank -eq 0 }).Count -eq 0)

    if ($allKnown) {
        $best = $members | Sort-Object -Property @{ Expression = 'Rank'; Descending = $true },
                                                 @{ Expression = 'Size'; Descending = $true } |
                           Select-Object -First 1
    } else {
        $best = $members | Sort-Object -Property Size -Descending | Select-Object -First 1
    }
    $keeping = "keeping $(Get-DisplayPath $best.File.FullName $root)"

    foreach ($o in $members) {
        if ([object]::ReferenceEquals($o, $best)) { continue }
        $o.Type = 'Duplicate'
        if ($allKnown -and $o.Rank -lt $best.Rank) {
            $o.Review = "duplicate - lower resolution ($($o.Resolution) vs $($best.Resolution)); $keeping"
        } elseif ($o.Size -lt $best.Size) {
            $what = 'resolution unknown'
            if ($allKnown) { $what = 'same resolution' }
            $o.Review = "duplicate - $what, smaller file ($(Format-Size $o.Size) vs $(Format-Size $best.Size)); $keeping"
        } else {
            $o.Review = "duplicate - same resolution and size; $keeping"
        }
    }
}

# ========================================================================================
# Phase 4: plan file operations
# ========================================================================================

$reviewEntries = New-Object System.Collections.Generic.List[object]
$renameEntries = New-Object System.Collections.Generic.List[object]
$conflicts     = New-Object System.Collections.Generic.List[string]
$compliant     = 0
$claimed       = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$vacated       = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$plannedDirs   = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$existingDirs  = @{}
$keepers       = @($items | Where-Object { -not $_.Review })
$keeperBases   = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($k in $keepers) { [void]$keeperBases.Add((Join-Path $k.File.DirectoryName $k.File.BaseName)) }
$reviewDir     = Get-ReviewDirectory -Root $root

function Test-DirExists {
    # Cached existence check (one SMB round trip per folder, not per episode).
    param([string]$Dir)
    if (-not $existingDirs.ContainsKey($Dir)) { $existingDirs[$Dir] = (Test-Path -LiteralPath $Dir -PathType Container) }
    return $existingDirs[$Dir]
}

function Test-Taken {
    # A destination is taken if something is there now (and isn't moving away first) or another op claimed it.
    param([string]$Source, [string]$Destination)
    if ($Source -ieq $Destination) { return $false }
    if ($claimed.Contains($Destination)) { return $true }
    return ((Test-Path -LiteralPath $Destination) -and -not $vacated.Contains($Destination))
}

# --- Folder-level review ---
# If EVERY movie/episode file in a top-level folder (e.g. "Waterworld[1995]DvDrip[Eng] HarrHarrr")
# is going to review, move the whole folder, so its .nfo, sample, artwork and subtitle folders go
# with it instead of being stranded in the library under the old name.
function Get-TopFolder {
    param([string]$FilePath)
    $parts = (Get-RelativePath $FilePath $root).Split('\')
    $cur = $root
    for ($i = 0; $i -lt $parts.Count - 1; $i++) {
        $cur = Join-Path $cur $parts[$i]
        if (-not (Test-ProtectedDirectory $cur $root)) { return $cur }
    }
    return $null   # file sits directly in the library (or a movies/tv) folder
}

$stayingFiles = New-Object System.Collections.Generic.List[string]
foreach ($k in $keepers)       { $stayingFiles.Add($k.File.FullName) }
foreach ($u in $unparsedFiles) { $stayingFiles.Add($u.FullName) }

$flaggedByTop = @{}
# Everything headed for review: flagged movies/episodes plus movies with no year.
$reviewCandidates = New-Object System.Collections.Generic.List[object]
foreach ($it in $items)       { if ($it.Review) { $reviewCandidates.Add($it) } }
foreach ($it in $noYearItems) { $reviewCandidates.Add($it) }

foreach ($it in $reviewCandidates) {
    $top = Get-TopFolder $it.File.FullName
    if (-not $top) { continue }
    if (-not $flaggedByTop.ContainsKey($top)) { $flaggedByTop[$top] = New-Object System.Collections.Generic.List[object] }
    $flaggedByTop[$top].Add($it)
}

$handledFiles = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$movedTops    = New-Object System.Collections.Generic.List[string]
foreach ($top in @($flaggedByTop.Keys | Sort-Object)) {
    $stays = $false
    foreach ($sf in $stayingFiles) {
        if ($sf.StartsWith("$top\", [StringComparison]::OrdinalIgnoreCase)) { $stays = $true; break }
    }
    if ($stays) { continue }   # something in this folder is staying: move just the flagged files

    $group   = $flaggedByTop[$top]
    $reason  = (@($group | ForEach-Object { $_.Review } | Select-Object -Unique)) -join '; '
    if ($group.Count -gt 1) { $reason = "all $($group.Count) $($unit.ToLower()) files: $reason" }

    $ops = New-Object System.Collections.Generic.List[object]
    if (-not (Test-DirExists $reviewDir) -and -not $plannedDirs.Contains($reviewDir)) {
        $ops.Add([pscustomobject]@{ Action = 'CreateFolder'; Source = ''; Destination = $reviewDir })
        [void]$plannedDirs.Add($reviewDir)
    }
    $leaf = Get-Leaf $top
    $destName = $leaf
    $n = 2
    while ((Test-Path -LiteralPath (Join-Path $reviewDir $destName)) -or $claimed.Contains((Join-Path $reviewDir $destName))) {
        $destName = '{0} ({1})' -f $leaf, $n; $n++
    }
    $dest = Join-Path $reviewDir $destName
    $ops.Add([pscustomobject]@{ Action = 'MoveFolderToReview'; Source = $top; Destination = $dest })
    [void]$claimed.Add($dest)

    # Everything under this folder is leaving: its paths become free, and the folder itself
    # no longer exists as far as later planning (e.g. a better copy moving in) is concerned.
    foreach ($k in @($script:DirInfo.Keys)) {
        if ($k -ieq $top -or $k.StartsWith("$top\", [StringComparison]::OrdinalIgnoreCase)) {
            $existingDirs[$k] = $false
            foreach ($fi in @($script:DirCache[$k])) { [void]$vacated.Add($fi.FullName) }
        }
    }
    foreach ($it in $group) { [void]$handledFiles.Add($it.File.FullName) }

    $reviewEntries.Add([pscustomobject]@{
        Kind = 'Review'; Type = $group[0].Type; Reason = $reason; ReviewDir = $reviewDir
        OldPath = $top; NewPath = $dest; SourceDir = (Get-Parent $top)
        SubCount = 0; Ops = $ops
    })
    $movedTops.Add($top)
}

# --- Review moves for individual files: planned and executed first, so their old paths are free for keepers ---
foreach ($it in @($reviewCandidates | Where-Object { -not $handledFiles.Contains($_.File.FullName) })) {
    $f   = $it.File
    $ext = $f.Extension.ToLower()
    $ops = New-Object System.Collections.Generic.List[object]

    if (-not (Test-DirExists $reviewDir) -and -not $plannedDirs.Contains($reviewDir)) {
        $ops.Add([pscustomobject]@{ Action = 'CreateFolder'; Source = ''; Destination = $reviewDir })
        [void]$plannedDirs.Add($reviewDir)
    }

    $base = $it.ReviewBase
    $n = 2
    while ((Test-Path -LiteralPath (Join-Path $reviewDir ($base + $ext))) -or
           $claimed.Contains((Join-Path $reviewDir ($base + $ext)))) {
        $base = '{0} ({1})' -f $it.ReviewBase, $n; $n++
    }

    $videoDest = Join-Path $reviewDir ($base + $ext)
    $ops.Add([pscustomobject]@{ Action = 'MoveVideoToReview'; Source = $f.FullName; Destination = $videoDest })
    if (-not $keeperBases.Contains((Join-Path $f.DirectoryName $f.BaseName))) {
        foreach ($op in @(Get-SubtitleOps -File $f -SourceDir $f.DirectoryName -TargetDir $reviewDir -NewBase $base -Action 'MoveSubtitleToReview')) {
            $ops.Add($op)
        }
    }

    foreach ($op in $ops) {
        [void]$claimed.Add($op.Destination)
        if ($op.Source) { [void]$vacated.Add($op.Source) }
    }

    $reviewEntries.Add([pscustomobject]@{
        Kind = 'Review'; Type = $it.Type; Reason = $it.Review; ReviewDir = $reviewDir
        OldPath = $f.FullName; NewPath = $videoDest; SourceDir = $f.DirectoryName
        SubCount = @($ops | Where-Object { $_.Action -eq 'MoveSubtitleToReview' }).Count
        Ops = $ops
    })
}

# --- Keepers: rename and organize ---
$keepDirs = @($keepers | ForEach-Object { $_.File.DirectoryName })

foreach ($it in $keepers) {
    $f         = $it.File
    $dir       = $f.DirectoryName
    $sourceDir = $dir     # where the files are when the file moves run
    $targetDir = $dir     # where they should end up
    $ops       = New-Object System.Collections.Generic.List[object]

    if (-not $NoFolders -and -not $isTv) {
        # ---- Movies: one folder per movie ----
        if ((Get-Leaf $dir) -ne $it.FolderName) {
            $movieCount = @($keepDirs | Where-Object {
                $_ -ieq $dir -or $_.StartsWith("$dir\", [StringComparison]::OrdinalIgnoreCase) }).Count
            $parentDir = Get-Parent $dir
            $childDir  = Join-Path $dir $it.FolderName

            if ($parentDir -and -not (Test-ProtectedDirectory $dir $root) -and $movieCount -eq 1) {
                # Folder holds only this movie (e.g. a release folder): rename it, or merge into an existing one.
                $siblingDir = Join-Path $parentDir $it.FolderName
                if ((Test-DirExists $siblingDir) -or $plannedDirs.Contains($siblingDir)) {
                    $targetDir = $siblingDir
                } else {
                    $ops.Add([pscustomobject]@{ Action = 'RenameFolder'; Source = $dir; Destination = $siblingDir })
                    $sourceDir = $siblingDir
                    $targetDir = $siblingDir
                }
            } else {
                # Loose file among other movies: give it its own subfolder.
                if (-not (Test-DirExists $childDir) -and -not $plannedDirs.Contains($childDir)) {
                    $ops.Add([pscustomobject]@{ Action = 'CreateFolder'; Source = ''; Destination = $childDir })
                }
                $targetDir = $childDir
            }
        }
    }
    elseif (-not $NoFolders -and $isTv) {
        # ---- TV: Series\Season NN ----
        $targetDir = $it.SeasonDir
        foreach ($d in @($it.SeriesDir, $it.SeasonDir)) {
            if ($d -ieq $root) { continue }
            if (-not (Test-DirExists $d) -and -not $plannedDirs.Contains($d)) {
                $ops.Add([pscustomobject]@{ Action = 'CreateFolder'; Source = ''; Destination = $d })
            }
        }
    }

    $newPath = Join-Path $targetDir ($it.NewBase + $f.Extension.ToLower())
    $ops.Add([pscustomobject]@{ Action = 'RenameVideo'; Source = (Join-Path $sourceDir $f.Name); Destination = $newPath })
    foreach ($op in @(Get-SubtitleOps -File $f -SourceDir $sourceDir -TargetDir $targetDir -NewBase $it.NewBase -Action 'RenameSubtitle')) {
        if (-not $vacated.Contains((Join-Path $dir (Split-Path -Path $op.Source -Leaf)))) { $ops.Add($op) }
    }

    $problem = $null
    foreach ($op in @($ops | Where-Object { $_.Action -eq 'RenameVideo' -or $_.Action -eq 'RenameSubtitle' })) {
        if (Test-Taken $op.Source $op.Destination) {
            $problem = "target already exists: $(Split-Path -Path $op.Destination -Leaf)"
            break
        }
    }
    if ($problem) { $conflicts.Add("$(Get-DisplayPath $f.FullName $root)  ->  $problem"); continue }

    $ops = @($ops | Where-Object { $_.Source -cne $_.Destination })
    if ($ops.Count -eq 0) { $compliant++; continue }

    foreach ($op in $ops) {
        [void]$claimed.Add($op.Destination)
        if ($op.Action -eq 'CreateFolder' -or $op.Action -eq 'RenameFolder') { [void]$plannedDirs.Add($op.Destination) }
    }

    $renameEntries.Add([pscustomobject]@{
        Kind = 'Rename'; Type = ''; Reason = ''; ReviewDir = ''
        OldPath = $f.FullName; NewPath = $newPath; SourceDir = $dir
        SubCount = @($ops | Where-Object { $_.Action -eq 'RenameSubtitle' }).Count
        Ops = $ops
    })
}

# ========================================================================================
# Preview
# ========================================================================================

$lowRes  = @($reviewEntries | Where-Object { $_.Type -eq 'LowRes' }).Count
$dupes   = @($reviewEntries | Where-Object { $_.Type -eq 'Duplicate' }).Count
$noYear  = @($reviewEntries | Where-Object { $_.Type -eq 'NoYear' }).Count
$unknown = @($items | Where-Object { $_.Rank -eq 0 }).Count
$subs    = 0
foreach ($e in $renameEntries) { $subs += $e.SubCount }
foreach ($e in $reviewEntries) { $subs += $e.SubCount }
$junkToDelete = 0
if (-not $KeepMacJunk) { $junkToDelete = $script:JunkFiles.Count }

# Folders that are empty now (or will be once junk is deleted), including folders holding only
# such folders. Deepest first so a parent sees its children's result. Skipped folders (extras,
# the other media type, etc.) were never walked, so a folder containing one never counts as empty.
$emptyDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($d in @($script:DirInfo.Keys | Sort-Object -Property Length -Descending)) {
    $info = $script:DirInfo[$d]
    if ($info.Remaining -gt 0) { continue }
    if (Test-ProtectedDirectory $d $root) { continue }
    $allChildrenEmpty = $true
    foreach ($c in $info.Children) { if (-not $emptyDirs.Contains($c)) { $allChildrenEmpty = $false; break } }
    if ($allChildrenEmpty) { [void]$emptyDirs.Add($d) }
}

# Folders directly under the library (or under a movies/tv folder) with no movie/episode file
# anywhere inside - e.g. just sample.avi + an .nfo - go to review as a whole folder.
# Only top-level folders are considered, so Subs\, artwork or metadata subfolders inside a real
# movie/series folder are never picked up.
$hasVideo = @{}
foreach ($d in @($script:DirInfo.Keys | Sort-Object -Property Length -Descending)) {
    $info = $script:DirInfo[$d]
    $hv = ($info.RealVideos -gt 0)
    if (-not $hv) {
        foreach ($c in $info.Children) { if ($hasVideo.ContainsKey($c) -and $hasVideo[$c]) { $hv = $true; break } }
    }
    $hasVideo[$d] = $hv
}

$leftoverDirs = New-Object System.Collections.Generic.List[string]
foreach ($d in @($script:DirInfo.Keys | Sort-Object)) {
    $parent = Get-Parent $d
    if (-not $parent) { continue }
    if (-not ($parent -ieq $root -or (Test-ProtectedDirectory $parent $root))) { continue }   # top-level only
    if (Test-ProtectedDirectory $d $root) { continue }
    if ($hasVideo[$d] -or $emptyDirs.Contains($d)) { continue }

    # Leave it alone if a kept file is about to be moved into it (e.g. an existing "Avatar (2009)" folder).
    $receiving = $false
    foreach ($c in $claimed) {
        if ($c -ieq $d -or $c.StartsWith("$d\", [StringComparison]::OrdinalIgnoreCase)) { $receiving = $true; break }
    }
    if ($receiving) { continue }

    $info     = $script:DirInfo[$d]
    $contents = @($info.Names) + @($info.Children | ForEach-Object { (Get-Leaf $_) + '\' })
    $shown    = (@($contents | Select-Object -First 3)) -join ', '
    if ($contents.Count -gt 3) { $shown += ", +$($contents.Count - 3) more" }

    $ops = New-Object System.Collections.Generic.List[object]
    if (-not (Test-DirExists $reviewDir) -and -not $plannedDirs.Contains($reviewDir)) {
        $ops.Add([pscustomobject]@{ Action = 'CreateFolder'; Source = ''; Destination = $reviewDir })
        [void]$plannedDirs.Add($reviewDir)
    }
    $leaf = Get-Leaf $d
    $destName = $leaf
    $n = 2
    while ((Test-Path -LiteralPath (Join-Path $reviewDir $destName)) -or $claimed.Contains((Join-Path $reviewDir $destName))) {
        $destName = '{0} ({1})' -f $leaf, $n; $n++
    }
    $dest = Join-Path $reviewDir $destName
    $ops.Add([pscustomobject]@{ Action = 'MoveFolderToReview'; Source = $d; Destination = $dest })
    [void]$claimed.Add($dest)

    $reviewEntries.Add([pscustomobject]@{
        Kind = 'Review'; Type = 'Leftover'
        Reason = "no $($unit.ToLower()) file found (contains: $shown)"
        ReviewDir = $reviewDir; OldPath = $d; NewPath = $dest; SourceDir = $parent
        SubCount = 0; Ops = $ops
    })
    $leftoverDirs.Add($d)
}

# Release folders emptied of video by the renames, e.g. "Show\Show.S01.COMPLETE.720p.WEB-GRP\" left
# holding only .txt/.nfo/artwork after its episodes moved to "Show\Season 01". Any depth (not just
# top-level). Moved to review as a whole AFTER the renames run; folders left with nothing at all are
# handled by the empty-folder cleanup instead.
# Built with pipelines rather than a foreach loop: Windows PowerShell 5.1 threw "Argument types do not
# match" compiling the loop version once the entry count got large.
$plannedOps    = @(@($reviewEntries | ForEach-Object { $_.Ops }) + @($renameEntries | ForEach-Object { $_.Ops }) |
                   Where-Object { $null -ne $_ })
$fileActions   = @('RenameVideo', 'RenameSubtitle', 'MoveVideoToReview', 'MoveSubtitleToReview')
$folderActions = @('RenameFolder', 'MoveFolderToReview')
[string[]]$leavingList = @($plannedOps | Where-Object { $fileActions -contains $_.Action } |
                           ForEach-Object { [string]$_.Source })
[string[]]$movedFolders = @($plannedOps | Where-Object { $folderActions -contains $_.Action } |
                            ForEach-Object { [string]$_.Source })
$leavingFiles  = [System.Collections.Generic.HashSet[string]]::new($leavingList, [StringComparer]::OrdinalIgnoreCase)

function Test-InOrUnder {
    param([string]$PathText, [string]$Dir)
    return ($PathText -ieq $Dir -or $PathText.StartsWith("$Dir\", [StringComparison]::OrdinalIgnoreCase))
}

$vacatedCheck = @{}
function Get-VacatedState {
    # 'Yes' = no video stays and something else does; 'Empty' = nothing at all stays; 'No' = keep it.
    param([string]$Dir)
    if ($vacatedCheck.ContainsKey($Dir)) { return $vacatedCheck[$Dir].State }
    $state = 'No'; $left = New-Object System.Collections.Generic.List[string]
    $blocked = $false
    foreach ($m in $movedFolders) { if (Test-InOrUnder $Dir $m) { $blocked = $true; break } }
    if (-not $blocked) { foreach ($c in $claimed) { if (Test-InOrUnder $c $Dir) { $blocked = $true; break } } }
    if (-not $blocked) {
        foreach ($k in @($script:DirInfo.Keys | Where-Object { Test-InOrUnder $_ $Dir })) {
            foreach ($fi in @($script:DirCache[$k])) {
                if (-not $KeepMacJunk -and (Test-MacJunk $fi)) { continue }
                if ($leavingFiles.Contains($fi.FullName)) { continue }
                if (Test-RealVideo $fi) { $blocked = $true; break }
                $left.Add((Get-RelativePath $fi.FullName $Dir))
            }
            if ($blocked) { break }
            # Folders that were never scanned (sample, extras...) travel with it.
            foreach ($c in $script:DirInfo[$k].Children) {
                if (-not $script:DirInfo.ContainsKey($c)) { $left.Add((Get-RelativePath $c $Dir) + '\') }
            }
        }
        if (-not $blocked) { if ($left.Count -gt 0) { $state = 'Yes' } else { $state = 'Empty' } }
    }
    $vacatedCheck[$Dir] = [pscustomobject]@{ State = $state; Left = $left }
    return $state
}

$vacatedDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($src in @($leavingFiles)) {
    # Walk up from the file's folder; keep the highest folder that qualifies.
    $cur = Get-Parent $src; $best = $null
    while ($cur -and $cur.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase) -and -not (Test-ProtectedDirectory $cur $root)) {
        $st = Get-VacatedState $cur
        if ($st -eq 'No') { break }
        if ($st -eq 'Yes') { $best = $cur }
        $cur = Get-Parent $cur
    }
    if ($best) { [void]$vacatedDirs.Add($best) }
}

$vacatedEntries = New-Object System.Collections.Generic.List[object]
foreach ($d in @($vacatedDirs | Sort-Object -Property Length)) {
    $nested = $false
    foreach ($v in $vacatedEntries) { if (Test-InOrUnder $d $v.OldPath) { $nested = $true; break } }
    if ($nested) { continue }

    $leftNames = @($vacatedCheck[$d].Left)
    $shown = (@($leftNames | Select-Object -First 3)) -join ', '
    if ($leftNames.Count -gt 3) { $shown += ", +$($leftNames.Count - 3) more" }

    $ops = New-Object System.Collections.Generic.List[object]
    if (-not (Test-DirExists $reviewDir) -and -not $plannedDirs.Contains($reviewDir)) {
        $ops.Add([pscustomobject]@{ Action = 'CreateFolder'; Source = ''; Destination = $reviewDir })
        [void]$plannedDirs.Add($reviewDir)
    }
    $leaf = Get-Leaf $d
    $destName = $leaf
    $n = 2
    while ((Test-Path -LiteralPath (Join-Path $reviewDir $destName)) -or $claimed.Contains((Join-Path $reviewDir $destName))) {
        $destName = '{0} ({1})' -f $leaf, $n; $n++
    }
    $dest = Join-Path $reviewDir $destName
    $ops.Add([pscustomobject]@{ Action = 'MoveFolderToReview'; Source = $d; Destination = $dest })
    [void]$claimed.Add($dest)

    $vacatedEntries.Add([pscustomobject]@{
        Kind = 'Review'; Type = 'Vacated'
        Reason = "no $($unit.ToLower()) file left after renaming (contains: $shown)"
        ReviewDir = $reviewDir; OldPath = $d; NewPath = $dest; SourceDir = (Get-Parent $d)
        SubCount = 0; Ops = $ops
    })
}

# Empty subfolders inside a folder going to review travel with it; don't list them separately.
$travelling = New-Object System.Collections.Generic.List[string]
foreach ($l in $leftoverDirs)   { $travelling.Add($l) }
foreach ($l in $movedTops)      { $travelling.Add($l) }
foreach ($v in $vacatedEntries) { $travelling.Add([string]$v.OldPath) }
foreach ($l in $travelling) {
    foreach ($e in @($emptyDirs | Where-Object { $_.StartsWith("$l\", [StringComparison]::OrdinalIgnoreCase) })) {
        [void]$emptyDirs.Remove($e)
    }
}

Write-Host "`nScan complete ($MediaType)." -ForegroundColor Cyan
Write-ReportLine "$unit files found" $videos.Count
if ($script:Ffprobe) { Write-ReportLine 'Resolution read by ffprobe' $probed }
Write-ReportLine 'Resolution unknown (not checked)' $unknown
Write-ReportLine 'Already correctly named/placed' $compliant
Write-ReportLine 'To rename / organize' $renameEntries.Count 'Green'
Write-ReportLine "To review - below $MinResolution" $lowRes 'Magenta'
Write-ReportLine 'To review - inferior duplicates' $dupes 'Magenta'
if (-not $isTv) {
    Write-ReportLine 'Named with (YEAR) placeholder' $placeholderCount 'Yellow'
    Write-ReportLine 'To review - no year, no resolution' $noYear 'Magenta'
}
Write-ReportLine "To review - folders with no $($unit.ToLower())" $leftoverDirs.Count 'Magenta'
Write-ReportLine 'To review - folders emptied by renames' $vacatedEntries.Count 'Magenta'
Write-ReportLine 'Subtitle files moving with them' $subs
if ($KeepMacJunk) {
    Write-ReportLine 'OS junk files (kept)' $script:JunkFiles.Count
} else {
    Write-ReportLine 'OS junk files to DELETE' $script:JunkFiles.Count 'Red'
}
Write-ReportLine 'Empty folders to remove' ('{0}  (plus any emptied by the moves)' -f $emptyDirs.Count)
Write-ReportLine 'Skipped - could not parse' $unparsed.Count 'Yellow'
Write-ReportLine 'Skipped - name conflict' $conflicts.Count 'Yellow'

if ($unparsed.Count -gt 0) {
    Write-Host ("`n" + (Get-ListHeading 'Skipped, could not parse (fix by hand)' $unparsed.Count)) -ForegroundColor Yellow
    $unparsed | Select-Object -First $PreviewCount | ForEach-Object { Write-Host "  $_" }
}
if ($conflicts.Count -gt 0) {
    Write-Host ("`n" + (Get-ListHeading 'Skipped, name conflict' $conflicts.Count)) -ForegroundColor Yellow
    $conflicts | Select-Object -First $PreviewCount | ForEach-Object { Write-Host "  $_" }
}
if ($probeFailed.Count -gt 0) {
    Write-Host ("`n" + (Get-ListHeading 'ffprobe could not read (resolution unknown)' $probeFailed.Count)) -ForegroundColor Yellow
    $probeFailed | Select-Object -First $PreviewCount | ForEach-Object { Write-Host "  $_" }
}

if ($reviewEntries.Count + $renameEntries.Count + $vacatedEntries.Count + $junkToDelete + $emptyDirs.Count -eq 0) { Write-Host "`nNothing to change." -ForegroundColor Green; return }

if ($emptyDirs.Count -gt 0) {
    Write-Host ("`n" + (Get-ListHeading 'Removing empty folders' $emptyDirs.Count)) -ForegroundColor Cyan
    foreach ($d in @($emptyDirs | Sort-Object | Select-Object -First $PreviewCount)) { Write-Host "  $(Get-DisplayPath $d $root)" }
}

if ($junkToDelete -gt 0) {
    Write-Host ("`n" + (Get-ListHeading 'DELETING OS junk files (.DS_Store, ._*, Thumbs.db, desktop.ini) - cannot be undone' $junkToDelete)) -ForegroundColor Red
    foreach ($j in @($script:JunkFiles | Select-Object -First $PreviewCount)) {
        Write-Host ('  {0}  ({1:N0} bytes)' -f (Get-DisplayPath $j.FullName $root), $j.Length)
    }
    Write-Host '  (use -KeepMacJunk to skip this)'
}

if ($reviewEntries.Count -gt 0) {
    Write-Host ("`n" + (Get-ListHeading "Moving to $reviewDir" $reviewEntries.Count)) -ForegroundColor Magenta
    $i = 0
    foreach ($e in @($reviewEntries | Select-Object -First $PreviewCount)) {
        $i++
        Write-Host ('[{0}] {1}' -f $i, (Get-DisplayPath $e.OldPath $root)) -ForegroundColor Gray
        Write-Host ('    -> {0}' -f (Split-Path -Path $e.NewPath -Leaf)) -ForegroundColor Magenta
        Write-Host ('    reason: {0}' -f $e.Reason)
    }
}

if ($renameEntries.Count -gt 0) {
    Write-Host ("`n" + (Get-ListHeading 'Renaming / organizing' $renameEntries.Count)) -ForegroundColor Cyan
    $i = 0
    foreach ($e in @($renameEntries | Select-Object -First $PreviewCount)) {
        $i++
        Write-Host ('[{0}] {1}' -f $i, (Get-DisplayPath $e.OldPath $root)) -ForegroundColor Gray
        Write-Host ('    -> {0}' -f (Get-DisplayPath $e.NewPath $root)) -ForegroundColor Green
        if ($e.SubCount -gt 0) { Write-Host ('       (+ {0} subtitle file(s))' -f $e.SubCount) }
    }
}

if ($vacatedEntries.Count -gt 0) {
    Write-Host ("`n" + (Get-ListHeading "Then moving to $reviewDir (folders emptied by the renames)" $vacatedEntries.Count)) -ForegroundColor Magenta
    $i = 0
    foreach ($e in @($vacatedEntries | Select-Object -First $PreviewCount)) {
        $i++
        Write-Host ('[{0}] {1}' -f $i, (Get-DisplayPath $e.OldPath $root)) -ForegroundColor Gray
        Write-Host ('    -> {0}' -f (Split-Path -Path $e.NewPath -Leaf)) -ForegroundColor Magenta
        Write-Host ('    reason: {0}' -f $e.Reason)
    }
}

$stamp          = Get-Date -Format 'yyyyMMdd-HHmmss'
$planFile       = Join-Path $LogDirectory "jellyfin-cleanup-plan-$stamp.csv"
$script:LogFile = Join-Path $LogDirectory "jellyfin-cleanup-log-$stamp.csv"

$allEntries = New-Object System.Collections.Generic.List[object]
foreach ($e in $reviewEntries) { $allEntries.Add($e) }
foreach ($e in $renameEntries) { $allEntries.Add($e) }
foreach ($e in $vacatedEntries) { $allEntries.Add($e) }   # after the renames have emptied them

$planRows = New-Object System.Collections.Generic.List[object]
if ($junkToDelete -gt 0) {
    foreach ($j in $script:JunkFiles) {
        $planRows.Add([pscustomobject]@{
            Kind = 'MacJunk'; Reason = 'OS junk file'; Action = 'DeleteFile'
            Source = [string]$j.FullName; Destination = ''
        })
    }
}
foreach ($d in @($emptyDirs | Sort-Object)) {
    $planRows.Add([pscustomobject]@{
        Kind = 'Cleanup'; Reason = 'empty folder'; Action = 'RemoveEmptyFolder'; Source = [string]$d; Destination = ''
    })
}
foreach ($e in $allEntries) {
    foreach ($op in $e.Ops) {
        $planRows.Add([pscustomobject]@{
            Kind = [string]$e.Kind; Reason = [string]$e.Reason; Action = [string]$op.Action
            Source = [string]$op.Source; Destination = [string]$op.Destination
        })
    }
}
$planRows | Export-Csv -LiteralPath $planFile -NoTypeInformation
Write-Host "`nFull plan (every file and reason) written to: $planFile"

if ((Read-Host "`nType YES to apply these changes (anything else cancels)") -cne 'YES') {
    Write-Host 'Cancelled. No changes made.'
    return
}

# ========================================================================================
# Execute
# ========================================================================================

# 1. OS junk first, so folders holding only junk + a moved file can be removed afterwards.
$junkDeleted = 0; $junkFailed = 0
if ($junkToDelete -gt 0) {
    $junkEntry = [pscustomobject]@{ Kind = 'MacJunk'; Reason = 'OS junk file' }
    foreach ($j in $script:JunkFiles) {
        try {
            Remove-Item -LiteralPath $j.FullName -Force
            Write-LogRow $junkEntry 'DeleteFile' $j.FullName '' 'Done' ''
            $junkDeleted++
        } catch {
            Write-LogRow $junkEntry 'DeleteFile' $j.FullName '' 'Failed' $_.Exception.Message
            Write-Warning "Could not delete $($j.FullName): $($_.Exception.Message)"
            $junkFailed++
        }
    }
    Write-Host "Deleted $junkDeleted OS junk file(s), $junkFailed failed." -ForegroundColor Cyan
}

# 2. Review moves, then renames.
$done = 0; $failed = 0; $n = 0
foreach ($e in $allEntries) {
    $n++
    Write-Progress -Activity 'Applying changes' -Status (Split-Path -Path $e.NewPath -Leaf) -PercentComplete (($n / $allEntries.Count) * 100)
    $ok = $true

    if ($e.Type -eq 'Vacated') {
        # Safety net: if a rename failed, the video is still in here - don't send it to review.
        $still = @(Get-ChildItem -LiteralPath $e.OldPath -Recurse -File -Force -ErrorAction SilentlyContinue |
                   Where-Object { Test-RealVideo $_ })
        if ($still.Count -gt 0) {
            Write-LogRow $e 'MoveFolderToReview' $e.OldPath $e.NewPath 'Skipped' "still contains $($still.Count) video file(s)"
            Write-Warning "Left in place (still contains video): $($e.OldPath)"
            $failed++
            continue
        }
    }

    foreach ($op in $e.Ops) {
        $status = 'Done'; $err = ''
        try {
            if ($op.Action -eq 'CreateFolder') {
                if (Test-Path -LiteralPath $op.Destination) { $status = 'AlreadyExisted' }
                else { [void][IO.Directory]::CreateDirectory($op.Destination) }
                if ($op.Destination -ieq $reviewDir) {
                    $ignore = Join-Path $reviewDir '.ignore'
                    if (-not (Test-Path -LiteralPath $ignore)) { [IO.File]::WriteAllText($ignore, '') }
                }
            } else {
                Move-PathSafe -Source $op.Source -Destination $op.Destination
            }
        } catch {
            $status = 'Failed'; $err = $_.Exception.Message; $ok = $false
        }
        Write-LogRow $e $op.Action $op.Source $op.Destination $status $err
        if (-not $ok) {
            Write-Warning "Failed: $($op.Source) -> $($op.Destination): $err"
            break   # leave the rest of this item untouched rather than half-done
        }
    }

    if ($ok -and $e.Kind -eq 'Review') {
        Write-Host ('REVIEW  {0}' -f (Get-DisplayPath $e.OldPath $root)) -ForegroundColor Magenta
        Write-Host ('        reason: {0}' -f $e.Reason)
        try {
            $ignore = Join-Path $e.ReviewDir '.ignore'
            if (-not (Test-Path -LiteralPath $ignore)) { [IO.File]::WriteAllText($ignore, '') }
            [pscustomobject]@{
                Date = (Get-Date -Format s); File = (Split-Path -Path $e.NewPath -Leaf)
                OriginalPath = $e.OldPath; Reason = $e.Reason
            } | Export-Csv -LiteralPath (Join-Path $e.ReviewDir '_review_reasons.csv') -NoTypeInformation -Append
        } catch {
            Write-Warning "Could not update review notes in $($e.ReviewDir): $($_.Exception.Message)"
        }
    }

    if ($ok) { $done++ } else { $failed++ }
}
Write-Progress -Activity 'Applying changes' -Completed

# 3. Remove folders left empty (deepest first, walking up toward the library root).
$cleanupEntry = [pscustomobject]@{ Kind = 'Cleanup'; Reason = 'empty folder' }
$candidates   = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$startDirs    = New-Object System.Collections.Generic.List[string]
foreach ($d in $emptyDirs)  { $startDirs.Add($d) }
foreach ($e in $allEntries) { $startDirs.Add($e.SourceDir) }
foreach ($sd in $startDirs) {
    $cur = $sd
    while ($cur -and $cur.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase)) {
        [void]$candidates.Add($cur)
        $cur = Get-Parent $cur
    }
}
$removedDirs = 0
foreach ($d in @($candidates | Sort-Object -Property Length -Descending)) {
    if (Test-ProtectedDirectory $d $root) { continue }
    if (-not (Test-Path -LiteralPath $d -PathType Container)) { continue }
    if (@(Get-ChildItem -LiteralPath $d -Force).Count -gt 0) { continue }
    try {
        Remove-Item -LiteralPath $d
        Write-LogRow $cleanupEntry 'RemoveEmptyFolder' $d '' 'Done' ''
        $removedDirs++
    } catch {
        Write-Warning "Could not remove empty folder ${d}: $($_.Exception.Message)"
    }
}

Write-Host "`nFinished: $done change set(s) applied, $failed failed, $removedDirs empty folder(s) removed." -ForegroundColor Green
if ($reviewEntries.Count + $vacatedEntries.Count -gt 0) {
    Write-Host "Files moved for review are listed with reasons in $(Join-Path $reviewDir '_review_reasons.csv')."
}
Write-Host "Change log: $script:LogFile"
Write-Host "To reverse this run:  .\$(Split-Path -Path $PSCommandPath -Leaf) -Undo `"$script:LogFile`""
Write-Host "Then rescan the library in Jellyfin (Dashboard > Libraries > Scan All Libraries)."
