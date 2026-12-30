[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$Exe)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$dir = Join-Path $env:TEMP ("DeskFuseShelfUI-" + [Guid]::NewGuid())
New-Item -ItemType Directory -Path $dir | Out-Null
$peer = Join-Path $dir 'peer.json'
'{"schema":1}' | Set-Content $peer -Encoding Ascii
function Find-Control($window, $id) {
    $condition = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    $deadline = [DateTime]::UtcNow.AddSeconds(12)
    do {
        $element = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
        if ($null -ne $element) { return $element }
        Start-Sleep -Milliseconds 150
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "UI control not found: $id"
}
try {
    foreach ($expected in 'Off','On') {
        $app = Start-Process -FilePath $Exe -ArgumentList '--allow-multiple',("--data-dir=" + $dir) -PassThru
        try {
            $deadline = [DateTime]::UtcNow.AddSeconds(15)
            do {
                $app.Refresh()
                if ($app.HasExited) { throw "Isolated WinUI app exited: $($app.ExitCode)" }
                if ($app.MainWindowHandle -ne 0) { break }
                Start-Sleep -Milliseconds 150
            } while ([DateTime]::UtcNow -lt $deadline)
            if ($app.MainWindowHandle -eq 0) { throw 'No window; run on a Windows desktop session.' }
            $window = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
            $settings = Find-Control $window 'NavSettings'
            $settings.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
            $files = Find-Control $window 'SettingsGroupFiles'
            $files.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
            $shelf = Find-Control $window 'FileShelfEnabled'
            $toggle = $shelf.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($toggle.Current.ToggleState.ToString() -ne $expected) { throw "Expected toggle: $expected" }
            $toggle.Toggle()
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            do {
                $config = Get-Content $peer -Raw | ConvertFrom-Json
                if ($config.fileShelfEnabled -is [bool] -and $config.fileShelfEnabled -eq ($expected -eq 'Off')) { break }
                Start-Sleep -Milliseconds 100
            } while ([DateTime]::UtcNow -lt $deadline)
            if ($config.fileShelfEnabled -isnot [bool] -or $config.fileShelfEnabled -ne ($expected -eq 'Off')) { throw 'UI setting was not persisted' }
        } finally { if (!$app.HasExited) { $app.Kill(); $app.WaitForExit() }; $app.Dispose() }
    }
    'PASS: WinUI shelf setting (default off, toggle on, restart on, toggle off)'
} finally { Remove-Item -Recurse -Force -LiteralPath $dir }
