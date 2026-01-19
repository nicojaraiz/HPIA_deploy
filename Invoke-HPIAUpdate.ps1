<#
.SYNOPSIS
    Downloads HPIA, asks the active user for permission (via Pop-up), and installs updates.
    Designed for Microsoft Intune (System Context).

.DESCRIPTION
    1. Checks if the device is HP.
    2. Downloads and extracts the latest HPIA.
    3. Detects if a user is logged in.
       - If YES: Creates a scheduled task to show a WPF Pop-up to the user.
       - If NO: Skips installation (can be modified to force install).
    4. If user approves (or if configured to force), runs HPIA to install drivers/BIOS.

.NOTES
    Merged from InstallHPIA.ps1 and PruebaPopUp.ps1
    Date: 2025-11-24
#>

# ============================================
# CONFIGURATION
# ============================================
$LogPath = "$env:ProgramData\HP\HPIAUpdateService\Logs"
$ReportPath = "$env:ProgramData\HP\HPIAUpdateService\Reports"
$HPIAInstallPath = "$env:ProgramFiles\HP\HPIA\bin"
$PopUpScriptPath = "$env:ProgramData\HP\HPIAUpdateService\PopUpScript.ps1"
$InstallFlag = "$env:ProgramData\HP\HPIAUpdateService\InstallApproved.flag"
$LogFile = "$LogPath\HPIA_AutoFlow.log"

# Ensure directories exist
if (-not (Test-Path $LogPath)) { New-Item -Path $LogPath -ItemType Directory -Force | Out-Null }
if (-not (Test-Path $ReportPath)) { New-Item -Path $ReportPath -ItemType Directory -Force | Out-Null }
if (-not (Test-Path $HPIAInstallPath)) { New-Item -Path $HPIAInstallPath -ItemType Directory -Force | Out-Null }

Start-Transcript -Path $LogFile -Append | Out-Null
Write-Host "==== Inicio de flujo HPIA Unificado ($(Get-Date)) ===="

# ============================================
# 1. CHECK MANUFACTURER
# ============================================
$manufacturer = (Get-WmiObject -Class Win32_ComputerSystem).Manufacturer
if ($manufacturer -notlike "*HP*" -and $manufacturer -notlike "*Hewlett*") {
    Write-Warning "Este dispositivo no es HP ($manufacturer). Abortando."
    Stop-Transcript | Out-Null
    exit 0
}

# ============================================
# 2. FUNCTIONS (From InstallHPIA.ps1)
# ============================================

Function Install-HPIA {
    [CmdletBinding()]
    Param (
        [Parameter(Mandatory = $false)]
        $InstallPath = $HPIAInstallPath
    )
    
    $TempWorkFolder = "$env:windir\Temp\HPIA"
    $HPIACABUrl = "https://hpia.hpcloud.hp.com/HPIAMsg.cab"
    
    if (-not (Test-Path $TempWorkFolder)) { New-Item -Path $TempWorkFolder -ItemType Directory -Force | Out-Null }

    Write-Host "Checking HPIA version..."
    
    # Download CAB
    $OutFile = "$TempWorkFolder\HPIAMsg.cab"
    Invoke-WebRequest -Uri $HPIACABUrl -UseBasicParsing -OutFile $OutFile
    
    # Expand CAB
    if (Test-Path "$env:windir\System32\expand.exe") {
        Start-Process cmd.exe -ArgumentList "/c expand.exe -F:* `"$OutFile`" `"$TempWorkFolder\HPIAMsg.xml`"" -Wait -WindowStyle Hidden
    }

    # Parse XML or Fallback to Web Scraping
    if (Test-Path "$TempWorkFolder\HPIAMsg.xml") {
        [XML]$HPIAXML = Get-Content -Path "$TempWorkFolder\HPIAMsg.xml"
        $HPIADownloadURL = $HPIAXML.ImagePal.HPIALatest.SoftpaqURL
        $HPIAVersion = $HPIAXML.ImagePal.HPIALatest.Version
        $HPIAFileName = $HPIADownloadURL.Split('/')[-1]
    }
    else {
        Write-Warning "XML not found, falling back to web scraping..."
        $HPIAWebUrl = "https://ftp.hp.com/pub/caps-softpaq/cmit/HPIA.html"
        $HTML = Invoke-WebRequest -Uri $HPIAWebUrl -UseBasicParsing
        $HPIADownloadURL = ($HTML.Links | Where-Object { $_.href -match "hp-hpia-" }).href
        $HPIAFileName = $HPIADownloadURL.Split('/')[-1]
        $HPIAVersion = ($HPIAFileName.Split("-") | Select-Object -Last 1).replace(".exe", "")
    }

    Write-Host "Latest HPIA Version: $HPIAVersion"

    # Check if installed
    $HPIAIsCurrent = $false
    if (Test-Path "$InstallPath\HPImageAssistant.exe") {
        $CurrentVersion = (Get-Item "$InstallPath\HPImageAssistant.exe").VersionInfo.FileVersion
        if ($CurrentVersion -match $HPIAVersion) {
            Write-Host "HPIA is already up to date."
            $HPIAIsCurrent = $true
        }
    }

    if (-not $HPIAIsCurrent) {
        Write-Host "Downloading HPIA from $HPIADownloadURL..."
        $DownloadPath = "$TempWorkFolder\$HPIAFileName"
        Invoke-WebRequest -Uri $HPIADownloadURL -OutFile $DownloadPath -UseBasicParsing
        
        Write-Host "Extracting HPIA..."
        # Clean old version
        if (Test-Path $InstallPath) { Remove-Item "$InstallPath\*" -Recurse -Force -ErrorAction SilentlyContinue }
        
        Start-Process -FilePath $DownloadPath -ArgumentList "/s /f `"$InstallPath`" /e" -Wait -NoNewWindow
        
        # Cleanup
        Remove-Item $DownloadPath -Force -ErrorAction SilentlyContinue
        Write-Host "HPIA Installed/Updated."
    }
}

Function Run-HPIA-Analysis {
    Param (
        $Action = "Install",
        $Category = "All",
        $Selection = "All"
    )
    
    $HPIAExe = "$HPIAInstallPath\HPImageAssistant.exe"
    if (-not (Test-Path $HPIAExe)) {
        Write-Error "HPIA Executable not found at $HPIAExe"
        return
    }

    $Arguments = "/Operation:Analyze /Category:$Category /Selection:$Selection /Action:$Action /Silent /ReportFolder:`"$ReportPath`" /SoftpaqDownloadFolder:`"C:\HPIADownloads`""
    
    Write-Host "Running HPIA: $HPIAExe $Arguments"
    $Process = Start-Process -FilePath $HPIAExe -ArgumentList $Arguments -Wait -PassThru -NoNewWindow
    
    Write-Host "HPIA Exit Code: $($Process.ExitCode)"
    
    if ($Process.ExitCode -eq 3010) {
        Write-Warning "Reboot required by HPIA."
    }
}

# ============================================
# 3. MAIN LOGIC
# ============================================

# Step 1: Install/Update HPIA
Install-HPIA

# Step 2: Check for Active User
$ActiveUser = (Get-WmiObject -Class Win32_ComputerSystem).UserName

if ($ActiveUser) {
    Write-Host "User detected: $ActiveUser. Initiating Pop-up sequence..."
    
    # Create Pop-up Script
    $PopUpContent = @"
Add-Type -AssemblyName PresentationFramework
`$InstallFlag = "$InstallFlag"
`$msg = 'El departament de IT ha detectat actualitzacions IMPORTANTS pot causar perdua temporal de la imatge. Vols aplicar-les ara? (Pot requerir reinici)'
`$choice = [System.Windows.MessageBox]::Show(`$msg, 'Actualitzacions HP', 'YesNo', 'Question')
if (`$choice -eq 'Yes') {
    New-Item -Path `$InstallFlag -ItemType File -Force | Out-Null
}
"@
    $PopUpContent | Out-File -FilePath $PopUpScriptPath -Encoding UTF8 -Force

    # Register Interactive Task
    $TaskName = "HPIA_User_Prompt"
    $Action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PopUpScriptPath`""
    $Trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds(2)
    $Principal = New-ScheduledTaskPrincipal -UserId $ActiveUser -LogonType Interactive -RunLevel Limited
    
    Register-ScheduledTask -TaskName $TaskName -Action $Action -Trigger $Trigger -Principal $Principal -Force | Out-Null
    Write-Host "Pop-up task registered."

    # Wait for response (Timeout 5 mins)
    $Timeout = 300
    $Elapsed = 0
    $Approved = $false
    
    Write-Host "Waiting for user response..."
    while ($Elapsed -lt $Timeout) {
        if (Test-Path $InstallFlag) {
            $Approved = $true
            break
        }
        Start-Sleep -Seconds 5
        $Elapsed += 5
    }

    # Cleanup Task
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue

    if ($Approved) {
        Write-Host "User APPROVED. Starting installation..."
        Remove-Item $InstallFlag -Force
        Run-HPIA-Analysis -Action Install
    }
    else {
        Write-Warning "User DENIED or TIMED OUT. Skipping installation."
    }

}
else {
    Write-Host "No active user detected."
    
    # Run-HPIA-Analysis -Action Install
    Write-Host "Skipping installation (No user to approve)."
}

Stop-Transcript | Out-Null
