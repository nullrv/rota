# Groups the diagnostics build's pipeline failure lines from a run's log: numbers and hashes only.
#   scripts\pipeline-failures.ps1 <run.log> [<run.log> ...]
# Capture the log with stderr redirected, e.g. `victory.exe run ... 2> run.log`. For the driver's
# reason behind "The parameter is incorrect", run with VICTORY_D3D12_DEBUG=1: the D3D12 messages
# printed right after each refusal are attached to it.
#
# Three groups:
#   - host pipelines refused by the driver, by error and shader hashes, with the D3D12 messages;
#   - pipelines the translator gave no host pipeline (logged once per reason);
#   - the device's pipeline creation methods that are not implemented, by slot: the words of the
#     descriptions they were called with, and which words stay the same from call to call.
# Words that read as text are masked, so the output stays numbers only.
param([Parameter(Mandatory, ValueFromRemainingArguments)][string[]]$Log)
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture

$ansi = [regex]'\x1b\[[0-9;]*m'
$line = [regex]'^\S+\s+(WARN|ERROR|INFO|DEBUG|TRACE)\s+\S+?:\s+(.*)$'
$refused = [regex]'^(host (?:mesh |root signature )?(?:pipeline )?refused(?: with the rectangle geometry stage)?)(?: error=(.*?))? shaders=\[(.*)\]$'
$noHost = [regex]'^no host pipeline: (.*) \(logged once\) shaders=\[(.*)\]$'
$notImpl = [regex]'^a pipeline creation method that is not implemented:.*? slot=(\S+) calls=(\d+) description=(.*?) first_points_at=(.*)$'
$d3d = [regex]'^D3D12: (.*?) id=(\d+) severity=(\d+)$'

# "Some([1a, 0, ...])" -> the words; "None" -> $null.
function Split-Words([string]$v) {
    if ($v -notmatch '^Some\(\[(.*)\]\)$') { return $null }
    , @($Matches[1] -split ',\s*' | Where-Object { $_ -ne '' } | ForEach-Object { Hide-Text $_ })
}
# A word whose bytes are mostly printable ASCII is probably a piece of a name: masked.
function Hide-Text([string]$w) {
    $n = [UInt64]::Parse($w, 'AllowHexSpecifier')
    $printable = 0; $zero = 0
    for ($i = 0; $i -lt 8; $i++) {
        $b = ($n -shr (8 * $i)) -band 0xff
        if ($b -eq 0) { $zero++ } elseif ($b -ge 0x20 -and $b -lt 0x7f) { $printable++ }
    }
    if ($printable -ge 4 -and $printable + $zero -eq 8) { '<text>' } else { $w }
}

foreach ($file in $Log) {
    $refusals = [ordered]@{}   # key -> @{ count; messages = @{ text -> count } }
    $noHosts = [ordered]@{}
    $slots = [ordered]@{}      # slot -> @{ calls (highest); logged = list of @{ desc; first } }
    $d3dErrors = @{}
    $last = $null              # the refusal the next D3D12 lines belong to

    foreach ($raw in [IO.File]::ReadLines((Resolve-Path $file))) {
        $m = $line.Match($ansi.Replace($raw, ''))
        if (-not $m.Success) { continue }
        $text = $m.Groups[2].Value

        $r = $d3d.Match($text)
        if ($r.Success) {
            $msg = '{0} (id {1}, severity {2})' -f $r.Groups[1].Value, $r.Groups[2].Value, $r.Groups[3].Value
            if ([int]$r.Groups[3].Value -le 1) { $d3dErrors[$msg] = 1 + [int]$d3dErrors[$msg] }
            if ($last) { $last.messages[$msg] = 1 + [int]$last.messages[$msg] }
            continue
        }
        $last = $null

        $r = $refused.Match($text)
        if ($r.Success) {
            $err = if ($r.Groups[2].Success) { $r.Groups[2].Value } else { '(retried without it)' }
            $key = "$($r.Groups[1].Value) | $err | $($r.Groups[3].Value)"
            if (-not $refusals.Contains($key)) { $refusals[$key] = @{ count = 0; messages = @{} } }
            $refusals[$key].count++
            $last = $refusals[$key]
            continue
        }
        $r = $noHost.Match($text)
        if ($r.Success) {
            $noHosts["$($r.Groups[1].Value) | $($r.Groups[2].Value)"] = 1
            continue
        }
        $r = $notImpl.Match($text)
        if ($r.Success) {
            $slot = $r.Groups[1].Value
            if (-not $slots.Contains($slot)) { $slots[$slot] = @{ calls = 0; logged = New-Object Collections.ArrayList } }
            $slots[$slot].calls = [math]::Max($slots[$slot].calls, [int]$r.Groups[2].Value)
            [void]$slots[$slot].logged.Add(@{
                    call = [int]$r.Groups[2].Value
                    desc = Split-Words $r.Groups[3].Value
                    first = Split-Words $r.Groups[4].Value
                })
        }
    }

    "== $(Split-Path $file -Leaf)"
    ''
    $total = 0; foreach ($v in $refusals.Values) { $total += $v['count'] }
    "Host pipelines refused: $total lines, $($refusals.Count) distinct"
    foreach ($k in $refusals.Keys) {
        $what, $err, $shaders = $k -split ' \| ', 3
        '  {0,4}x  {1}: {2}' -f $refusals[$k].count, $what, $err
        "         shaders: $shaders"
        foreach ($msg in $refusals[$k].messages.Keys) { '         {0,4}x D3D12: {1}' -f $refusals[$k].messages[$msg], $msg }
    }
    if ($refusals.Count -and -not ($refusals.Values | Where-Object { $_.messages.Count })) {
        '  (no D3D12 messages: run with VICTORY_D3D12_DEBUG=1 for the reasons)'
    }
    ''
    "No host pipeline from the translator: $($noHosts.Count) reasons (each logged once)"
    foreach ($k in $noHosts.Keys) {
        $reason, $shaders = $k -split ' \| ', 2
        "  $reason"
        "         first seen with: $shaders"
    }
    ''
    "Pipeline creation methods not implemented: $($slots.Count) slots"
    foreach ($slot in $slots.Keys) {
        $s = $slots[$slot]
        "  slot $slot`: $($s.calls) calls, $($s.logged.Count) logged (calls $(($s.logged | ForEach-Object { $_.call }) -join ', '))"
        foreach ($part in 'desc', 'first') {
            $rows = @($s.logged | Where-Object { $null -ne $_.$part } | ForEach-Object { , $_.$part })
            $label = if ($part -eq 'desc') { 'description' } else { 'at its first word' }
            if (-not $rows.Count) { "    $label`: not readable"; continue }
            "    $label, word by word ($($rows.Count) calls):"
            $width = ($rows | ForEach-Object { $_.Count } | Measure-Object -Maximum).Maximum
            for ($i = 0; $i -lt $width; $i++) {
                $values = @($rows | ForEach-Object { if ($i -lt $_.Count) { $_[$i] } })
                $distinct = @($values | Select-Object -Unique)
                $shown = if ($distinct.Count -eq 1) { "always $($distinct[0])" }
                else { "$($distinct.Count) values: $(($distinct | Select-Object -First 4) -join ', ')$(if ($distinct.Count -gt 4) { ', ...' })" }
                '      [{0,2}] +0x{1:x2}  {2}' -f $i, ($i * 8), $shown
            }
        }
    }
    if ($d3dErrors.Count) {
        ''
        "D3D12 errors and corruption messages, whole log: $($d3dErrors.Count) distinct"
        $d3dErrors.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { '  {0,5}x {1}' -f $_.Value, $_.Key }
    }
    ''
}
