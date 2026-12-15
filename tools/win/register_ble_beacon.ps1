$ErrorActionPreference = 'Stop'

$taskName = 'BLE Beacon'
$pythonw  = 'C:\Users\Meng\AppData\Local\Python\pythoncore-3.14-64\pythonw.exe'
$script   = 'C:\Scripts\ble_beacon.py'
$workdir  = 'C:\Scripts'

$action  = New-ScheduledTaskAction -Execute $pythonw -Argument ('"' + $script + '"') -WorkingDirectory $workdir
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$trigger.Delay = 'PT20S'

$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -MultipleInstances IgnoreNew `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -StartWhenAvailable `
    -DontStopOnIdleEnd

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings `
    -Description 'Windows BLE 信标（WinRT BluetoothLEAdvertisementPublisher）' `
    -Force | Out-Null

Get-ScheduledTask -TaskName $taskName | Format-List TaskName, State
(Get-ScheduledTask -TaskName $taskName).Triggers | Format-List Delay, UserId, Enabled
(Get-ScheduledTask -TaskName $taskName).Settings | Format-List ExecutionTimeLimit, DisallowStartIfOnBatteries, StopIfGoingOnBatteries, MultipleInstances, RestartCount
(Get-ScheduledTask -TaskName $taskName).Principal | Format-List UserId, LogonType, RunLevel
