param(
    [string]$Root = (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "data"),
    [string]$BaseUrl = "http://127.0.0.1:3900",
    [ValidatePattern('^[0-9a-f]{32}$')]
    [string]$RetrySampleId
)

$ErrorActionPreference = "Stop"
$stateDir = Join-Path $Root "state"
$outputRoot = Join-Path $Root "output"
$translatedDir = Join-Path $Root "translated"
$profilesDir = Join-Path $Root "profiles"
$script:activeTtsEngine = "omnivoice-gguf"
$script:skipGoogleTranslate = $false
$lockPath = Join-Path $Root "worker.lock"
New-Item -ItemType Directory -Force -Path $stateDir, $outputRoot, $translatedDir, $profilesDir | Out-Null

$lockStream = $null
try {
    $lockStream = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
} catch {
    exit 0
}

$cli = "D:\ai 助手\VoiceStudio\resources\cli\voicestudio.exe"
if (-not (Test-Path -LiteralPath $cli)) { $cli = "voicestudio.exe" }

function Save-State([string]$path, $state) {
    $state.updated_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $tmp = "$path.tmp"
    $json = $state | ConvertTo-Json -Depth 12
    [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Update-State([string]$path, [hashtable]$changes) {
    $state = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($key in $changes.Keys) {
        Add-Member -InputObject $state -MemberType NoteProperty -Name $key -Value $changes[$key] -Force
    }
    Save-State $path $state
}

function Set-Stage([string]$path, [string]$stage, [int]$progress, [string]$status = "running") {
    Update-State $path @{ status = $status; stage = $stage; progress = $progress; error = "" }
}

function Format-SrtTime([double]$seconds) {
    if ($seconds -lt 0) { $seconds = 0 }
    $ts = [TimeSpan]::FromSeconds($seconds)
    return "{0:00}:{1:00}:{2:00},{3:000}" -f [int]$ts.TotalHours, $ts.Minutes, $ts.Seconds, $ts.Milliseconds
}

function Split-SrtTextParts([string]$text, [int]$limit) {
    $text = $text.Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return @() }
    $sentences = @([regex]::Split($text, '(?<=[.!?;:])\s+') | Where-Object { $_ -and $_.Trim() })
    $parts = @()
    foreach ($sentence in $sentences) {
        $sentence = $sentence.Trim()
        if ($sentence.Length -le $limit) { $parts += $sentence; continue }
        $current = ""
        foreach ($word in @($sentence -split '\s+' | Where-Object { $_ })) {
            $candidate = if ($current) { "$current $word" } else { $word }
            if ($candidate.Length -gt $limit -and $current) {
                $parts += $current
                $current = $word
            } else {
                $current = $candidate
            }
        }
        if ($current) { $parts += $current }
    }
    return $parts
}

function ConvertFrom-MarkedTranslation([string]$translatedText, $sourceSegments) {
    $segments = @($sourceSegments)
    if ([string]::IsNullOrWhiteSpace($translatedText) -or $segments.Count -eq 0) { return $null }
    $matches = @([regex]::Matches($translatedText, '\[\[\s*SEG\s*[_-]?\s*(\d+)\s*\]\]', 'IgnoreCase'))
    if ($matches.Count -lt $segments.Count) { return $null }
    $parts = @{}
    for ($i = 0; $i -lt $matches.Count; $i++) {
        $index = [int]$matches[$i].Groups[1].Value
        if ($index -lt 0 -or $index -ge $segments.Count) { continue }
        $start = $matches[$i].Index + $matches[$i].Length
        $end = if ($i + 1 -lt $matches.Count) { $matches[$i + 1].Index } else { $translatedText.Length }
        $value = $translatedText.Substring($start, $end - $start).Trim()
        if ($value) { $parts[$index] = $value }
    }
    if ($parts.Count -ne $segments.Count) { return $null }
    $result = @()
    for ($i = 0; $i -lt $segments.Count; $i++) {
        if (-not $parts.ContainsKey($i)) { return $null }
        $result += [string]$parts[$i]
    }
    return $result
}
function Write-SrtFromSegments($segments, [string]$path, [int]$maxChars = 60, [double]$maxDuration = 4.0) {
    $cues = @()
    foreach ($segment in $segments) {
        $parts = @(Split-SrtTextParts ([string]$segment.text) $maxChars)
        if ($parts.Count -eq 0) { continue }
        $totalChars = ($parts | ForEach-Object { $_.Length } | Measure-Object -Sum).Sum
        $cursor = [double]$segment.start
        $remainingChars = [double]$totalChars
        for ($i = 0; $i -lt $parts.Count; $i++) {
            $part = $parts[$i]
            $isLast = ($i -eq $parts.Count - 1)
            if ($isLast) {
                $cueEnd = [double]$segment.end
            } else {
                $share = [double]$part.Length / $remainingChars
                $cueEnd = $cursor + (([double]$segment.end - $cursor) * $share)
            }
            if (($cueEnd - $cursor) -gt $maxDuration) { $cueEnd = $cursor + $maxDuration }
            if ($cueEnd -lt $cursor) { $cueEnd = $cursor + 0.5 }
            $cues += [pscustomobject]@{ start = $cursor; end = $cueEnd; text = $part }
            $remainingChars -= $part.Length
            $cursor = $cueEnd
        }
    }
    $blocks = @()
    for ($i = 0; $i -lt $cues.Count; $i++) {
        $cue = $cues[$i]
        $blocks += ("{0}`r`n{1} --> {2}`r`n{3}" -f ($i + 1), (Format-SrtTime $cue.start), (Format-SrtTime $cue.end), $cue.text)
    }
    $srt = (($blocks -join "`r`n`r`n") + "`r`n")
    [IO.File]::WriteAllText($path, $srt, [Text.UTF8Encoding]::new($true))
}
function Read-Utf8JsonResponse($response) {
    $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
    $text = [Text.Encoding]::UTF8.GetString($bytes)
    if (-not $response.IsSuccessStatusCode) {
        throw "API failed: $([int]$response.StatusCode) $text"
    }
    return ($text | ConvertFrom-Json)
}

function Invoke-Utf8JsonPost([string]$url, [string]$body = $null) {
    Add-Type -AssemblyName System.Net.Http
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromMinutes(30)
    try {
        $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $url)
        if (-not [string]::IsNullOrWhiteSpace($body)) {
            $request.Content = New-Object System.Net.Http.StringContent($body, [Text.Encoding]::UTF8, "application/json")
        }
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        return (Read-Utf8JsonResponse $response)
    }
    finally {
        $client.Dispose()
    }
}

function Invoke-Utf8JsonGet([string]$url) {
    Add-Type -AssemblyName System.Net.Http
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromMinutes(5)
    try {
        $response = $client.GetAsync($url).GetAwaiter().GetResult()
        return (Read-Utf8JsonResponse $response)
    }
    finally {
        $client.Dispose()
    }
}
function Invoke-CreateVoiceProfile([string]$name, [string]$refPath, [string]$refText) {
    Add-Type -AssemblyName System.Net.Http
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromMinutes(10)
    $stream = [IO.File]::OpenRead($refPath)
    $multipart = New-Object System.Net.Http.MultipartFormDataContent
    try {
        $filePart = New-Object System.Net.Http.StreamContent($stream)
        $filePart.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse("audio/wav")
        [void]$multipart.Add($filePart, "ref_audio", [IO.Path]::GetFileName($refPath))
        [void]$multipart.Add((New-Object System.Net.Http.StringContent($name, [Text.Encoding]::UTF8)), "name")
        [void]$multipart.Add((New-Object System.Net.Http.StringContent($refText, [Text.Encoding]::UTF8)), "ref_text")
        [void]$multipart.Add((New-Object System.Net.Http.StringContent("English", [Text.Encoding]::UTF8)), "language")
        [void]$multipart.Add((New-Object System.Net.Http.StringContent("clone")), "kind")
        [void]$multipart.Add((New-Object System.Net.Http.StringContent($script:activeTtsEngine)), "engine")
        $response = $client.PostAsync("$BaseUrl/profiles", $multipart).GetAwaiter().GetResult()
        $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        $text = [Text.Encoding]::UTF8.GetString($bytes)
        if (-not $response.IsSuccessStatusCode) { throw "Profile creation failed: $([int]$response.StatusCode) $text" }
        return ($text | ConvertFrom-Json)
    }
    finally {
        $stream.Dispose(); $multipart.Dispose(); $client.Dispose()
    }
}
function Get-QueuedState {
    $candidates = @()
    foreach ($file in Get-ChildItem -LiteralPath $stateDir -File -Filter "*.json" -ErrorAction SilentlyContinue) {
        try {
            $state = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($state.status -eq "queued") {
                $candidates += [pscustomobject]@{ Path = $file.FullName; State = $state; Created = [long]$state.created_at }
            }
        } catch { }
    }
    return $candidates | Sort-Object Created | Select-Object -First 1
}

function Process-Job($item) {
    $path = $item.Path
    $state = $item.State
    $source = [string]$state.source_path
    $outputDir = [string]$state.output_dir
    if (-not (Test-Path -LiteralPath $outputDir -PathType Container)) { New-Item -ItemType Directory -Force -Path $outputDir | Out-Null }
    $baseName = [IO.Path]::GetFileNameWithoutExtension($state.file_name)
    $videoOut = Join-Path $outputDir ($baseName + "_fr.mp4")
    try {
        $ttsEngineInfo = Invoke-Utf8JsonGet "$BaseUrl/engines/tts"
        if ($ttsEngineInfo.active) { $script:activeTtsEngine = [string]$ttsEngineInfo.active }
    } catch { }

    try {
        $dubJobId = [string]$state.dub_job_id
        $existingJobDir = if ($dubJobId) { Join-Path $env:APPDATA "OmniVoice\dub_jobs\$dubJobId" } else { "" }
        $originalName = "original" + [IO.Path]::GetExtension($source).ToLowerInvariant()
        $canReuseJob = $dubJobId -and (Test-Path -LiteralPath (Join-Path $existingJobDir $originalName) -PathType Leaf)
        if ($canReuseJob) {
            Set-Stage $path "复用已有任务和片段缓存" 10
        } else {
            Set-Stage $path "上传并分离人声" 5
            $uploadText = (& $cli dub upload $source --field source_lang=en --json 2>$null | Out-String).Trim()
            if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($uploadText)) { throw "Dub 上传失败。" }
            $upload = $uploadText | ConvertFrom-Json
            $dubJobId = [string]$upload.job_id
            if ([string]::IsNullOrWhiteSpace($dubJobId)) { throw "Dub 上传未返回 job_id。" }
            Update-State $path @{ dub_job_id = $dubJobId }
            if ($state.sample_mode -and $upload.task_id) {
                $prepDeadline = (Get-Date).AddMinutes(10)
                do {
                    $prepState = Invoke-Utf8JsonGet "$BaseUrl/jobs/$($upload.task_id)"
                    if ($prepState.status -in @("failed", "cancelled")) { throw "视频准备失败：$($prepState.error)" }
                    if ($prepState.status -eq "done") { break }
                    Start-Sleep -Seconds 2
                } while ((Get-Date) -lt $prepDeadline)
                if ($prepState.status -ne "done") { throw "等待视频准备超时。" }
            }
        }

        Set-Stage $path "转写源视频" 25
        $isSample = [bool]$state.sample_mode
        $sourceDraftPath = Join-Path $outputDir "source-segments.json"
        $approvedScriptPath = Join-Path $outputDir "approved-french.json"
        $mode = if ($state.mode) { [string]$state.mode } else { "single" }
        $expectedSpeakers = if ($state.expected_speakers) { [int]$state.expected_speakers } else { 0 }
        if ($mode -eq "multi") {
            $diarization = Invoke-Utf8JsonGet "$BaseUrl/engines/diarisation"
            if (-not $diarization.installed) { throw "多人模式需要安装 Pyannote 说话人分离模型。请前往 设置 → 模型 → 说话人分离 安装后再开始。" }
        }
        $speakerQuery = if ($mode -eq "single") { "?num_speakers=1" } elseif ($expectedSpeakers -gt 0) { "?num_speakers=$expectedSpeakers" } else { "" }
        $useApprovedScript = $isSample -or [string]$state.translation_mode -eq "manual"
        if ($useApprovedScript -and $canReuseJob -and (Test-Path -LiteralPath $sourceDraftPath)) {
            $savedSegments = Get-Content -LiteralPath $sourceDraftPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $segments = @()
            foreach ($savedSegment in $savedSegments) { $segments += $savedSegment }
        } else {
            $trans = Invoke-Utf8JsonPost "$BaseUrl/dub/transcribe/$dubJobId$speakerQuery"
            $segments = @($trans.segments | ForEach-Object {
                [pscustomobject]@{
                    id = [string]$_.id
                    speaker_id = [string]$_.speaker_id
                    original_text = [string]$_.text
                    text = [string]$_.text
                    start = [double]$_.start
                    end = [double]$_.end
                }
            })
        }
        if ($segments.Count -eq 0) { throw "转写没有返回任何片段。" }
        if ($mode -eq "single") {
            foreach ($segment in $segments) { $segment.speaker_id = "Speaker 1" }
        }
        $speakerIds = @($segments | ForEach-Object { [string]$_.speaker_id } | Where-Object { $_ } | Select-Object -Unique)
        if ($mode -eq "multi" -and $expectedSpeakers -gt 0 -and $speakerIds.Count -ne $expectedSpeakers) {
            throw "检测到 $($speakerIds.Count) 位说话人，但设置为 $expectedSpeakers 位。请重新分析或修改人数。"
        }
        Update-State $path @{ speaker_count = $speakerIds.Count; detected_speakers = @($speakerIds) }

        $approved = $null
        if ($useApprovedScript) {
            [IO.File]::WriteAllText($sourceDraftPath, (ConvertTo-Json -InputObject $segments -Depth 8), [Text.UTF8Encoding]::new($false))
            if (-not (Test-Path -LiteralPath $approvedScriptPath -PathType Leaf)) {
                $draftPath = Join-Path $outputDir "french-review-template.json"
                $existingDraft = if (Test-Path -LiteralPath $draftPath -PathType Leaf) { Get-Content -LiteralPath $draftPath -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
                if ($existingDraft -and [string]$existingDraft.dub_job_id -eq $dubJobId -and @($existingDraft.segments | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.text) }).Count -eq 0) {
                    $reviewTemplate = $existingDraft
                } else {
                    $translateBody = @{
                        segments = $segments
                        target_lang = "fr"
                        provider = "argos"
                        source_lang = "en"
                        quality = "fast"
                        reflect = $false
                        condense = $false
                    } | ConvertTo-Json -Depth 10
                    $draftResponse = Invoke-Utf8JsonPost "$BaseUrl/dub/translate" $translateBody
                    $draftById = @{}
                    foreach ($row in @($draftResponse.translated)) {
                        if ($row.error -or [string]::IsNullOrWhiteSpace([string]$row.text)) { throw "法语初稿生成失败：$($row.error)" }
                        $draftById[[string]$row.id] = [string]$row.text
                    }
                    if ($draftById.Count -ne $segments.Count) { throw "法语初稿片段数与转写不一致。" }
                    $reviewTemplate = [pscustomobject]@{
                        dub_job_id = $dubJobId
                        segments = @($segments | ForEach-Object {
                            if (-not $draftById.ContainsKey([string]$_.id)) { throw "法语初稿缺少片段 $($_.id)。" }
                            [pscustomobject]@{ id = [string]$_.id; original_text = [string]$_.original_text; text = $draftById[[string]$_.id] }
                        })
                    }
                    [IO.File]::WriteAllText($draftPath, (ConvertTo-Json -InputObject $reviewTemplate -Depth 8), [Text.UTF8Encoding]::new($false))
                }
                $draftSrtPath = Join-Path $outputDir "french-draft.srt"
                $srtLines = @()
                for ($i = 0; $i -lt $segments.Count; $i++) {
                    $srtLines += [string]($i + 1)
                    $srtLines += "$(Format-SrtTime ([double]$segments[$i].start)) --> $(Format-SrtTime ([double]$segments[$i].end))"
                    $srtLines += [string]$reviewTemplate.segments[$i].text
                    $srtLines += ""
                }
                [IO.File]::WriteAllText($draftSrtPath, ($srtLines -join "`r`n"), [Text.UTF8Encoding]::new($false))
                Set-Stage $path "等待法语口播稿" 40 "awaiting_script"
                return
            }
            $approved = Get-Content -LiteralPath $approvedScriptPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($approved.dub_job_id -ne $dubJobId) { throw "法语稿与当前转写任务不匹配。" }
            $approvedById = @{}
            foreach ($row in $approved.segments) {
                $id = [string]$row.id
                if ([string]::IsNullOrWhiteSpace($id) -or $approvedById.ContainsKey($id) -or [string]::IsNullOrWhiteSpace($row.text)) {
                    throw "法语稿包含缺失、重复或未填写的片段。"
                }
                $approvedById[$id] = ([string]$row.text).Trim()
            }
            if ($approvedById.Count -ne $segments.Count) { throw "法语稿片段数与转写不一致。" }
            foreach ($segment in $segments) {
                if (-not $approvedById.ContainsKey([string]$segment.id)) { throw "法语稿缺少片段 $($segment.id)。" }
                $segment.text = $approvedById[[string]$segment.id]
            }
            Update-State $path @{ translation_provider_used = "approved_script" }
        } else {
            Set-Stage $path "英译法" 45
            $providerPlans = @()
            if (-not $script:skipGoogleTranslate) {
                $providerPlans += [pscustomobject]@{ Id = "google"; Source = "en"; Target = "fr" }
            }
            $providerPlans += [pscustomobject]@{ Id = "argos"; Source = "en"; Target = "fr" }

            $markedParts = @()
            for ($i = 0; $i -lt $segments.Count; $i++) {
                $markedParts += "[[SEG_$i]] $(([string]$segments[$i].original_text).Trim())"
            }
            $markedText = $markedParts -join "`n"
            $lastTranslationError = ""
            $usedProvider = ""
            $splitTranslations = $null

            foreach ($plan in $providerPlans) {
                try {
                    if ($plan.Id -eq "google") {
                        $translateBody = @{
                            segments = @([pscustomobject]@{
                                id = "whole"
                                text = $markedText
                                start = [double]$segments[0].start
                                end = [double]$segments[$segments.Count - 1].end
                            })
                            target_lang = $plan.Target
                            provider = $plan.Id
                            source_lang = $plan.Source
                            quality = "fast"
                            reflect = $false
                            condense = $false
                        } | ConvertTo-Json -Depth 10
                        $candidateResponse = Invoke-Utf8JsonPost "$BaseUrl/dub/translate" $translateBody
                        $translatedRow = @($candidateResponse.translated)[0]
                        if (-not $translatedRow) { throw "Google 没有返回结果。" }
                        if ($translatedRow.PSObject.Properties.Name -contains "error" -and $translatedRow.error) {
                            throw "Google 返回错误：$($translatedRow.error)"
                        }
                        $wholeText = [string]$translatedRow.text
                        if ([string]::IsNullOrWhiteSpace($wholeText)) { throw "Google 翻译结果为空。" }
                        $splitTranslations = @(ConvertFrom-MarkedTranslation $wholeText $segments)
                        if ($splitTranslations.Count -ne $segments.Count) {
                            throw "Google 整段翻译后无法恢复分段标记。"
                        }
                    } else {
                        # Argos fallback stays segment-scoped and exact-mapped.
                        $translateBody = @{
                            segments = $segments
                            target_lang = $plan.Target
                            provider = $plan.Id
                            source_lang = $plan.Source
                            quality = "fast"
                            reflect = $false
                            condense = $false
                        } | ConvertTo-Json -Depth 10
                        $candidateResponse = Invoke-Utf8JsonPost "$BaseUrl/dub/translate" $translateBody
                        $argosById = @{}
                        $itemErrors = @($candidateResponse.translated | Where-Object { $_.PSObject.Properties.Name -contains "error" -and $_.error })
                        if ($itemErrors.Count -gt 0) { throw "Argos 返回错误：$($itemErrors[0].error)" }
                        foreach ($row in @($candidateResponse.translated)) { $argosById[[string]$row.id] = [string]$row.text }
                        $splitTranslations = @()
                        foreach ($segment in $segments) {
                            $argosText = [string]$argosById[[string]$segment.id]
                            if ([string]::IsNullOrWhiteSpace($argosText)) { throw "Argos 缺少片段 $($segment.id) 的翻译。" }
                            if ($argosText.Trim() -eq ([string]$segment.original_text).Trim()) { throw "Argos 翻译结果仍是英文。" }
                            $splitTranslations += $argosText
                        }
                    }
                    $usedProvider = $plan.Id
                    break
                } catch {
                    $lastTranslationError = $_.Exception.Message
                    if ($plan.Id -eq "google" -and $lastTranslationError -match "TooManyRequests|too many requests|ConnectTimeout|timed out") {
                        $script:skipGoogleTranslate = $true
                    }
                    $splitTranslations = $null
                }
            }
            if (-not $splitTranslations) { throw "Google 和 Argos 整段翻译均失败：$lastTranslationError" }
            for ($i = 0; $i -lt $segments.Count; $i++) {
                $segments[$i].text = [string]$splitTranslations[$i]
            }
            Update-State $path @{ translation_provider_used = $usedProvider }
        }

        $translatedPath = Join-Path $translatedDir ($state.id + ".json")
        [IO.File]::WriteAllText($translatedPath, ($segments | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($true))
        $srtOut = Join-Path $outputDir ($baseName + "_fr.srt")
        if (-not $isSample) {
            Write-SrtFromSegments $segments $srtOut 60 4
            Update-State $path @{ output_srt = $srtOut }
        }
        Update-State $path @{ translated_json = $translatedPath }

        $ffmpegExe = Get-ChildItem -Path "$env:APPDATA\VoiceStudio\runtime\project\.venv\Lib\site-packages\imageio_ffmpeg\binaries" -Filter "ffmpeg*.exe" -File -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
        if (-not $ffmpegExe) { throw "找不到 FFmpeg，无法创建固定 Speaker 声音档案。" }
        $speakerProfileMap = @{}
        if ($isSample) {
            foreach ($speakerId in $speakerIds) {
                $voice = $approved.voices.PSObject.Properties[$speakerId]
                if (-not $voice -or [string]::IsNullOrWhiteSpace($voice.Value)) { throw "法语稿缺少 $speakerId 的固定法语声音。" }
                $speakerProfileMap[$speakerId] = [string]$voice.Value
            }
        } else {
            $vocalsPath = Join-Path $env:APPDATA "OmniVoice\dub_jobs\$dubJobId\vocals.wav"
            if (-not (Test-Path -LiteralPath $vocalsPath)) { throw "找不到分离后的人声文件：$vocalsPath" }
            foreach ($speakerId in @($speakerIds)) {
                $candidate = $segments | Where-Object { $_.speaker_id -eq $speakerId -and $_.original_text } | Sort-Object { ([double]$_.end - [double]$_.start) } -Descending | Select-Object -First 1
                if (-not $candidate) { throw "说话人 $speakerId 没有可用于克隆的片段。" }
                $safeSpeaker = ($speakerId -replace '[^A-Za-z0-9_-]', '_')
                $refPath = Join-Path $profilesDir ("{0}_{1}.wav" -f $dubJobId, $safeSpeaker)
                $startText = ([double]$candidate.start).ToString([Globalization.CultureInfo]::InvariantCulture)
                $durationText = (([double]$candidate.end - [double]$candidate.start)).ToString([Globalization.CultureInfo]::InvariantCulture)
                $previousEap = $ErrorActionPreference
                $ErrorActionPreference = "Continue"
                $LASTEXITCODE = 0
                & $ffmpegExe -y -ss $startText -t $durationText -i $vocalsPath -ac 1 -ar 24000 $refPath 2>&1 | Out-Null
                $ffmpegExit = $LASTEXITCODE
                $ErrorActionPreference = $previousEap
                if ($ffmpegExit -ne 0 -or -not (Test-Path -LiteralPath $refPath -PathType Leaf)) { throw "无法截取 $speakerId 的参考音频（FFmpeg $ffmpegExit）。" }
                $profile = Invoke-CreateVoiceProfile "$($state.file_name) · $speakerId" $refPath ([string]$candidate.original_text)
                $profileId = if ($profile.id) { [string]$profile.id } elseif ($profile.profile_id) { [string]$profile.profile_id } else { "" }
                if ([string]::IsNullOrWhiteSpace($profileId)) { throw "为 $speakerId 创建声音档案失败。" }
                $speakerProfileMap[$speakerId] = $profileId
            }
        }
        Update-State $path @{ speaker_profiles = $speakerProfileMap; speaker_count = @($speakerIds).Count }

        Set-Stage $path "生成法语配音" 60
        $generationSegments = @($segments | ForEach-Object {
            [pscustomobject]@{
                start = [double]$_.start
                end = [double]$_.end
                text = [string]$_.text
                instruct = ""
                profile_id = if ($speakerProfileMap[$_.speaker_id]) { [string]$speakerProfileMap[$_.speaker_id] } else { "" }
                speed = $null
                gain = $null
                target_lang = "fr"
                direction = $null
                effect_preset = "broadcast"
                cue_source_id = $null
            }
        })
        $multiQuality = $isSample -or $mode -eq "multi"
        $ttsSteps = if ($multiQuality) { 16 } else { 8 }
        $ttsPreview = -not $multiQuality
        $generateBody = @{
            segments = $generationSegments
            language = "fr"
            language_code = "fr"
            instruct = ""
            preview = $ttsPreview
            slot_fit = "time_stretch"
            timing_strategy = "smart_fit"
            fit_options = @{ max_audio_only_rate = 1.2; audio_rate_cap = 1.5; video_slow_cap = 1.5; allow_video_retime = $true; gap_guard_s = 0.05; min_audio_rate = 1.0 }
            voice_match = "consistent"
            num_step = $ttsSteps
        }
        if ($isSample) {
            $generateBody.segment_ids = @($segments | ForEach-Object { [string]$_.id })
            $generateBody.fit_options.audio_rate_cap = 1.2
        }
        $generateResponse = Invoke-Utf8JsonPost "$BaseUrl/dub/generate/$dubJobId" ($generateBody | ConvertTo-Json -Depth 12)
        $taskId = [string]$generateResponse.task_id
        if ($taskId) { Update-State $path @{ dub_task_id = $taskId } }

        $deadline = (Get-Date).AddMinutes(30)
        $trackReady = $false
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 3
            $taskFailure = ""
            $taskDone = -not [bool]$taskId
            if ($taskId) {
                try {
                    $taskState = Invoke-Utf8JsonGet "$BaseUrl/jobs/$taskId"
                    if ($taskState.status -in @("failed", "cancelled")) {
                        $taskFailure = "配音生成失败：$([string]$taskState.error)"
                    } elseif ($taskState.status -eq "done") {
                        $taskDone = $true
                    }
                } catch { }
            }
            if ($taskFailure) { throw $taskFailure }
            if (-not $taskDone) { continue }
            try {
                $tracks = Invoke-Utf8JsonGet "$BaseUrl/dub/tracks/$dubJobId"
                if ($tracks.tracks -and $tracks.tracks.fr) { $trackReady = $true; break }
            } catch { }
        }
        if (-not $trackReady) { throw "等待法语配音生成超时。" }

        $fitHistory = Invoke-Utf8JsonGet "$BaseUrl/dub/history"
        $fitItem = @($fitHistory | Where-Object { [string]$_.id -eq $dubJobId })[0]
        if (-not $fitItem) { throw "找不到法语配音的时间适配记录。" }
        $fitData = $fitItem.job_data
        if ($fitData -is [string]) { $fitData = $fitData | ConvertFrom-Json }
        $fitPlan = $fitData.fit_plans.fr
        if (-not $fitPlan) { throw "法语配音缺少时间适配计划。" }
        $videoRetimed = @($fitPlan.plan | Where-Object { [double]$_.stretch_ratio -gt 1.0001 }).Count -gt 0

        if (-not $isSample) {
            try {
                if ($fitItem) {
                    $fitted = @($fitPlan.fitted_segments)
                    if ($fitted.Count -eq $segments.Count) {
                        $timedSegments = @()
                        for ($i = 0; $i -lt $segments.Count; $i++) {
                            $timedSegments += [pscustomobject]@{
                                id = $segments[$i].id
                                speaker_id = $segments[$i].speaker_id
                                original_text = $segments[$i].original_text
                                text = $segments[$i].text
                                start = [double]$fitted[$i].start
                                end = [double]$fitted[$i].end
                            }
                        }
                        Write-SrtFromSegments $timedSegments $srtOut 60 4
                        Update-State $path @{ srt_timing = "fitted" }
                    }
                }
            } catch {
                Update-State $path @{ srt_timing = "source_fallback" }
            }
        }
        Set-Stage $path "导出法语视频" 90
        if ($videoRetimed -and -not $isSample) {
            $renderOut = Join-Path $outputDir ($baseName + "_retimed.mp4")
            $videoUrl = "$BaseUrl/dub/download/${dubJobId}?preserve_bg=true&bed_level=1.0&include_tracks=fr&default_track=fr"
            $exportResponse = Invoke-WebRequest -Uri $videoUrl -OutFile $renderOut -PassThru -UseBasicParsing -TimeoutSec 1800
            if (($exportResponse -and $exportResponse.Headers["X-Dub-Export-Warning"]) -or -not (Test-Path -LiteralPath $renderOut -PathType Leaf) -or (Get-Item -LiteralPath $renderOut).Length -eq 0) {
                throw "画面慢放导出失败，请检查 VoiceStudio 导出记录。"
            }
            Move-Item -LiteralPath $renderOut -Destination $videoOut -Force
            Update-State $path @{ status = "done"; stage = "已完成"; progress = 100; output_video = $videoOut; completed_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
            return
        }
        $audioOut = Join-Path $outputDir ($baseName + "_fr_audio.wav")
        $audioUrl = if ($isSample) { "$BaseUrl/dub/download-audio/${dubJobId}?lang=fr&preserve_bg=false" } else { "$BaseUrl/dub/download-audio/${dubJobId}?lang=fr&preserve_bg=true&bed_level=1.0" }
        $downloaded = $false
        for ($attempt = 1; $attempt -le 10; $attempt++) {
            try {
                if (Test-Path -LiteralPath $audioOut) { Remove-Item -LiteralPath $audioOut -Force }
                Invoke-WebRequest -Uri $audioUrl -OutFile $audioOut -UseBasicParsing -TimeoutSec 900
                $downloaded = $true
                break
            }
            catch {
                if ($attempt -eq 10) { throw }
                Start-Sleep -Seconds 3
            }
        }
        if (-not $downloaded -or -not (Test-Path -LiteralPath $audioOut -PathType Leaf)) { throw "法语音频下载失败。" }
        $renderOut = if ($isSample) { Join-Path $outputDir ($baseName + "_rendering.mp4") } else { $videoOut }
        if (Test-Path -LiteralPath $renderOut) { Remove-Item -LiteralPath $renderOut -Force }
        $previousEap2 = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $LASTEXITCODE = 0
        if ($isSample) {
            $history = Invoke-Utf8JsonGet "$BaseUrl/dub/history"
            $historyItem = @($history | Where-Object { [string]$_.id -eq $dubJobId })[0]
            $jobData = $historyItem.job_data
            if ($jobData -is [string]) { $jobData = $jobData | ConvertFrom-Json }
            $duration = [double]$jobData.duration
            if ($duration -le 0) { throw "无法读取原片时长。" }
            $durationText = $duration.ToString([Globalization.CultureInfo]::InvariantCulture)
            $bedPath = Join-Path $existingJobDir "no_vocals.wav"
            if (-not (Test-Path -LiteralPath $bedPath -PathType Leaf)) { throw "找不到分离后的背景轨。" }
            $mix = '[1:a]volume=1.0[v];[2:a]volume=0.25[b];[v][b]amix=inputs=2:duration=longest:dropout_transition=0,alimiter=limit=0.95[m]'
            & $ffmpegExe -y -nostdin -hide_banner -loglevel error -i $source -i $audioOut -i $bedPath -filter_complex $mix -map 0:v:0 -map '[m]' -c:v copy -c:a aac -b:a 256k -t $durationText $renderOut 2>&1 | Out-Null
        } else {
            & $ffmpegExe -y -i $source -i $audioOut -map 0:v:0 -map 1:a:0 -c:v copy -c:a aac -b:a 256k -shortest $renderOut 2>&1 | Out-Null
        }
        $muxExit = $LASTEXITCODE
        $ErrorActionPreference = $previousEap2
        if ($muxExit -ne 0 -or -not (Test-Path -LiteralPath $renderOut -PathType Leaf) -or (Get-Item -LiteralPath $renderOut).Length -eq 0) { throw "视频与法语音频封装失败（FFmpeg $muxExit）。" }
        if ($isSample) { Move-Item -LiteralPath $renderOut -Destination $videoOut -Force }
        Remove-Item -LiteralPath $audioOut -Force -ErrorAction SilentlyContinue

        Update-State $path @{
            status = "done"
            stage = "已完成"
            progress = 100
            output_video = $videoOut
            error = ""
            completed_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        }
    }
    catch {
        $message = $_.Exception.Message
        try { Update-State $path @{ status = "failed"; stage = "失败"; error = $message; failed_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() } } catch { }
    }
}

try {
    if ($RetrySampleId) {
        $samplePath = Join-Path $stateDir "$RetrySampleId.json"
        $sample = Get-Content -LiteralPath $samplePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $sample.sample_mode -or $sample.status -ne "failed") { throw "只可重试指定的失败样片。" }
        Update-State $samplePath @{ status = "running"; stage = "重试法语配音"; progress = 1; error = ""; started_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
        Process-Job ([pscustomobject]@{ Path = $samplePath; State = $sample })
    } else {
        while ($true) {
            $item = Get-QueuedState
            if (-not $item) { break }
            Update-State $item.Path @{ status = "running"; stage = "开始处理"; progress = 1; error = ""; started_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
            Process-Job $item
        }
    }
} finally {
    $lockStream.Dispose()
}
