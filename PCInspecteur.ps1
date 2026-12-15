<#
    PC Inspecteur
    Diagnostic matériel, compatibilité, journaux, réparations, pilotes / mises à jour
    et configurateur de PC sur mesure.

    Windows 10 / 11 - PowerShell 5.1 (intégré à Windows), aucune installation requise.
    Lancer avec « Lancer PC Inspecteur.bat » (demande les droits administrateur).
#>
param([switch]$NoElevate, [string]$DataDir, [string]$AppDir, [string]$ExePath)

$ErrorActionPreference = 'Continue'
# Les erreurs inattendues sont notées dans erreur-demarrage.log ; si la fenêtre n'a pas pu s'ouvrir, elles sont affichées.
$StartupLog = Join-Path $env:LOCALAPPDATA 'PCInspecteur\erreur-demarrage.log'
trap {
    $m = "$(Get-Date -Format 'dd/MM/yyyy HH:mm:ss') - $($_.Exception.Message) - ligne $($_.InvocationInfo.ScriptLineNumber) : $("$($_.InvocationInfo.Line)".Trim())"
    try { New-Item -ItemType Directory -Path (Split-Path $StartupLog) -Force | Out-Null; Add-Content -Path $StartupLog -Value $m -Encoding UTF8 } catch { }
    continue
}
$ScriptPath = $MyInvocation.MyCommand.Path
# AppDir : fourni par « PC Inspecteur.exe », qui exécute ce script directement (sans fichier .ps1 sur le disque)
$ScriptDir  = if ($AppDir) { $AppDir } else { Split-Path -Parent $ScriptPath }
# Dossier des données (prix, configurations) : à côté de l'exe sur une clé USB, sinon à côté du script
if (-not $DataDir) { $DataDir = $ScriptDir }
try { if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null } } catch { $DataDir = $ScriptDir }
$AppName    = 'PC Inspecteur'
$AppVersion = '1.6'

# ---------------------------------------------------------------------------
#  Élévation administrateur + mode STA (obligatoire pour WPF)
# ---------------------------------------------------------------------------
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

if ($ScriptPath -and ((-not $IsAdmin -and -not $NoElevate) -or [Threading.Thread]::CurrentThread.ApartmentState -ne 'STA')) {
    $argList = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$ScriptPath`""
    if ($NoElevate) { $argList += ' -NoElevate' }
    if ($DataDir -ne $ScriptDir) { $argList += " -DataDir `"$DataDir`"" }
    try {
        if ($IsAdmin -or $NoElevate) { Start-Process powershell.exe -ArgumentList $argList -ErrorAction Stop }
        else { Start-Process powershell.exe -Verb RunAs -ArgumentList $argList -ErrorAction Stop }
        exit
    } catch {
        # Refus de l'UAC : on continue en mode limité si on est déjà en STA
        if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { exit }
    }
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

# ===========================================================================
#  FONCTIONS D'ANALYSE (exécutées aussi en arrière-plan dans des runspaces)
# ===========================================================================
$CoreScript = {

$SevOrder = @{ 'Critique' = 0; 'Avertissement' = 1; 'Info' = 2; 'OK' = 3 }
$SevIcon  = @{ 'Critique' = '⛔'; 'Avertissement' = '⚠'; 'Info' = 'ℹ'; 'OK' = '✔' }

function Get-SafeCim {
    param([string]$Class, [string]$Namespace = 'root/cimv2', [string]$Filter)
    try {
        if ($Filter) { @(Get-CimInstance -ClassName $Class -Namespace $Namespace -Filter $Filter -ErrorAction Stop) }
        else         { @(Get-CimInstance -ClassName $Class -Namespace $Namespace -ErrorAction Stop) }
    } catch { @() }
}

function New-Issue {
    param([string]$Gravite, [string]$Categorie, [string]$Probleme, [string]$Solution)
    [pscustomobject]@{
        Icone     = $SevIcon[$Gravite]
        Gravite   = $Gravite
        Categorie = $Categorie
        Probleme  = $Probleme
        Solution  = $Solution
    }
}

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { '{0:N2} To' -f ($Bytes / 1TB) }
    elseif ($Bytes -ge 1GB) { '{0:N0} Go' -f ($Bytes / 1GB) }
    else { '{0:N0} Mo' -f ($Bytes / 1MB) }
}

function Get-MemTypeName {
    param($Code)
    switch ([int]$Code) {
        20 { 'DDR' } 21 { 'DDR2' } 24 { 'DDR3' } 26 { 'DDR4' } 29 { 'LPDDR3' }
        30 { 'LPDDR4' } 34 { 'DDR5' } 35 { 'LPDDR5' } default { 'Inconnu' }
    }
}

function Get-GpuVram {
    param([string]$Name)
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    foreach ($k in @(Get-ChildItem $base -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
        if ($p -and $p.DriverDesc -eq $Name) {
            $q = $p.'HardwareInformation.qwMemorySize'
            if ($q) { return [double]$q }
            $m = $p.'HardwareInformation.MemorySize'
            if ($m -is [byte[]]) { return [double][BitConverter]::ToUInt32($m, 0) }
            if ($m) { return [double]$m }
        }
    }
    return $null
}

function Get-ChannelLetter {
    param([string]$Text)
    $ctrl = if ($Text -match 'Controller(\d)') { "C$($matches[1])-" } else { '' }
    if ($Text -match 'CHANNEL\s*([A-H])\b')       { return $ctrl + $matches[1].ToUpper() }
    if ($Text -match 'Channel([A-H])')            { return $ctrl + $matches[1].ToUpper() }
    if ($Text -match 'DIMM[_\s-]?([A-H])\d')      { return $ctrl + $matches[1].ToUpper() }
    return $null
}

function Test-PendingReboot {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )
    foreach ($k in $keys) { if (Test-Path $k) { return $true } }
    try {
        $p = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction Stop
        if ($p.PendingFileRenameOperations) { return $true }
    } catch { }
    return $false
}

function ConvertTo-Text {
    param($Value, [hashtable]$Map)
    if ($null -eq $Value) { return '' }
    $s = "$Value"
    if ($Map -and $Map.ContainsKey($s)) { return $Map[$s] }
    return $s
}

function Get-Inventory {
    $os    = Get-SafeCim Win32_OperatingSystem | Select-Object -First 1
    $cs    = Get-SafeCim Win32_ComputerSystem  | Select-Object -First 1
    $cpus  = Get-SafeCim Win32_Processor
    $bb    = Get-SafeCim Win32_BaseBoard | Select-Object -First 1
    $bios  = Get-SafeCim Win32_BIOS | Select-Object -First 1
    $mems  = Get-SafeCim Win32_PhysicalMemory
    $arr   = Get-SafeCim Win32_PhysicalMemoryArray | Where-Object { $_.Use -eq 3 -or $null -eq $_.Use }
    $vids  = Get-SafeCim Win32_VideoController
    $ddrv  = Get-SafeCim Win32_DiskDrive

    # --- Processeur
    $cpu = $cpus | Select-Object -First 1
    $cpuInfo = [pscustomobject]@{
        Name     = if ($cpu) { ($cpu.Name -replace '\s+', ' ').Trim() } else { 'Inconnu' }
        Cores    = ($cpus | Measure-Object -Property NumberOfCores -Sum).Sum
        Threads  = ($cpus | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
        MaxClock = if ($cpu) { $cpu.MaxClockSpeed } else { 0 }
        Socket   = if ($cpu) { $cpu.SocketDesignation } else { '' }
        Arch     = if ($cpu) { $cpu.AddressWidth } else { 0 }
        Virt     = if ($cpu -and -not ($cs -and $cs.HypervisorPresent)) { $cpu.VirtualizationFirmwareEnabled } else { $null }
    }

    # --- Mémoire
    $modules = foreach ($m in $mems) {
        [pscustomobject]@{
            Slot       = $m.DeviceLocator
            Bank       = $m.BankLabel
            CapacityGB = [math]::Round($m.Capacity / 1GB, 0)
            Speed      = [int]$m.Speed
            Configured = [int]$m.ConfiguredClockSpeed
            Type       = Get-MemTypeName $m.SMBIOSMemoryType
            Maker      = "$($m.Manufacturer)".Trim()
            Part       = "$($m.PartNumber)".Trim()
        }
    }
    $modules = @($modules)
    $ramSlots = ($arr | Measure-Object -Property MemoryDevices -Sum).Sum
    $maxKB = 0
    foreach ($a in $arr) {
        $v = if ($a.MaxCapacityEx) { [double]$a.MaxCapacityEx } else { [double]$a.MaxCapacity }
        $maxKB += $v
    }
    $ramTotal = if ($cs) { [math]::Round($cs.TotalPhysicalMemory / 1GB, 1) } else { 0 }

    # --- Cartes graphiques
    $gpus = foreach ($v in $vids) {
        $vram = Get-GpuVram $v.Name
        if (-not $vram -and $v.AdapterRAM) { $vram = [double][uint32]$v.AdapterRAM }
        [pscustomobject]@{
            Name          = $v.Name
            PnpId         = $v.PNPDeviceID
            DriverVersion = $v.DriverVersion
            DriverDate    = $v.DriverDate
            Vram          = $vram
            Resolution    = if ($v.CurrentHorizontalResolution) { "$($v.CurrentHorizontalResolution) x $($v.CurrentVerticalResolution) @ $($v.CurrentRefreshRate) Hz" } else { '' }
            Status        = $v.Status
            ErrorCode     = $v.ConfigManagerErrorCode
        }
    }
    $gpus = @($gpus)

    # --- Disques
    $sysLetter = $env:SystemDrive.TrimEnd(':')
    $sysDiskNum = $null
    try { $sysDiskNum = "$((Get-Partition -DriveLetter $sysLetter -ErrorAction Stop).DiskNumber)" } catch { }
    $mediaMap  = @{ '0' = 'Non spécifié'; '3' = 'HDD'; '4' = 'SSD'; '5' = 'SCM'; 'Unspecified' = 'Non spécifié' }
    $busMap    = @{ '7' = 'USB'; '8' = 'RAID'; '11' = 'SATA'; '17' = 'NVMe'; '10' = 'SAS'; '3' = 'ATA' }
    $healthMap = @{ '0' = 'Healthy'; '1' = 'Warning'; '2' = 'Unhealthy'; '5' = 'Unknown' }
    $disks = @()
    $pds = @()
    try { $pds = @(Get-PhysicalDisk -ErrorAction Stop) } catch { }
    foreach ($d in $pds) {
        $rel = $null
        try { $rel = Get-StorageReliabilityCounter -PhysicalDisk $d -ErrorAction Stop } catch { }
        $disks += [pscustomobject]@{
            Num      = "$($d.DeviceId)"
            Name     = $d.FriendlyName
            Media    = ConvertTo-Text $d.MediaType $mediaMap
            Bus      = ConvertTo-Text $d.BusType $busMap
            SizeGB   = [math]::Round($d.Size / 1GB, 0)
            Health   = ConvertTo-Text $d.HealthStatus $healthMap
            IsSystem = ("$($d.DeviceId)" -eq $sysDiskNum)
            Temp     = if ($rel) { $rel.Temperature } else { $null }
            Wear     = if ($rel) { $rel.Wear } else { $null }
            ReadErr  = if ($rel) { $rel.ReadErrorsUncorrected } else { $null }
            Hours    = if ($rel) { $rel.PowerOnHours } else { $null }
            Smart    = ''
        }
    }
    foreach ($dd in $ddrv) {
        $match = $disks | Where-Object { $_.Num -eq "$($dd.Index)" } | Select-Object -First 1
        if ($match) { $match.Smart = $dd.Status }
        elseif (-not $pds) {
            $disks += [pscustomobject]@{ Num = "$($dd.Index)"; Name = $dd.Model; Media = 'Inconnu'; Bus = $dd.InterfaceType
                SizeGB = [math]::Round($dd.Size / 1GB, 0); Health = 'Unknown'; IsSystem = $false; Temp = $null; Wear = $null
                ReadErr = $null; Hours = $null; Smart = $dd.Status }
        }
    }

    # --- Volumes
    $vols = @()
    try {
        $vols = @(Get-Volume -ErrorAction Stop | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' -and $_.Size -gt 0 } | ForEach-Object {
            [pscustomobject]@{
                Letter  = "$($_.DriveLetter):"
                Label   = $_.FileSystemLabel
                FS      = $_.FileSystem
                SizeGB  = [math]::Round($_.Size / 1GB, 1)
                FreeGB  = [math]::Round($_.SizeRemaining / 1GB, 1)
                FreePct = [math]::Round(100 * $_.SizeRemaining / $_.Size, 0)
            }
        })
    } catch {
        $vols = @(Get-SafeCim Win32_LogicalDisk -Filter 'DriveType=3' | Where-Object { $_.Size -gt 0 } | ForEach-Object {
            [pscustomobject]@{ Letter = $_.DeviceID; Label = $_.VolumeName; FS = $_.FileSystem
                SizeGB = [math]::Round($_.Size / 1GB, 1); FreeGB = [math]::Round($_.FreeSpace / 1GB, 1)
                FreePct = [math]::Round(100 * $_.FreeSpace / $_.Size, 0) }
        })
    }

    # --- Firmware / sécurité
    $fw = $env:firmware_type
    if (-not $fw) {
        try { $fw = if ((bcdedit /enum '{current}' 2>$null) -match 'winload\.efi') { 'UEFI' } else { 'Legacy' } } catch { $fw = 'Inconnu' }
    }
    $sb = 'Inconnu'
    try { $sb = if (Confirm-SecureBootUEFI -ErrorAction Stop) { 'Activé' } else { 'Désactivé' } }
    catch { if ($_.Exception.Message -match 'not supported|non pris en charge|nicht unterst') { $sb = 'Non supporté (BIOS Legacy)' } }

    $tpmVer = $null; $tpmPresent = $null
    $tpm = Get-SafeCim -Class Win32_Tpm -Namespace 'root/cimv2/Security/MicrosoftTpm' | Select-Object -First 1
    if ($tpm) {
        $tpmPresent = $true
        $tpmVer = ("$($tpm.SpecVersion)" -split ',')[0].Trim()
    } else {
        try { $t = Get-Tpm -ErrorAction Stop; $tpmPresent = [bool]$t.TpmPresent } catch { }
    }

    # --- Batterie (portables)
    $battery = $null
    if (Get-SafeCim Win32_Battery) {
        $static = Get-SafeCim -Class BatteryStaticData -Namespace 'root/wmi' | Select-Object -First 1
        $full   = Get-SafeCim -Class BatteryFullChargedCapacity -Namespace 'root/wmi' | Select-Object -First 1
        if ($static -and $full -and $static.DesignedCapacity -gt 0) {
            $battery = [pscustomobject]@{
                DesignWh = [math]::Round($static.DesignedCapacity / 1000, 1)
                FullWh   = [math]::Round($full.FullChargedCapacity / 1000, 1)
                WearPct  = [math]::Round(100 - (100 * $full.FullChargedCapacity / $static.DesignedCapacity), 0)
            }
        }
    }

    # --- Capteurs : température ACPI (indicative) et GPU NVIDIA (nvidia-smi)
    $thermal = @(Get-SafeCim -Class MSAcpi_ThermalZoneTemperature -Namespace 'root/wmi' |
        ForEach-Object { [math]::Round($_.CurrentTemperature / 10 - 273.15, 0) } | Where-Object { $_ -gt 15 -and $_ -lt 120 })
    $cpuTemp = if ($thermal.Count) { ($thermal | Measure-Object -Maximum).Maximum } else { $null }
    $nvGpus = @()
    $smi = Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'
    if (-not (Test-Path $smi)) { $smi = Join-Path $env:ProgramFiles 'NVIDIA Corporation\NVSMI\nvidia-smi.exe' }
    if (Test-Path $smi) {
        try {
            $out = & $smi '--query-gpu=name,temperature.gpu,utilization.gpu,fan.speed' '--format=csv,noheader,nounits' 2>$null
            $nvGpus = @($out | Where-Object { $_ } | ForEach-Object {
                $p = $_ -split ',\s*'
                [pscustomobject]@{ Name = $p[0].Trim(); Temp = [int]$p[1]; Util = $p[2].Trim(); Fan = $p[3].Trim() }
            })
        } catch { }
    }

    # --- Périphériques en erreur
    $probs = @(Get-SafeCim Win32_PnPEntity -Filter 'ConfigManagerErrorCode <> 0' |
        Where-Object { $_.ConfigManagerErrorCode -notin 24, 45 } |
        ForEach-Object { [pscustomobject]@{ Name = $(if ($_.Name) { $_.Name } else { $_.DeviceID }); Code = [int]$_.ConfigManagerErrorCode; Class = $_.PNPClass; Id = $_.DeviceID } })

    [pscustomobject]@{
        Date        = Get-Date
        ComputerName = $env:COMPUTERNAME
        OS          = [pscustomobject]@{
            Caption = if ($os) { $os.Caption } else { '' }
            Version = if ($os) { $os.Version } else { '' }
            Build   = if ($os) { [int]$os.BuildNumber } else { 0 }
            Arch    = if ($os) { $os.OSArchitecture } else { '' }
            Install = if ($os) { $os.InstallDate } else { $null }
            LastBoot = if ($os) { $os.LastBootUpTime } else { $null }
            DisplayVersion = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue).DisplayVersion
        }
        System      = [pscustomobject]@{
            Maker  = if ($cs) { $cs.Manufacturer } else { '' }
            Model  = if ($cs) { $cs.Model } else { '' }
            Laptop = if ($cs) { $cs.PCSystemType -eq 2 } else { $false }
        }
        CPU         = $cpuInfo
        Board       = [pscustomobject]@{
            Maker   = if ($bb) { "$($bb.Manufacturer)".Trim() } else { '' }
            Product = if ($bb) { "$($bb.Product)".Trim() } else { '' }
        }
        BIOS        = [pscustomobject]@{
            Vendor  = if ($bios) { $bios.Manufacturer } else { '' }
            Version = if ($bios) { $bios.SMBIOSBIOSVersion } else { '' }
            Date    = if ($bios) { $bios.ReleaseDate } else { $null }
        }
        RamModules  = $modules
        RamSlots    = [int]$ramSlots
        RamMaxGB    = [math]::Round($maxKB / 1MB, 0)
        RamTotalGB  = $ramTotal
        Gpus        = $gpus
        Disks       = @($disks)
        Volumes     = $vols
        Firmware    = $fw
        SecureBoot  = $sb
        TpmPresent  = $tpmPresent
        TpmVersion  = $tpmVer
        Battery     = $battery
        Problems    = $probs
        CpuTemp     = $cpuTemp
        NvGpus      = $nvGpus
        PendingReboot = Test-PendingReboot
        UptimeDays  = if ($os -and $os.LastBootUpTime) { [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalDays, 1) } else { 0 }
    }
}

function Get-DeviceErrorText {
    param([int]$Code)
    switch ($Code) {
        1  { 'Périphérique mal configuré (code 1)' }
        3  { 'Pilote endommagé ou mémoire insuffisante (code 3)' }
        10 { 'Le périphérique ne peut pas démarrer (code 10)' }
        12 { 'Ressources insuffisantes / conflit (code 12)' }
        14 { 'Redémarrage nécessaire (code 14)' }
        18 { 'Pilote à réinstaller (code 18)' }
        19 { 'Configuration du registre corrompue (code 19)' }
        21 { 'Périphérique en cours de suppression (code 21)' }
        22 { 'Périphérique désactivé (code 22)' }
        28 { 'Aucun pilote installé (code 28)' }
        29 { 'Désactivé par le firmware/BIOS (code 29)' }
        31 { 'Windows ne peut pas charger le pilote (code 31)' }
        32 { 'Service du pilote désactivé (code 32)' }
        37 { 'Échec d''initialisation du pilote (code 37)' }
        39 { 'Pilote absent ou corrompu (code 39)' }
        43 { 'Le périphérique a signalé un problème (code 43)' }
        48 { 'Pilote bloqué (incompatibilité connue) (code 48)' }
        52 { 'Signature du pilote invalide (code 52)' }
        default { "Erreur du gestionnaire de périphériques (code $Code)" }
    }
}

function Get-DeviceErrorFix {
    param([int]$Code)
    switch ($Code) {
        22 { "Gestionnaire de périphériques > clic droit > « Activer le périphérique »." }
        28 { "Installer le pilote : onglet « Pilotes et mises à jour » > Rechercher, ou site du fabricant." }
        29 { "Activer le périphérique dans le BIOS/UEFI." }
        43 { "Débrancher/rebrancher (USB), réinstaller le pilote. Pour une carte graphique : réinstallation propre du pilote (DDU), vérifier l'alimentation PCIe." }
        14 { "Redémarrer l'ordinateur." }
        48 { "Installer une version plus récente du pilote depuis le site du fabricant." }
        52 { "Réinstaller un pilote signé depuis le site du fabricant ; vérifier que Secure Boot n'interdit pas ce pilote." }
        12 { "Retirer les périphériques inutiles, mettre à jour le BIOS, désactiver les périphériques non utilisés." }
        default { "Gestionnaire de périphériques > clic droit > « Désinstaller l'appareil » puis « Rechercher les modifications sur le matériel », ou installer le pilote du fabricant." }
    }
}

function Test-Win11Cpu {
    param([string]$Name)
    if ($Name -match 'Core\(TM\) Ultra|Core Ultra') { return $true }
    if ($Name -match 'i[3579]-(\d{4,5})') {
        $n = $matches[1]
        if ($n.Length -eq 5) { $gen = [int]$n.Substring(0, 2) }
        elseif ($n -match '^1[0-4]') { $gen = [int]$n.Substring(0, 2) }
        else { $gen = [int]$n.Substring(0, 1) }
        return ($gen -ge 8)
    }
    if ($Name -match 'Ryzen\s+(Threadripper\s+)?\d?\s*(PRO\s+)?(\d)(\d{3})') {
        $g = [int]$matches[3]
        if ($g -ge 3) { return $true }
        if ($g -eq 2) { return ($Name -notmatch '\b2\d{3}(G|GE|U|H)\b') }
        return $false
    }
    if ($Name -match 'Ryzen.*\b(\d)\d{3}') { return ([int]$matches[1] -ge 3) }
    return $null
}

function Get-CompatIssues {
    param($Inv)
    $L = New-Object System.Collections.ArrayList

    # ---------- Système d'exploitation
    $isWin10 = $Inv.OS.Build -lt 22000 -and $Inv.OS.Build -gt 0
    $cpuOk = Test-Win11Cpu $Inv.CPU.Name
    $tpmOk = $Inv.TpmVersion -and ($Inv.TpmVersion -like '2*')
    $sbOk = $Inv.SecureBoot -eq 'Activé'
    $uefi = $Inv.Firmware -eq 'UEFI'

    if ($isWin10) {
        [void]$L.Add((New-Issue 'Avertissement' 'Windows' "Windows 10 n'est plus pris en charge depuis le 14/10/2025 (plus de correctifs de sécurité hors programme ESU)." `
            "Passer à Windows 11 si le PC est compatible (voir les points ci-dessous), sinon s'inscrire aux mises à jour de sécurité étendues (ESU)."))
    }
    if ($Inv.OS.Arch -and $Inv.OS.Arch -notmatch '64') {
        [void]$L.Add((New-Issue 'Avertissement' 'Windows' 'Windows 32 bits : limité à 4 Go de RAM et incompatible avec Windows 11.' 'Réinstaller Windows en version 64 bits (sauvegarder vos données avant).'))
    }

    # Exigences Windows 11
    if ($Inv.Firmware -eq 'Legacy') {
        [void]$L.Add((New-Issue 'Avertissement' 'Windows 11' "Démarrage en mode BIOS hérité (Legacy/CSM) : Windows 11 exige l'UEFI." `
            "Convertir le disque système en GPT avec « mbr2gpt /convert /allowFullOS » (en administrateur), puis dans le BIOS désactiver CSM et activer le mode UEFI."))
    }
    if ($Inv.TpmPresent -eq $false -or ($Inv.TpmVersion -and -not $tpmOk)) {
        [void]$L.Add((New-Issue 'Avertissement' 'Windows 11' "TPM 2.0 absent ou désactivé (détecté : $(if ($Inv.TpmVersion) { $Inv.TpmVersion } else { 'aucun' }))." `
            "Activer le TPM dans le BIOS : « Intel PTT » (Intel) ou « AMD fTPM » (AMD), généralement dans les menus Sécurité/Advanced."))
    } elseif ($null -eq $Inv.TpmPresent) {
        [void]$L.Add((New-Issue 'Info' 'Windows 11' 'État du TPM non lisible (droits administrateur nécessaires).' "Relancer l'application en administrateur, ou taper « tpm.msc » dans Exécuter (Win+R)."))
    }
    if ($uefi -and -not $sbOk -and $Inv.SecureBoot -ne 'Inconnu') {
        [void]$L.Add((New-Issue 'Info' 'Sécurité' 'Secure Boot (démarrage sécurisé) désactivé.' "Activer « Secure Boot » dans le BIOS (section Boot/Sécurité). Requis par certains jeux anti-triche et recommandé par Windows 11."))
    }
    if ($cpuOk -eq $false) {
        [void]$L.Add((New-Issue 'Avertissement' 'Windows 11' "Processeur probablement non pris en charge par Windows 11 : $($Inv.CPU.Name)." `
            'Intel 8e génération ou plus récent / AMD Ryzen 2000 (Zen+) ou plus récent requis. Un remplacement processeur + carte mère est nécessaire pour un passage officiel.'))
    }
    if ($Inv.RamTotalGB -lt 4) {
        [void]$L.Add((New-Issue 'Critique' 'Mémoire' "Seulement $($Inv.RamTotalGB) Go de RAM : en dessous du minimum de Windows 11 (4 Go)." 'Ajouter de la mémoire (voir le type et les emplacements libres ci-dessous).'))
    }
    if (-not $isWin10 -and $Inv.OS.Build -ge 22000 -and $Inv.OS.Build -lt 26100) {
        [void]$L.Add((New-Issue 'Info' 'Windows' "Version de Windows 11 ancienne ($($Inv.OS.DisplayVersion), build $($Inv.OS.Build))." 'Installer la dernière version via Windows Update (« Paramètres > Windows Update »).'))
    }

    # ---------- Mémoire
    $mods = @($Inv.RamModules)
    if ($mods.Count -gt 0) {
        $types = @($mods | Select-Object -ExpandProperty Type -Unique)
        $caps  = @($mods | Select-Object -ExpandProperty CapacityGB -Unique)
        $speeds = @($mods | Select-Object -ExpandProperty Speed -Unique)
        $parts = @($mods | Where-Object { $_.Part } | Select-Object -ExpandProperty Part -Unique)
        $memType = $types[0]

        if ($types.Count -gt 1) {
            [void]$L.Add((New-Issue 'Critique' 'Mémoire' "Types de mémoire mélangés détectés : $($types -join ', ')." 'Utiliser uniquement le type supporté par la carte mère (les DDR4 et DDR5 ne sont pas interchangeables).'))
        }
        if ($mods.Count -eq 1 -and -not $Inv.System.Laptop) {
            [void]$L.Add((New-Issue 'Avertissement' 'Mémoire' 'Une seule barrette installée : la mémoire fonctionne en simple canal (jusqu''à -30 % de performances, surtout en jeu et avec la puce graphique intégrée).' `
                "Ajouter une seconde barrette identique ($($mods[0].CapacityGB) Go $memType) pour passer en double canal, ou acheter un kit 2 barrettes."))
        } elseif ($mods.Count -eq 1) {
            [void]$L.Add((New-Issue 'Info' 'Mémoire' 'Une seule barrette détectée (simple canal).' 'Si le portable a un emplacement libre, ajouter une barrette identique améliore les performances.'))
        }
        if ($mods.Count -ge 2) {
            $letters = @($mods | ForEach-Object { Get-ChannelLetter ("$($_.Bank) $($_.Slot)") })
            if (($letters | Where-Object { $_ }).Count -eq $mods.Count -and @($letters | Select-Object -Unique).Count -eq 1 -and $mods.Count -eq 2) {
                [void]$L.Add((New-Issue 'Avertissement' 'Mémoire' "Les 2 barrettes semblent installées sur le même canal ($($mods[0].Slot) et $($mods[1].Slot)) : le double canal n'est pas actif." `
                    'Installer les barrettes dans les emplacements recommandés par le manuel de la carte mère (en général A2 et B2, les 2e et 4e en partant du processeur).'))
            }
        }
        if ($caps.Count -gt 1) {
            [void]$L.Add((New-Issue 'Avertissement' 'Mémoire' "Barrettes de capacités différentes ($(($caps | ForEach-Object { "$_ Go" }) -join ' / ')) : le double canal n'est que partiel." 'Pour des performances optimales, utiliser des barrettes identiques (idéalement un kit).'))
        }
        if ($speeds.Count -gt 1 -or $parts.Count -gt 1) {
            [void]$L.Add((New-Issue 'Avertissement' 'Mémoire' "Barrettes de modèles ou vitesses différents (références : $($parts -join ', ')). Toutes tournent à la vitesse de la plus lente et peuvent provoquer des instabilités (écrans bleus) avec XMP/EXPO." `
                "En cas de plantages : désactiver XMP/EXPO ou remplacer par un kit identique. Tester la mémoire avec l'outil « Diagnostic de mémoire Windows » (onglet Réparations)."))
        }

        $conf = ($mods | Measure-Object -Property Configured -Minimum).Minimum
        $rated = ($mods | Measure-Object -Property Speed -Maximum).Maximum
        $partSpeed = 0
        $KnownSpeeds = 2400, 2666, 2933, 3000, 3200, 3466, 3600, 3733, 3800, 4000, 4400, 4800, 5200, 5600, 6000, 6200, 6400, 6600, 6800, 7200, 7600, 8000, 8200
        foreach ($p in $parts) {
            foreach ($mt in [regex]::Matches($p, '(?<!\d)(\d{4})(?!\d)')) {
                $v = [int]$mt.Groups[1].Value
                if ($KnownSpeeds -contains $v -and $v -gt $partSpeed) { $partSpeed = $v }
            }
        }
        if ($conf -gt 0) {
            if ($rated -gt $conf + 100) {
                [void]$L.Add((New-Issue 'Avertissement' 'Mémoire' "La mémoire tourne à $conf MT/s alors que les barrettes annoncent $rated MT/s." `
                    "Activer le profil XMP (Intel) ou EXPO/DOCP (AMD) dans le BIOS (souvent sur la page d'accueil, « A-XMP », « Extreme Memory Profile » ou « AI Overclock Tuner »)."))
            } elseif ($partSpeed -gt $conf + 200) {
                [void]$L.Add((New-Issue 'Avertissement' 'Mémoire' "La référence des barrettes indique $partSpeed MT/s, mais elles tournent à $conf MT/s (vitesse de base)." `
                    'Activer le profil XMP / EXPO / DOCP dans le BIOS pour obtenir la vitesse prévue.'))
            } elseif (($memType -eq 'DDR4' -and $conf -le 2400) -or ($memType -eq 'DDR5' -and $conf -le 4800)) {
                [void]$L.Add((New-Issue 'Info' 'Mémoire' "Mémoire $memType à $conf MT/s (vitesse de base JEDEC)." 'Si votre kit est vendu pour une fréquence plus élevée, activer XMP / EXPO dans le BIOS.'))
            }
        }
        if ($Inv.RamTotalGB -lt 8 -and $Inv.RamTotalGB -ge 4) {
            [void]$L.Add((New-Issue 'Avertissement' 'Mémoire' "$($Inv.RamTotalGB) Go de RAM : insuffisant pour un usage confortable en 2026." "Passer à 16 Go minimum ($memType, idéalement 2 barrettes identiques)."))
        } elseif ($Inv.RamTotalGB -lt 15 -and $Inv.RamTotalGB -ge 8) {
            [void]$L.Add((New-Issue 'Info' 'Mémoire' "$($Inv.RamTotalGB) Go de RAM : correct en bureautique, juste pour le jeu ou le montage." "16 à 32 Go sont recommandés pour le jeu et la création ($memType)."))
        }
        if ($Inv.RamSlots -gt 0) {
            $free = $Inv.RamSlots - $mods.Count
            $maxTxt = if ($Inv.RamMaxGB -gt 0) { " (maximum annoncé par la carte mère : $($Inv.RamMaxGB) Go)" } else { '' }
            [void]$L.Add((New-Issue 'Info' 'Évolution' "Mémoire : $($mods.Count) emplacement(s) utilisé(s) sur $($Inv.RamSlots), type $memType$maxTxt." `
                $(if ($free -gt 0) { "Évolution possible : ajouter des barrettes $memType identiques aux actuelles ($($mods[0].Part))." } else { "Pour évoluer, remplacer les barrettes par un kit de plus grande capacité ($memType)." })))
        }
    }

    # ---------- Carte graphique
    foreach ($g in $Inv.Gpus) {
        if ($g.Name -match 'Microsoft Basic Display|Carte graphique de base Microsoft|Standard VGA') {
            [void]$L.Add((New-Issue 'Critique' 'Carte graphique' "Pilote graphique générique Microsoft utilisé ($($g.Name)) : aucune accélération 3D, résolution limitée." `
                'Installer le pilote du fabricant (NVIDIA / AMD / Intel), voir l''onglet « Pilotes et mises à jour ».'))
            continue
        }
        if ($g.ErrorCode -and $g.ErrorCode -ne 0) {
            [void]$L.Add((New-Issue 'Critique' 'Carte graphique' "$($g.Name) : $(Get-DeviceErrorText $g.ErrorCode)" (Get-DeviceErrorFix 43)))
        }
        if ($g.DriverDate -and $g.DriverDate -lt (Get-Date).AddMonths(-12) -and $g.Name -notmatch 'Virtual|Remote|Parsec|Meta') {
            [void]$L.Add((New-Issue 'Avertissement' 'Carte graphique' "Pilote de $($g.Name) daté du $($g.DriverDate.ToString('dd/MM/yyyy')) (plus d'un an)." `
                'Mettre à jour le pilote : NVIDIA App, AMD Software Adrenalin ou Intel Driver & Support Assistant.'))
        }
    }
    if (@($Inv.Gpus).Count -eq 0) {
        [void]$L.Add((New-Issue 'Critique' 'Carte graphique' 'Aucune carte graphique détectée.' 'Vérifier le gestionnaire de périphériques et installer le pilote graphique.'))
    }

    # ---------- Stockage
    foreach ($d in $Inv.Disks) {
        $name = "Disque $($d.Num) « $($d.Name) » ($($d.SizeGB) Go)"
        if ($d.Health -in 'Unhealthy', 'Warning' -or $d.Smart -eq 'Pred Fail') {
            [void]$L.Add((New-Issue 'Critique' 'Stockage' "$name : état de santé « $($d.Health) » / SMART « $($d.Smart) ». Risque de panne." `
                'SAUVEGARDER IMMÉDIATEMENT vos données puis remplacer le disque.'))
        }
        if ($d.ReadErr -gt 0) {
            [void]$L.Add((New-Issue 'Critique' 'Stockage' "$name : $($d.ReadErr) erreur(s) de lecture non corrigée(s)." 'Sauvegarder les données, lancer une vérification du disque (onglet Réparations) et prévoir le remplacement.'))
        }
        if ($d.Wear -ge 80) {
            [void]$L.Add((New-Issue 'Avertissement' 'Stockage' "$name : usure du SSD à $($d.Wear) %." 'Prévoir le remplacement du SSD et sauvegarder régulièrement.'))
        }
        if ($d.Temp -and $d.Temp -ge 65) {
            [void]$L.Add((New-Issue 'Avertissement' 'Stockage' "$name : température élevée ($($d.Temp) °C)." 'Améliorer la ventilation du boîtier, ajouter un dissipateur sur le SSD M.2.'))
        }
        if ($d.IsSystem -and $d.Media -eq 'HDD') {
            [void]$L.Add((New-Issue 'Avertissement' 'Stockage' "Windows est installé sur un disque dur mécanique ($($d.Name)) : démarrage et ouverture des programmes très lents." `
                'Remplacer par un SSD (SATA ou NVMe selon la carte mère) : c''est l''amélioration la plus visible pour un PC ancien.'))
        }
        if ($d.Bus -eq 'USB' -and $d.IsSystem) {
            [void]$L.Add((New-Issue 'Info' 'Stockage' 'Windows démarre depuis un disque USB.' 'Pour de meilleures performances, installer Windows sur un disque interne.'))
        }
    }
    foreach ($v in $Inv.Volumes) {
        $isSys = $v.Letter -eq $env:SystemDrive
        if ($v.FreePct -lt 10 -or ($isSys -and $v.FreeGB -lt 15)) {
            $sev = if ($isSys -and ($v.FreePct -lt 5 -or $v.FreeGB -lt 8)) { 'Critique' } else { 'Avertissement' }
            [void]$L.Add((New-Issue $sev 'Stockage' "Lecteur $($v.Letter) presque plein : $($v.FreeGB) Go libres sur $($v.SizeGB) Go ($($v.FreePct) %)." `
                'Nettoyer les fichiers temporaires (onglet Réparations), désinstaller les programmes inutiles, déplacer photos/vidéos sur un autre disque.'))
        }
    }

    # ---------- Périphériques
    foreach ($p in $Inv.Problems) {
        if ($p.Class -eq 'Display') { continue }  # déjà traité
        $sev = if ($p.Code -eq 22) { 'Info' } else { 'Avertissement' }
        [void]$L.Add((New-Issue $sev 'Périphériques' "$($p.Name) : $(Get-DeviceErrorText $p.Code)" (Get-DeviceErrorFix $p.Code)))
    }

    # ---------- BIOS
    if ($Inv.BIOS.Date -and $Inv.BIOS.Date -lt (Get-Date).AddYears(-3)) {
        [void]$L.Add((New-Issue 'Info' 'BIOS' "BIOS daté du $($Inv.BIOS.Date.ToString('dd/MM/yyyy')) (version $($Inv.BIOS.Version))." `
            "Vérifier sur le site de $($Inv.Board.Maker) s'il existe une mise à jour (stabilité, sécurité, compatibilité processeurs/mémoire). Ne jamais couper le courant pendant la mise à jour."))
    }

    # ---------- Batterie
    if ($Inv.Battery) {
        if ($Inv.Battery.WearPct -ge 40) {
            [void]$L.Add((New-Issue 'Avertissement' 'Batterie' "Batterie usée à $($Inv.Battery.WearPct) % ($($Inv.Battery.FullWh) Wh sur $($Inv.Battery.DesignWh) Wh d'origine)." 'Remplacer la batterie. Rapport détaillé : onglet Réparations > Rapport de batterie.'))
        } elseif ($Inv.Battery.WearPct -ge 20) {
            [void]$L.Add((New-Issue 'Info' 'Batterie' "Batterie usée à $($Inv.Battery.WearPct) %." 'Normal après quelques années. Éviter de la laisser longtemps à 100 % ou à 0 %.'))
        }
    }

    # ---------- Divers
    if ($Inv.PendingReboot) {
        [void]$L.Add((New-Issue 'Avertissement' 'Windows' 'Un redémarrage est en attente (mises à jour ou pilotes).' 'Redémarrer l''ordinateur (« Redémarrer » et non « Arrêter »).'))
    }
    if ($Inv.UptimeDays -gt 14) {
        [void]$L.Add((New-Issue 'Info' 'Windows' "Le PC n'a pas redémarré depuis $($Inv.UptimeDays) jours (le démarrage rapide fait qu'« Arrêter » ne compte pas)." 'Redémarrer de temps en temps libère la mémoire et termine l''installation des mises à jour.'))
    }
    if ($Inv.CPU.Virt -eq $false) {
        [void]$L.Add((New-Issue 'Info' 'Processeur' 'Virtualisation désactivée dans le BIOS.' 'À activer (Intel VT-x / AMD SVM) seulement si vous utilisez des machines virtuelles, WSL ou l''émulateur Android.'))
    }

    if ($L.Count -eq 0 -or -not ($L | Where-Object { $_.Gravite -in 'Critique', 'Avertissement' })) {
        [void]$L.Add((New-Issue 'OK' 'Général' 'Aucun problème de compatibilité important détecté.' '-'))
    }
    @($L | Sort-Object { $SevOrder[$_.Gravite] }, Categorie)
}

# ---------------------------------------------------------------- Journaux
function Get-BugcheckInfo {
    param([string]$Hex)
    $h = $Hex.ToLower() -replace '^0x0*', '0x'
    $map = @{
        '0x124' = 'WHEA_UNCORRECTABLE_ERROR : erreur matérielle (overclocking/XMP instable, tension, alimentation, surchauffe, processeur).'
        '0x1a'  = 'MEMORY_MANAGEMENT : souvent la RAM (barrette défectueuse ou XMP instable).'
        '0x50'  = 'PAGE_FAULT_IN_NONPAGED_AREA : pilote défectueux ou RAM.'
        '0xd1'  = 'DRIVER_IRQL_NOT_LESS_OR_EQUAL : pilote défectueux (souvent réseau, audio ou antivirus).'
        '0xa'   = 'IRQL_NOT_LESS_OR_EQUAL : pilote ou RAM.'
        '0x3b'  = 'SYSTEM_SERVICE_EXCEPTION : pilote (graphique souvent) ou fichiers système.'
        '0x7e'  = 'SYSTEM_THREAD_EXCEPTION_NOT_HANDLED : pilote défectueux.'
        '0x116' = 'VIDEO_TDR_FAILURE : la carte graphique ne répond plus (pilote, overclocking, alimentation, surchauffe GPU).'
        '0x117' = 'VIDEO_TDR_TIMEOUT : carte graphique (pilote/surchauffe).'
        '0x133' = 'DPC_WATCHDOG_VIOLATION : pilote de stockage ou firmware du SSD.'
        '0xef'  = 'CRITICAL_PROCESS_DIED : fichiers système corrompus ou disque défaillant.'
        '0x9f'  = 'DRIVER_POWER_STATE_FAILURE : pilote lors de la mise en veille/réveil.'
        '0x139' = 'KERNEL_SECURITY_CHECK_FAILURE : pilote incompatible ou RAM.'
        '0x101' = 'CLOCK_WATCHDOG_TIMEOUT : processeur instable (overclocking, tension, BIOS).'
        '0x7a'  = 'KERNEL_DATA_INPAGE_ERROR : disque ou câble défaillant.'
        '0x77'  = 'KERNEL_STACK_INPAGE_ERROR : disque ou RAM.'
        '0xc2'  = 'BAD_POOL_CALLER : pilote défectueux.'
        '0x19'  = 'BAD_POOL_HEADER : pilote ou RAM.'
        '0x3d'  = 'INTERRUPT_EXCEPTION_NOT_HANDLED : pilote.'
        '0x1e'  = 'KMODE_EXCEPTION_NOT_HANDLED : pilote ou RAM.'
        '0x154' = 'UNEXPECTED_STORE_EXCEPTION : disque/SSD ou pilote de stockage.'
        '0x9c'  = 'MACHINE_CHECK_EXCEPTION : erreur matérielle (processeur/alimentation).'
        '0xc000021a' = 'Erreur critique du système (fichiers système).'
    }
    if ($map.ContainsKey($h)) { return $map[$h] }
    return 'Code d''arrêt peu courant : rechercher ce code sur le site de Microsoft (« bug check code reference »).'
}

$KnownEvents = @{
    'Microsoft-Windows-Kernel-Power|41' = @('Critique', 'Redémarrage brutal sans arrêt propre (coupure, plantage ou alimentation).',
        'Si ce n''est pas une coupure de courant : vérifier l''alimentation (PSU), les températures, désactiver l''overclocking/XMP pour tester, mettre à jour BIOS et pilotes.')
    'EventLog|6008' = @('Avertissement', 'Arrêt inattendu du système.', 'Voir les autres erreurs à la même heure (écran bleu, alimentation, surchauffe).')
    'Microsoft-Windows-WER-SystemErrorReporting|1001' = @('Critique', 'Écran bleu (BSOD).', 'Voir le code d''arrêt ci-dessous ; mettre à jour les pilotes, tester la RAM, lancer SFC/DISM.')
    'BugCheck|1001' = @('Critique', 'Écran bleu (BSOD).', 'Voir le code d''arrêt ; mettre à jour les pilotes, tester la RAM, lancer SFC/DISM.')
    'Microsoft-Windows-WHEA-Logger|1'  = @('Critique', 'Erreur matérielle fatale signalée par le processeur.', 'Désactiver overclocking/undervolt/XMP, mettre à jour le BIOS, vérifier l''alimentation et les températures.')
    'Microsoft-Windows-WHEA-Logger|17' = @('Avertissement', 'Erreur PCI Express corrigée (carte graphique, SSD NVMe ou port PCIe).', 'Mettre à jour BIOS et chipset ; réinstaller la carte dans son slot ; dans les options d''alimentation, régler « Gestion de l''alimentation de l''état de lien » (PCI Express) sur « Désactivé ».')
    'Microsoft-Windows-WHEA-Logger|18' = @('Critique', 'Erreur matérielle fatale du processeur (Machine Check).', 'Retirer overclocking/undervolt, réinitialiser le BIOS, mettre à jour le BIOS, vérifier refroidissement et alimentation.')
    'Microsoft-Windows-WHEA-Logger|19' = @('Avertissement', 'Erreur matérielle corrigée (processeur/cache).', 'Souvent due à un overclocking ou une mémoire instable : désactiver XMP/EXPO ou l''undervolt pour tester.')
    'Microsoft-Windows-WHEA-Logger|47' = @('Avertissement', 'Erreur mémoire corrigée (RAM).', 'Tester la mémoire (onglet Réparations > Diagnostic mémoire) ; réduire la fréquence XMP/EXPO.')
    'disk|7'   = @('Critique', 'Secteur défectueux sur un disque.', 'SAUVEGARDER les données, vérifier le disque (CHKDSK) et prévoir son remplacement.')
    'disk|51'  = @('Avertissement', 'Erreur d''accès au disque pendant une opération de pagination.', 'Vérifier/changer le câble SATA, mettre à jour le firmware du disque, vérifier sa santé.')
    'disk|153' = @('Avertissement', 'Opérations disque réessayées (délais d''attente).', 'Câble SATA, port, firmware du SSD ou disque en fin de vie.')
    'disk|11'  = @('Critique', 'Erreur du contrôleur de disque.', 'Vérifier les câbles et la santé du disque ; mettre à jour les pilotes du chipset/stockage.')
    'Ntfs|55'  = @('Critique', 'Système de fichiers corrompu.', 'Lancer « Planifier CHKDSK complet » dans l''onglet Réparations puis redémarrer.')
    'Ntfs|98'  = @('Avertissement', 'Volume nécessitant une vérification.', 'Lancer une vérification du disque (CHKDSK).')
    'Microsoft-Windows-Ntfs|55' = @('Critique', 'Système de fichiers corrompu.', 'Lancer « Planifier CHKDSK complet » dans l''onglet Réparations puis redémarrer.')
    'Microsoft-Windows-Ntfs|98' = @('Avertissement', 'Volume nécessitant une vérification.', 'Lancer une vérification du disque (CHKDSK).')
    'storahci|129' = @('Avertissement', 'Réinitialisation du contrôleur SATA (le disque ne répondait plus).', 'Câble SATA, firmware du SSD, pilote chipset ; désactiver la mise en veille des disques.')
    'stornvme|129' = @('Avertissement', 'Réinitialisation du SSD NVMe (il ne répondait plus).', 'Mettre à jour le firmware du SSD et le BIOS ; vérifier la température du SSD.')
    'stornvme|11'  = @('Critique', 'Erreur du contrôleur NVMe.', 'Firmware du SSD, BIOS, réinstallation du SSD dans son slot M.2.')
    'Display|4101' = @('Avertissement', 'Le pilote graphique a cessé de répondre puis a été récupéré (TDR).', 'Réinstallation propre du pilote graphique (DDU), retirer l''overclocking GPU, vérifier alimentation et températures.')
    'nvlddmkm|13'  = @('Avertissement', 'Erreur du pilote NVIDIA.', 'Mettre à jour ou réinstaller proprement le pilote NVIDIA ; retirer l''overclocking.')
    'nvlddmkm|14'  = @('Avertissement', 'Erreur du pilote NVIDIA.', 'Mettre à jour ou réinstaller proprement le pilote NVIDIA.')
    'nvlddmkm|153' = @('Avertissement', 'Réinitialisation du GPU NVIDIA.', 'Pilote NVIDIA, alimentation, températures.')
    'amdkmdag|*'   = @('Avertissement', 'Erreur du pilote graphique AMD.', 'Mettre à jour ou réinstaller proprement AMD Software Adrenalin.')
    'Microsoft-Windows-WindowsUpdateClient|20' = @('Avertissement', 'Échec d''installation d''une mise à jour Windows.', 'Onglet Réparations : « Réinitialiser Windows Update » puis « DISM » et réessayer.')
    'Microsoft-Windows-Kernel-Processor-Power|37' = @('Avertissement', 'Processeur bridé par le firmware (souvent surchauffe).', 'Dépoussiérer, vérifier le ventirad, remplacer la pâte thermique ; vérifier le mode d''alimentation.')
    'Microsoft-Windows-Resource-Exhaustion-Detector|2004' = @('Avertissement', 'Mémoire virtuelle presque épuisée.', 'Un programme consomme trop de mémoire (fuite) : le repérer dans le Gestionnaire des tâches ; augmenter la RAM ou le fichier d''échange.')
    'Microsoft-Windows-Kernel-PnP|219' = @('Info', 'Un pilote n''a pas pu se charger au démarrage.', 'Souvent sans gravité ; vérifier les périphériques en erreur dans l''onglet Pilotes.')
    'volmgr|161' = @('Avertissement', 'Impossible d''écrire le fichier de vidage mémoire (écran bleu).', 'Vérifier l''espace disque et la taille du fichier d''échange.')
    'volmgr|46'  = @('Info', 'Vidage mémoire non initialisé.', 'Vérifier les paramètres du fichier d''échange.')
    'Service Control Manager|7000' = @('Info', 'Un service n''a pas pu démarrer.', 'Si un logiciel ne fonctionne plus, le réinstaller ; sinon généralement sans gravité.')
    'Service Control Manager|7009' = @('Info', 'Un service a dépassé le délai de démarrage.', 'Souvent sans gravité si cela reste occasionnel.')
    'Service Control Manager|7023' = @('Info', 'Un service s''est terminé avec une erreur.', 'Généralement sans gravité si occasionnel.')
    'Service Control Manager|7031' = @('Avertissement', 'Un service s''est arrêté de façon inattendue.', 'Mettre à jour/réinstaller le logiciel concerné ; lancer SFC si cela concerne un service Windows.')
    'Service Control Manager|7034' = @('Avertissement', 'Un service s''est arrêté de façon inattendue.', 'Mettre à jour/réinstaller le logiciel concerné.')
    'Microsoft-Windows-DistributedCOM|10016' = @('Info', 'Avertissement DCOM de permissions (bénin).', 'Aucune action : erreur connue et sans conséquence.')
    'Microsoft-Windows-DNS-Client|1014' = @('Info', 'Délai de résolution DNS dépassé.', 'Si la connexion est instable : onglet Réparations > Réparer le réseau ; essayer un autre DNS.')
    'Tcpip|4199' = @('Avertissement', 'Conflit d''adresse IP sur le réseau.', 'Redémarrer la box/routeur ; onglet Réparations > Réparer le réseau.')
    'e1dexpress|27' = @('Info', 'Carte réseau Intel déconnectée.', 'Câble/box ; mettre à jour le pilote réseau ; désactiver « Energy Efficient Ethernet ».')
    'e1iexpress|27' = @('Info', 'Carte réseau Intel déconnectée.', 'Câble/box ; mettre à jour le pilote réseau.')
    'Netwtw10|7021' = @('Info', 'Erreur de la carte Wi-Fi Intel.', 'Mettre à jour le pilote Wi-Fi depuis le site d''Intel.')
    'Netwtw14|7021' = @('Info', 'Erreur de la carte Wi-Fi Intel.', 'Mettre à jour le pilote Wi-Fi depuis le site d''Intel.')
    'Application Error|1000' = @('Avertissement', 'Plantage d''application.', 'Mettre à jour ou réinstaller l''application ; si de nombreuses applications plantent : tester la RAM et lancer SFC/DISM.')
    'Application Hang|1002' = @('Info', 'Application figée (ne répondait plus).', 'Mettre à jour l''application ; vérifier l''espace disque et la RAM disponible.')
}

function Get-LogAnalysis {
    param([int]$Days = 7, $Since)
    $start = (Get-Date).AddDays(-$Days)
    if ($Since -and [datetime]$Since -gt $start) { $start = [datetime]$Since }   # erreurs antérieures marquées comme vues
    $evs = New-Object System.Collections.ArrayList
    foreach ($q in @(
            @{ LogName = 'System';      Level = 1, 2, 3; StartTime = $start },
            @{ LogName = 'Application'; Level = 1, 2;    StartTime = $start })) {
        try { foreach ($e in (Get-WinEvent -FilterHashtable $q -MaxEvents 6000 -ErrorAction Stop)) { [void]$evs.Add($e) } } catch { }
    }

    $rows = New-Object System.Collections.ArrayList
    $bsods = New-Object System.Collections.ArrayList
    $groups = $evs | Group-Object { "$($_.ProviderName)|$($_.Id)" }

    foreach ($g in $groups) {
        $first = $g.Group | Sort-Object TimeCreated -Descending | Select-Object -First 1
        $key = $g.Name
        $known = $null
        if ($KnownEvents.ContainsKey($key)) { $known = $KnownEvents[$key] }
        elseif ($KnownEvents.ContainsKey("$($first.ProviderName)|*")) { $known = $KnownEvents["$($first.ProviderName)|*"] }

        if (-not $known -and $first.Level -eq 3) { continue }  # avertissements non répertoriés : ignorés (bruit)

        $msg = "$($first.Message)"
        $short = ($msg -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
        if ($short.Length -gt 220) { $short = $short.Substring(0, 220) + '…' }

        if ($key -eq 'Application Error|1000') {
            # Regroupe par application
            foreach ($ag in ($g.Group | Group-Object { try { "$($_.Properties[0].Value)" } catch { '?' } } | Sort-Object Count -Descending | Select-Object -First 6)) {
                $last = $ag.Group | Sort-Object TimeCreated -Descending | Select-Object -First 1
                $sev = if ($ag.Count -ge 3) { 'Avertissement' } else { 'Info' }
                [void]$rows.Add([pscustomobject]@{ Icone = $SevIcon[$sev]; Gravite = $sev; Source = 'Application Error'; Id = 1000
                    Nombre = $ag.Count; Derniere = $last.TimeCreated.ToString('dd/MM HH:mm'); Quand = $last.TimeCreated
                    Diagnostic = "Plantage de l'application « $($ag.Name) »."; Solution = $known[2]; Message = "$($last.Message)" })
            }
            continue
        }

        if ($known) { $sev = $known[0]; $diag = $known[1]; $sol = $known[2] }
        else {
            $sev = if ($first.Level -eq 1) { 'Avertissement' } else { 'Info' }
            $diag = "Erreur non répertoriée : $short"
            $sol = 'Double-cliquer pour lire le message complet ; si elle se répète souvent, rechercher « source + ID » sur le site de Microsoft.'
        }

        # Écrans bleus : extraire les codes d'arrêt
        if ($key -match '\|1001$' -and $first.ProviderName -match 'WER-SystemErrorReporting|BugCheck') {
            foreach ($e in $g.Group) {
                if ("$($e.Message)" -match '0x[0-9a-fA-F]{8}') { [void]$bsods.Add([pscustomobject]@{ Date = $e.TimeCreated; Code = $matches[0] }) }
            }
        }
        if ($key -eq 'Microsoft-Windows-Kernel-Power|41') {
            foreach ($e in $g.Group) {
                try { $bc = [int64]$e.Properties[0].Value } catch { $bc = 0 }
                if ($bc -ne 0) { [void]$bsods.Add([pscustomobject]@{ Date = $e.TimeCreated; Code = ('0x{0:X8}' -f $bc) }) }
            }
        }

        # Atténuation : quelques occurrences isolées de messages bénins
        if ($sev -eq 'Info' -and $g.Count -lt 3 -and -not $known) { continue }

        [void]$rows.Add([pscustomobject]@{
            Icone = $SevIcon[$sev]; Gravite = $sev; Source = $first.ProviderName; Id = $first.Id; Nombre = $g.Count
            Derniere = $first.TimeCreated.ToString('dd/MM HH:mm'); Quand = $first.TimeCreated; Diagnostic = $diag; Solution = $sol; Message = $msg
        })
    }

    # Synthèse écrans bleus (un même plantage est souvent journalisé deux fois : 41 + 1001)
    $uniq = New-Object System.Collections.ArrayList
    foreach ($b in ($bsods | Sort-Object Date)) {
        $dup = $uniq | Where-Object { $_.Code -eq $b.Code -and [math]::Abs(($_.Date - $b.Date).TotalMinutes) -lt 10 }
        if (-not $dup) { [void]$uniq.Add($b) }
    }
    $bsods = $uniq
    $codes = $bsods | Group-Object Code
    foreach ($c in $codes) {
        $last = ($c.Group | Sort-Object Date -Descending | Select-Object -First 1).Date
        [void]$rows.Add([pscustomobject]@{
            Icone = $SevIcon['Critique']; Gravite = 'Critique'; Source = 'Écran bleu'; Id = $c.Name; Nombre = $c.Count
            Derniere = $last.ToString('dd/MM HH:mm'); Quand = $last; Diagnostic = "Code d'arrêt $($c.Name) : $(Get-BugcheckInfo $c.Name)"
            Solution = 'Analyser les fichiers C:\Windows\Minidump avec WinDbg (Microsoft Store) ou BlueScreenView pour identifier le pilote en cause.'
            Message = ''
        })
    }

    $dumps = @()
    try { $dumps = @(Get-ChildItem "$env:SystemRoot\Minidump\*.dmp" -ErrorAction Stop | Where-Object { $_.LastWriteTime -ge $start }) } catch { }

    if ($rows.Count -eq 0) {
        [void]$rows.Add([pscustomobject]@{ Icone = $SevIcon['OK']; Gravite = 'OK'; Source = '-'; Id = ''; Nombre = 0; Derniere = ''
            Diagnostic = "Aucune erreur significative sur les $Days derniers jours."; Solution = '-'; Message = '' })
    }

    $sorted = @($rows | Sort-Object { $SevOrder[$_.Gravite] }, @{ Expression = { [int]$_.Nombre }; Descending = $true })
    $counts = @{}
    foreach ($g in $groups) { $counts[$g.Name] = $g.Count }
    $kp41Clean = 0
    foreach ($e in $evs) {
        if ($e.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $e.Id -eq 41) {
            $bc = 0; try { $bc = [int64]$e.Properties[0].Value } catch { }
            if ($bc -eq 0) { $kp41Clean++ }
        }
    }
    [pscustomobject]@{
        Rows      = $sorted
        Total     = $evs.Count
        Critical  = @($sorted | Where-Object { $_.Gravite -eq 'Critique' }).Count
        Warnings  = @($sorted | Where-Object { $_.Gravite -eq 'Avertissement' }).Count
        Bsod      = $bsods.Count
        Dumps     = $dumps.Count
        Days      = $Days
        Counts    = $counts
        BsodCodes = @($bsods | ForEach-Object { $_.Code })
        Kp41Clean = $kp41Clean
    }
}

# ---------------------------------------------------------------- Bilan de santé
function New-HState { @{ Sev = 'OK'; N = (New-Object System.Collections.ArrayList); A = (New-Object System.Collections.ArrayList) } }

function Add-HFind {
    param($St, [string]$Sev, [string]$Note, [string]$Advice)
    if ($SevOrder[$Sev] -lt $SevOrder[$St.Sev]) { $St.Sev = $Sev }
    if ($Note) { [void]$St.N.Add($Note) }
    if ($Advice -and -not $St.A.Contains($Advice)) { [void]$St.A.Add($Advice) }
}

function Out-HState {
    param([string]$Comp, $St, [string]$Base)
    $etat = switch ($St.Sev) { 'Critique' { 'Défaillant / à traiter' } 'Avertissement' { 'À surveiller' } default { 'Bon' } }
    $det = ((@($Base) + @($St.N)) | Where-Object { $_ }) -join ' · '
    $adv = if ($St.A.Count) { $St.A -join ' ' } else { 'Rien à faire.' }
    [pscustomobject]@{ Icone = $SevIcon[$(if ($St.Sev -eq 'Info') { 'OK' } else { $St.Sev })]; Gravite = $(if ($St.Sev -eq 'Info') { 'OK' } else { $St.Sev })
        Composant = $Comp; Etat = $etat; Details = $det; Conseil = $adv }
}

function Get-HealthReport {
    param($Inv, $Logs)
    $R = New-Object System.Collections.ArrayList
    $cnt = if ($Logs -and $Logs.Counts) { $Logs.Counts } else { @{} }
    $per = if ($Logs) { "sur les $($Logs.Days) derniers jours" } else { '(journaux non analysés)' }
    $codes = if ($Logs) { @($Logs.BsodCodes | ForEach-Object { "$_".ToLower() -replace '^0x0*', '0x' }) } else { @() }
    function Get-EvCount([string]$k) { if ($cnt.ContainsKey($k)) { [int]$cnt[$k] } else { 0 } }
    function Get-EvPrefixCount([string]$prefix) { $t = 0; foreach ($k in @($cnt.Keys)) { if ($k -like "$prefix*") { $t += [int]$cnt[$k] } }; $t }
    function Get-BsodCount([string[]]$list) { @($codes | Where-Object { $list -contains $_ }).Count }

    # ---- Processeur
    $s = New-HState
    if ($Inv.CpuTemp) {
        if ($Inv.CpuTemp -ge 90) { Add-HFind $s 'Critique' "Température très élevée : $($Inv.CpuTemp) °C" 'Dépoussiérer, vérifier que le ventirad tourne et refaire la pâte thermique.' }
        elseif ($Inv.CpuTemp -ge 80) { Add-HFind $s 'Avertissement' "Température élevée : $($Inv.CpuTemp) °C" 'Dépoussiérer et vérifier le refroidissement.' }
        else { Add-HFind $s 'OK' "Température : $($Inv.CpuTemp) °C (sonde de la carte mère, indicative)" '' }
    } else { Add-HFind $s 'OK' 'Température non exposée à Windows (HWiNFO pour la lire)' '' }
    $n = (Get-EvCount 'Microsoft-Windows-WHEA-Logger|18') + (Get-EvCount 'Microsoft-Windows-WHEA-Logger|1')
    if ($n) { Add-HFind $s 'Critique' "$n erreur(s) matérielle(s) fatale(s) $per" 'Retirer tout overclocking/undervolt, mettre à jour le BIOS, vérifier alimentation et refroidissement.' }
    $n = Get-EvCount 'Microsoft-Windows-WHEA-Logger|19'
    if ($n -ge 5) { Add-HFind $s 'Avertissement' "$n erreurs processeur corrigées $per" 'Souvent un overclocking ou un profil XMP/EXPO instable : tester sans.' }
    $n = Get-EvCount 'Microsoft-Windows-Kernel-Processor-Power|37'
    if ($n) { Add-HFind $s 'Avertissement' "Fréquence bridée $n fois $per (souvent la chaleur)" 'Dépoussiérer, vérifier le ventirad et le mode d''alimentation de Windows.' }
    $n = Get-BsodCount @('0x124', '0x101', '0x9c')
    if ($n) { Add-HFind $s 'Critique' "$n écran(s) bleu(s) d'erreur matérielle (WHEA / CLOCK_WATCHDOG)" 'Retirer l''overclocking, réinitialiser le BIOS (paramètres par défaut), vérifier l''alimentation.' }
    [void]$R.Add((Out-HState 'Processeur' $s "$($Inv.CPU.Name)"))

    # ---- Mémoire
    $s = New-HState
    $n = Get-EvCount 'Microsoft-Windows-WHEA-Logger|47'
    if ($n) { Add-HFind $s 'Avertissement' "$n erreur(s) mémoire corrigée(s) $per" 'Tester la mémoire : onglet Réparations > Diagnostic de mémoire Windows (ou MemTest86).' }
    $n = Get-BsodCount @('0x1a', '0x50', '0xa', '0x139', '0x19', '0x1e')
    if ($n) { Add-HFind $s 'Avertissement' "$n écran(s) bleu(s) pouvant venir de la RAM" 'Tester la mémoire ; désactiver XMP/EXPO pour voir si les plantages cessent.' }
    $mods = @($Inv.RamModules)
    if (@($mods | Select-Object -ExpandProperty Part -Unique).Count -gt 1) { Add-HFind $s 'Info' 'Barrettes de modèles différents (source possible d''instabilité)' '' }
    [void]$R.Add((Out-HState 'Mémoire (RAM)' $s "$($Inv.RamTotalGB) Go, $($mods.Count) barrette(s)"))

    # ---- Cartes graphiques
    $tdr = (Get-EvCount 'Display|4101') + (Get-EvPrefixCount 'nvlddmkm|') + (Get-EvPrefixCount 'amdkmdag|')
    $gb = Get-BsodCount @('0x116', '0x117')
    foreach ($g in @($Inv.Gpus)) {
        if ($g.Name -match 'Virtual|Remote|Parsec|Meta|Mirage|DisplayLink') { continue }
        $s = New-HState
        if ($g.Name -match 'Microsoft Basic Display|Carte graphique de base Microsoft') { Add-HFind $s 'Critique' 'Pilote générique : carte non reconnue' 'Installer le pilote du fabricant (onglet Pilotes et mises à jour).' }
        if ($g.ErrorCode -and $g.ErrorCode -ne 0) { Add-HFind $s 'Critique' (Get-DeviceErrorText $g.ErrorCode) (Get-DeviceErrorFix 43) }
        $nv = @($Inv.NvGpus) | Where-Object { $_ -and $g.Name -like "*$($_.Name -replace '^NVIDIA ', '')*" } | Select-Object -First 1
        if ($nv) {
            $t = "Température : $($nv.Temp) °C, charge $($nv.Util) %"
            if ($nv.Fan -match '^\d') { $t += ", ventilateur $($nv.Fan) %" }
            if ($nv.Temp -ge 95) { Add-HFind $s 'Critique' $t 'Surchauffe : nettoyer la carte, améliorer la ventilation du boîtier, vérifier les ventilateurs.' }
            elseif ($nv.Temp -ge 87) { Add-HFind $s 'Avertissement' $t 'Carte chaude : nettoyer les ventilateurs et améliorer le flux d''air.' }
            else { Add-HFind $s 'OK' $t '' }
        }
        if ($tdr) { Add-HFind $s 'Avertissement' "$tdr plantage(s)/réinitialisation(s) du pilote graphique $per" 'Réinstallation propre du pilote (DDU), retirer l''overclocking, vérifier l''alimentation et les câbles PCIe.' }
        if ($gb) { Add-HFind $s 'Critique' "$gb écran(s) bleu(s) liés à la carte graphique (VIDEO_TDR)" 'Pilote, alimentation, température : si cela persiste avec un pilote propre, la carte peut être défaillante.' }
        $base = "$($g.Name)$(if ($g.Vram) { ' - ' + (Format-Size $g.Vram) })"
        [void]$R.Add((Out-HState 'Carte graphique' $s $base))
    }

    # ---- Disques
    foreach ($d in @($Inv.Disks)) {
        $s = New-HState
        if ($d.Health -eq 'Unhealthy' -or $d.Smart -eq 'Pred Fail') { Add-HFind $s 'Critique' "Santé : $($d.Health) / SMART : $($d.Smart)" 'SAUVEGARDER IMMÉDIATEMENT vos données et remplacer le disque.' }
        elseif ($d.Health -eq 'Warning') { Add-HFind $s 'Avertissement' 'Santé : avertissement du disque' 'Sauvegarder les données et prévoir le remplacement.' }
        elseif ($d.Health -eq 'Unknown' -or -not $d.Health) { Add-HFind $s 'OK' 'Santé non lisible' '' }
        else { Add-HFind $s 'OK' 'Santé : bonne' '' }
        if ($d.ReadErr -gt 0) { Add-HFind $s 'Critique' "$($d.ReadErr) erreur(s) de lecture non corrigée(s)" 'Sauvegarder les données et remplacer le disque.' }
        if ($null -ne $d.Wear) {
            if ($d.Wear -ge 95) { Add-HFind $s 'Critique' "Usure : $($d.Wear) %" 'SSD en fin de vie : sauvegarder et remplacer.' }
            elseif ($d.Wear -ge 80) { Add-HFind $s 'Avertissement' "Usure : $($d.Wear) %" 'Prévoir le remplacement du SSD.' }
            else { Add-HFind $s 'OK' "Usure : $($d.Wear) %" '' }
        }
        if ($d.Temp -gt 0) {
            if ($d.Temp -ge 70) { Add-HFind $s 'Avertissement' "Température : $($d.Temp) °C" 'Améliorer la ventilation, ajouter un dissipateur M.2.' }
            else { Add-HFind $s 'OK' "Température : $($d.Temp) °C" '' }
        }
        if ($d.Hours) { Add-HFind $s 'OK' ("{0:N0} h de fonctionnement" -f $d.Hours) '' }
        $base = "$($d.Name) - $($d.Media) $($d.Bus) - $($d.SizeGB) Go$(if ($d.IsSystem) { ' (Windows)' })"
        [void]$R.Add((Out-HState "Disque $($d.Num)" $s $base))
    }
    $s = New-HState
    $n = Get-EvCount 'disk|7'; if ($n) { Add-HFind $s 'Critique' "$n secteur(s) défectueux signalé(s) $per" 'Sauvegarder, lancer CHKDSK (onglet Réparations) et prévoir le remplacement du disque concerné.' }
    $n = (Get-EvCount 'disk|51') + (Get-EvCount 'disk|153') + (Get-EvCount 'disk|11'); if ($n) { Add-HFind $s 'Avertissement' "$n erreur(s) d'accès disque $per" 'Vérifier le câble SATA et le firmware du disque.' }
    $n = (Get-EvCount 'storahci|129') + (Get-EvCount 'stornvme|129') + (Get-EvCount 'stornvme|11'); if ($n) { Add-HFind $s 'Avertissement' "$n réinitialisation(s) du contrôleur de stockage $per" 'Mettre à jour le firmware du SSD, le BIOS et le pilote du chipset.' }
    $n = (Get-EvCount 'Ntfs|55') + (Get-EvCount 'Microsoft-Windows-Ntfs|55'); if ($n) { Add-HFind $s 'Avertissement' "$n corruption(s) du système de fichiers $per" 'Onglet Réparations > Planifier CHKDSK complet.' }
    if ($s.Sev -ne 'OK') { [void]$R.Add((Out-HState 'Stockage (journaux)' $s 'Erreurs disque relevées par Windows')) }

    # ---- Alimentation / stabilité
    $s = New-HState
    $n = if ($Logs) { [int]$Logs.Kp41Clean } else { 0 }
    if ($n -ge 3) { Add-HFind $s 'Critique' "$n extinction(s) brutale(s) sans écran bleu $per" 'Si ce ne sont pas des coupures de courant : alimentation (PSU) suspecte. Vérifier les câbles, les températures, tester avec une autre alimentation.' }
    elseif ($n -ge 1) { Add-HFind $s 'Avertissement' "$n extinction(s) brutale(s) sans écran bleu $per" 'Coupure de courant ou bouton maintenu ? Sinon surveiller l''alimentation et les températures.' }
    elseif ($Logs) { Add-HFind $s 'OK' "Aucune extinction brutale $per" '' }
    if ($Logs -and $Logs.Bsod) { Add-HFind $s 'Avertissement' "$($Logs.Bsod) écran(s) bleu(s) $per" 'Voir le détail des codes dans l''onglet Journaux.' }
    [void]$R.Add((Out-HState 'Alimentation / stabilité' $s ''))

    # ---- Carte mère / BIOS
    $s = New-HState
    $n = Get-EvCount 'Microsoft-Windows-WHEA-Logger|17'
    if ($n -ge 10) { Add-HFind $s 'Avertissement' "$n erreurs PCI Express corrigées $per" 'Mettre à jour BIOS et chipset ; réinsérer la carte graphique / le SSD ; désactiver la gestion d''alimentation PCIe (ASPM).' }
    if ($Inv.BIOS.Date) {
        $age = [math]::Floor(((Get-Date) - $Inv.BIOS.Date).TotalDays / 365.25)
        if ($age -ge 3) { Add-HFind $s 'Info' "BIOS de $age ans" "Vérifier s'il existe une mise à jour du BIOS sur le site du fabricant." }
    }
    [void]$R.Add((Out-HState 'Carte mère / BIOS' $s "$($Inv.Board.Maker) $($Inv.Board.Product) - BIOS $($Inv.BIOS.Version)$(if ($Inv.BIOS.Date) { ' du ' + $Inv.BIOS.Date.ToString('dd/MM/yyyy') })"))

    # ---- Batterie
    if ($Inv.Battery) {
        $s = New-HState
        $w = $Inv.Battery.WearPct
        if ($w -ge 50) { Add-HFind $s 'Critique' "Usure : $w %" 'Remplacer la batterie.' }
        elseif ($w -ge 30) { Add-HFind $s 'Avertissement' "Usure : $w %" 'Autonomie réduite : prévoir le remplacement.' }
        else { Add-HFind $s 'OK' "Usure : $w %" '' }
        [void]$R.Add((Out-HState 'Batterie' $s "$($Inv.Battery.FullWh) Wh sur $($Inv.Battery.DesignWh) Wh d'origine"))
    }

    # ---- Périphériques et Windows
    $s = New-HState
    $probs = @($Inv.Problems | Where-Object { $_.Code -ne 22 })
    if ($probs.Count) { Add-HFind $s 'Avertissement' "$($probs.Count) périphérique(s) en erreur : $(($probs | Select-Object -First 3 | ForEach-Object { $_.Name }) -join ', ')" 'Voir l''onglet Pilotes et mises à jour.' }
    $n = Get-EvCount 'Microsoft-Windows-WindowsUpdateClient|20'
    if ($n) { Add-HFind $s 'Avertissement' "$n échec(s) de mise à jour Windows $per" 'Onglet Réparations : Réinitialiser Windows Update puis DISM.' }
    $n = Get-EvCount 'Application Error|1000'
    if ($n -ge 10) { Add-HFind $s 'Avertissement' "$n plantages d'applications $per" 'Si beaucoup d''applications différentes plantent : tester la RAM et lancer DISM + SFC.' }
    if ($Inv.PendingReboot) { Add-HFind $s 'Info' 'Redémarrage en attente' 'Redémarrer le PC.' }
    $sysVol = @($Inv.Volumes) | Where-Object { $_.Letter -eq $env:SystemDrive } | Select-Object -First 1
    if ($sysVol -and ($sysVol.FreePct -lt 10 -or $sysVol.FreeGB -lt 15)) { Add-HFind $s 'Avertissement' "Disque système presque plein ($($sysVol.FreeGB) Go libres)" 'Onglet Réparations : nettoyer les fichiers temporaires.' }
    [void]$R.Add((Out-HState 'Windows et périphériques' $s "$($Inv.OS.Caption) $($Inv.OS.DisplayVersion)"))

    @($R | Sort-Object { $SevOrder[$_.Gravite] })
}

# ---------------------------------------------------------------- Pilotes
function Get-DriverReport {
    $rows = New-Object System.Collections.ArrayList
    foreach ($p in (Get-SafeCim Win32_PnPEntity -Filter 'ConfigManagerErrorCode <> 0')) {
        if ($p.ConfigManagerErrorCode -in 24, 45) { continue }
        $sev = if ($p.ConfigManagerErrorCode -eq 22) { 'Info' } else { 'Critique' }
        [void]$rows.Add([pscustomobject]@{ Icone = $SevIcon[$sev]; Gravite = $sev
            Peripherique = $(if ($p.Name) { $p.Name } else { $p.DeviceID }); Classe = $p.PNPClass; Fournisseur = $p.Manufacturer
            Version = ''; Date = ''; DeviceId = $p.DeviceID; Code = [int]$p.ConfigManagerErrorCode; Remarque = "$(Get-DeviceErrorText $p.ConfigManagerErrorCode) - $(Get-DeviceErrorFix $p.ConfigManagerErrorCode)" })
    }
    $classes = 'DISPLAY', 'NET', 'MEDIA', 'SCSIADAPTER', 'HDC', 'BLUETOOTH', 'SYSTEM', 'USB', 'IMAGE', 'CAMERA', 'BIOMETRIC', 'MONITOR', 'PRINTER'
    $seen = @{}
    $drv = Get-SafeCim Win32_PnPSignedDriver | Where-Object { $_.DeviceName -and $_.DeviceClass -and ($classes -contains $_.DeviceClass) }
    foreach ($d in $drv) {
        $isMs = "$($d.DriverProviderName)" -match '^Microsoft'
        if ($isMs -and $d.DeviceClass -ne 'DISPLAY') { continue }   # pilotes génériques Windows : non listés
        $k = "$($d.DeviceName)|$($d.DriverVersion)"
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = 1
        $date = $d.DriverDate
        $age = if ($date) { ((Get-Date) - $date).TotalDays / 365.25 } else { 0 }
        $sev = 'OK'; $rem = 'À jour ou récent'
        if ($d.DeviceClass -eq 'DISPLAY' -and $isMs) { $sev = 'Critique'; $rem = 'Pilote graphique générique : installer le pilote du fabricant.' }
        elseif ($d.DeviceClass -eq 'DISPLAY' -and $age -gt 1) { $sev = 'Avertissement'; $rem = 'Pilote graphique de plus d''un an : mise à jour conseillée.' }
        elseif ($age -gt 3) { $sev = 'Avertissement'; $rem = 'Pilote de plus de 3 ans : vérifier sur le site du fabricant.' }
        elseif ($age -gt 1.5) { $sev = 'Info'; $rem = 'Pilote de plus de 18 mois.' }
        [void]$rows.Add([pscustomobject]@{ Icone = $SevIcon[$sev]; Gravite = $sev; Peripherique = $d.DeviceName; Classe = $d.DeviceClass
            Fournisseur = $d.DriverProviderName; Version = $d.DriverVersion
            Date = $(if ($date) { $date.ToString('dd/MM/yyyy') } else { '' }); Remarque = $rem })
    }
    @($rows | Sort-Object { $SevOrder[$_.Gravite] }, Classe, Peripherique)
}

# ---------------------------------------------------------------- Windows Update
function Search-WinUpdates {
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'PC Inspecteur'
    $searcher = $session.CreateUpdateSearcher()
    $res = $searcher.Search("IsInstalled=0 and IsHidden=0")
    $list = New-Object System.Collections.ArrayList
    foreach ($u in $res.Updates) {
        $cats = @($u.Categories | ForEach-Object { $_.Name }) -join ', '
        [void]$list.Add([pscustomobject]@{
            Titre  = $u.Title
            Type   = $(if ($u.Type -eq 2) { 'Pilote' } else { 'Windows / logiciel' })
            Categorie = $cats
            Taille = $(if ($u.MaxDownloadSize -gt 0) { Format-Size $u.MaxDownloadSize } else { '' })
            KB     = (@($u.KBArticleIDs) | ForEach-Object { "KB$_" }) -join ', '
            Id     = $u.Identity.UpdateID
        })
    }
    @($list | Sort-Object Type, Titre)
}

function Install-WinUpdates {
    param([string[]]$Ids)
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'PC Inspecteur'
    $res = $session.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0")
    $coll = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($u in $res.Updates) {
        if ($Ids -contains $u.Identity.UpdateID) {
            if (-not $u.EulaAccepted) { $u.AcceptEula() }
            [void]$coll.Add($u)
        }
    }
    if ($coll.Count -eq 0) { return [pscustomobject]@{ Text = 'Aucune mise à jour à installer.'; Reboot = $false } }
    $dl = $session.CreateUpdateDownloader(); $dl.Updates = $coll; [void]$dl.Download()
    $inst = $session.CreateUpdateInstaller(); $inst.Updates = $coll
    $r = $inst.Install()
    $codes = @{ 0 = 'non démarrée'; 1 = 'en cours'; 2 = 'réussie'; 3 = 'réussie avec erreurs'; 4 = 'échec'; 5 = 'annulée' }
    $lines = for ($i = 0; $i -lt $coll.Count; $i++) { "- $($coll.Item($i).Title) : $($codes[[int]$r.GetUpdateResult($i).ResultCode])" }
    [pscustomobject]@{ Text = ($lines -join "`n"); Reboot = [bool]$r.RebootRequired }
}


# ---------------------------------------------------------------- Sécurité et programmes (aussi utilisés en arrière-plan)
function Split-CommandLine {
    param([string]$Cmd)
    $Cmd = [Environment]::ExpandEnvironmentVariables($Cmd.Trim())
    if ($Cmd -match '^"([^"]+)"\s*(.*)$') { return @($matches[1], $matches[2]) }
    if ($Cmd -match '^(.+?\.(exe|com|bat|cmd))\s*(.*)$') { return @($matches[1], $matches[3]) }
    @($Cmd, '')
}

function Get-SecurityState {
    $o = [ordered]@{ Defender = $false; Mode = ''; RealTime = $null; SigDate = $null; SigVer = ''; Pua = $null; Others = @(); Excl = @(); Error = '' }
    try {
        $s = Get-MpComputerStatus -ErrorAction Stop
        $o.Defender = [bool]$s.AntivirusEnabled; $o.Mode = "$($s.AMRunningMode)"; $o.RealTime = [bool]$s.RealTimeProtectionEnabled
        $o.SigDate = $s.AntivirusSignatureLastUpdated; $o.SigVer = "$($s.AntivirusSignatureVersion)"
        $o.QuickEnd = $s.QuickScanEndTime; $o.FullEnd = $s.FullScanEndTime
        $pr = Get-MpPreference -ErrorAction Stop
        $o.Pua = [int]$pr.PUAProtection
        $ex = @()
        foreach ($x in @($pr.ExclusionPath)) { if ($x -and $x -notmatch '^N/A') { $ex += [pscustomobject]@{ Kind = 'Path'; Value = $x } } }
        foreach ($x in @($pr.ExclusionProcess)) { if ($x -and $x -notmatch '^N/A') { $ex += [pscustomobject]@{ Kind = 'Process'; Value = $x } } }
        foreach ($x in @($pr.ExclusionExtension)) { if ($x -and $x -notmatch '^N/A') { $ex += [pscustomobject]@{ Kind = 'Extension'; Value = $x } } }
        $o.Excl = $ex
    } catch { $o.Error = $_.Exception.Message }
    try { $o.Others = @(Get-SafeCim -Class AntiVirusProduct -Namespace 'root/SecurityCenter2' | Where-Object { $_.displayName -notmatch 'Windows Defender|Microsoft Defender' } | ForEach-Object { $_.displayName }) } catch { }
    [pscustomobject]$o
}

function Get-ThreatList {
    $rows = New-Object System.Collections.ArrayList
    try {
        $names = @{}
        foreach ($t in @(Get-MpThreat -ErrorAction Stop)) { $names["$($t.ThreatID)"] = $t }
        $status = @{ 0 = 'Inconnu'; 1 = 'Détectée'; 2 = 'Nettoyée'; 3 = 'En quarantaine'; 4 = 'Supprimée'; 5 = 'Autorisée'; 6 = 'Bloquée'; 102 = 'Échec de la quarantaine'; 103 = 'Échec de la suppression'; 104 = 'Échec de l''autorisation'; 105 = 'Abandonnée'; 107 = 'Échec du blocage' }
        $sev = @{ 0 = 'Inconnu'; 1 = 'Faible'; 2 = 'Moyen'; 4 = 'Élevé'; 5 = 'Grave' }
        foreach ($d in @(Get-MpThreatDetection -ErrorAction Stop | Where-Object { $_.InitialDetectionTime -gt (Get-Date).AddDays(-90) } | Sort-Object InitialDetectionTime -Descending)) {
            $t = $names["$($d.ThreatID)"]
            $st = [int]$d.ThreatStatusID
            $active = $st -in 1, 102, 103, 105, 107
            $g = if ($active) { 'Critique' } elseif ($st -eq 5) { 'Avertissement' } else { 'OK' }
            [void]$rows.Add([pscustomobject]@{ Icone = $SevIcon[$g]; Gravite = $g; Menace = $(if ($t) { $t.ThreatName } else { "ID $($d.ThreatID)" })
                Niveau = $(if ($t) { $sev[[int]$t.SeverityID] } else { '' }); Etat = $status[$st]
                Fichier = (@($d.Resources) | ForEach-Object { "$_" -replace '^\w+:_', '' }) -join "`n"; Date = $d.InitialDetectionTime.ToString('dd/MM/yyyy HH:mm') })
        }
    } catch { }
    @($rows)
}

$LolBins = 'powershell', 'pwsh', 'cmd', 'wscript', 'cscript', 'mshta', 'rundll32', 'regsvr32', 'certutil', 'bitsadmin', 'msiexec'

function Test-SuspectCommand {
    param([string]$Exe, [string]$ArgsText)
    $why = New-Object System.Collections.Generic.List[string]
    $sev = 0
    $exeX = [Environment]::ExpandEnvironmentVariables("$Exe".Trim('"'))
    $base = [IO.Path]::GetFileNameWithoutExtension($exeX).ToLower()
    if ($LolBins -contains $base) {
        if ("$ArgsText" -match '(?i)http[s]?://|-enc|encodedcommand|frombase64|downloadstring|iex|invoke-expression|\.(vbs|js|jse|hta|ps1)\b|javascript:|scrobj') { $why.Add("outil Windows ($base) lancé avec un script ou une adresse Internet : méthode typique des malwares"); $sev = 2 }
        elseif ($base -in 'mshta', 'regsvr32', 'certutil', 'bitsadmin') { $why.Add("outil Windows ($base) au démarrage : inhabituel"); $sev = [math]::Max($sev, 1) }
        return [pscustomobject]@{ Sev = $sev; Why = ($why -join ' ; ') }
    }
    if (-not $exeX) { return [pscustomobject]@{ Sev = 0; Why = '' } }
    if (-not [IO.Path]::IsPathRooted($exeX)) { $c = Get-Command $exeX -ErrorAction SilentlyContinue; if ($c) { $exeX = $c.Source } }
    if (-not (Test-Path -LiteralPath $exeX)) { return [pscustomobject]@{ Sev = 1; Why = 'fichier introuvable (entrée orpheline d''un programme supprimé, ou malware déjà retiré)' } }
    if ($exeX -match '(?i)\\AppData\\Local\\Temp\\|\\Windows\\Temp\\|\\Downloads\\|\\Téléchargements\\|\\Users\\Public\\|^[A-Z]:\\ProgramData\\[^\\]+\.(exe|dll|bat|cmd|vbs|js)$|\\AppData\\Roaming\\[^\\]+\.(exe|dll|bat|cmd|vbs|js)$') { $why.Add('programme placé dans un dossier temporaire ou inhabituel'); $sev = 1 }
    $sig = $null; try { $sig = Get-AuthenticodeSignature -LiteralPath $exeX -ErrorAction Stop } catch { }
    if ($sig -and $sig.Status -eq 'HashMismatch') { $why.Add('signature numérique corrompue (fichier modifié)'); $sev = 2 }
    elseif ($sig -and $sig.Status -ne 'Valid') { $why.Add('programme non signé par son éditeur'); if ($sev -ge 1) { $sev = 2 } elseif ($exeX -match '(?i)\\AppData\\') { $sev = 1 } }
    [pscustomobject]@{ Sev = $sev; Why = ($why -join ' ; ') }
}

function Get-SuspectReport {
    $rows = New-Object System.Collections.ArrayList
    function Add-Sus($sev, $type, $elem, $why, $cmd, $action, $data, $file) {
        $g = switch ($sev) { 2 { 'Critique' } 1 { 'Avertissement' } default { 'Info' } }
        [void]$rows.Add([pscustomobject]@{ Icone = $SevIcon[$g]; Gravite = $g; Type = $type; Element = $elem; Raison = $why; Commande = $cmd; Action = $action; Data = $data; Fichier = $file })
    }
    # 1. Programmes lancés au démarrage (registre)
    foreach ($rk in 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
                    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce',
                    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run') {
        $k = Get-ItemProperty $rk -ErrorAction SilentlyContinue
        if (-not $k) { continue }
        foreach ($p in $k.PSObject.Properties) {
            if ($p.Name -like 'PS*') { continue }
            $cmd = "$($p.Value)"; $parts = Split-CommandLine $cmd
            $t = Test-SuspectCommand $parts[0] $parts[1]
            if ($t.Sev -gt 0) { Add-Sus $t.Sev 'Démarrage (registre)' $p.Name $t.Why $cmd 'runkey' @{ Key = $rk; Name = $p.Name } $parts[0] }
        }
    }
    # 2. Dossiers Démarrage
    $sh = New-Object -ComObject WScript.Shell
    foreach ($sf in @([Environment]::GetFolderPath('Startup'), [Environment]::GetFolderPath('CommonStartup'))) {
        foreach ($f in @(Get-ChildItem -LiteralPath $sf -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' })) {
            $exe = $f.FullName; $arg = ''
            if ($f.Extension -eq '.lnk') { try { $l = $sh.CreateShortcut($f.FullName); $exe = $l.TargetPath; $arg = $l.Arguments } catch { } }
            $t = Test-SuspectCommand $exe $arg
            if ($f.Extension -match '\.(vbs|js|jse|bat|cmd|ps1|hta)$') { $t = [pscustomobject]@{ Sev = 2; Why = 'script lancé automatiquement au démarrage' } }
            if ($t.Sev -gt 0) { Add-Sus $t.Sev 'Dossier Démarrage' $f.Name $t.Why "$exe $arg".Trim() 'startup' @{ File = $f.FullName } $exe }
        }
    }
    # 3. Tâches planifiées hors Microsoft
    foreach ($task in @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskPath -notlike '\Microsoft\*' -and $_.State -ne 'Disabled' })) {
        foreach ($act in @($task.Actions)) {
            if (-not $act.Execute) { continue }
            $t = Test-SuspectCommand $act.Execute $act.Arguments
            if ($t.Sev -gt 0) { Add-Sus $t.Sev 'Tâche planifiée' "$($task.TaskPath)$($task.TaskName)" $t.Why "$($act.Execute) $($act.Arguments)".Trim() 'task' @{ Path = $task.TaskPath; Name = $task.TaskName } ([Environment]::ExpandEnvironmentVariables("$($act.Execute)".Trim('"'))) }
        }
    }
    # 4. Fichier hosts
    $hosts = Join-Path $env:windir 'System32\drivers\etc\hosts'
    $hl = @(Get-Content $hosts -ErrorAction SilentlyContinue | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^#' -and $_ -notmatch '^(127\.0\.0\.1|::1)\s+localhost$' })
    if ($hl.Count) { Add-Sus 1 'Fichier hosts' "$($hl.Count) redirection(s) de sites" 'des adresses de sites sont redirigées : peut bloquer l''antivirus ou les mises à jour, ou rediriger vers de faux sites (sauf si vous l''avez fait vous-même, par exemple un bloqueur de publicités)' (($hl | Select-Object -First 5) -join ' | ') 'hosts' @{} $hosts }
    # 5. Proxy
    $is = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    if ($is -and ($is.ProxyEnable -eq 1 -or $is.AutoConfigURL)) { Add-Sus 1 'Proxy Internet' $(if ($is.AutoConfigURL) { $is.AutoConfigURL } else { $is.ProxyServer }) 'le trafic Internet passe par un proxy : normal en entreprise, sinon typique des adwares qui espionnent la navigation' "$($is.ProxyServer) $($is.AutoConfigURL)".Trim() 'proxy' @{} '' }
    # 6. Stratégies imposées aux navigateurs (« Géré par votre organisation »)
    foreach ($bp in @(@{ N = 'Google Chrome'; K = 'SOFTWARE\Policies\Google\Chrome' }, @{ N = 'Microsoft Edge'; K = 'SOFTWARE\Policies\Microsoft\Edge' }, @{ N = 'Firefox'; K = 'SOFTWARE\Policies\Mozilla\Firefox' })) {
        foreach ($hive in 'HKLM:', 'HKCU:') {
            $kp = "$hive\$($bp.K)"
            if (-not (Test-Path $kp)) { continue }
            $vals = @((Get-Item $kp).GetValueNames()) + @(Get-ChildItem $kp -ErrorAction SilentlyContinue | ForEach-Object { $_.PSChildName })
            $bad = @($vals | Where-Object { $_ -match 'ExtensionInstallForcelist|ExtensionSettings|HomepageLocation|RestoreOnStartupURLs|NewTabPageLocation|DefaultSearchProvider|Proxy|Extensions' })
            if ($bad.Count) { Add-Sus 1 'Stratégie navigateur' "$($bp.N) « géré par votre organisation »" 'extensions, page d''accueil ou moteur de recherche imposés : typique des adwares et pirates de navigateur (sauf PC d''entreprise ou contrôle parental)' ($bad -join ', ') 'policy' @{ Key = $kp } '' }
        }
    }
    # 7. Exclusions de l'antivirus
    try {
        $pr = Get-MpPreference -ErrorAction Stop
        foreach ($x in @(@($pr.ExclusionPath | ForEach-Object { @{ K = 'Path'; V = $_ } }) + @($pr.ExclusionProcess | ForEach-Object { @{ K = 'Process'; V = $_ } }) + @($pr.ExclusionExtension | ForEach-Object { @{ K = 'Extension'; V = $_ } }))) {
            if (-not $x.V -or "$($x.V)" -match '^N/A') { continue }
            $sv = if ("$($x.V)" -match '(?i)^[A-Z]:\\?$|\\Users\\?$|\\AppData|\\Temp|\\Windows\\?$|^\.?(exe|dll|ps1|bat|vbs)$') { 2 } else { 1 }
            Add-Sus $sv 'Exclusion antivirus' "$($x.V)" 'élément exclu de l''analyse antivirus : les malwares en ajoutent pour se cacher (sauf si vous l''avez ajouté vous-même, par exemple pour un jeu)' "Exclusion de type $($x.K)" 'exclusion' @{ Kind = $x.K; Value = $x.V } ''
        }
    } catch { }
    @($rows | Sort-Object { $SevOrder[$_.Gravite] }, Type)
}

} # fin $CoreScript

. $CoreScript

# ===========================================================================
#  CONFIGURATEUR DE PC
# ===========================================================================
$DbPath = Join-Path $DataDir 'composants.json'
if (-not (Test-Path $DbPath) -and (Test-Path (Join-Path $ScriptDir 'composants.json'))) { Copy-Item (Join-Path $ScriptDir 'composants.json') $DbPath -ErrorAction SilentlyContinue }
if (-not (Test-Path $DbPath)) { $DbPath = Join-Path $ScriptDir 'composants.json' }
# Catalogue d'origine livré avec cette version (composants-origine.json extrait par l'exe à chaque lancement).
# S'il est plus récent (catalogVersion) que la copie de l'utilisateur, on remplace la copie en gardant les prix saisis.
$BundledDb = @((Join-Path $ScriptDir 'composants-origine.json'), (Join-Path $ScriptDir 'composants.json')) | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($BundledDb -and (Test-Path $DbPath) -and ([IO.Path]::GetFullPath($BundledDb) -ne [IO.Path]::GetFullPath($DbPath))) {
    try {
        $oldDb = Get-Content -Path $DbPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $newDb = Get-Content -Path $BundledDb -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([int]$newDb.catalogVersion -gt [int]$oldDb.catalogVersion) {
            $prices = @{}
            foreach ($cat in 'cpus', 'motherboards', 'ram', 'gpus', 'storage', 'psus', 'cases', 'coolers') {
                foreach ($x in @($oldDb.$cat)) { if ($x -and $x.id) { $prices["$cat|$($x.id)"] = $x.price } }
            }
            foreach ($cat in 'cpus', 'motherboards', 'ram', 'gpus', 'storage', 'psus', 'cases', 'coolers') {
                foreach ($x in @($newDb.$cat)) { if ($x -and $prices.ContainsKey("$cat|$($x.id)")) { $x.price = $prices["$cat|$($x.id)"] } }
            }
            Copy-Item -Path $DbPath -Destination "$DbPath.v$([int]$oldDb.catalogVersion).bak" -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText($DbPath, ($newDb | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding $false))
        }
    } catch { }
}
$script:Db = $null
try { $script:Db = Get-Content -Path $DbPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }

$NoGpu = [pscustomobject]@{ id = 'none'; name = 'Aucune (graphique intégré au processeur)'; brand = ''; vram = 0; power = 0; length = 0; price = 0; score = 0 }
$StockCooler = [pscustomobject]@{ id = 'stock'; name = 'Ventirad fourni avec le processeur'; sockets = @(); tdpMax = 0; height = 0; price = 0 }

function Get-UsageProfile {
    param([string]$Usage, [int]$Budget)
    switch ($Usage) {
        'Gaming'      { @{ wGame = 0.25; wMulti = 0.0;  wGpu = 0.75; ram = $(if ($Budget -ge 900) { 32 } else { 16 }); needGpu = $true } }
        'Bureautique' { @{ wGame = 0.3;  wMulti = 0.6;  wGpu = 0.1;  ram = 16; needGpu = $false } }
        'Creation'    { @{ wGame = 0.05; wMulti = 0.55; wGpu = 0.40; ram = $(if ($Budget -ge 2200) { 64 } else { 32 }); needGpu = $false } }
        default       { @{ wGame = 0.2;  wMulti = 0.25; wGpu = 0.55; ram = $(if ($Budget -ge 900) { 32 } else { 16 }); needGpu = $true } }
    }
}

function Get-BuildPower {
    param($Cpu, $Gpu)
    $need = [int]$Cpu.power + [int]$Gpu.power + 75
    [pscustomobject]@{ Need = $need; Recommended = [int]([math]::Ceiling($need * 1.3 / 50) * 50) }
}

function Get-BuildPerf {
    param($Cpu, $Gpu, $Prof)
    $g = if ($Gpu.id -eq 'none') { [double]$Cpu.igpuScore } else { [double]$Gpu.score }
    $cap = [double]$Cpu.game * 1.3
    if ($g -gt $cap) { $g = $cap + ($g - $cap) * 0.25 }   # goulot d'étranglement processeur
    $Prof.wGame * $Cpu.game + $Prof.wMulti * $Cpu.multi + $Prof.wGpu * $g
}

function Get-BuildTotal {
    param($B)
    $t = 0
    foreach ($k in 'cpu', 'mb', 'ram', 'gpu', 'ssd', 'psu', 'case', 'cooler') { if ($B[$k]) { $t += [double]$B[$k].price } }
    $t
}

function Test-Build {
    param($B)
    $L = New-Object System.Collections.ArrayList
    function Add-Check($sev, $txt) { [void]$L.Add([pscustomobject]@{ Icone = $SevIcon[$sev]; Gravite = $sev; Texte = $txt }) }
    $cpu = $B.cpu; $mb = $B.mb; $ram = $B.ram; $gpu = $B.gpu; $ssd = $B.ssd; $psu = $B.psu; $case = $B.case; $cool = $B.cooler
    if (-not $gpu) { $gpu = $NoGpu }
    $names = @{ cpu = 'processeur'; mb = 'carte mère'; ram = 'mémoire'; ssd = 'stockage'; psu = 'alimentation'; case = 'boîtier'; cooler = 'refroidissement' }
    $missing = @($names.Keys | Where-Object { -not $B[$_] } | ForEach-Object { $names[$_] })
    if ($missing.Count) { Add-Check 'Critique' "Configuration incomplète : choisir $($missing -join ', ')."; return @($L) }

    # Processeur / carte mère
    if ($cpu.socket -eq $mb.socket) { Add-Check 'OK' "Socket $($cpu.socket) : processeur et carte mère compatibles." }
    else { Add-Check 'Critique' "Socket incompatible : le processeur est en $($cpu.socket), la carte mère en $($mb.socket). Choisir une carte mère $($cpu.socket)." }
    if (@($cpu.needsBios) -contains $mb.chipset) {
        Add-Check 'Avertissement' "Chipset $($mb.chipset) : une mise à jour du BIOS peut être nécessaire pour reconnaître le $($cpu.name). Préférer une carte avec « BIOS Flashback » ou demander au vendeur si le BIOS est à jour."
    }
    if (([int]$cpu.tdp -ge 105 -or [int]$cpu.power -ge 200) -and [int]$mb.tier -lt 2) {
        Add-Check 'Avertissement' "Carte mère d'entrée de gamme pour un processeur aussi puissant : étage d'alimentation (VRM) limité, risque de chauffe et de baisse de fréquence. Préférer une carte de milieu de gamme."
    }

    # Mémoire
    if (@($cpu.ramTypes) -notcontains $mb.ramType) { Add-Check 'Critique' "Le processeur ne supporte pas la $($mb.ramType) de la carte mère." }
    if ($ram.type -eq $mb.ramType) { Add-Check 'OK' "Mémoire $($ram.type) compatible avec la carte mère." }
    else { Add-Check 'Critique' "Mémoire incompatible : la carte mère accepte la $($mb.ramType), le kit choisi est en $($ram.type)." }
    if ([int]$ram.modules -gt [int]$mb.ramSlots) { Add-Check 'Critique' "Le kit a $($ram.modules) barrettes mais la carte mère n'a que $($mb.ramSlots) emplacements." }
    if ([int]$ram.capacity -gt [int]$mb.maxRam) { Add-Check 'Critique' "Capacité $($ram.capacity) Go supérieure au maximum de la carte mère ($($mb.maxRam) Go)." }
    if ($ram.type -eq 'DDR5' -and [int]$ram.modules -ge 4) { Add-Check 'Avertissement' "4 barrettes DDR5 : la fréquence baisse souvent fortement (souvent 4800 à 5200 MT/s au lieu de $($ram.speed)). Préférer 2 barrettes de plus grande capacité." }
    elseif ($ram.type -eq 'DDR5' -and [int]$mb.ramSlots -ge 4 -and [int]$ram.modules -eq 2) { Add-Check 'Info' 'Pour ajouter de la mémoire plus tard, préférer remplacer le kit plutôt qu''ajouter 2 barrettes : avec 4 barrettes DDR5, la fréquence baisse.' }
    if ($ram.type -eq 'DDR5' -and [int]$ram.speed -gt 6000 -and $cpu.brand -eq 'AMD') { Add-Check 'Info' 'Sur AMD Ryzen, 6000 MT/s est le meilleur compromis ; au-delà, le gain est faible.' }
    if ($ram.type -ne 'DDR5' -or [int]$ram.speed -gt 4800) { Add-Check 'Info' "Penser à activer le profil XMP/EXPO dans le BIOS pour obtenir $($ram.speed) MT/s." }

    # Graphique
    if ($gpu.id -eq 'none') {
        if ($cpu.igpu) { Add-Check 'Info' 'Pas de carte graphique : l''affichage utilise la puce intégrée au processeur (brancher l''écran sur la carte mère). Suffisant pour bureautique et vidéo, pas pour les jeux récents.' }
        else { Add-Check 'Critique' "Le $($cpu.name) n'a pas de puce graphique intégrée (modèle « F » ou sans iGPU) : une carte graphique est obligatoire." }
    } else {
        $margin = [int]$case.maxGpu - [int]$gpu.length
        if ($margin -lt 0) { Add-Check 'Critique' "Carte graphique trop longue : $($gpu.length) mm pour $($case.maxGpu) mm maximum dans le boîtier." }
        elseif ($margin -lt 30) { Add-Check 'Avertissement' "Carte graphique ($($gpu.length) mm) juste pour le boîtier (max $($case.maxGpu) mm) : la longueur varie selon la marque, vérifier la fiche du modèle exact." }
        else { Add-Check 'OK' "Carte graphique (~$($gpu.length) mm) compatible avec le boîtier (max $($case.maxGpu) mm)." }
        if ([double]$gpu.score -gt [double]$cpu.game * 1.4) { Add-Check 'Avertissement' 'Le processeur risque de limiter cette carte graphique (goulot d''étranglement) : choisir un processeur plus performant en jeu.' }
        if ([int]$gpu.power -ge 250 -and -not $psu.atx3 -and -not $gpu.c12v) { Add-Check 'Info' 'Carte graphique gourmande : une alimentation ATX 3.x encaisse mieux les pics de consommation brefs de ces cartes.' }
        # Épaisseur (nombre d'emplacements)
        if ($null -ne $gpu.slots -and $null -ne $case.maxGpuSlots) {
            if ([int]$gpu.slots -gt [int]$case.maxGpuSlots) { Add-Check 'Critique' "Carte graphique trop épaisse : les modèles courants occupent $($gpu.slots) emplacements, le boîtier en accepte $($case.maxGpuSlots) au maximum. Choisir un modèle plus fin (vérifier la fiche) ou un autre boîtier." }
            elseif ([int]$gpu.slots -eq [int]$case.maxGpuSlots -and @($case.formFactors) -notcontains 'ATX') { Add-Check 'Avertissement' "Petit boîtier : l'épaisseur de la carte graphique ($($gpu.slots) emplacements) est à la limite, vérifier l'épaisseur exacte du modèle (en mm) sur sa fiche." }
        }
        # Connecteurs d'alimentation de la carte graphique
        if ($null -ne $gpu.pcie8 -and $null -ne $psu.pcie8) {
            $need8 = [int]$gpu.pcie8; $have8 = [int]$psu.pcie8
            if ($gpu.c12v) {
                if ($psu.c12v) { Add-Check 'OK' 'Connecteur 12V-2x6 (16 broches) natif sur l''alimentation pour la carte graphique.' }
                elseif ($have8 -ge $need8) { Add-Check 'Avertissement' "Cette carte graphique utilise un connecteur 12V-2x6 (16 broches) : l'alimentation n'en a pas, il faudra l'adaptateur fourni avec la carte ($need8 câbles PCIe 8 broches, l'alimentation en a $have8). Une alimentation ATX 3.x est préférable." }
                else { Add-Check 'Critique' "Connecteurs insuffisants : la carte graphique demande un 12V-2x6 ou $need8 câbles PCIe 8 broches, l'alimentation n'a que $have8 câbles PCIe 8 broches." }
            } elseif ($need8 -gt 0) {
                if ($have8 -ge $need8) { Add-Check 'OK' "Connecteurs PCIe : $need8 × 8 broches nécessaires (selon le modèle), l'alimentation en a $have8." }
                elseif ($psu.c12v -and ($have8 + 2) -ge $need8) { Add-Check 'Avertissement' "Connecteurs PCIe : $need8 × 8 broches nécessaires, l'alimentation en a $have8 + un 12V-2x6. Vérifier qu'un câble 12V-2x6 vers 2 × 8 broches est fourni avec l'alimentation." }
                else { Add-Check 'Critique' "Connecteurs insuffisants : la carte graphique demande $need8 câbles PCIe 8 broches, l'alimentation n'en a que $have8." }
            }
        }
    }

    # Boîtier
    if (@($case.formFactors) -contains $mb.formFactor) { Add-Check 'OK' "Format $($mb.formFactor) accepté par le boîtier." }
    else { Add-Check 'Critique' "Le boîtier n'accepte pas une carte mère $($mb.formFactor) (formats acceptés : $(@($case.formFactors) -join ', '))." }

    # Refroidissement
    if ($cool.id -eq 'stock') {
        if ($cpu.cooler) {
            if ([int]$cpu.tdp -le 65) { Add-Check 'OK' 'Ventirad fourni suffisant pour ce processeur (il peut être bruyant en charge).' }
            else { Add-Check 'Avertissement' 'Le ventirad fourni sera juste : un ventirad tour est conseillé.' }
            if ([int]$case.maxCooler -lt 60) { Add-Check 'Avertissement' 'Vérifier que le ventirad fourni rentre dans le boîtier.' }
        } else { Add-Check 'Critique' "Le $($cpu.name) est vendu SANS ventirad : en ajouter un." }
    } else {
        if (@($cool.sockets) -contains $cpu.socket) { Add-Check 'OK' "Refroidissement compatible socket $($cpu.socket)." }
        else { Add-Check 'Critique' "Le refroidissement choisi ne supporte pas le socket $($cpu.socket)." }
        if ([int]$cool.tdpMax -ge [int]$cpu.tdp) { Add-Check 'OK' "Capacité de refroidissement suffisante ($($cool.tdpMax) W pour $($cpu.tdp) W)." }
        else { Add-Check 'Avertissement' "Refroidissement sous-dimensionné : $($cool.tdpMax) W pour un processeur de $($cpu.tdp) W (bruit, baisse de fréquence)." }
        if ([int]$cool.height -gt 0 -and [int]$cool.height -gt [int]$case.maxCooler) { Add-Check 'Critique' "Ventirad trop haut : $($cool.height) mm pour $($case.maxCooler) mm maximum dans le boîtier." }
        elseif ([int]$cool.height -gt 0 -and ([int]$case.maxCooler - [int]$cool.height) -lt 5) { Add-Check 'Avertissement' "Ventirad ($($cool.height) mm) à la limite du boîtier ($($case.maxCooler) mm maximum)." }
        # Dégagement mémoire sous le ventirad (ramMax : 0 = aucune limite, vide = non publié)
        if ([int]$cool.height -gt 0) {
            if ($null -eq $cool.ramMax) { Add-Check 'Info' "Dégagement mémoire du ventirad non publié par le fabricant : avec des barrettes hautes$(if ($ram.height) { " ($($ram.height) mm)" }), vérifier qu'elles passent sous le ventilateur." }
            elseif ([int]$cool.ramMax -gt 0 -and $ram.height -and [double]$ram.height -gt [double]$cool.ramMax) {
                Add-Check 'Avertissement' "Barrettes de $($ram.height) mm pour $($cool.ramMax) mm de dégagement sous le ventirad : remonter le ventilateur avant (le ventirad devient plus haut) ou choisir une mémoire plus basse."
            } elseif ([int]$cool.ramMax -gt 0 -and $ram.height) { Add-Check 'OK' "Mémoire ($($ram.height) mm) compatible avec le dégagement du ventirad ($($cool.ramMax) mm)." }
        }
        if ([int]$cool.rad -gt 0) {
            if ([int]$case.rad -ge [int]$cool.rad) { Add-Check 'OK' "Radiateur $($cool.rad) mm compatible avec le boîtier (jusqu'à $($case.rad) mm)." }
            else { Add-Check 'Critique' "Radiateur de $($cool.rad) mm trop grand : le boîtier accepte au maximum $(if ([int]$case.rad -gt 0) { "$($case.rad) mm" } else { 'aucun watercooling AIO' })." }
        }
    }

    # Stockage
    if ($ssd.hdd) { Add-Check 'Avertissement' 'Disque dur mécanique comme disque principal : Windows sera lent. Prendre un SSD pour le système (le disque dur en complément pour les fichiers).' }
    elseif ($ssd.interface -eq 'NVMe') {
        if ([int]$mb.m2 -ge 1) { Add-Check 'OK' "SSD NVMe : la carte mère a $($mb.m2) emplacement(s) M.2." }
        else { Add-Check 'Critique' 'La carte mère n''a pas d''emplacement M.2 pour le SSD NVMe.' }
    } else {
        if ($null -ne $mb.sata -and [int]$mb.sata -eq 0) { Add-Check 'Critique' 'La carte mère n''a aucun port SATA pour ce disque.' }
        else { Add-Check 'OK' "Disque SATA : prévoir un câble SATA (fourni avec la carte mère)$(if ($mb.sata) { ", $($mb.sata) ports SATA disponibles" })." }
    }
    if ($mb.note) { Add-Check 'Info' "Carte mère : $($mb.note)" }

    # Alimentation
    if (@($case.psu) -contains $psu.format) { Add-Check 'OK' "Alimentation au format $($psu.format) acceptée par le boîtier." }
    elseif ($psu.format -eq 'SFX') { Add-Check 'Info' 'Alimentation SFX dans un boîtier ATX : prévoir un adaptateur SFX vers ATX (souvent fourni).' }
    else { Add-Check 'Critique' "Le boîtier n'accepte qu'une alimentation $(@($case.psu) -join ' ou ') : l'alimentation ATX choisie ne rentre pas." }
    if ($psu.length -and $case.maxPsu -and [int]$psu.length -gt [int]$case.maxPsu) { Add-Check 'Critique' "Alimentation trop longue : $($psu.length) mm pour $($case.maxPsu) mm maximum dans le boîtier." }
    elseif ($psu.length -and $case.maxPsu -and ([int]$case.maxPsu - [int]$psu.length) -lt 20 -and $psu.format -eq 'ATX') { Add-Check 'Avertissement' "Alimentation de $($psu.length) mm pour $($case.maxPsu) mm maximum : peu de place pour les câbles modulaires." }
    if ($case.note) { Add-Check 'Info' "Boîtier : $($case.note)" }
    $pw = Get-BuildPower $cpu $gpu
    if ([int]$psu.watts -ge $pw.Recommended) { Add-Check 'OK' "Alimentation $($psu.watts) W suffisante (consommation max estimée $($pw.Need) W, conseillé $($pw.Recommended) W)." }
    elseif ([int]$psu.watts -ge [int]($pw.Need * 1.1)) { Add-Check 'Avertissement' "Alimentation $($psu.watts) W un peu juste (conseillé : $($pw.Recommended) W pour $($pw.Need) W estimés)." }
    else { Add-Check 'Critique' "Alimentation insuffisante : $($psu.watts) W pour $($pw.Need) W estimés (conseillé : $($pw.Recommended) W)." }

    # Réseau
    if ($mb.wifi) { Add-Check 'OK' 'Wi-Fi et Bluetooth intégrés à la carte mère.' }
    else { Add-Check 'Info' 'Pas de Wi-Fi intégré : connexion par câble Ethernet, ou ajouter une carte/clé Wi-Fi (~25 €).' }

    Add-Check 'Info' 'Windows 11 : prévoir une licence (non incluse dans le total).'
    @($L | Sort-Object { $SevOrder[$_.Gravite] })
}

function Select-Cheapest {
    param($List, [scriptblock]$Filter)
    $cheapest = $null
    foreach ($it in $List) {
        if (& $Filter $it) { if (-not $cheapest -or [double]$it.price -lt [double]$cheapest.price) { $cheapest = $it } }
    }
    $cheapest
}

function New-Builds {
    param([int]$Budget, [string]$Usage, [string]$Platform, [string]$Format, [bool]$Wifi)
    $db = $script:Db
    $prof = Get-UsageProfile $Usage $Budget
    $ssdCap = if ($Budget -lt 600) { 500 } elseif ($Budget -lt 1800) { 1000 } elseif ($Budget -lt 3000) { 2000 } else { 4000 }
    $ssdTier = if ($Budget -lt 1000) { 1 } elseif ($Budget -lt 2500) { 2 } else { 3 }
    $all = New-Object System.Collections.ArrayList
    $minTotal = [double]::MaxValue

    foreach ($cpu in $db.cpus) {
        if ($Platform -ne 'Auto' -and $cpu.brand -ne $Platform) { continue }
        $minTier = if ([int]$cpu.tdp -ge 105 -or [int]$cpu.power -ge 200) { 2 } else { 1 }
        $mbOk = { param($m) $m.socket -eq $cpu.socket -and (@($cpu.ramTypes) -contains $m.ramType) -and
                  ($Format -eq 'Auto' -or $m.formFactor -eq $Format) -and (-not $Wifi -or $m.wifi) -and [int]$m.tier -ge $minTier }
        $mb = Select-Cheapest $db.motherboards { param($m) (& $mbOk $m) -and (@($cpu.needsBios) -notcontains $m.chipset) }
        if (-not $mb) { $mb = Select-Cheapest $db.motherboards $mbOk }
        if (-not $mb) { continue }
        $ram = Select-Cheapest $db.ram { param($r) $r.type -eq $mb.ramType -and [int]$r.capacity -ge $prof.ram -and [int]$r.capacity -le [int]$mb.maxRam -and [int]$r.modules -le [int]$mb.ramSlots }
        if (-not $ram) { continue }
        $ssd = Select-Cheapest $db.storage { param($s) -not $s.hdd -and [int]$s.capacity -eq $ssdCap -and [int]$s.tier -ge $ssdTier -and ($s.interface -eq 'NVMe' -or [int]$mb.m2 -eq 0) }
        if (-not $ssd) { $ssd = Select-Cheapest $db.storage { param($s) -not $s.hdd -and [int]$s.capacity -eq $ssdCap } }
        if (-not $ssd) { continue }
        if ($cpu.cooler -and [int]$cpu.tdp -le 65) { $coolBase = $StockCooler }
        else { $coolBase = Select-Cheapest $db.coolers { param($k) (@($k.sockets) -contains $cpu.socket) -and [int]$k.tdpMax -ge [int]$cpu.tdp -and [int]$k.height -gt 0 } }
        if (-not $coolBase) { continue }

        $gpuOptions = @($db.gpus)
        if ($cpu.igpu -and -not $prof.needGpu) { $gpuOptions = @($NoGpu) + $gpuOptions }
        foreach ($gpu in $gpuOptions) {
            $cool = $coolBase
            $coolH = if ($cool.id -eq 'stock') { 60 } else { [int]$cool.height }
            $case = Select-Cheapest $db.cases { param($c) (@($c.formFactors) -contains $mb.formFactor) -and [int]$c.maxGpu -ge ([int]$gpu.length + 10) -and [int]$c.maxCooler -ge $coolH -and ($null -eq $gpu.slots -or $null -eq $c.maxGpuSlots -or [int]$gpu.slots -le [int]$c.maxGpuSlots) }
            if (-not $case -and $mb.formFactor -eq 'ITX') {
                $lp = Select-Cheapest $db.coolers { param($k) (@($k.sockets) -contains $cpu.socket) -and [int]$k.height -gt 0 -and [int]$k.height -le 77 -and [int]$k.tdpMax -ge [int]$cpu.tdp }
                if ($lp) {
                    $cool = $lp
                    $case = Select-Cheapest $db.cases { param($c) (@($c.formFactors) -contains 'ITX') -and [int]$c.maxGpu -ge ([int]$gpu.length + 10) -and [int]$c.maxCooler -ge [int]$lp.height }
                }
            }
            if (-not $case) { continue }
            $pw = Get-BuildPower $cpu $gpu
            $needAtx3 = [int]$gpu.power -ge 250
            $psu = Select-Cheapest $db.psus { param($p) [int]$p.watts -ge $pw.Recommended -and (@($case.psu) -contains $p.format) -and (-not $needAtx3 -or $p.atx3) -and
                (-not $case.maxPsu -or -not $p.length -or [int]$p.length -le [int]$case.maxPsu) -and ($null -eq $gpu.pcie8 -or $null -eq $p.pcie8 -or [int]$p.pcie8 -ge [int]$gpu.pcie8 -or ($p.c12v -and $gpu.c12v)) }
            if (-not $psu) { continue }
            $b = @{ cpu = $cpu; mb = $mb; ram = $ram; gpu = $gpu; ssd = $ssd; psu = $psu; case = $case; cooler = $cool }
            $b.total = Get-BuildTotal $b
            $b.perf = Get-BuildPerf $cpu $gpu $prof
            if ($b.total -lt $minTotal) { $minTotal = $b.total }
            if ($b.total -le $Budget) { [void]$all.Add($b) }
        }
    }

    if ($all.Count -eq 0) { return [pscustomobject]@{ Builds = @(); MinTotal = $minTotal } }

    $byPerf = @($all | Sort-Object @{ Expression = { $_.perf }; Descending = $true }, @{ Expression = { $_.total }; Descending = $false })
    $best = $byPerf[0]
    $picked = New-Object System.Collections.ArrayList
    $best.label = 'Performances maximales pour le budget'
    [void]$picked.Add($best)

    $value = @($all | Where-Object { $_.perf -ge $best.perf * 0.88 -and $_.total -lt $best.total - 40 } | Sort-Object { $_.total }) | Select-Object -First 1
    if ($value) { $value.label = "Meilleur rapport qualité/prix (-$([int]($best.total - $value.total)) €)"; [void]$picked.Add($value) }

    $alt = $byPerf | Where-Object { $_.cpu.brand -ne $best.cpu.brand -and -not $picked.Contains($_) } | Select-Object -First 1
    if ($alt) { $alt.label = "Alternative $($alt.cpu.brand)"; [void]$picked.Add($alt) }

    # Améliorations avec le reste du budget (stockage puis mémoire)
    $result = foreach ($p in $picked) {
        $b = $p.Clone()
        foreach ($i in 1..3) {
            $left = $Budget - $b.total
            $up = $db.storage | Where-Object { -not $_.hdd -and $_.interface -eq $b.ssd.interface -and [int]$_.capacity -gt [int]$b.ssd.capacity -and [int]$_.tier -ge [int]$b.ssd.tier -and ([double]$_.price - [double]$b.ssd.price) -le $left } | Sort-Object { [int]$_.capacity }, { [double]$_.price } | Select-Object -First 1
            if (-not $up) { break }
            $b.ssd = $up; $b.total = Get-BuildTotal $b
        }
        if ($Usage -in 'Creation', 'Polyvalent', 'Gaming') {
            $left = $Budget - $b.total
            $upR = $db.ram | Where-Object { $_.type -eq $b.ram.type -and [int]$_.capacity -gt [int]$b.ram.capacity -and [int]$_.capacity -le [int]$b.mb.maxRam -and [int]$_.modules -le [int]$b.mb.ramSlots -and ([double]$_.price - [double]$b.ram.price) -le $left } | Sort-Object { [int]$_.capacity }, { [double]$_.price } | Select-Object -First 1
            if ($upR -and ($Usage -ne 'Gaming' -or [int]$b.ram.capacity -lt 32)) { $b.ram = $upR; $b.total = Get-BuildTotal $b }
        }
        $b
    }
    [pscustomobject]@{ Builds = @($result); MinTotal = $minTotal }
}

# ===========================================================================
#  INTERFACE GRAPHIQUE (WPF)
# ===========================================================================
[xml]$Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="PC Inspecteur" Width="1240" Height="800" MinWidth="980" MinHeight="600"
        WindowStartupLocation="CenterScreen" FontFamily="Segoe UI" FontSize="13" Background="#F1F5F9">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="Background" Value="#2563EB"/>
      <Setter Property="Padding" Value="12,6"/>
      <Setter Property="Margin" Value="4"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="5" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.85"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Wrap" TargetType="TextBlock">
      <Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="Margin" Value="4,3"/>
      <Setter Property="VerticalAlignment" Value="Center"/>
    </Style>
    <Style x:Key="Center" TargetType="TextBlock">
      <Setter Property="HorizontalAlignment" Value="Center"/>
      <Setter Property="VerticalAlignment" Value="Center"/>
      <Setter Property="FontSize" Value="15"/>
    </Style>
    <Style TargetType="DataGrid">
      <Setter Property="AutoGenerateColumns" Value="False"/>
      <Setter Property="IsReadOnly" Value="True"/>
      <Setter Property="HeadersVisibility" Value="Column"/>
      <Setter Property="GridLinesVisibility" Value="Horizontal"/>
      <Setter Property="HorizontalGridLinesBrush" Value="#E2E8F0"/>
      <Setter Property="Background" Value="White"/>
      <Setter Property="BorderBrush" Value="#CBD5E1"/>
      <Setter Property="CanUserAddRows" Value="False"/>
      <Setter Property="SelectionMode" Value="Extended"/>
      <Setter Property="Margin" Value="4"/>
    </Style>
    <Style TargetType="DataGridRow">
      <Style.Triggers>
        <DataTrigger Binding="{Binding Gravite}" Value="Critique"><Setter Property="Background" Value="#FEE2E2"/></DataTrigger>
        <DataTrigger Binding="{Binding Gravite}" Value="Avertissement"><Setter Property="Background" Value="#FEF3C7"/></DataTrigger>
        <DataTrigger Binding="{Binding Gravite}" Value="OK"><Setter Property="Background" Value="#DCFCE7"/></DataTrigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="DataGridColumnHeader">
      <Setter Property="Background" Value="#E2E8F0"/>
      <Setter Property="Padding" Value="6,5"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style TargetType="ComboBox"><Setter Property="Margin" Value="4"/><Setter Property="Padding" Value="6,4"/></Style>
    <Style TargetType="TextBox"><Setter Property="Margin" Value="4"/><Setter Property="Padding" Value="4,3"/></Style>
    <Style x:Key="Label" TargetType="TextBlock"><Setter Property="VerticalAlignment" Value="Center"/><Setter Property="Margin" Value="8,4,2,4"/></Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="White"/><Setter Property="CornerRadius" Value="6"/>
      <Setter Property="BorderBrush" Value="#CBD5E1"/><Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="10"/><Setter Property="Margin" Value="4"/>
    </Style>
  </Window.Resources>

  <DockPanel>
    <Border DockPanel.Dock="Top" Background="#0F172A" Padding="16,10">
      <Grid>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <TextBlock Text="PC Inspecteur" Foreground="White" FontSize="21" FontWeight="SemiBold"/>
          <TextBlock x:Name="TxtAdmin" Foreground="#94A3B8" Margin="18,0,0,0" VerticalAlignment="Center"/>
        </StackPanel>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
          <CheckBox x:Name="ChkShowHidden" Content="Afficher les masqués" Foreground="White" VerticalAlignment="Center" Margin="6,0,10,0" ToolTip="Afficher aussi les défauts marqués comme vus"/>
          <Button x:Name="BtnUpdate" Content="Mises à jour" Background="#64748B" ToolTip="Vérifier s'il existe une nouvelle version de PC Inspecteur"/>
          <Button x:Name="BtnBios" Content="⚙ Redémarrer sur le BIOS" Background="#7C3AED" ToolTip="Redémarrer le PC directement dans le BIOS / UEFI (réglages de la carte mère)"/>
          <Button x:Name="BtnShot" Content="📷 Capture" Background="#64748B" ToolTip="Capture de la fenêtre : copiée dans le presse-papiers et enregistrée sur le Bureau"/>
          <Button x:Name="BtnClaude" Content="🤖 Demander à Claude" Background="#D97757"/>
          <Button x:Name="BtnAll" Content="Tout analyser"/>
          <Button x:Name="BtnExport" Content="Exporter le rapport" Background="#0F766E"/>
        </StackPanel>
      </Grid>
    </Border>
    <Border DockPanel.Dock="Bottom" Background="White" BorderBrush="#CBD5E1" BorderThickness="0,1,0,0" Padding="12,5">
      <DockPanel>
        <ProgressBar x:Name="Prog" DockPanel.Dock="Right" Width="180" Height="10" IsIndeterminate="True" Visibility="Collapsed"/>
        <TextBlock x:Name="TxtStatus" Text="Prêt." VerticalAlignment="Center"/>
      </DockPanel>
    </Border>

    <TabControl x:Name="Tabs" Margin="8" Padding="6">
      <!-- ================= SANTÉ ================= -->
      <TabItem Header="  Santé  ">
        <DockPanel>
          <TextBlock x:Name="TxtHealthSummary" DockPanel.Dock="Top" Margin="6" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap" Text="Analyse en cours…"/>
          <TextBlock DockPanel.Dock="Bottom" Margin="6,2" Foreground="#64748B" TextWrapping="Wrap"
            Text="Bilan établi à partir des informations du matériel (SMART des disques, capteurs exposés à Windows, nvidia-smi) et des journaux Windows de la période choisie dans l'onglet Journaux. Pour le détail de tous les capteurs (tensions, ventilateurs), utiliser HWiNFO."/>
          <DataGrid x:Name="GridHealth">
            <DataGrid.Columns>
              <DataGridTextColumn Header="" Binding="{Binding Icone}" Width="34" ElementStyle="{StaticResource Center}"/>
              <DataGridTextColumn Header="Composant" Binding="{Binding Composant}" Width="150" FontWeight="SemiBold" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="État" Binding="{Binding Etat}" Width="140" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Détails" Binding="{Binding Details}" Width="1.3*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Que faire" Binding="{Binding Conseil}" Width="*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTemplateColumn Header="Solution directe" Width="140">
                <DataGridTemplateColumn.CellTemplate>
                  <DataTemplate>
                    <Button Content="{Binding ActionLabel}" IsEnabled="{Binding HasAction}" Margin="2" Padding="6,3" FontSize="12" Cursor="Hand" ToolTip="Voir la solution et l'appliquer"/>
                  </DataTemplate>
                </DataGridTemplateColumn.CellTemplate>
              </DataGridTemplateColumn>
            </DataGrid.Columns>
          </DataGrid>
        </DockPanel>
      </TabItem>

      <!-- ================= MON PC ================= -->
      <TabItem Header="  Mon PC  ">
        <DataGrid x:Name="GridInv">
          <DataGrid.Columns>
            <DataGridTextColumn Header="Composant" Binding="{Binding Categorie}" Width="190" FontWeight="SemiBold"/>
            <DataGridTextColumn Header="Détails" Binding="{Binding Valeur}" Width="*" ElementStyle="{StaticResource Wrap}"/>
          </DataGrid.Columns>
        </DataGrid>
      </TabItem>

      <!-- ================= COMPATIBILITÉ ================= -->
      <TabItem Header="  Compatibilité  ">
        <DockPanel>
          <TextBlock x:Name="TxtCompatSummary" DockPanel.Dock="Top" Margin="6" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap"/>
          <DataGrid x:Name="GridCompat">
            <DataGrid.Columns>
              <DataGridTextColumn Header="" Binding="{Binding Icone}" Width="34" ElementStyle="{StaticResource Center}"/>
              <DataGridTextColumn Header="Catégorie" Binding="{Binding Categorie}" Width="120" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Problème détecté" Binding="{Binding Probleme}" Width="*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Solution" Binding="{Binding Solution}" Width="*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTemplateColumn Header="Solution directe" Width="140">
                <DataGridTemplateColumn.CellTemplate>
                  <DataTemplate>
                    <Button Content="{Binding ActionLabel}" IsEnabled="{Binding HasAction}" Margin="2" Padding="6,3" FontSize="12" Cursor="Hand" ToolTip="Voir la solution et l'appliquer"/>
                  </DataTemplate>
                </DataGridTemplateColumn.CellTemplate>
              </DataGridTemplateColumn>
            </DataGrid.Columns>
          </DataGrid>
        </DockPanel>
      </TabItem>

      <!-- ================= CONFIGURATEUR ================= -->
      <TabItem x:Name="TabBuilder" Header="  Configurateur PC  ">
        <Grid>
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
          <WrapPanel Grid.Row="0" Margin="2">
            <TextBlock Text="Budget (€) :" Style="{StaticResource Label}"/>
            <TextBox x:Name="TxtBudget" Width="80" Text="1000"/>
            <TextBlock Text="Usage :" Style="{StaticResource Label}"/>
            <ComboBox x:Name="CmbUsage" Width="200"/>
            <TextBlock Text="Plateforme :" Style="{StaticResource Label}"/>
            <ComboBox x:Name="CmbPlatform" Width="90"/>
            <TextBlock Text="Format :" Style="{StaticResource Label}"/>
            <ComboBox x:Name="CmbFormat" Width="90"/>
            <CheckBox x:Name="ChkWifi" Content="Wi-Fi intégré" VerticalAlignment="Center" Margin="10,4"/>
            <Button x:Name="BtnGenerate" Content="Générer les configurations"/>
          </WrapPanel>
          <Grid Grid.Row="1">
            <Grid.ColumnDefinitions><ColumnDefinition Width="1.6*"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
            <Border Grid.Column="0" Style="{StaticResource Card}">
              <ScrollViewer VerticalScrollBarVisibility="Auto">
                <StackPanel>
                  <DockPanel Margin="0,0,0,4">
                    <TextBlock Text="Mes configurations :" Style="{StaticResource Label}" Margin="0,4,4,4"/>
                    <Button x:Name="BtnCfgDelete" DockPanel.Dock="Right" Content="Supprimer" Background="#B91C1C" Padding="9,3"/>
                    <Button x:Name="BtnCfgLoad" DockPanel.Dock="Right" Content="Ouvrir" Padding="9,3"/>
                    <ComboBox x:Name="CmbSaved" DisplayMemberPath="Label"/>
                  </DockPanel>
                  <DockPanel>
                    <TextBlock Text="Proposition :" Style="{StaticResource Label}" Margin="0,4,4,4"/>
                    <ComboBox x:Name="CmbProposal"/>
                  </DockPanel>
                  <TextBlock Text="Composants (modifiables, la compatibilité est revérifiée à chaque changement) :" Margin="0,10,0,4" Foreground="#475569" TextWrapping="Wrap"/>
                  <CheckBox x:Name="ChkCompatOnly" IsChecked="True" Margin="0,8,0,4" Content="Ne proposer que les pièces compatibles avec celles déjà choisies"/>
                  <Grid>
                    <Grid.ColumnDefinitions><ColumnDefinition Width="115"/><ColumnDefinition Width="*"/><ColumnDefinition Width="72"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                    <Grid.RowDefinitions>
                      <RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/>
                    </Grid.RowDefinitions>
                    <TextBlock Grid.Row="0" Grid.Column="2" Text="Prix (€)" Foreground="#475569" Margin="6,0,0,0"/>
                    <TextBlock Grid.Row="0" Grid.Column="3" Text="Prix du jour" Foreground="#475569" Margin="6,0,0,0"/>
                    <TextBlock Grid.Row="0" Grid.Column="4" Text="Constructeur" Foreground="#475569" Margin="6,0,0,0"/>
                    <TextBlock Grid.Row="1" Text="Processeur" Style="{StaticResource Label}"/>
                    <ComboBox Grid.Row="1" Grid.Column="1" x:Name="CmbCpu" DisplayMemberPath="Label"/>
                    <TextBox Grid.Row="1" Grid.Column="2" x:Name="TxtP_cpu" HorizontalContentAlignment="Right" ToolTip="Prix relevé en euros (modifiable)"/>
                    <Button Grid.Row="1" Grid.Column="3" x:Name="BtnQ_cpu" Content="Idealo" Padding="9,3" Background="#EA580C" ToolTip="Voir le prix du jour sur Idealo"/>
                    <Button Grid.Row="1" Grid.Column="4" x:Name="BtnF_cpu" Content="Fiche" Padding="9,3" Margin="4,2,0,2" Background="#0F766E" ToolTip="Fiche constructeur : caractéristiques officielles sur le site du fabricant"/>
                    <TextBlock Grid.Row="2" Text="Carte mère" Style="{StaticResource Label}"/>
                    <ComboBox Grid.Row="2" Grid.Column="1" x:Name="CmbMb" DisplayMemberPath="Label"/>
                    <TextBox Grid.Row="2" Grid.Column="2" x:Name="TxtP_mb" HorizontalContentAlignment="Right" ToolTip="Prix relevé en euros (modifiable)"/>
                    <Button Grid.Row="2" Grid.Column="3" x:Name="BtnQ_mb" Content="Idealo" Padding="9,3" Background="#EA580C" ToolTip="Voir le prix du jour sur Idealo"/>
                    <Button Grid.Row="2" Grid.Column="4" x:Name="BtnF_mb" Content="Fiche" Padding="9,3" Margin="4,2,0,2" Background="#0F766E" ToolTip="Fiche constructeur : caractéristiques officielles sur le site du fabricant"/>
                    <TextBlock Grid.Row="3" Text="Mémoire" Style="{StaticResource Label}"/>
                    <ComboBox Grid.Row="3" Grid.Column="1" x:Name="CmbRam" DisplayMemberPath="Label"/>
                    <TextBox Grid.Row="3" Grid.Column="2" x:Name="TxtP_ram" HorizontalContentAlignment="Right" ToolTip="Prix relevé en euros (modifiable)"/>
                    <Button Grid.Row="3" Grid.Column="3" x:Name="BtnQ_ram" Content="Idealo" Padding="9,3" Background="#EA580C" ToolTip="Voir le prix du jour sur Idealo"/>
                    <Button Grid.Row="3" Grid.Column="4" x:Name="BtnF_ram" Content="Fiche" Padding="9,3" Margin="4,2,0,2" Background="#0F766E" ToolTip="Fiche constructeur : caractéristiques officielles sur le site du fabricant"/>
                    <TextBlock Grid.Row="4" Text="Carte graphique" Style="{StaticResource Label}"/>
                    <ComboBox Grid.Row="4" Grid.Column="1" x:Name="CmbGpu" DisplayMemberPath="Label"/>
                    <TextBox Grid.Row="4" Grid.Column="2" x:Name="TxtP_gpu" HorizontalContentAlignment="Right" ToolTip="Prix relevé en euros (modifiable)"/>
                    <Button Grid.Row="4" Grid.Column="3" x:Name="BtnQ_gpu" Content="Idealo" Padding="9,3" Background="#EA580C" ToolTip="Voir le prix du jour sur Idealo"/>
                    <Button Grid.Row="4" Grid.Column="4" x:Name="BtnF_gpu" Content="Fiche" Padding="9,3" Margin="4,2,0,2" Background="#0F766E" ToolTip="Fiche constructeur : caractéristiques officielles sur le site du fabricant"/>
                    <TextBlock Grid.Row="5" Text="Stockage" Style="{StaticResource Label}"/>
                    <ComboBox Grid.Row="5" Grid.Column="1" x:Name="CmbSsd" DisplayMemberPath="Label"/>
                    <TextBox Grid.Row="5" Grid.Column="2" x:Name="TxtP_ssd" HorizontalContentAlignment="Right" ToolTip="Prix relevé en euros (modifiable)"/>
                    <Button Grid.Row="5" Grid.Column="3" x:Name="BtnQ_ssd" Content="Idealo" Padding="9,3" Background="#EA580C" ToolTip="Voir le prix du jour sur Idealo"/>
                    <Button Grid.Row="5" Grid.Column="4" x:Name="BtnF_ssd" Content="Fiche" Padding="9,3" Margin="4,2,0,2" Background="#0F766E" ToolTip="Fiche constructeur : caractéristiques officielles sur le site du fabricant"/>
                    <TextBlock Grid.Row="6" Text="Alimentation" Style="{StaticResource Label}"/>
                    <ComboBox Grid.Row="6" Grid.Column="1" x:Name="CmbPsu" DisplayMemberPath="Label"/>
                    <TextBox Grid.Row="6" Grid.Column="2" x:Name="TxtP_psu" HorizontalContentAlignment="Right" ToolTip="Prix relevé en euros (modifiable)"/>
                    <Button Grid.Row="6" Grid.Column="3" x:Name="BtnQ_psu" Content="Idealo" Padding="9,3" Background="#EA580C" ToolTip="Voir le prix du jour sur Idealo"/>
                    <Button Grid.Row="6" Grid.Column="4" x:Name="BtnF_psu" Content="Fiche" Padding="9,3" Margin="4,2,0,2" Background="#0F766E" ToolTip="Fiche constructeur : caractéristiques officielles sur le site du fabricant"/>
                    <TextBlock Grid.Row="7" Text="Boîtier" Style="{StaticResource Label}"/>
                    <ComboBox Grid.Row="7" Grid.Column="1" x:Name="CmbCase" DisplayMemberPath="Label"/>
                    <TextBox Grid.Row="7" Grid.Column="2" x:Name="TxtP_case" HorizontalContentAlignment="Right" ToolTip="Prix relevé en euros (modifiable)"/>
                    <Button Grid.Row="7" Grid.Column="3" x:Name="BtnQ_case" Content="Idealo" Padding="9,3" Background="#EA580C" ToolTip="Voir le prix du jour sur Idealo"/>
                    <Button Grid.Row="7" Grid.Column="4" x:Name="BtnF_case" Content="Fiche" Padding="9,3" Margin="4,2,0,2" Background="#0F766E" ToolTip="Fiche constructeur : caractéristiques officielles sur le site du fabricant"/>
                    <TextBlock Grid.Row="8" Text="Refroidissement" Style="{StaticResource Label}"/>
                    <ComboBox Grid.Row="8" Grid.Column="1" x:Name="CmbCooler" DisplayMemberPath="Label"/>
                    <TextBox Grid.Row="8" Grid.Column="2" x:Name="TxtP_cooler" HorizontalContentAlignment="Right" ToolTip="Prix relevé en euros (modifiable)"/>
                    <Button Grid.Row="8" Grid.Column="3" x:Name="BtnQ_cooler" Content="Idealo" Padding="9,3" Background="#EA580C" ToolTip="Voir le prix du jour sur Idealo"/>
                    <Button Grid.Row="8" Grid.Column="4" x:Name="BtnF_cooler" Content="Fiche" Padding="9,3" Margin="4,2,0,2" Background="#0F766E" ToolTip="Fiche constructeur : caractéristiques officielles sur le site du fabricant"/>
                  </Grid>
                  <TextBlock x:Name="TxtTotal" FontSize="20" FontWeight="SemiBold" Margin="0,12,0,2"/>
                  <TextBlock x:Name="TxtBuildInfo" Foreground="#475569" TextWrapping="Wrap"/>
                  <WrapPanel Margin="0,8,0,0">
                    <Button x:Name="BtnIdealoAll" Content="Prix du jour de toute la config (Idealo)" Background="#EA580C"/>
                    <Button x:Name="BtnSavePrices" Content="Enregistrer les prix saisis" Background="#16A34A"/>
                    <Button x:Name="BtnCfgSave" Content="Enregistrer cette config" Background="#2563EB"/>
                    <Button x:Name="BtnCfgExport" Content="Exporter la config (HTML)" Background="#0F766E"/>
                    <Button x:Name="BtnCopyBuild" Content="Copier la liste" Background="#0F766E"/>
                    <Button x:Name="BtnOpenDb" Content="Ouvrir le catalogue" Background="#64748B"/>
                  </WrapPanel>
                  <TextBlock Margin="0,8,0,0" Foreground="#64748B" TextWrapping="Wrap"
                     Text="Prix du jour : cliquer sur « Idealo », puis taper le prix trouvé dans la case Prix (€). Le total et le budget se recalculent ; « Enregistrer les prix saisis » les garde pour la prochaine fois et pour la génération automatique. Les performances sont des indices relatifs (100 = haut de gamme jeu)."/>
                </StackPanel>
              </ScrollViewer>
            </Border>
            <Border Grid.Column="1" Style="{StaticResource Card}">
              <DockPanel>
                <TextBlock DockPanel.Dock="Top" Text="Vérification de compatibilité" FontSize="15" FontWeight="SemiBold" Margin="2,0,0,6"/>
                <DataGrid x:Name="GridBuildChecks" Margin="0">
                  <DataGrid.Columns>
                    <DataGridTextColumn Header="" Binding="{Binding Icone}" Width="34" ElementStyle="{StaticResource Center}"/>
                    <DataGridTextColumn Header="Contrôle" Binding="{Binding Texte}" Width="*" ElementStyle="{StaticResource Wrap}"/>
                  </DataGrid.Columns>
                </DataGrid>
              </DockPanel>
            </Border>
          </Grid>
        </Grid>
      </TabItem>

      <!-- ================= JOURNAUX ================= -->
      <TabItem Header="  Journaux et santé  ">
        <DockPanel>
          <WrapPanel DockPanel.Dock="Top">
            <TextBlock Text="Période :" Style="{StaticResource Label}"/>
            <ComboBox x:Name="CmbDays" Width="150"/>
            <Button x:Name="BtnLogs" Content="Analyser les journaux"/>
            <Button x:Name="BtnEventViewer" Content="Observateur d'événements" Background="#64748B"/>
            <Button x:Name="BtnReliability" Content="Moniteur de fiabilité" Background="#64748B"/>
            <Button x:Name="BtnLogsSeen" Content="✔ Marquer comme vu" Background="#0F766E" ToolTip="Masque les erreurs actuelles : seules les nouvelles erreurs seront affichées (les journaux de Windows ne sont pas effacés)"/>
            <Button x:Name="BtnLogsAll" Content="Tout réafficher" Background="#64748B"/>
          </WrapPanel>
          <TextBlock x:Name="TxtLogSummary" DockPanel.Dock="Top" Margin="6" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap"/>
          <TextBlock DockPanel.Dock="Bottom" Margin="6,2" Foreground="#64748B" Text="Bouton « Corriger » ou double-clic sur une ligne : solution détaillée, message complet de l'événement et correction automatique quand c'est possible."/>
          <DataGrid x:Name="GridLogs">
            <DataGrid.Columns>
              <DataGridTextColumn Header="" Binding="{Binding Icone}" Width="34" ElementStyle="{StaticResource Center}"/>
              <DataGridTextColumn Header="Source" Binding="{Binding Source}" Width="150" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="ID" Binding="{Binding Id}" Width="80"/>
              <DataGridTextColumn Header="Nb" Binding="{Binding Nombre}" Width="45"/>
              <DataGridTextColumn Header="Dernière" Binding="{Binding Derniere}" Width="85"/>
              <DataGridTextColumn Header="Diagnostic" Binding="{Binding Diagnostic}" Width="*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Réparation conseillée" Binding="{Binding Solution}" Width="*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTemplateColumn Header="Solution directe" Width="140">
                <DataGridTemplateColumn.CellTemplate>
                  <DataTemplate>
                    <Button Content="{Binding ActionLabel}" IsEnabled="{Binding HasAction}" Margin="2" Padding="6,3" FontSize="12" Cursor="Hand" ToolTip="Voir la solution et l'appliquer"/>
                  </DataTemplate>
                </DataGridTemplateColumn.CellTemplate>
              </DataGridTemplateColumn>
            </DataGrid.Columns>
          </DataGrid>
        </DockPanel>
      </TabItem>

      <!-- ================= CODES ERREUR ================= -->
      <TabItem x:Name="TabCodes" Header="  Codes erreur  ">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/><RowDefinition Height="150"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <TextBlock Grid.Row="0" Margin="6" TextWrapping="Wrap" Text="Taper ou coller un code d'erreur (0x80070005, Code 43, IRQL_NOT_LESS_OR_EQUAL, ID d'événement 41, erreur MySQL 1064…) ou un journal entier : PC Inspecteur explique chaque erreur et propose la solution. Ctrl+Entrée pour analyser."/>
          <TextBox Grid.Row="1" x:Name="TxtCodeInput" Margin="6,0" AcceptsReturn="True" AcceptsTab="True" TextWrapping="NoWrap" HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Auto" FontFamily="Consolas" FontSize="12"/>
          <WrapPanel Grid.Row="2" Margin="0,4,0,0">
            <Button x:Name="BtnCodeAnalyze" Content="Trouver la solution" Background="#16A34A"/>
            <Button x:Name="BtnCodePaste" Content="Coller et analyser"/>
            <Button x:Name="BtnCodeFile" Content="Ouvrir un fichier journal…" Background="#64748B"/>
            <Button x:Name="BtnCodeClaude" Content="🤖 Demander à Claude" Background="#D97757"/>
            <Button x:Name="BtnCodeWeb" Content="Rechercher sur le web" Background="#64748B"/>
            <Button x:Name="BtnCodeClear" Content="Effacer" Background="#64748B"/>
          </WrapPanel>
          <TextBlock Grid.Row="3" x:Name="TxtCodeSummary" Margin="6,2" FontWeight="SemiBold" TextWrapping="Wrap"/>
          <DataGrid Grid.Row="4" x:Name="GridCodes">
            <DataGrid.Columns>
              <DataGridTextColumn Header="" Binding="{Binding Icone}" Width="30" ElementStyle="{StaticResource Center}"/>
              <DataGridTextColumn Header="Code" Binding="{Binding Code}" Width="130" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Type" Binding="{Binding Type}" Width="130" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Nb" Binding="{Binding Nb}" Width="45"/>
              <DataGridTextColumn Header="Signification" Binding="{Binding Signification}" Width="*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Solution" Binding="{Binding Solution}" Width="*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTemplateColumn Header="Solution directe" Width="140">
                <DataGridTemplateColumn.CellTemplate>
                  <DataTemplate>
                    <Button Content="{Binding ActionLabel}" IsEnabled="{Binding HasAction}" Margin="2" Padding="6,3" FontSize="12" Cursor="Hand" ToolTip="Voir la solution et l'appliquer"/>
                  </DataTemplate>
                </DataGridTemplateColumn.CellTemplate>
              </DataGridTemplateColumn>
            </DataGrid.Columns>
          </DataGrid>
        </Grid>
      </TabItem>

      <!-- ================= RÉPARATIONS ================= -->
      <TabItem Header="  Réparations  ">
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel>
            <TextBlock Margin="6" TextWrapping="Wrap" Foreground="#475569"
              Text="Chaque réparation s'ouvre dans une fenêtre séparée pour suivre sa progression. Conseil : créer d'abord un point de restauration. Ordre recommandé en cas de problème Windows : DISM puis SFC, puis redémarrer."/>
            <StackPanel x:Name="PanelRepairs"/>
          </StackPanel>
        </ScrollViewer>
      </TabItem>

      <!-- ================= PILOTES ET MISES À JOUR ================= -->
      <TabItem x:Name="TabDrivers" Header="  Pilotes et mises à jour  ">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="1.2*"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <WrapPanel Grid.Row="0">
            <Button x:Name="BtnDrivers" Content="Analyser les pilotes"/>
            <Button x:Name="BtnGpuSite" Content="Pilote carte graphique (site officiel)" Background="#64748B"/>
            <Button x:Name="BtnBoardSite" Content="Pilotes / BIOS carte mère" Background="#64748B"/>
            <Button x:Name="BtnDevMgr" Content="Gestionnaire de périphériques" Background="#64748B"/>
          </WrapPanel>
          <TextBlock Grid.Row="1" x:Name="TxtDrivers" Margin="6,2" FontWeight="SemiBold" Text="Pilotes : cliquer sur « Analyser les pilotes »."/>
          <DataGrid Grid.Row="2" x:Name="GridDrivers">
            <DataGrid.Columns>
              <DataGridTextColumn Header="" Binding="{Binding Icone}" Width="34" ElementStyle="{StaticResource Center}"/>
              <DataGridTextColumn Header="Périphérique" Binding="{Binding Peripherique}" Width="2*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Classe" Binding="{Binding Classe}" Width="95"/>
              <DataGridTextColumn Header="Fournisseur" Binding="{Binding Fournisseur}" Width="120" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Version" Binding="{Binding Version}" Width="120"/>
              <DataGridTextColumn Header="Date" Binding="{Binding Date}" Width="85"/>
              <DataGridTextColumn Header="Remarque" Binding="{Binding Remarque}" Width="2*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTemplateColumn Header="Solution directe" Width="140">
                <DataGridTemplateColumn.CellTemplate>
                  <DataTemplate>
                    <Button Content="{Binding ActionLabel}" IsEnabled="{Binding HasAction}" Margin="2" Padding="6,3" FontSize="12" Cursor="Hand" ToolTip="Voir la solution et l'appliquer"/>
                  </DataTemplate>
                </DataGridTemplateColumn.CellTemplate>
              </DataGridTemplateColumn>
            </DataGrid.Columns>
          </DataGrid>
          <WrapPanel Grid.Row="3" Margin="0,6,0,0">
            <Button x:Name="BtnWuSearch" Content="Rechercher les mises à jour Windows et pilotes"/>
            <Button x:Name="BtnWuInstall" Content="Installer la sélection" Background="#16A34A" IsEnabled="False"/>
            <Button x:Name="BtnWuAll" Content="Tout installer" Background="#16A34A" IsEnabled="False"/>
            <Button x:Name="BtnWuOpen" Content="Ouvrir Windows Update" Background="#64748B"/>
            <Button x:Name="BtnWuOptional" Content="Mises à jour facultatives" Background="#64748B"/>
            <Button x:Name="BtnWinget" Content="Mettre à jour les applications (winget)" Background="#7C3AED"/>
          </WrapPanel>
          <TextBlock Grid.Row="4" x:Name="TxtUpdates" Margin="6,2" FontWeight="SemiBold" Text="Mises à jour : cliquer sur « Rechercher » (peut prendre quelques minutes). Ctrl+clic pour une sélection multiple."/>
          <DataGrid Grid.Row="5" x:Name="GridUpdates">
            <DataGrid.Columns>
              <DataGridTextColumn Header="Type" Binding="{Binding Type}" Width="130"/>
              <DataGridTextColumn Header="Mise à jour" Binding="{Binding Titre}" Width="3*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Catégorie" Binding="{Binding Categorie}" Width="*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Taille" Binding="{Binding Taille}" Width="80"/>
            </DataGrid.Columns>
          </DataGrid>
        </Grid>
      </TabItem>

      <!-- ================= ESPACE DISQUE ================= -->
      <TabItem Header="  Espace disque  ">
        <DockPanel>
          <WrapPanel DockPanel.Dock="Top">
            <TextBlock Text="Lecteur :" Style="{StaticResource Label}"/>
            <ComboBox x:Name="CmbDrive" Width="230"/>
            <Button x:Name="BtnDiskScan" Content="Analyser le lecteur"/>
            <Button x:Name="BtnDiskFolder" Content="Analyser un dossier…" Background="#64748B"/>
            <Button x:Name="BtnDiskUp" Content="⬆ Dossier parent" Background="#64748B"/>
            <Button x:Name="BtnDiskOpen" Content="Ouvrir dans l'Explorateur" Background="#64748B"/>
            <Button x:Name="BtnDiskDelete" Content="Mettre à la corbeille" Background="#B91C1C"/>
          </WrapPanel>
          <TextBlock x:Name="TxtDiskPath" DockPanel.Dock="Top" Margin="6" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap" Text="Choisir un lecteur puis « Analyser le lecteur » (quelques secondes à quelques minutes selon la taille)."/>
          <TextBlock DockPanel.Dock="Bottom" Margin="6,2" Foreground="#64748B" TextWrapping="Wrap"
            Text="Double-cliquer sur un dossier pour voir son contenu. La colonne Conseil indique ce qui peut être supprimé sans risque. Les dossiers de Windows et des programmes sont protégés contre la suppression : désinstaller le programme dans l'onglet Programmes."/>
          <Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="3*"/><ColumnDefinition Width="2*"/></Grid.ColumnDefinitions>
            <DockPanel Grid.Column="0">
              <TextBlock DockPanel.Dock="Top" Text="Contenu du dossier (du plus gros au plus petit)" FontWeight="SemiBold" Margin="6,2"/>
              <DataGrid x:Name="GridDisk">
                <DataGrid.Columns>
                  <DataGridTextColumn Header="" Binding="{Binding Icone}" Width="30" ElementStyle="{StaticResource Center}"/>
                  <DataGridTextColumn Header="Nom" Binding="{Binding Nom}" Width="2*" ElementStyle="{StaticResource Wrap}"/>
                  <DataGridTextColumn Header="Taille" Binding="{Binding Taille}" Width="80"/>
                  <DataGridTemplateColumn Header="%" Width="90">
                    <DataGridTemplateColumn.CellTemplate>
                      <DataTemplate><ProgressBar Value="{Binding Pct}" Maximum="100" Height="12" Margin="2" Foreground="#2563EB"/></DataTemplate>
                    </DataGridTemplateColumn.CellTemplate>
                  </DataGridTemplateColumn>
                  <DataGridTextColumn Header="Fichiers" Binding="{Binding Nb}" Width="70"/>
                  <DataGridTextColumn Header="Modifié" Binding="{Binding Modifie}" Width="80"/>
                  <DataGridTextColumn Header="Conseil" Binding="{Binding Conseil}" Width="2*" ElementStyle="{StaticResource Wrap}"/>
                </DataGrid.Columns>
              </DataGrid>
            </DockPanel>
            <DockPanel Grid.Column="1">
              <TextBlock DockPanel.Dock="Top" Text="Plus gros fichiers (100 Mo et plus)" FontWeight="SemiBold" Margin="6,2"/>
              <DataGrid x:Name="GridBigFiles">
                <DataGrid.Columns>
                  <DataGridTextColumn Header="Fichier" Binding="{Binding Nom}" Width="*" ElementStyle="{StaticResource Wrap}"/>
                  <DataGridTextColumn Header="Taille" Binding="{Binding Taille}" Width="75"/>
                  <DataGridTextColumn Header="Dossier" Binding="{Binding Dossier}" Width="*" ElementStyle="{StaticResource Wrap}"/>
                </DataGrid.Columns>
              </DataGrid>
            </DockPanel>
          </Grid>
        </DockPanel>
      </TabItem>

      <!-- ================= PROGRAMMES ================= -->
      <TabItem Header="  Programmes  ">
        <DockPanel>
          <WrapPanel DockPanel.Dock="Top">
            <Button x:Name="BtnProgList" Content="Actualiser la liste"/>
            <TextBlock Text="Rechercher :" Style="{StaticResource Label}"/>
            <TextBox x:Name="TxtProgSearch" Width="220"/>
            <Button x:Name="BtnProgUninstall" Content="🗑 Désinstaller proprement" Background="#B91C1C"/>
            <Button x:Name="BtnProgLeftovers" Content="Chercher les restes" Background="#64748B"/>
            <Button x:Name="BtnProgSettings" Content="Applications (Paramètres Windows)" Background="#64748B"/>
          </WrapPanel>
          <TextBlock x:Name="TxtProg" DockPanel.Dock="Top" Margin="6" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap"/>
          <TextBlock DockPanel.Dock="Bottom" Margin="6,2" Foreground="#64748B" TextWrapping="Wrap"
            Text="Désinstaller proprement : point de restauration, programme de désinstallation de l'éditeur, puis recherche des restes (dossiers, raccourcis, clés de registre). Les restes sont proposés un par un : les dossiers vont à la corbeille et les clés de registre sont sauvegardées (fichier .reg) avant suppression."/>
          <DataGrid x:Name="GridProgs" SelectionMode="Single">
            <DataGrid.Columns>
              <DataGridTextColumn Header="Programme" Binding="{Binding Nom}" Width="2*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Éditeur" Binding="{Binding Editeur}" Width="*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Version" Binding="{Binding Version}" Width="110"/>
              <DataGridTextColumn Header="Installé le" Binding="{Binding Installe}" Width="85"/>
              <DataGridTextColumn Header="Taille" Binding="{Binding Taille}" Width="75"/>
              <DataGridTextColumn Header="Remarque" Binding="{Binding Remarque}" Width="*" ElementStyle="{StaticResource Wrap}"/>
            </DataGrid.Columns>
          </DataGrid>
        </DockPanel>
      </TabItem>

      <!-- ================= SÉCURITÉ ================= -->
      <TabItem Header="  Sécurité  ">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="1.3*"/>
          </Grid.RowDefinitions>
          <TextBlock Grid.Row="0" x:Name="TxtSecStatus" Margin="6" FontSize="14" TextWrapping="Wrap" Text="État de la protection : analyse en cours…"/>
          <WrapPanel Grid.Row="1">
            <Button x:Name="BtnSecUpdate" Content="Mettre à jour la base antivirus"/>
            <Button x:Name="BtnSecQuick" Content="Analyse rapide" Background="#16A34A"/>
            <Button x:Name="BtnSecFull" Content="Analyse complète" Background="#16A34A"/>
            <Button x:Name="BtnSecFolder" Content="Analyser un dossier…" Background="#16A34A"/>
            <Button x:Name="BtnSecOffline" Content="Analyse hors ligne (rootkits)" Background="#B45309"/>
            <Button x:Name="BtnSecPua" Content="Bloquer les adwares (PUA)" Background="#7C3AED"/>
            <Button x:Name="BtnSecMsert" Content="Microsoft Safety Scanner" Background="#64748B"/>
            <Button x:Name="BtnSecWin" Content="Sécurité Windows" Background="#64748B"/>
          </WrapPanel>
          <DockPanel Grid.Row="2">
            <Button x:Name="BtnThreatRemove" DockPanel.Dock="Right" Content="Supprimer les menaces actives" Background="#B91C1C"/>
            <TextBlock x:Name="TxtThreats" Margin="6,4" FontWeight="SemiBold" VerticalAlignment="Center" TextWrapping="Wrap" Text="Menaces détectées par l'antivirus (90 derniers jours)"/>
          </DockPanel>
          <DataGrid Grid.Row="3" x:Name="GridThreats">
            <DataGrid.Columns>
              <DataGridTextColumn Header="" Binding="{Binding Icone}" Width="30" ElementStyle="{StaticResource Center}"/>
              <DataGridTextColumn Header="Menace" Binding="{Binding Menace}" Width="*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Niveau" Binding="{Binding Niveau}" Width="85"/>
              <DataGridTextColumn Header="État" Binding="{Binding Etat}" Width="140" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Fichier" Binding="{Binding Fichier}" Width="2*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Date" Binding="{Binding Date}" Width="110"/>
            </DataGrid.Columns>
          </DataGrid>
          <WrapPanel Grid.Row="4" Margin="0,6,0,0">
            <Button x:Name="BtnSusScan" Content="Rechercher les points suspects" Background="#0F766E"/>
            <Button x:Name="BtnSusDisable" Content="Désactiver / corriger la sélection" Background="#B91C1C"/>
            <Button x:Name="BtnSusOpen" Content="Ouvrir l'emplacement" Background="#64748B"/>
            <Button x:Name="BtnSusVT" Content="Vérifier sur VirusTotal" Background="#64748B"/>
            <Button x:Name="BtnSusWeb" Content="Rechercher sur le web" Background="#64748B"/>
          </WrapPanel>
          <TextBlock Grid.Row="5" x:Name="TxtSuspects" Margin="6,2" FontWeight="SemiBold" TextWrapping="Wrap"
            Text="Points suspects : programmes au démarrage, tâches planifiées, réglages du navigateur, fichier hosts, proxy, exclusions de l'antivirus (méthodes typiques des adwares et malwares)."/>
          <DataGrid Grid.Row="6" x:Name="GridSuspects">
            <DataGrid.Columns>
              <DataGridTextColumn Header="" Binding="{Binding Icone}" Width="30" ElementStyle="{StaticResource Center}"/>
              <DataGridTextColumn Header="Type" Binding="{Binding Type}" Width="120" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Élément" Binding="{Binding Element}" Width="*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Pourquoi c'est suspect" Binding="{Binding Raison}" Width="1.3*" ElementStyle="{StaticResource Wrap}"/>
              <DataGridTextColumn Header="Commande / fichier" Binding="{Binding Commande}" Width="1.3*" ElementStyle="{StaticResource Wrap}"/>
            </DataGrid.Columns>
          </DataGrid>
        </Grid>
      </TabItem>
    </TabControl>
  </DockPanel>
</Window>
'@

$Window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $Xaml))
$IconPath = Join-Path $ScriptDir 'icone.ico'
if (Test-Path $IconPath) { try { $Window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create((New-Object Uri $IconPath)) } catch { } }
$Ui = @{}
foreach ($n in $Xaml.SelectNodes('//*[@*[local-name()="Name"]]')) {
    $name = $n.Attributes | Where-Object { $_.LocalName -eq 'Name' } | Select-Object -First 1 -ExpandProperty Value
    $Ui[$name] = $Window.FindName($name)
}

$script:Inventory = $null
$script:Issues = @()
$script:Logs = $null
$script:Drivers = @()
$script:Updates = @()

$Ui.TxtAdmin.Text = if ($IsAdmin) { "v$AppVersion  ·  Administrateur  ·  $env:COMPUTERNAME" } else { "v$AppVersion  ·  ⚠ Mode limité (non administrateur) : certaines analyses et réparations sont indisponibles" }

function Set-Status { param([string]$Text) $Ui.TxtStatus.Text = $Text }

# ---------------------------------------------------------------- Tâches en arrière-plan
$script:Jobs = New-Object System.Collections.ArrayList
$script:CoreText = $CoreScript.ToString()

function Start-Background {
    param([scriptblock]$Work, [scriptblock]$OnDone, $Arg, [string]$Status)
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('JobArg', $Arg)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($script:CoreText + "`n" + $Work.ToString())
    $job = [pscustomobject]@{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke(); OnDone = $OnDone; Status = $Status }
    [void]$script:Jobs.Add($job)
    if ($Status) { Set-Status $Status }
    $Ui.Prog.Visibility = 'Visible'
}

$JobTimer = New-Object System.Windows.Threading.DispatcherTimer
$JobTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$JobTimer.Add_Tick({
    foreach ($j in @($script:Jobs)) {
        if (-not $j.Handle.IsCompleted) { continue }
        [void]$script:Jobs.Remove($j)
        $res = $null; $err = $null
        try { $res = $j.PS.EndInvoke($j.Handle) } catch { $err = $_.Exception.InnerException; if (-not $err) { $err = $_.Exception } }
        try { $j.PS.Dispose(); $j.RS.Close(); $j.RS.Dispose() } catch { }
        try {
            if ($err) { Set-Status "Erreur : $($err.Message)" }
            else {
                $out = if ($res -and $res.Count -gt 0) { $res[$res.Count - 1] } else { $null }
                & $j.OnDone $out
            }
        } catch { Set-Status "Erreur d'affichage : $($_.Exception.Message)" }
    }
    $Ui.Prog.Visibility = if ($script:Jobs.Count -gt 0) { 'Visible' } else { 'Collapsed' }
})
$JobTimer.Start()

# ---------------------------------------------------------------- Inventaire / compatibilité
function Show-Inventory {
    param($Inv)
    $rows = New-Object System.Collections.ArrayList
    function Add-InvRow($c, $v) { [void]$rows.Add([pscustomobject]@{ Categorie = $c; Valeur = "$v" }) }
    Add-InvRow 'Ordinateur' "$($Inv.ComputerName) - $($Inv.System.Maker) $($Inv.System.Model)$(if ($Inv.System.Laptop) { ' (portable)' })"
    Add-InvRow 'Windows' "$($Inv.OS.Caption) $($Inv.OS.DisplayVersion) - build $($Inv.OS.Build) - $($Inv.OS.Arch)$(if ($Inv.OS.Install) { " - installé le $($Inv.OS.Install.ToString('dd/MM/yyyy'))" })"
    Add-InvRow 'Démarrage' "Firmware : $($Inv.Firmware)  ·  Secure Boot : $($Inv.SecureBoot)  ·  TPM : $(if ($Inv.TpmVersion) { $Inv.TpmVersion } elseif ($Inv.TpmPresent -eq $false) { 'absent / désactivé' } else { 'inconnu' })  ·  Allumé depuis $($Inv.UptimeDays) j"
    Add-InvRow 'Processeur' "$($Inv.CPU.Name) - $($Inv.CPU.Cores) cœurs / $($Inv.CPU.Threads) threads - $($Inv.CPU.MaxClock) MHz - socket $($Inv.CPU.Socket)"
    Add-InvRow 'Carte mère' "$($Inv.Board.Maker) $($Inv.Board.Product)"
    Add-InvRow 'BIOS' "$($Inv.BIOS.Vendor) version $($Inv.BIOS.Version)$(if ($Inv.BIOS.Date) { " du $($Inv.BIOS.Date.ToString('dd/MM/yyyy'))" })"
    Add-InvRow 'Mémoire (total)' "$($Inv.RamTotalGB) Go utilisables - $(@($Inv.RamModules).Count) barrette(s) sur $($Inv.RamSlots) emplacement(s)$(if ($Inv.RamMaxGB) { " - maximum $($Inv.RamMaxGB) Go" })"
    foreach ($m in $Inv.RamModules) {
        Add-InvRow "   Barrette $($m.Slot)" "$($m.CapacityGB) Go $($m.Type) - $($m.Configured) MT/s (annoncée $($m.Speed)) - $($m.Maker) $($m.Part)"
    }
    foreach ($g in $Inv.Gpus) {
        Add-InvRow 'Carte graphique' "$($g.Name)$(if ($g.Vram) { ' - ' + (Format-Size $g.Vram) }) - pilote $($g.DriverVersion)$(if ($g.DriverDate) { ' du ' + $g.DriverDate.ToString('dd/MM/yyyy') })$(if ($g.Resolution) { ' - ' + $g.Resolution })"
    }
    foreach ($d in $Inv.Disks) {
        $extra = @()
        if ($null -ne $d.Temp -and $d.Temp -gt 0) { $extra += "$($d.Temp) °C" }
        if ($null -ne $d.Wear) { $extra += "usure $($d.Wear) %" }
        if ($d.Hours) { $extra += "$($d.Hours) h de fonctionnement" }
        Add-InvRow "Disque $($d.Num)$(if ($d.IsSystem) { ' (système)' })" "$($d.Name) - $($d.Media) $($d.Bus) - $($d.SizeGB) Go - santé : $($d.Health)$(if ($extra) { ' - ' + ($extra -join ', ') })"
    }
    foreach ($v in $Inv.Volumes) { Add-InvRow "   Lecteur $($v.Letter)" "$($v.Label) $($v.FS) - $($v.FreeGB) Go libres sur $($v.SizeGB) Go ($($v.FreePct) %)" }
    if ($Inv.Battery) { Add-InvRow 'Batterie' "$($Inv.Battery.FullWh) Wh sur $($Inv.Battery.DesignWh) Wh d'origine (usure $($Inv.Battery.WearPct) %)" }
    Add-InvRow 'Périphériques en erreur' $(if (@($Inv.Problems).Count) { (@($Inv.Problems) | ForEach-Object { $_.Name }) -join ' ; ' } else { 'Aucun' })
    $Ui.GridInv.ItemsSource = $rows
}

function Show-Compat {
    param($All)
    Add-FixInfo $All 'compat'
    $Issues = Select-Visible $All 'compat'
    $nh = Get-HiddenCount $All 'compat'
    $Ui.GridCompat.ItemsSource = @($Issues)
    $c = @($Issues | Where-Object { $_.Gravite -eq 'Critique' }).Count
    $w = @($Issues | Where-Object { $_.Gravite -eq 'Avertissement' }).Count
    $i = @($Issues | Where-Object { $_.Gravite -eq 'Info' }).Count
    $Ui.TxtCompatSummary.Text = if ($c -eq 0 -and $w -eq 0) { "✔ Aucun défaut de compatibilité important ($i information(s))." }
                               else { "$c problème(s) critique(s), $w avertissement(s), $i information(s)." }
    if ($nh) { $Ui.TxtCompatSummary.Text += "  ($nh masqué(s))" }
    $Ui.TxtCompatSummary.Foreground = if ($c -gt 0) { '#B91C1C' } elseif ($w -gt 0) { '#B45309' } else { '#15803D' }
}

$script:Health = @()
function Update-Health {
    if (-not $script:Inventory) { return }
    try { $script:Health = @(Get-HealthReport $script:Inventory $script:Logs) } catch { Set-Status "Bilan de santé : $($_.Exception.Message)"; return }
    Add-FixInfo $script:Health 'health'
    $vis = Select-Visible $script:Health 'health'
    $nh = Get-HiddenCount $script:Health 'health'
    $Ui.GridHealth.ItemsSource = $vis
    $c = @($vis | Where-Object { $_.Gravite -eq 'Critique' }).Count
    $w = @($vis | Where-Object { $_.Gravite -eq 'Avertissement' }).Count
    $txt = if ($c) { "⛔ $c composant(s) défaillant(s) ou à traiter, $w à surveiller." }
           elseif ($w) { "⚠ $w composant(s) à surveiller, le reste est en bon état." }
           else { '✔ Tous les composants analysés sont en bon état.' }
    if (-not $script:Logs) { $txt += '  (analyse des journaux en cours…)' }
    if ($nh) { $txt += "  ($nh masqué(s))" }
    $Ui.TxtHealthSummary.Text = $txt
    $Ui.TxtHealthSummary.Foreground = if ($c) { '#B91C1C' } elseif ($w) { '#B45309' } else { '#15803D' }
}

function Start-InventoryScan {
    Start-Background -Status 'Analyse du matériel en cours…' -Work {
        $inv = Get-Inventory
        [pscustomobject]@{ Inv = $inv; Issues = Get-CompatIssues $inv }
    } -OnDone {
        param($r)
        if (-not $r) { Set-Status 'Analyse du matériel impossible.'; return }
        $script:Inventory = $r.Inv
        $script:Issues = $r.Issues
        Show-Inventory $r.Inv
        Show-Compat $r.Issues
        Update-Health
        Set-Status "Analyse du matériel terminée ($((Get-Date).ToString('HH:mm')))."
    }
}

function Start-LogScan {
    $days = @(1, 7, 30)[[math]::Max(0, $Ui.CmbDays.SelectedIndex)]
    $since = $(if ($Ui.ChkShowHidden.IsChecked) { $null } else { $script:Seen.LogsSince })
    Start-Background -Status 'Analyse des journaux Windows…' -Arg @{ Days = $days; Since = $since } -Work { Get-LogAnalysis -Days $JobArg.Days -Since $JobArg.Since } -OnDone {
        param($r)
        if (-not $r) { return }
        $script:Logs = $r
        Show-Logs $r
        Update-Health
        Set-Status 'Analyse des journaux terminée.'
    }
}

function Show-Logs {
    param($r)
    Add-FixInfo $r.Rows 'logs'
    $vis = Select-Visible $r.Rows 'logs'
    $nh = Get-HiddenCount $r.Rows 'logs'
    $Ui.GridLogs.ItemsSource = $vis
    $crit = @($vis | Where-Object { $_.Gravite -eq 'Critique' }).Count
    $warn = @($vis | Where-Object { $_.Gravite -eq 'Avertissement' }).Count
    $txt = "$($r.Total) événements d'erreur/avertissement sur $($r.Days) jour(s) : $crit problème(s) critique(s), $warn avertissement(s)"
    if ($r.Bsod) { $txt += " · $($r.Bsod) écran(s) bleu(s)" }
    if ($r.Dumps) { $txt += " · $($r.Dumps) fichier(s) minidump" }
    $txt += '.'
    if ($script:Seen.LogsSince -and -not $Ui.ChkShowHidden.IsChecked) { $txt += "  Erreurs comptées depuis le $($script:Seen.LogsSince.ToString('dd/MM/yyyy HH:mm')) (les précédentes sont marquées comme vues)." }
    if ($nh) { $txt += "  ($nh masquée(s))" }
    $Ui.TxtLogSummary.Text = $txt
    $Ui.TxtLogSummary.Foreground = if ($crit) { '#B91C1C' } elseif ($warn) { '#B45309' } else { '#15803D' }
}

# ---------------------------------------------------------------- Réparations
$Repairs = @(
    @{ Id = 'restore'; T = 'Créer un point de restauration'; D = 'Sauvegarde de l''état du système avant toute modification (1 par 24 h maximum).'
       C = "Enable-ComputerRestore -Drive `"`$env:SystemDrive\`" -ErrorAction SilentlyContinue; Checkpoint-Computer -Description 'PC Inspecteur' -RestorePointType MODIFY_SETTINGS; Write-Host 'Point de restauration créé.' -ForegroundColor Green" }
    @{ Id = 'dism'; T = 'DISM : réparer l''image Windows'; D = 'Répare le magasin de composants de Windows via Windows Update (10 à 30 min). À lancer avant SFC.'
       C = 'DISM /Online /Cleanup-Image /RestoreHealth' }
    @{ Id = 'sfc'; T = 'SFC : réparer les fichiers système'; D = 'Vérifie et remplace les fichiers système Windows corrompus (5 à 15 min).'
       C = 'sfc /scannow' }
    @{ Id = 'dismsfc'; T = 'Réparation complète (DISM + SFC)'; D = 'Enchaîne les deux réparations ci-dessus. Redémarrer ensuite.'
       C = 'DISM /Online /Cleanup-Image /RestoreHealth; sfc /scannow' }
    @{ Id = 'chkscan'; T = 'Vérifier le disque système (en ligne)'; D = 'Analyse le système de fichiers sans redémarrer (CHKDSK /scan).'
       C = 'chkdsk $env:SystemDrive /scan' }
    @{ Id = 'chkfull'; T = 'Planifier CHKDSK complet au redémarrage'; D = 'Réparation approfondie du disque système au prochain démarrage (peut être long).'
       C = 'fsutil dirty set $env:SystemDrive; Write-Host ''Vérification planifiée : redémarrez le PC.'' -ForegroundColor Green'; Q = 'Planifier une vérification complète du disque au prochain redémarrage ?' }
    @{ Id = 'resetwu'; T = 'Réinitialiser Windows Update'; D = 'Corrige les mises à jour bloquées ou en échec (vide le cache de Windows Update).'
       C = @'
$s = 'wuauserv','cryptSvc','bits','msiserver'
Write-Host 'Arrêt des services...'; $s | ForEach-Object { Stop-Service $_ -Force -ErrorAction SilentlyContinue }
$d = Get-Date -Format yyyyMMddHHmm
Rename-Item "$env:SystemRoot\SoftwareDistribution" "SoftwareDistribution.old$d" -ErrorAction SilentlyContinue
Rename-Item "$env:SystemRoot\System32\catroot2" "catroot2.old$d" -ErrorAction SilentlyContinue
Write-Host 'Redémarrage des services...'; $s | ForEach-Object { Start-Service $_ -ErrorAction SilentlyContinue }
Write-Host 'Windows Update réinitialisé. Relancez la recherche de mises à jour.' -ForegroundColor Green
'@ ; Q = 'Réinitialiser les composants de Windows Update ?' }
    @{ Id = 'network'; T = 'Réparer le réseau'; D = 'Vide le cache DNS, réinitialise Winsock et la pile TCP/IP. Redémarrage nécessaire.'
       C = 'ipconfig /flushdns; netsh winsock reset; netsh int ip reset; Write-Host ''Redémarrez le PC pour terminer.'' -ForegroundColor Green'; Q = 'Réinitialiser la configuration réseau (un redémarrage sera nécessaire) ?' }
    @{ Id = 'temp'; T = 'Nettoyer les fichiers temporaires'; D = 'Supprime les fichiers temporaires puis ouvre le Nettoyage de disque de Windows.'
       C = @'
$before = (Get-PSDrive ($env:SystemDrive.TrimEnd(':'))).Free
Remove-Item "$env:TEMP\*" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item "$env:SystemRoot\Temp\*" -Recurse -Force -ErrorAction SilentlyContinue
$after = (Get-PSDrive ($env:SystemDrive.TrimEnd(':'))).Free
Write-Host ("Espace libéré : {0:N0} Mo" -f (($after - $before) / 1MB)) -ForegroundColor Green
Start-Process cleanmgr.exe -ArgumentList "/d $env:SystemDrive"
'@ }
    @{ Id = 'cleanupwu'; T = 'Nettoyer les anciennes mises à jour'; D = 'Supprime les versions remplacées des composants Windows (libère souvent plusieurs Go).'
       C = 'DISM /Online /Cleanup-Image /StartComponentCleanup' }
    @{ Id = 'mdsched'; T = 'Diagnostic de mémoire Windows'; D = 'Teste la RAM au redémarrage (en cas d''écrans bleus ou de plantages).'; Open = 'mdsched.exe' }
    @{ Id = 'battery'; T = 'Rapport de batterie'; D = 'Génère un rapport détaillé de la batterie (portables) sur le Bureau.'
       C = '$f = Join-Path ([Environment]::GetFolderPath(''Desktop'')) ''rapport-batterie.html''; powercfg /batteryreport /output $f; Start-Process $f' }
    @{ Id = 'energy'; T = 'Rapport énergétique'; D = 'Analyse pendant 60 s les problèmes d''économie d''énergie et de veille.'
       C = '$f = Join-Path ([Environment]::GetFolderPath(''Desktop'')) ''rapport-energie.html''; powercfg /energy /output $f; Start-Process $f' }
    @{ Id = 'reliability'; T = 'Moniteur de fiabilité'; D = 'Historique des plantages et installations, jour par jour.'; Open = 'perfmon.exe'; A = '/rel' }
    @{ Id = 'devmgr'; T = 'Gestionnaire de périphériques'; D = 'Voir et réinstaller les pilotes des périphériques.'; Open = 'devmgmt.msc' }
    @{ Id = 'rstrui'; T = 'Restauration du système'; D = 'Revenir à un point de restauration précédent.'; Open = 'rstrui.exe' }
)

function Invoke-Repair {
    param($R, [switch]$NoConfirm)
    if ($R.Q -and -not $NoConfirm) {
        $a = [System.Windows.MessageBox]::Show($R.Q, $AppName, 'YesNo', 'Question')
        if ("$a" -ne 'Yes') { return }
    }
    try {
        if ($R.Open) {
            if ($R.A) { Start-Process $R.Open -ArgumentList $R.A } else { Start-Process $R.Open }
        } else {
            $cmd = "`$Host.UI.RawUI.WindowTitle = '$AppName - $($R.T -replace "'", "''")'`nWrite-Host '$($R.T -replace "'", "''")' -ForegroundColor Cyan`n" + $R.C +
                   "`nWrite-Host ''`nWrite-Host 'Terminé. Vous pouvez fermer cette fenêtre.' -ForegroundColor Green"
            # Script lisible enregistré dans %LOCALAPPDATA%\PCInspecteur\taches, puis ouvert dans une fenêtre visible
            $dir = Join-Path $env:LOCALAPPDATA 'PCInspecteur\taches'
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Get-ChildItem $dir -Filter *.ps1 -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } | Remove-Item -Force -ErrorAction SilentlyContinue
            $file = Join-Path $dir ("tache-{0:yyyyMMdd-HHmmss}.ps1" -f (Get-Date))
            [IO.File]::WriteAllText($file, $cmd, (New-Object Text.UTF8Encoding $true))
            $p = @{ FilePath = 'powershell.exe'; ArgumentList = "-NoProfile -ExecutionPolicy RemoteSigned -NoExit -File `"$file`"" }
            if (-not $IsAdmin) { $p.Verb = 'RunAs' }
            Start-Process @p
        }
        Set-Status "Lancé : $($R.T)"
    } catch { Set-Status "Impossible de lancer « $($R.T) » : $($_.Exception.Message)" }
}

foreach ($r in $Repairs) {
    $row = New-Object System.Windows.Controls.Grid
    $row.Margin = '4,3'
    $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = '300'
    $c2 = New-Object System.Windows.Controls.ColumnDefinition
    $row.ColumnDefinitions.Add($c1); $row.ColumnDefinitions.Add($c2)
    $b = New-Object System.Windows.Controls.Button
    $b.Content = $r.T
    $b.Tag = $r
    $b.HorizontalAlignment = 'Stretch'
    if ($r.Open) { $b.Background = '#64748B' }
    $b.Add_Click({ param($s, $e) Invoke-Repair $s.Tag })
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $r.D; $t.TextWrapping = 'Wrap'; $t.VerticalAlignment = 'Center'; $t.Margin = '10,0,0,0'
    [System.Windows.Controls.Grid]::SetColumn($t, 1)
    [void]$row.Children.Add($b); [void]$row.Children.Add($t)
    [void]$Ui.PanelRepairs.Children.Add($row)
}

# ---------------------------------------------------------------- Configurateur : remplissage
$script:Suppress = $false
$script:Proposals = @()
$script:DbDirty = $false
# Ordre de traitement : chaque pièce est filtrée selon celles qui la précèdent.
$PartDefs = [ordered]@{
    cpu    = @{ Combo = 'CmbCpu';    Price = 'TxtP_cpu';    Btn = 'BtnQ_cpu'; Fiche = 'BtnF_cpu';    Fmt = { param($x) "$($x.name)  ·  $($x.socket)  ·  $($x.price) €" } }
    mb     = @{ Combo = 'CmbMb';     Price = 'TxtP_mb';     Btn = 'BtnQ_mb'; Fiche = 'BtnF_mb';     Fmt = { param($x) "$($x.name)  ·  $($x.socket) $($x.ramType) $($x.formFactor)$(if ($x.wifi) { ' Wi-Fi' })  ·  $($x.price) €" } }
    ram    = @{ Combo = 'CmbRam';    Price = 'TxtP_ram';    Btn = 'BtnQ_ram'; Fiche = 'BtnF_ram';    Fmt = { param($x) "$($x.name)  ·  $($x.price) €" } }
    cooler = @{ Combo = 'CmbCooler'; Price = 'TxtP_cooler'; Btn = 'BtnQ_cooler'; Fiche = 'BtnF_cooler'; Fmt = { param($x) if ($x.id -eq 'stock') { $x.name } else { "$($x.name)  ·  $($x.tdpMax) W  ·  $($x.price) €" } } }
    gpu    = @{ Combo = 'CmbGpu';    Price = 'TxtP_gpu';    Btn = 'BtnQ_gpu'; Fiche = 'BtnF_gpu';    Fmt = { param($x) if ($x.id -eq 'none') { $x.name } else { "$($x.name)  ·  ~$($x.length) mm  ·  $($x.price) €" } } }
    ssd    = @{ Combo = 'CmbSsd';    Price = 'TxtP_ssd';    Btn = 'BtnQ_ssd'; Fiche = 'BtnF_ssd';    Fmt = { param($x) "$($x.name)  ·  $($x.price) €" } }
    case   = @{ Combo = 'CmbCase';   Price = 'TxtP_case';   Btn = 'BtnQ_case'; Fiche = 'BtnF_case';   Fmt = { param($x) "$($x.name)  ·  GPU max $($x.maxGpu) mm  ·  $($x.price) €" } }
    psu    = @{ Combo = 'CmbPsu';    Price = 'TxtP_psu';    Btn = 'BtnQ_psu'; Fiche = 'BtnF_psu';    Fmt = { param($x) "$($x.name)  ·  $($x.price) €" } }
}
$PartFilters = @{
    mb     = { param($x, $b) -not $b.cpu -or ($x.socket -eq $b.cpu.socket -and (@($b.cpu.ramTypes) -contains $x.ramType)) }
    ram    = { param($x, $b) -not $b.mb -or ($x.type -eq $b.mb.ramType -and [int]$x.modules -le [int]$b.mb.ramSlots -and [int]$x.capacity -le [int]$b.mb.maxRam) }
    cooler = { param($x, $b) if ($x.id -eq 'stock') { -not $b.cpu -or [bool]$b.cpu.cooler } else { -not $b.cpu -or (@($x.sockets) -contains $b.cpu.socket) } }
    gpu    = { param($x, $b) $x.id -ne 'none' -or -not $b.cpu -or [bool]$b.cpu.igpu }
    case   = { param($x, $b) (-not $b.mb -or (@($x.formFactors) -contains $b.mb.formFactor)) -and (-not $b.gpu -or [int]$x.maxGpu -ge [int]$b.gpu.length) -and
                             (-not $b.cooler -or $b.cooler.id -eq 'stock' -or [int]$x.maxCooler -ge [int]$b.cooler.height) -and (-not $b.cooler -or [int]$b.cooler.rad -eq 0 -or [int]$x.rad -ge [int]$b.cooler.rad) -and
                             (-not $b.gpu -or $null -eq $b.gpu.slots -or $null -eq $x.maxGpuSlots -or [int]$b.gpu.slots -le [int]$x.maxGpuSlots) }
    psu    = { param($x, $b) (-not $b.case -or (@($b.case.psu) -contains $x.format)) -and (-not $b.case -or -not $b.case.maxPsu -or -not $x.length -or [int]$x.length -le [int]$b.case.maxPsu) -and
                             (-not $b.gpu -or $null -eq $b.gpu.pcie8 -or $null -eq $x.pcie8 -or [int]$x.pcie8 -ge [int]$b.gpu.pcie8 -or ($x.c12v -and ($b.gpu.c12v -or ([int]$x.pcie8 + 2) -ge [int]$b.gpu.pcie8))) }
}

function Get-SourceList {
    param([string]$K)
    switch ($K) {
        'cpu'    { @($script:Db.cpus) }
        'mb'     { @($script:Db.motherboards) }
        'ram'    { @($script:Db.ram) }
        'gpu'    { @($NoGpu) + @($script:Db.gpus) }
        'ssd'    { @($script:Db.storage) }
        'psu'    { @($script:Db.psus) }
        'case'   { @($script:Db.cases) }
        'cooler' { @($StockCooler) + @($script:Db.coolers) }
    }
}

function Get-CurrentBuild {
    $b = @{}
    foreach ($k in $PartDefs.Keys) {
        $s = $Ui[$PartDefs[$k].Combo].SelectedItem
        $b[$k] = if ($s) { $s.Item } else { $null }
    }
    $b
}

# Remplit les listes (filtrées si « pièces compatibles » est coché), sélectionne $Target ou la config en cours.
function Update-ComboLists {
    param($Target, [string]$Skip)
    $b = if ($Target) { $Target.Clone() } else { Get-CurrentBuild }
    $only = [bool]$Ui.ChkCompatOnly.IsChecked
    $script:Suppress = $true
    try {
        foreach ($k in $PartDefs.Keys) {
            $def = $PartDefs[$k]
            $combo = $Ui[$def.Combo]
            if ($k -ne $Skip) {
                $f = $PartFilters[$k]
                $items = foreach ($x in (Get-SourceList $k)) {
                    if ($only -and $f -and -not (& $f $x $b)) { continue }
                    [pscustomobject]@{ Label = (& $def.Fmt $x); Item = $x }
                }
                $items = @($items)
                $combo.ItemsSource = $items
                $sel = $null
                if ($b[$k]) { foreach ($it in $items) { if ($it.Item.id -eq $b[$k].id) { $sel = $it; break } } }
                $combo.SelectedItem = $sel
            }
            $b[$k] = if ($combo.SelectedItem) { $combo.SelectedItem.Item } else { $null }
            $editable = [bool]($b[$k] -and $b[$k].id -notin 'stock', 'none')
            $Ui[$def.Price].Text = if ($editable) { "$($b[$k].price)" } else { '' }
            $Ui[$def.Price].IsEnabled = $editable
            $Ui[$def.Btn].IsEnabled = $editable
            $Ui[$def.Fiche].IsEnabled = $editable
        }
    } finally { $script:Suppress = $false }
    Update-BuildView
}

function Set-BuildInCombos { param($B) Update-ComboLists -Target $B }

function Open-PriceSearch {
    param($Item)
    if (-not $Item -or $Item.id -in 'stock', 'none') { return }
    $q = if ($Item.q) { $Item.q } else { $Item.name }
    $tpl = if ($script:Db.priceSearchUrl) { [string]$script:Db.priceSearchUrl } else { 'https://www.idealo.fr/prechcat.html?q={q}' }
    Start-Process ($tpl.Replace('{q}', [uri]::EscapeDataString($q)))
}

# Site officiel de chaque fabricant (repli quand le catalogue n'a pas de lien direct)
$MakerSites = [ordered]@{
    'AMD' = 'amd.com'; 'Intel' = 'intel.com'; 'NVIDIA' = 'nvidia.com'; 'MSI' = 'msi.com'; 'ASUS' = 'asus.com'; 'Gigabyte' = 'gigabyte.com'
    'ASRock' = 'asrock.com'; 'Kingston' = 'kingston.com'; 'Corsair' = 'corsair.com'; 'G.Skill' = 'gskill.com'; 'Crucial' = 'crucial.com'
    'WD' = 'westerndigital.com'; 'Samsung' = 'samsung.com'; 'Lexar' = 'lexar.com'; 'Seagate' = 'seagate.com'; 'be quiet!' = 'bequiet.com'
    'Seasonic' = 'seasonic.com'; 'Cooler Master' = 'coolermaster.com'; 'Montech' = 'montechpc.com'; 'Fractal' = 'fractal-design.com'
    'Phanteks' = 'phanteks.com'; 'NZXT' = 'nzxt.com'; 'Lian Li' = 'lian-li.com'; 'Thermalright' = 'thermalright.com'; 'Arctic' = 'arctic.de'
    'DeepCool' = 'deepcool.com'; 'Noctua' = 'noctua.at'
}
function Open-MakerPage {
    param($Item)
    if (-not $Item -or $Item.id -in 'stock', 'none') { return }
    $url = [string]$Item.url
    if (-not ($url -match '^https://')) {
        $site = $null
        foreach ($m in $MakerSites.Keys) { if ($Item.name -like "$m *") { $site = $MakerSites[$m]; break } }
        $q = if ($site) { "site:$site $($Item.name)" } else { "$($Item.name) caractéristiques fabricant" }
        $url = 'https://www.google.com/search?q=' + [uri]::EscapeDataString($q)
    }
    try { Start-Process $url } catch { [void][System.Windows.MessageBox]::Show("Impossible d'ouvrir la page : $url", $AppName) }
}

function Save-Db {
    try {
        $json = $script:Db | ConvertTo-Json -Depth 8
        [IO.File]::WriteAllText($DbPath, $json, (New-Object System.Text.UTF8Encoding $false))
        $script:DbDirty = $false
        Update-ComboLists
        Set-Status "Prix enregistrés dans $DbPath"
        return $true
    } catch {
        [void][System.Windows.MessageBox]::Show("Impossible d'enregistrer les prix : $($_.Exception.Message)", $AppName)
        return $false
    }
}

function Initialize-Builder {
    $Ui.CmbUsage.ItemsSource = @('Gaming', 'Bureautique / Internet', 'Création (montage, 3D)', 'Streaming / polyvalent')
    $Ui.CmbUsage.SelectedIndex = 0
    $Ui.CmbPlatform.ItemsSource = @('Auto', 'AMD', 'Intel'); $Ui.CmbPlatform.SelectedIndex = 0
    $Ui.CmbFormat.ItemsSource = @('Auto', 'ATX', 'mATX', 'ITX'); $Ui.CmbFormat.SelectedIndex = 0
    $Ui.CmbDays.ItemsSource = @('Dernières 24 heures', '7 derniers jours', '30 derniers jours'); $Ui.CmbDays.SelectedIndex = 1
    if (-not $script:Db) {
        $Ui.TxtTotal.Text = 'Fichier composants.json introuvable ou invalide.'
        $Ui.BtnGenerate.IsEnabled = $false
        return
    }
    foreach ($k in $PartDefs.Keys) {
        $def = $PartDefs[$k]
        $combo = $Ui[$def.Combo]; $combo.Tag = $k
        $combo.Add_SelectionChanged({ param($s, $e) if (-not $script:Suppress) { Update-ComboLists -Skip $s.Tag } })
        $box = $Ui[$def.Price]; $box.Tag = $k
        $box.Add_TextChanged({
            param($s, $e)
            if ($script:Suppress) { return }
            $sel = $Ui[$PartDefs[$s.Tag].Combo].SelectedItem
            if (-not $sel) { return }
            $v = 0.0
            $txt = ($s.Text -replace ',', '.') -replace '[^\d.]', ''
            if ([double]::TryParse($txt, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$v) -and $v -ge 0) {
                if ([double]$sel.Item.price -ne $v) { $sel.Item.price = $v; $script:DbDirty = $true; Update-BuildView }
            }
        })
        $btn = $Ui[$def.Btn]; $btn.Tag = $k
        $btn.Add_Click({ param($s, $e) $sel = $Ui[$PartDefs[$s.Tag].Combo].SelectedItem; if ($sel) { Open-PriceSearch $sel.Item } })
        $fb = $Ui[$def.Fiche]; $fb.Tag = $k
        $fb.Add_Click({ param($s, $e) $sel = $Ui[$PartDefs[$s.Tag].Combo].SelectedItem; if ($sel) { Open-MakerPage $sel.Item } })
    }
    $Ui.ChkCompatOnly.Add_Click({ Update-ComboLists })
    $Ui.BtnSavePrices.Add_Click({ [void](Save-Db) })
    $Ui.BtnIdealoAll.Add_Click({
        $b = Get-CurrentBuild
        $parts = @($PartDefs.Keys | Where-Object { $b[$_] -and $b[$_].id -notin 'stock', 'none' })
        if (-not $parts.Count) { [void][System.Windows.MessageBox]::Show('Choisir ou générer d''abord une configuration.', $AppName); return }
        foreach ($k in $parts) { Open-PriceSearch $b[$k]; Start-Sleep -Milliseconds 350 }
        Set-Status "$($parts.Count) recherches Idealo ouvertes : reportez les prix du jour dans les cases « Prix »."
    })
    $Window.Add_Closing({
        param($s, $e)
        if ($script:DbDirty) {
            $a = [System.Windows.MessageBox]::Show('Des prix ont été modifiés. Les enregistrer pour les prochaines fois ?', $AppName, 'YesNoCancel', 'Question')
            if ("$a" -eq 'Cancel') { $e.Cancel = $true }
            elseif ("$a" -eq 'Yes') { if (-not (Save-Db)) { $e.Cancel = $true } }
        }
    })
    Update-ComboLists
}

function Update-BuildView {
    $b = Get-CurrentBuild
    $checks = Test-Build $b
    $Ui.GridBuildChecks.ItemsSource = @($checks)
    $total = Get-BuildTotal $b
    $crit = @($checks | Where-Object { $_.Gravite -eq 'Critique' }).Count
    $warn = @($checks | Where-Object { $_.Gravite -eq 'Avertissement' }).Count
    $state = if ($crit) { "✖ $crit incompatibilité(s)" } elseif ($warn) { "⚠ compatible, $warn point(s) d'attention" } else { '✔ compatible' }
    $Ui.TxtTotal.Text = "Total : {0:N0} €   ·   {1}" -f $total, $state
    $Ui.TxtTotal.Foreground = if ($crit) { '#B91C1C' } elseif ($warn) { '#B45309' } else { '#15803D' }
    $info = @()
    if ($b.cpu) {
        $gpu = if ($b.gpu) { $b.gpu } else { $NoGpu }
        $pw = Get-BuildPower $b.cpu $gpu
        $info += "Consommation max estimée : $($pw.Need) W"
        $usage = @('Gaming', 'Bureautique', 'Creation', 'Polyvalent')[[math]::Max(0, $Ui.CmbUsage.SelectedIndex)]
        $info += 'Indice de performance ({0}) : {1:N0}' -f $Ui.CmbUsage.SelectedItem, (Get-BuildPerf $b.cpu $gpu (Get-UsageProfile $usage 1000))
    }
    $budget = 0
    if ([int]::TryParse(($Ui.TxtBudget.Text -replace '[^\d]', ''), [ref]$budget) -and $budget -gt 0) {
        $diff = $budget - $total
        $info += if ($diff -ge 0) { "Reste sur le budget : $([int]$diff) €" } else { "Dépassement du budget : $([int](-$diff)) €" }
    }
    if ($script:DbDirty) { $info += 'Prix modifiés non enregistrés' }
    $Ui.TxtBuildInfo.Text = $info -join '   ·   '
}

# ---------------------------------------------------------------- Configurateur : configurations enregistrées
$ConfigsPath = Join-Path $DataDir 'mes-configs.json'

function Get-SavedConfigs {
    if (-not (Test-Path $ConfigsPath)) { return @() }
    try {
        $data = Get-Content -Path $ConfigsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        @($data) | Where-Object { $_ -and $_.name }
    } catch { @() }
}

function Write-SavedConfigs {
    param($List)
    $json = ConvertTo-Json -InputObject @($List) -Depth 6
    [IO.File]::WriteAllText($ConfigsPath, $json, (New-Object System.Text.UTF8Encoding $false))
}

function Update-SavedList {
    param([string]$Select)
    $items = @(Get-SavedConfigs | ForEach-Object {
        [pscustomobject]@{ Label = ('{0}  ·  {1:N0} €  ·  {2}' -f $_.name, [double]$_.total, $_.date); Name = $_.name; Cfg = $_ }
    })
    $Ui.CmbSaved.ItemsSource = $items
    if ($Select) { $Ui.CmbSaved.SelectedItem = $items | Where-Object { $_.Name -eq $Select } | Select-Object -First 1 }
    $has = $items.Count -gt 0
    $Ui.BtnCfgLoad.IsEnabled = $has
    $Ui.BtnCfgDelete.IsEnabled = $has
}

function Save-CurrentConfig {
    $b = Get-CurrentBuild
    if (-not $b.cpu) { [void][System.Windows.MessageBox]::Show('Choisir ou générer d''abord une configuration.', $AppName); return }
    Add-Type -AssemblyName Microsoft.VisualBasic
    $total = Get-BuildTotal $b
    $default = if ($Ui.CmbSaved.SelectedItem) { $Ui.CmbSaved.SelectedItem.Name } else { "PC $($Ui.CmbUsage.SelectedItem) $([int]$total) €" }
    $name = [Microsoft.VisualBasic.Interaction]::InputBox('Nom de la configuration (ex. « PC de Julien », « Devis client Martin ») :', $AppName, $default)
    if (-not $name -or -not $name.Trim()) { return }
    $name = $name.Trim()
    $list = @(Get-SavedConfigs)
    if ($list | Where-Object { $_.name -eq $name }) {
        $a = [System.Windows.MessageBox]::Show("Une configuration « $name » existe déjà. La remplacer ?", $AppName, 'YesNo', 'Question')
        if ("$a" -ne 'Yes') { return }
        $list = @($list | Where-Object { $_.name -ne $name })
    }
    $parts = [ordered]@{}; $prices = [ordered]@{}; $names = [ordered]@{}
    foreach ($k in $PartDefs.Keys) {
        if ($b[$k]) { $parts[$k] = $b[$k].id; $prices[$k] = [double]$b[$k].price; $names[$k] = $b[$k].name }
    }
    $entry = [pscustomobject]@{
        name = $name; date = (Get-Date).ToString('dd/MM/yyyy HH:mm'); budget = $Ui.TxtBudget.Text
        usage = $Ui.CmbUsage.SelectedIndex; total = [double]$total; parts = $parts; prices = $prices; names = $names
    }
    try {
        Write-SavedConfigs (@($list) + $entry)
        Update-SavedList -Select $name
        Set-Status "Configuration « $name » enregistrée ($([int]$total) €)."
    } catch { [void][System.Windows.MessageBox]::Show("Impossible d'enregistrer : $($_.Exception.Message)", $AppName) }
}

function Open-SavedConfig {
    $sel = $Ui.CmbSaved.SelectedItem
    if (-not $sel) { return }
    $c = $sel.Cfg
    $target = @{}; $missing = @()
    foreach ($k in $PartDefs.Keys) {
        $id = $c.parts.$k
        if (-not $id) { continue }
        $item = Get-SourceList $k | Where-Object { $_.id -eq $id } | Select-Object -First 1
        if ($item) { $target[$k] = $item } else { $missing += $(if ($c.names.$k) { $c.names.$k } else { $id }) }
    }
    if ($c.budget) { $Ui.TxtBudget.Text = "$($c.budget)" }
    if ($null -ne $c.usage) { $Ui.CmbUsage.SelectedIndex = [int]$c.usage }
    $Ui.ChkCompatOnly.IsChecked = $false   # afficher la config telle qu'enregistrée, même si une pièce est incompatible
    Update-ComboLists -Target $target
    $now = Get-BuildTotal (Get-CurrentBuild)
    $msg = "Configuration « $($c.name) » ouverte : {0:N0} € lors de l'enregistrement ($($c.date)), {1:N0} € aux prix actuels." -f [double]$c.total, $now
    Set-Status $msg
    if ($missing.Count) { [void][System.Windows.MessageBox]::Show("Ces pièces ne sont plus dans le catalogue :`n- $($missing -join "`n- ")`n`nChoisir un remplaçant dans la liste.", $AppName) }
}

function Remove-SavedConfig {
    $sel = $Ui.CmbSaved.SelectedItem
    if (-not $sel) { return }
    $a = [System.Windows.MessageBox]::Show("Supprimer la configuration « $($sel.Name) » ?", $AppName, 'YesNo', 'Warning')
    if ("$a" -ne 'Yes') { return }
    Write-SavedConfigs @(Get-SavedConfigs | Where-Object { $_.name -ne $sel.Name })
    Update-SavedList
    Set-Status "Configuration « $($sel.Name) » supprimée."
}

function Export-BuildHtml {
    $b = Get-CurrentBuild
    if (-not $b.cpu) { [void][System.Windows.MessageBox]::Show('Choisir ou générer d''abord une configuration.', $AppName); return }
    $title = if ($Ui.CmbSaved.SelectedItem) { $Ui.CmbSaved.SelectedItem.Name } else { "Configuration PC $($Ui.CmbUsage.SelectedItem)" }
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Filter = 'Page web (*.html)|*.html'
    $dlg.FileName = (($title -replace '[\\/:*?"<>|]', '-') + '.html')
    $dlg.InitialDirectory = [Environment]::GetFolderPath('Desktop')
    if (-not $dlg.ShowDialog()) { return }
    function E($s) { [System.Net.WebUtility]::HtmlEncode("$s") }
    $labels = @{ cpu = 'Processeur'; mb = 'Carte mère'; ram = 'Mémoire'; gpu = 'Carte graphique'; ssd = 'Stockage'; psu = 'Alimentation'; case = 'Boîtier'; cooler = 'Refroidissement' }
    $tpl = if ($script:Db.priceSearchUrl) { [string]$script:Db.priceSearchUrl } else { 'https://www.idealo.fr/prechcat.html?q={q}' }
    $rows = foreach ($k in 'cpu', 'mb', 'ram', 'gpu', 'ssd', 'case', 'psu', 'cooler') {
        $x = $b[$k]
        if (-not $x) { continue }
        $link = if ($x.id -in 'stock', 'none') { '' } else { $q = if ($x.q) { $x.q } else { $x.name }; "<a href='$(E ($tpl.Replace('{q}', [uri]::EscapeDataString($q))))'>Prix du jour</a>" }
        "<tr><td>$(E $labels[$k])</td><td>$(E $x.name)</td><td class='n'>$('{0:N0} €' -f [double]$x.price)</td><td>$link</td></tr>"
    }
    $checks = foreach ($c in (Test-Build $b)) {
        $cls = switch ($c.Gravite) { 'Critique' { 'c' } 'Avertissement' { 'w' } 'OK' { 'o' } default { '' } }
        "<tr class='$cls'><td>$(E $c.Icone)</td><td>$(E $c.Texte)</td></tr>"
    }
    $html = @"
<!DOCTYPE html><html lang="fr"><head><meta charset="utf-8"><title>$(E $title)</title>
<style>body{font-family:Segoe UI,Arial,sans-serif;margin:28px;color:#0f172a}table{border-collapse:collapse;width:100%;margin-bottom:22px}
th,td{border:1px solid #e2e8f0;padding:7px 9px;text-align:left}th{background:#e2e8f0}.n{text-align:right;white-space:nowrap}
tfoot td{font-weight:600;font-size:16px}tr.c td{background:#fee2e2}tr.w td{background:#fef3c7}tr.o td{background:#dcfce7}.muted{color:#64748b}</style></head><body>
<h1>$(E $title)</h1><p class="muted">Usage : $(E $Ui.CmbUsage.SelectedItem) · établi le $((Get-Date).ToString('dd/MM/yyyy')) avec $AppName · prix indicatifs, vérifier le prix du jour</p>
<table><tr><th>Composant</th><th>Modèle</th><th>Prix</th><th>Idealo</th></tr>$($rows -join '')
<tfoot><tr><td colspan="2">Total</td><td class="n">$('{0:N0} €' -f (Get-BuildTotal $b))</td><td></td></tr></tfoot></table>
<h2>Compatibilité</h2><table>$($checks -join '')</table></body></html>
"@
    [IO.File]::WriteAllText($dlg.FileName, $html, (New-Object System.Text.UTF8Encoding $true))
    Set-Status "Configuration exportée : $($dlg.FileName)"
    Start-Process $dlg.FileName
}

$Ui.BtnCfgSave.Add_Click({ Save-CurrentConfig })
$Ui.BtnCfgLoad.Add_Click({ Open-SavedConfig })
$Ui.BtnCfgDelete.Add_Click({ Remove-SavedConfig })
$Ui.BtnCfgExport.Add_Click({ Export-BuildHtml })
Update-SavedList

# ---------------------------------------------------------------- Rapport HTML
function Export-Report {
    if (-not $script:Inventory) { [void][System.Windows.MessageBox]::Show('Lancez d''abord une analyse.', $AppName); return }
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Filter = 'Page web (*.html)|*.html'
    $dlg.FileName = "Rapport-PC-$env:COMPUTERNAME-$((Get-Date).ToString('yyyy-MM-dd')).html"
    $dlg.InitialDirectory = [Environment]::GetFolderPath('Desktop')
    if (-not $dlg.ShowDialog()) { return }
    function E($s) { [System.Net.WebUtility]::HtmlEncode("$s") }
    function Table($rows, $cols, $heads) {
        $h = '<table><tr>' + (($heads | ForEach-Object { "<th>$(E $_)</th>" }) -join '') + '</tr>'
        foreach ($r in $rows) {
            $cls = switch ($r.Gravite) { 'Critique' { 'c' } 'Avertissement' { 'w' } 'OK' { 'o' } default { '' } }
            $h += "<tr class='$cls'>" + (($cols | ForEach-Object { "<td>$(E $r.$_)</td>" }) -join '') + '</tr>'
        }
        $h + '</table>'
    }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append(@"
<!DOCTYPE html><html lang="fr"><head><meta charset="utf-8"><title>Rapport PC - $(E $env:COMPUTERNAME)</title>
<style>body{font-family:Segoe UI,Arial,sans-serif;margin:24px;color:#0f172a;background:#f8fafc}h1{margin-bottom:0}h2{margin-top:28px;border-bottom:2px solid #2563eb;padding-bottom:4px}
table{border-collapse:collapse;width:100%;background:#fff;font-size:13px}th,td{border:1px solid #e2e8f0;padding:6px 8px;text-align:left;vertical-align:top}th{background:#e2e8f0}
tr.c td{background:#fee2e2}tr.w td{background:#fef3c7}tr.o td{background:#dcfce7}.muted{color:#64748b}</style></head><body>
<h1>Rapport de diagnostic PC</h1><p class="muted">$(E $env:COMPUTERNAME) - généré le $((Get-Date).ToString('dd/MM/yyyy HH:mm')) par $AppName $AppVersion</p>
"@)
    if (@($script:Health).Count) { [void]$sb.Append('<h2>Santé des composants</h2>' + (Table $script:Health @('Gravite', 'Composant', 'Etat', 'Details', 'Conseil') @('Gravité', 'Composant', 'État', 'Détails', 'Que faire'))) }
    [void]$sb.Append('<h2>Configuration</h2>' + (Table $Ui.GridInv.ItemsSource @('Categorie', 'Valeur') @('Composant', 'Détails')))
    [void]$sb.Append('<h2>Compatibilité et défauts</h2>' + (Table $script:Issues @('Gravite', 'Categorie', 'Probleme', 'Solution') @('Gravité', 'Catégorie', 'Problème', 'Solution')))
    if ($script:Logs) { [void]$sb.Append("<h2>Journaux Windows ($($script:Logs.Days) jours)</h2>" + (Table $script:Logs.Rows @('Gravite', 'Source', 'Id', 'Nombre', 'Derniere', 'Diagnostic', 'Solution') @('Gravité', 'Source', 'ID', 'Nb', 'Dernière', 'Diagnostic', 'Réparation'))) }
    if (@($script:Drivers).Count) { [void]$sb.Append('<h2>Pilotes</h2>' + (Table $script:Drivers @('Gravite', 'Peripherique', 'Classe', 'Fournisseur', 'Version', 'Date', 'Remarque') @('Gravité', 'Périphérique', 'Classe', 'Fournisseur', 'Version', 'Date', 'Remarque'))) }
    if (@($script:Updates).Count) { [void]$sb.Append('<h2>Mises à jour disponibles</h2>' + (Table $script:Updates @('Type', 'Titre', 'Taille') @('Type', 'Mise à jour', 'Taille'))) }
    [void]$sb.Append('</body></html>')
    [IO.File]::WriteAllText($dlg.FileName, $sb.ToString(), (New-Object System.Text.UTF8Encoding $true))
    Set-Status "Rapport enregistré : $($dlg.FileName)"
    Start-Process $dlg.FileName
}

# ---------------------------------------------------------------- Événements
$Ui.BtnAll.Add_Click({ Start-InventoryScan; Start-LogScan; Start-DriverScan })
$Ui.BtnExport.Add_Click({ Export-Report })
$Ui.BtnLogs.Add_Click({ Start-LogScan })
$Ui.BtnEventViewer.Add_Click({ Start-Process eventvwr.msc })
$Ui.BtnReliability.Add_Click({ Start-Process perfmon.exe -ArgumentList '/rel' })
$Ui.BtnDevMgr.Add_Click({ Start-Process devmgmt.msc })
$Ui.BtnWuOpen.Add_Click({ Start-Process 'ms-settings:windowsupdate' })
$Ui.BtnWuOptional.Add_Click({ Start-Process 'ms-settings:windowsupdate-optionalupdates' })

function Start-DriverScan {
    Start-Background -Status 'Analyse des pilotes (peut prendre 10 à 30 s)…' -Work { ,@(Get-DriverReport) } -OnDone {
        param($r)
        $script:Drivers = @($r)
        Show-Drivers $script:Drivers
        Set-Status 'Analyse des pilotes terminée.'
    }
}

function Show-Drivers {
    param($All)
    Add-FixInfo $All 'drivers'
    $vis = Select-Visible $All 'drivers'
    $nh = Get-HiddenCount $All 'drivers'
    $Ui.GridDrivers.ItemsSource = $vis
    $c = @($vis | Where-Object { $_.Gravite -eq 'Critique' }).Count
    $w = @($vis | Where-Object { $_.Gravite -eq 'Avertissement' }).Count
    $Ui.TxtDrivers.Text = "Pilotes : $(@($All).Count) pilotes constructeur analysés - $c en erreur, $w à mettre à jour.$(if ($nh) { "  ($nh masqué(s))" })"
}
$Ui.BtnDrivers.Add_Click({ Start-DriverScan })

function Start-WuSearch {
    $Ui.BtnWuSearch.IsEnabled = $false
    $Ui.TxtUpdates.Text = 'Recherche des mises à jour en cours (1 à 5 minutes)…'
    Start-Background -Status 'Recherche Windows Update en cours…' -Work { ,@(Search-WinUpdates) } -OnDone {
        param($r)
        $Ui.BtnWuSearch.IsEnabled = $true
        $script:Updates = @($r | Where-Object { $_ })
        $Ui.GridUpdates.ItemsSource = $script:Updates
        $nd = @($script:Updates | Where-Object { $_.Type -eq 'Pilote' }).Count
        $Ui.TxtUpdates.Text = if ($script:Updates.Count) { "$($script:Updates.Count) mise(s) à jour disponible(s) dont $nd pilote(s). Sélectionner puis « Installer la sélection » (Ctrl+clic pour plusieurs)." } else { '✔ Windows et les pilotes distribués par Windows Update sont à jour.' }
        $canInstall = ($script:Updates.Count -gt 0 -and $IsAdmin)
        $Ui.BtnWuInstall.IsEnabled = $canInstall
        $Ui.BtnWuAll.IsEnabled = $canInstall
        Set-Status 'Recherche des mises à jour terminée.'
    }
}
$Ui.BtnWuSearch.Add_Click({ Start-WuSearch })

function Start-WuInstall {
    param($Items)
    $ids = @($Items | ForEach-Object { $_.Id })
    if (-not $ids.Count) { [void][System.Windows.MessageBox]::Show('Sélectionner au moins une mise à jour.', $AppName); return }
    $a = [System.Windows.MessageBox]::Show("Installer $($ids.Count) mise(s) à jour ? Le téléchargement et l'installation peuvent prendre du temps.", $AppName, 'YesNo', 'Question')
    if ("$a" -ne 'Yes') { return }
    $Ui.BtnWuInstall.IsEnabled = $false
    $Ui.BtnWuAll.IsEnabled = $false
    $Ui.BtnWuSearch.IsEnabled = $false
    $Ui.TxtUpdates.Text = 'Téléchargement et installation en cours… ne pas éteindre le PC.'
    Start-Background -Status 'Installation des mises à jour…' -Arg $ids -Work { Install-WinUpdates -Ids $JobArg } -OnDone {
        param($r)
        $Ui.BtnWuSearch.IsEnabled = $true
        $msg = "$($r.Text)"
        if ($r.Reboot) { $msg += "`n`nUn redémarrage est nécessaire pour terminer." }
        $Ui.TxtUpdates.Text = 'Installation terminée. Relancer la recherche pour actualiser la liste.'
        Set-Status 'Installation des mises à jour terminée.'
        [void][System.Windows.MessageBox]::Show($msg, $AppName)
    }
}
$Ui.BtnWuInstall.Add_Click({ Start-WuInstall @($Ui.GridUpdates.SelectedItems) })
$Ui.BtnWuAll.Add_Click({ Start-WuInstall @($script:Updates) })

function Invoke-WingetUpdate {
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
        [void][System.Windows.MessageBox]::Show("winget n'est pas installé. Installez « App Installer » depuis le Microsoft Store.", $AppName)
        Start-Process 'ms-windows-store://pdp/?productid=9NBLGGH4NNS1'
        return
    }
    Invoke-Repair @{ T = 'Mise à jour des applications (winget)'
        C = "winget upgrade --include-unknown --accept-source-agreements`nWrite-Host ''`nRead-Host 'Appuyez sur Entrée pour TOUT mettre à jour (ou fermez la fenêtre pour annuler)'`nwinget upgrade --all --include-unknown --accept-source-agreements --accept-package-agreements" }
}
$Ui.BtnWinget.Add_Click({ Invoke-WingetUpdate })

function Open-GpuDriverSite {
    $names = if ($script:Inventory) { (@($script:Inventory.Gpus) | ForEach-Object { $_.Name }) -join ' ' } else { (Get-SafeCim Win32_VideoController | ForEach-Object { $_.Name }) -join ' ' }
    $opened = $false
    if ($names -match 'NVIDIA|GeForce|Quadro') { Start-Process 'https://www.nvidia.com/fr-fr/software/nvidia-app/'; $opened = $true }
    if ($names -match 'AMD|Radeon') { Start-Process 'https://www.amd.com/fr/support/download/drivers.html'; $opened = $true }
    if ($names -match 'Intel') { Start-Process 'https://www.intel.fr/content/www/fr/fr/support/detect.html'; $opened = $true }
    if (-not $opened) { Start-Process 'ms-settings:windowsupdate' }
}
$Ui.BtnGpuSite.Add_Click({ Open-GpuDriverSite })

function Open-BoardSite {
    $bb = if ($script:Inventory) { $script:Inventory.Board } else { $null }
    $sys = if ($script:Inventory) { $script:Inventory.System } else { $null }
    $maker = "$($bb.Maker) $($sys.Maker)"
    $q = [uri]::EscapeDataString("$($bb.Maker) $($bb.Product) drivers BIOS support")
    $url = switch -Regex ($maker) {
        'ASUS'            { "https://www.asus.com/fr/support/" }
        'Micro-Star|MSI'  { "https://fr.msi.com/support" }
        'Gigabyte'        { "https://www.gigabyte.com/fr/Support" }
        'ASRock'          { "https://www.asrock.com/support/index.fr.asp" }
        'Dell'            { "https://www.dell.com/support/home/fr-fr" }
        'HP|Hewlett'      { "https://support.hp.com/fr-fr/drivers" }
        'Lenovo'          { "https://pcsupport.lenovo.com/fr/fr" }
        'Acer'            { "https://www.acer.com/fr-fr/support/drivers-and-manuals" }
        default           { "https://www.bing.com/search?q=$q" }
    }
    if ($bb -and $bb.Product) { [System.Windows.Clipboard]::SetText("$($bb.Maker) $($bb.Product)"); Set-Status "Modèle « $($bb.Maker) $($bb.Product) » copié : collez-le dans la recherche du site." }
    Start-Process $url
}
$Ui.BtnBoardSite.Add_Click({ Open-BoardSite })

# Configurateur
$Ui.BtnGenerate.Add_Click({
    $budget = 0
    if (-not [int]::TryParse(($Ui.TxtBudget.Text -replace '[^\d]', ''), [ref]$budget) -or $budget -lt 300) {
        [void][System.Windows.MessageBox]::Show('Indiquer un budget en euros (300 € minimum).', $AppName); return
    }
    $usage = @('Gaming', 'Bureautique', 'Creation', 'Polyvalent')[[math]::Max(0, $Ui.CmbUsage.SelectedIndex)]
    $res = New-Builds -Budget $budget -Usage $usage -Platform $Ui.CmbPlatform.SelectedItem -Format $Ui.CmbFormat.SelectedItem -Wifi ([bool]$Ui.ChkWifi.IsChecked)
    $script:Proposals = @($res.Builds)
    if (-not $script:Proposals.Count) {
        $min = if ($res.MinTotal -lt [double]::MaxValue) { " (minimum estimé avec ces critères : $([int]$res.MinTotal) €)" } else { '' }
        $Ui.CmbProposal.ItemsSource = $null
        $Ui.TxtTotal.Text = "Aucune configuration possible avec ce budget$min."
        $Ui.TxtTotal.Foreground = '#B91C1C'
        return
    }
    $Ui.CmbProposal.ItemsSource = @($script:Proposals | ForEach-Object { '{0}  -  {1:N0} €' -f $_.label, $_.total })
    $Ui.CmbProposal.SelectedIndex = 0
    Set-Status "$($script:Proposals.Count) configuration(s) générée(s) pour $budget €."
})
$Ui.CmbProposal.Add_SelectionChanged({
    $i = $Ui.CmbProposal.SelectedIndex
    if ($i -ge 0 -and $i -lt $script:Proposals.Count) { Set-BuildInCombos $script:Proposals[$i] }
})
$Ui.TxtBudget.Add_TextChanged({ if ($Ui.CmbCpu.SelectedItem) { Update-BuildView } })
$Ui.BtnCopyBuild.Add_Click({
    $b = Get-CurrentBuild
    $lines = foreach ($k in $PartDefs.Keys) {
        $lbl = @{ cpu = 'Processeur'; mb = 'Carte mère'; ram = 'Mémoire'; gpu = 'Carte graphique'; ssd = 'Stockage'; psu = 'Alimentation'; case = 'Boîtier'; cooler = 'Refroidissement' }[$k]
        if ($b[$k]) { '{0,-16}: {1} - {2} €' -f $lbl, $b[$k].name, $b[$k].price }
    }
    $lines += ('Total           : {0:N0} €' -f (Get-BuildTotal $b))
    [System.Windows.Clipboard]::SetText(($lines -join "`r`n"))
    Set-Status 'Liste des composants copiée dans le presse-papiers.'
})
$Ui.BtnOpenDb.Add_Click({ if ($script:DbDirty) { [void](Save-Db) }; if (Test-Path $DbPath) { Start-Process notepad.exe -ArgumentList "`"$DbPath`"" } })

# ===========================================================================
#  ESPACE DISQUE
# ===========================================================================
$script:Disk = $null      # résultat de la dernière analyse : Root, Sizes, Counts, Big
$script:DiskCur = $null   # dossier affiché
$script:DiskLastGrid = $null

$DiskAdvice = @(
    @{ P = '^[A-Z]:\\Windows\.old$'; T = 'Ancienne installation de Windows : à supprimer avec le Nettoyage de disque (« Nettoyer les fichiers système » > « Installation(s) précédente(s) de Windows »).' }
    @{ P = '\\hiberfil\.sys$'; T = 'Fichier de veille prolongée. Pour le supprimer : désactiver la veille prolongée (commande powercfg /h off). Ne pas l''effacer à la main.' }
    @{ P = '\\(pagefile|swapfile)\.sys$'; T = 'Mémoire virtuelle de Windows : ne pas supprimer.' }
    @{ P = '\\Windows\\WinSxS$'; T = 'Composants de Windows : ne pas supprimer. Réduire avec « Nettoyer les anciennes mises à jour » (onglet Réparations).' }
    @{ P = '\\Windows\\SoftwareDistribution$'; T = 'Cache de Windows Update : se vide avec « Réinitialiser Windows Update » (onglet Réparations).' }
    @{ P = '\\Windows\\Installer$'; T = 'Fichiers d''installation des programmes : ne jamais supprimer à la main.' }
    @{ P = '\\Windows$'; T = 'Dossier de Windows : ne rien supprimer à la main. Utiliser l''onglet Réparations (nettoyages).' }
    @{ P = '\\\$Recycle\.Bin$'; T = 'Corbeille : la vider pour récupérer cet espace.' }
    @{ P = '\\System Volume Information$'; T = 'Points de restauration et index : réduire l''espace dans Protection du système (Propriétés système).' }
    @{ P = '\\(Downloads|Téléchargements)$'; T = 'Téléchargements : trier et supprimer les anciens installeurs et fichiers.' }
    @{ P = '\\(AppData\\Local\\Temp|Windows\\Temp)$'; T = 'Fichiers temporaires : « Nettoyer les fichiers temporaires » (onglet Réparations).' }
    @{ P = '\\Program Files( \(x86\))?$'; T = 'Programmes installés : désinstaller ceux qui ne servent plus (onglet Programmes).' }
    @{ P = '\\NVIDIA Corporation\\Installer2$'; T = 'Anciens installeurs de pilotes NVIDIA : supprimables (le pilote actuel n''en a pas besoin).' }
    @{ P = '\\(\.cache|Cache|Code Cache|GPUCache|cache2)$'; T = 'Cache : supprimable, il se recrée au besoin (fermer d''abord le programme concerné).' }
    @{ P = '\\steamapps$'; T = 'Jeux Steam : désinstaller les jeux depuis Steam.' }
    @{ P = '\\(OneDrive[^\\]*)$'; T = 'OneDrive : libérer de l''espace avec « Libérer de l''espace » (clic droit) plutôt que supprimer.' }
    @{ P = '\.(iso|img)$'; T = 'Image disque : souvent un ancien installeur, supprimable si plus utile.' }
    @{ P = '\.(zip|7z|rar)$'; T = 'Archive : supprimable si son contenu a déjà été extrait.' }
)
function Get-DiskAdvice { param([string]$Path) foreach ($a in $DiskAdvice) { if ($Path -match $a.P) { return $a.T } }; '' }

function Test-ProtectedPath {
    param([string]$Path)
    $p = $Path.TrimEnd('\')
    if ($p -match '^[A-Z]:$') { return $true }
    $prot = @($env:windir, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:USERPROFILE, (Split-Path $env:USERPROFILE),
              (Join-Path $env:USERPROFILE 'AppData'), $env:APPDATA, $env:LOCALAPPDATA) | Where-Object { $_ }
    foreach ($x in $prot) { if ($p -ieq $x.TrimEnd('\')) { return $true } }
    if ($p -like "$env:windir\*") { return $true }
    if ($p -like "$env:ProgramFiles\*" -or ($env:ProgramFiles -and ${env:ProgramFiles(x86)} -and $p -like "${env:ProgramFiles(x86)}\*")) { return $true }
    if ($p -match '\\(pagefile|swapfile|hiberfil)\.sys$|\\System Volume Information|\\\$Recycle\.Bin$') { return $true }
    $false
}

function Initialize-DiskTab {
    $items = @(Get-SafeCim Win32_LogicalDisk -Filter 'DriveType=3 OR DriveType=2' | Where-Object { $_.Size } | ForEach-Object {
        "$($_.DeviceID)\  $(if ($_.VolumeName) { $_.VolumeName } else { 'Disque' })  ($(Format-Size $_.FreeSpace) libres sur $(Format-Size $_.Size))" })
    $Ui.CmbDrive.ItemsSource = $items
    $sys = $items | Where-Object { $_ -like "$env:SystemDrive*" } | Select-Object -First 1
    $Ui.CmbDrive.SelectedItem = $(if ($sys) { $sys } else { $items | Select-Object -First 1 })
}

function Start-DiskScan {
    param([string]$Root)
    if (-not $Root -or -not (Test-Path -LiteralPath $Root)) { return }
    foreach ($b in 'BtnDiskScan', 'BtnDiskFolder') { $Ui[$b].IsEnabled = $false }
    $Ui.TxtDiskPath.Text = "Analyse de $Root en cours… (de quelques secondes à quelques minutes pour un disque entier)"
    Start-Background -Status "Analyse de l'espace disque : $Root…" -Arg $Root -Work {
        $sizes = @{}; $counts = @{}
        $big = New-Object System.Collections.Generic.List[object]
        function Measure-Dir([IO.DirectoryInfo]$d) {
            $t = [long]0; $n = 0
            try { foreach ($f in $d.EnumerateFiles()) { $t += $f.Length; $n++; if ($f.Length -ge 100MB) { $big.Add([pscustomobject]@{ Nom = $f.Name; Chemin = $f.FullName; Octets = $f.Length; Dossier = $f.DirectoryName; Taille = (Format-Size $f.Length) }) } } } catch { }
            try {
                foreach ($s in $d.EnumerateDirectories()) {
                    if ($s.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                    $r = Measure-Dir $s; $t += $r[0]; $n += $r[1]
                }
            } catch { }
            $sizes[$d.FullName.TrimEnd('\')] = $t; $counts[$d.FullName.TrimEnd('\')] = $n
            , @($t, $n)
        }
        $root = New-Object IO.DirectoryInfo $JobArg
        [void](Measure-Dir $root)
        [pscustomobject]@{ Root = $root.FullName.TrimEnd('\'); Sizes = $sizes; Counts = $counts
            Big = @($big | Sort-Object Octets -Descending | Select-Object -First 200) }
    } -OnDone {
        param($r)
        foreach ($b in 'BtnDiskScan', 'BtnDiskFolder') { $Ui[$b].IsEnabled = $true }
        if (-not $r) { $Ui.TxtDiskPath.Text = 'Analyse impossible.'; return }
        $script:Disk = $r
        $Ui.GridBigFiles.ItemsSource = @($r.Big)
        Show-DiskFolder $r.Root
        Set-Status "Analyse de l'espace terminée : $(Format-Size $r.Sizes[$r.Root]) dans $($r.Root)."
    }
}

function Show-DiskFolder {
    param([string]$Path)
    if (-not $script:Disk) { return }
    $Path = $Path.TrimEnd('\')
    $script:DiskCur = $Path
    $total = [double]$script:Disk.Sizes[$Path]
    $rows = New-Object System.Collections.ArrayList
    $dir = New-Object IO.DirectoryInfo ($Path + '\')
    try {
        foreach ($s in $dir.EnumerateDirectories()) {
            $k = $s.FullName.TrimEnd('\')
            $sz = if ($script:Disk.Sizes.ContainsKey($k)) { [double]$script:Disk.Sizes[$k] } else { -1 }
            [void]$rows.Add([pscustomobject]@{ Icone = '📁'; Nom = $s.Name; Chemin = $k; Dossier = $true; Octets = $sz
                Taille = $(if ($sz -ge 0) { Format-Size $sz } else { '?' }); Pct = $(if ($total -gt 0 -and $sz -gt 0) { [math]::Round(100 * $sz / $total, 1) } else { 0 })
                Nb = $(if ($script:Disk.Counts.ContainsKey($k)) { $script:Disk.Counts[$k] } else { '' }); Modifie = $s.LastWriteTime.ToString('dd/MM/yyyy')
                Conseil = $(if ($s.Attributes -band [IO.FileAttributes]::ReparsePoint) { 'Lien vers un autre dossier (non compté).' } elseif ($sz -lt 0) { 'Accès refusé ou non analysé.' } else { Get-DiskAdvice $k }) })
        }
    } catch { }
    try {
        foreach ($f in $dir.EnumerateFiles()) {
            [void]$rows.Add([pscustomobject]@{ Icone = '📄'; Nom = $f.Name; Chemin = $f.FullName; Dossier = $false; Octets = [double]$f.Length
                Taille = (Format-Size $f.Length); Pct = $(if ($total -gt 0) { [math]::Round(100 * $f.Length / $total, 1) } else { 0 }); Nb = ''
                Modifie = $f.LastWriteTime.ToString('dd/MM/yyyy'); Conseil = (Get-DiskAdvice $f.FullName) })
        }
    } catch { }
    $Ui.GridDisk.ItemsSource = @($rows | Sort-Object Octets -Descending)
    $Ui.TxtDiskPath.Text = "$Path   —   $(Format-Size $total) ($($script:Disk.Counts[$Path]) fichiers)"
    $Ui.BtnDiskUp.IsEnabled = ($Path -ne $script:Disk.Root -and $Path.Length -gt $script:Disk.Root.Length)
}

function Remove-DiskItems {
    $grid = if ($script:DiskLastGrid) { $script:DiskLastGrid } else { $Ui.GridDisk }
    $sel = @($grid.SelectedItems)
    if (-not $sel.Count) { [void][System.Windows.MessageBox]::Show('Sélectionner d''abord un ou plusieurs dossiers ou fichiers.', $AppName); return }
    $blocked = @($sel | Where-Object { Test-ProtectedPath $_.Chemin })
    if ($blocked.Count) {
        [void][System.Windows.MessageBox]::Show("Suppression bloquée pour protéger Windows et les programmes :`n`n$(($blocked | ForEach-Object { $_.Chemin }) -join "`n")`n`nPour un programme : onglet Programmes > Désinstaller proprement. Pour les fichiers système : onglet Réparations (nettoyages).", $AppName, 'OK', 'Warning'); return
    }
    $sum = ($sel | Measure-Object Octets -Sum).Sum
    $a = [System.Windows.MessageBox]::Show("Mettre à la corbeille $($sel.Count) élément(s) ($(Format-Size $sum)) ?`n`n$(($sel | Select-Object -First 8 | ForEach-Object { $_.Chemin }) -join "`n")$(if ($sel.Count -gt 8) { "`n…" })`n`nSur une clé USB ou un disque sans corbeille, la suppression est définitive.", $AppName, 'YesNo', 'Warning')
    if ("$a" -ne 'Yes') { return }
    Add-Type -AssemblyName Microsoft.VisualBasic
    $ok = 0; $err = @()
    foreach ($it in $sel) {
        try {
            if (Test-Path -LiteralPath $it.Chemin -PathType Container) { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($it.Chemin, 'OnlyErrorDialogs', 'SendToRecycleBin') }
            else { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($it.Chemin, 'OnlyErrorDialogs', 'SendToRecycleBin') }
            $ok++
            # Met à jour les tailles des dossiers parents
            $p = Split-Path $it.Chemin
            while ($p -and $script:Disk.Sizes.ContainsKey($p.TrimEnd('\'))) { $script:Disk.Sizes[$p.TrimEnd('\')] -= [long][math]::Max(0, $it.Octets); $p = Split-Path $p }
            [void]$script:Disk.Sizes.Remove($it.Chemin.TrimEnd('\'))
        } catch { $err += "$($it.Chemin) : $($_.Exception.Message)" }
    }
    $script:Disk.Big = @($script:Disk.Big | Where-Object { Test-Path -LiteralPath $_.Chemin })
    $Ui.GridBigFiles.ItemsSource = @($script:Disk.Big)
    Show-DiskFolder $script:DiskCur
    Set-Status "$ok élément(s) mis à la corbeille."
    if ($err.Count) { [void][System.Windows.MessageBox]::Show("Certains éléments n'ont pas pu être supprimés (fichier ouvert ou accès refusé) :`n`n$($err -join "`n")", $AppName) }
}

$Ui.BtnDiskScan.Add_Click({ $d = "$($Ui.CmbDrive.SelectedItem)"; if ($d) { Start-DiskScan ($d.Substring(0, 3)) } })
$Ui.BtnDiskFolder.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Dossier à analyser'
    if ($dlg.ShowDialog() -eq 'OK') { Start-DiskScan $dlg.SelectedPath }
})
$Ui.BtnDiskUp.Add_Click({ if ($script:DiskCur) { $p = Split-Path $script:DiskCur; if ($p) { Show-DiskFolder $p } } })
$Ui.BtnDiskOpen.Add_Click({
    $it = $(if ($script:DiskLastGrid) { $script:DiskLastGrid.SelectedItem } else { $null })
    if ($it) { Start-Process explorer.exe -ArgumentList "/select,`"$($it.Chemin)`"" } elseif ($script:DiskCur) { Start-Process explorer.exe -ArgumentList "`"$($script:DiskCur)\`"" }
})
$Ui.BtnDiskDelete.Add_Click({ Remove-DiskItems })
$Ui.GridDisk.Add_GotFocus({ $script:DiskLastGrid = $Ui.GridDisk })
$Ui.GridBigFiles.Add_GotFocus({ $script:DiskLastGrid = $Ui.GridBigFiles })
$Ui.GridDisk.Add_MouseDoubleClick({ $it = $Ui.GridDisk.SelectedItem; if ($it -and $it.Dossier -and $it.Octets -ge 0) { Show-DiskFolder $it.Chemin } })
$Ui.GridBigFiles.Add_MouseDoubleClick({ $it = $Ui.GridBigFiles.SelectedItem; if ($it) { Start-Process explorer.exe -ArgumentList "/select,`"$($it.Chemin)`"" } })
Initialize-DiskTab

# ===========================================================================
#  PROGRAMMES : désinstallation propre
# ===========================================================================
$script:Progs = @()
$RegBackupDir = Join-Path $env:LOCALAPPDATA 'PCInspecteur\sauvegardes-registre'

function Get-InstalledPrograms {
    $roots = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
             'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    $seen = @{}
    $list = New-Object System.Collections.ArrayList
    foreach ($root in $roots) {
        foreach ($key in (Get-ChildItem $root -ErrorAction SilentlyContinue)) {
            $k = Get-ItemProperty $key.PSPath -ErrorAction SilentlyContinue
            if (-not $k -or -not $k.DisplayName -or $k.SystemComponent -eq 1 -or $k.ParentKeyName -or "$($k.ReleaseType)" -match 'Update|Hotfix') { continue }
            $id = "$($k.DisplayName)|$($k.DisplayVersion)"
            if ($seen.ContainsKey($id)) { continue }; $seen[$id] = 1
            $date = $null
            if ("$($k.InstallDate)" -match '^(\d{4})(\d{2})(\d{2})$') { try { $date = Get-Date -Year $matches[1] -Month $matches[2] -Day $matches[3] } catch { } }
            $octets = if ($k.EstimatedSize) { [double]$k.EstimatedSize * 1KB } else { 0 }
            $rem = ''
            if (-not $k.UninstallString) { $rem = 'Pas de programme de désinstallation : entrée orpheline (« Chercher les restes » la supprime).' }
            elseif ($k.InstallLocation -and -not (Test-Path -LiteralPath $k.InstallLocation)) { $rem = 'Dossier d''installation introuvable : programme peut-être déjà supprimé à la main.' }
            [void]$list.Add([pscustomobject]@{ Nom = "$($k.DisplayName)".Trim(); Editeur = "$($k.Publisher)".Trim(); Version = $k.DisplayVersion
                Installe = $(if ($date) { $date.ToString('dd/MM/yyyy') } else { '' }); Taille = $(if ($octets) { Format-Size $octets } else { '' }); Octets = $octets
                Emplacement = "$($k.InstallLocation)".Trim('"', ' ', '\'); Desinstall = "$($k.UninstallString)"; Cle = $key.Name; Remarque = $rem
                Msi = ($key.PSChildName -match '^\{[0-9A-F-]{36}\}$' -and "$($k.UninstallString)" -match 'msiexec'); Guid = $key.PSChildName })
        }
    }
    @($list | Sort-Object Nom)
}

function Update-ProgList {
    $script:Progs = @(Get-InstalledPrograms)
    Show-ProgList
}

function Show-ProgList {
    $q = $Ui.TxtProgSearch.Text.Trim()
    $vis = if ($q) { @($script:Progs | Where-Object { $_.Nom -like "*$q*" -or $_.Editeur -like "*$q*" }) } else { $script:Progs }
    $Ui.GridProgs.ItemsSource = $vis
    $Ui.TxtProg.Text = "$(@($script:Progs).Count) programmes installés$(if ($q) { " - $(@($vis).Count) affiché(s)" }) - $(Format-Size (($script:Progs | Measure-Object Octets -Sum).Sum)) au total (taille déclarée par les éditeurs)."
}

function Get-CleanName {
    param([string]$Name)
    $n = $Name -replace '\s*[\(\[][^\)\]]*[\)\]]', ''               # (x64), [version]…
    $n = $n -replace '\s+(v|version\s*)?\d+([\.,]\d+)*.*$', ''       # numéro de version en fin de nom
    $n = $n -replace '\s+(x64|x86|64-bit|32-bit|64 bits|32 bits)$', ''
    $n.Trim(' ', '-', '_', '.')
}

function Get-CleanPublisher {
    param([string]$Pub)
    ($Pub -replace ',?\s+(Inc\.?|Ltd\.?|LLC|GmbH|Corporation|Corp\.?|Co\.?,? ?Ltd\.?|S\.?A\.?S?\.?|B\.V\.|AB|AG|SARL|Limited|Software|Technologies)$', '').Trim(' ', ',', '.')
}

function Find-Leftovers {
    param($P)
    $res = New-Object System.Collections.ArrayList
    $name = Get-CleanName $P.Nom
    $pub = Get-CleanPublisher $P.Editeur
    $never = 'Microsoft', 'Windows', 'Common Files', 'Microsoft Shared', 'Internet Explorer', 'WindowsApps', 'Packages', 'Temp', 'Programs', 'Google', 'Mozilla', 'Intel', 'NVIDIA Corporation', 'AMD', 'Realtek'
    if (-not $name -or $name.Length -lt 3 -or $never -contains $name) { return @() }
    $others = @($script:Progs | Where-Object { $_.Cle -ne $P.Cle -and $_.Emplacement } | ForEach-Object { $_.Emplacement })
    function Add-Folder($path, $why) {
        if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Container)) { return }
        $path = (Resolve-Path -LiteralPath $path).ProviderPath.TrimEnd('\')
        if (Test-ProtectedPath $path) { return }
        if ($res | Where-Object { $_.Chemin -ieq $path }) { return }
        if ($others | Where-Object { $_ -and ($_.TrimEnd('\') -ieq $path -or $_ -like "$path\*") }) { return }   # utilisé par un autre programme
        $sz = 0; try { $sz = (Get-ChildItem -LiteralPath $path -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum } catch { }
        [void]$res.Add([pscustomobject]@{ Type = 'Dossier'; Chemin = $path; Detail = "$why - $(Format-Size $sz)" })
    }
    function Add-Key($path, $why) {
        if (-not (Test-Path -LiteralPath $path)) { return }
        if ($res | Where-Object { $_.Chemin -ieq $path }) { return }
        [void]$res.Add([pscustomobject]@{ Type = 'Registre'; Chemin = $path; Detail = $why })
    }
    if ($P.Emplacement) { Add-Folder $P.Emplacement 'dossier d''installation' }
    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:APPDATA, $env:LOCALAPPDATA, (Join-Path $env:LOCALAPPDATA 'Programs')) | Where-Object { $_ } | Select-Object -Unique
    $names = @($name, ($name -replace '\s', '')) | Select-Object -Unique
    foreach ($r in $roots) {
        foreach ($n in $names) {
            Add-Folder (Join-Path $r $n) 'données du programme'
            if ($pub -and $pub.Length -ge 3 -and $never -notcontains $pub) {
                Add-Folder (Join-Path (Join-Path $r $pub) $n) 'données du programme (dossier de l''éditeur)'
                # Dossier de l'éditeur s'il ne contient plus que ce programme
                $pd = Join-Path $r $pub
                if (Test-Path -LiteralPath $pd) {
                    $kids = @(Get-ChildItem -LiteralPath $pd -Force -ErrorAction SilentlyContinue)
                    if ($kids.Count -le 1 -and (-not $kids.Count -or $kids[0].Name -ieq $n)) { Add-Folder $pd 'dossier de l''éditeur (vide une fois le programme retiré)' }
                }
            }
        }
    }
    # Raccourcis du menu Démarrer
    foreach ($sm in @((Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'), (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'))) {
        foreach ($n in $names) {
            Add-Folder (Join-Path $sm $n) 'raccourcis du menu Démarrer'
            $lnk = Join-Path $sm "$n.lnk"
            if (Test-Path -LiteralPath $lnk) { [void]$res.Add([pscustomobject]@{ Type = 'Raccourci'; Chemin = $lnk; Detail = 'raccourci du menu Démarrer' }) }
        }
    }
    $desk = Join-Path ([Environment]::GetFolderPath('Desktop')) "$name.lnk"
    if (Test-Path -LiteralPath $desk) { [void]$res.Add([pscustomobject]@{ Type = 'Raccourci'; Chemin = $desk; Detail = 'raccourci du Bureau' }) }
    $pubDesk = Join-Path $env:PUBLIC "Desktop\$name.lnk"
    if (Test-Path -LiteralPath $pubDesk) { [void]$res.Add([pscustomobject]@{ Type = 'Raccourci'; Chemin = $pubDesk; Detail = 'raccourci du Bureau (tous les utilisateurs)' }) }
    # Registre
    foreach ($hive in 'HKCU:\Software', 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node') {
        foreach ($n in $names) {
            Add-Key "$hive\$n" 'réglages du programme'
            if ($pub -and $pub.Length -ge 3 -and $never -notcontains $pub) { Add-Key "$hive\$pub\$n" 'réglages du programme' }
        }
    }
    # Entrée de désinstallation restée en place
    $uk = 'Registry::' + $P.Cle
    if (Test-Path -LiteralPath $uk) { Add-Key $uk 'entrée « Programmes installés » restée en place' }
    @($res)
}

function Show-LeftoversDialog {
    param($P, $Items)
    $w = New-Object System.Windows.Window
    $w.Title = "Restes de « $($P.Nom) »"; $w.Width = 820; $w.Height = 560; $w.Owner = $Window; $w.WindowStartupLocation = 'CenterOwner'
    $w.FontFamily = 'Segoe UI'; $w.FontSize = 13; try { $w.Icon = $Window.Icon } catch { }
    $dp = New-Object System.Windows.Controls.DockPanel; $dp.Margin = '14'
    $t = New-Object System.Windows.Controls.TextBlock; $t.TextWrapping = 'Wrap'; $t.Margin = '0,0,0,10'
    $t.Text = "$($Items.Count) reste(s) trouvé(s). Décocher ce qu'il faut garder. Les dossiers et raccourcis vont à la corbeille ; les clés de registre sont sauvegardées dans $RegBackupDir avant suppression (double-cliquer sur le fichier .reg pour les restaurer)."
    [System.Windows.Controls.DockPanel]::SetDock($t, 'Top'); [void]$dp.Children.Add($t)
    $bp = New-Object System.Windows.Controls.WrapPanel; $bp.HorizontalAlignment = 'Right'
    [System.Windows.Controls.DockPanel]::SetDock($bp, 'Bottom')
    $bDel = New-Object System.Windows.Controls.Button; $bDel.Content = 'Supprimer la sélection'; $bDel.Background = '#B91C1C'; $bDel.Foreground = 'White'; $bDel.Padding = '14,6'; $bDel.Margin = '4'
    $bCancel = New-Object System.Windows.Controls.Button; $bCancel.Content = 'Ne rien supprimer'; $bCancel.Background = '#64748B'; $bCancel.Foreground = 'White'; $bCancel.Padding = '14,6'; $bCancel.Margin = '4'
    [void]$bp.Children.Add($bDel); [void]$bp.Children.Add($bCancel); [void]$dp.Children.Add($bp)
    $sv = New-Object System.Windows.Controls.ScrollViewer; $sv.VerticalScrollBarVisibility = 'Auto'
    $sp = New-Object System.Windows.Controls.StackPanel
    $checks = New-Object System.Collections.ArrayList
    foreach ($it in $Items) {
        $cb = New-Object System.Windows.Controls.CheckBox; $cb.IsChecked = $true; $cb.Margin = '0,3'; $cb.Tag = $it
        $tb = New-Object System.Windows.Controls.TextBlock; $tb.TextWrapping = 'Wrap'
        $tb.Text = "[$($it.Type)] $($it.Chemin)`n      $($it.Detail)"
        $cb.Content = $tb
        [void]$sp.Children.Add($cb); [void]$checks.Add($cb)
    }
    $sv.Content = $sp; [void]$dp.Children.Add($sv)
    $w.Content = $dp
    $script:LeftCtx = @{ W = $w; Checks = $checks; P = $P }
    $bCancel.Add_Click({ $script:LeftCtx.W.Close() })
    $bDel.Add_Click({
        $ctx = $script:LeftCtx
        $sel = @($ctx.Checks | Where-Object { $_.IsChecked } | ForEach-Object { $_.Tag })
        $ctx.W.Close()
        Remove-Leftovers $ctx.P $sel
    })
    [void]$w.ShowDialog()
}

function Remove-Leftovers {
    param($P, $Items)
    if (-not @($Items).Count) { return }
    Add-Type -AssemblyName Microsoft.VisualBasic
    New-Item -ItemType Directory -Path $RegBackupDir -Force | Out-Null
    $ok = 0; $err = @()
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $safe = ($P.Nom -replace '[^\w\-]', '_')
    $i = 0
    foreach ($it in $Items) {
        try {
            switch ($it.Type) {
                'Registre' {
                    $i++
                    $regPath = ($it.Chemin -replace '^Registry::', '' -replace '^HKCU:\\', 'HKEY_CURRENT_USER\' -replace '^HKLM:\\', 'HKEY_LOCAL_MACHINE\')
                    $bak = Join-Path $RegBackupDir "$stamp-$safe-$i.reg"
                    $pr = Start-Process reg.exe -ArgumentList "export `"$regPath`" `"$bak`" /y" -Wait -PassThru -WindowStyle Hidden
                    if ($pr.ExitCode -ne 0) { throw 'sauvegarde impossible, clé non supprimée' }
                    Remove-Item -LiteralPath $it.Chemin -Recurse -Force -ErrorAction Stop
                }
                'Dossier' { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($it.Chemin, 'OnlyErrorDialogs', 'SendToRecycleBin') }
                default { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($it.Chemin, 'OnlyErrorDialogs', 'SendToRecycleBin') }
            }
            $ok++
        } catch { $err += "$($it.Chemin) : $($_.Exception.Message)" }
    }
    Update-ProgList
    $m = "$ok reste(s) supprimé(s)."
    if ($err.Count) { $m += "`n`nNon supprimés (fichier en cours d'utilisation ? redémarrer puis réessayer) :`n$($err -join "`n")" }
    [void][System.Windows.MessageBox]::Show($m, $AppName)
    Set-Status "« $($P.Nom) » : $ok reste(s) supprimé(s)."
}

function Start-LeftoverSearch {
    param($P)
    Set-Status "Recherche des restes de « $($P.Nom) »…"
    $items = @(Find-Leftovers $P)
    if (-not $items.Count) { [void][System.Windows.MessageBox]::Show("Aucun reste trouvé pour « $($P.Nom) ».", $AppName); Set-Status 'Aucun reste trouvé.'; return }
    Show-LeftoversDialog $P $items
}

function Start-ProgramUninstall {
    $p = $Ui.GridProgs.SelectedItem
    if (-not $p) { [void][System.Windows.MessageBox]::Show('Sélectionner d''abord un programme dans la liste.', $AppName); return }
    if (-not $p.Desinstall) { Start-LeftoverSearch $p; return }
    $a = [System.Windows.MessageBox]::Show("Désinstaller « $($p.Nom) » ?`n`n1. Un point de restauration est créé.`n2. Le programme de désinstallation de l'éditeur s'ouvre : suivez ses étapes.`n3. PC Inspecteur cherche ensuite les restes (dossiers, raccourcis, registre) et vous propose de les supprimer.", $AppName, 'YesNo', 'Question')
    if ("$a" -ne 'Yes') { return }
    if ($p.Msi) { $exe = 'msiexec.exe'; $args2 = "/x $($p.Guid)" } else { $parts = Split-CommandLine $p.Desinstall; $exe = $parts[0]; $args2 = $parts[1] }
    $Ui.BtnProgUninstall.IsEnabled = $false
    $script:UninstallTarget = $p
    Start-Background -Status "Désinstallation de « $($p.Nom) » : point de restauration puis programme de l'éditeur…" -Arg @{ Exe = $exe; Args = $args2; Key = $p.Cle; Name = $p.Nom } -Work {
        try { Checkpoint-Computer -Description "PC Inspecteur - avant désinstallation de $($JobArg.Name)" -RestorePointType APPLICATION_UNINSTALL -ErrorAction Stop } catch { }
        $err = $null
        try {
            $sp = @{ FilePath = $JobArg.Exe; Wait = $true; PassThru = $true; ErrorAction = 'Stop' }
            if ($JobArg.Args) { $sp.ArgumentList = $JobArg.Args }
            [void](Start-Process @sp)
        } catch { $err = $_.Exception.Message }
        # Certains désinstalleurs se relancent depuis le dossier temporaire : on attend que l'entrée disparaisse (60 s max)
        $gone = $false
        for ($i = 0; $i -lt 30; $i++) { if (-not (Test-Path -LiteralPath ('Registry::' + $JobArg.Key))) { $gone = $true; break }; Start-Sleep -Seconds 2 }
        [pscustomobject]@{ Gone = $gone; Error = $err }
    } -OnDone {
        param($r)
        $Ui.BtnProgUninstall.IsEnabled = $true
        $p = $script:UninstallTarget
        if ($r -and $r.Error) { [void][System.Windows.MessageBox]::Show("Le programme de désinstallation n'a pas pu être lancé :`n$($r.Error)`n`nVous pouvez utiliser « Chercher les restes » pour le retirer à la main.", $AppName) }
        if ($r -and -not $r.Gone) {
            $a = [System.Windows.MessageBox]::Show("La désinstallation de « $($p.Nom) » est-elle terminée ?`n`nOui : rechercher les restes maintenant.`nNon : terminer la désinstallation, puis cliquer sur « Chercher les restes ».", $AppName, 'YesNo', 'Question')
            if ("$a" -ne 'Yes') { Update-ProgList; return }
        }
        Update-ProgList
        Start-LeftoverSearch $p
    }
}

$Ui.BtnProgList.Add_Click({ Update-ProgList })
$Ui.TxtProgSearch.Add_TextChanged({ Show-ProgList })
$Ui.BtnProgUninstall.Add_Click({ Start-ProgramUninstall })
$Ui.BtnProgLeftovers.Add_Click({ $p = $Ui.GridProgs.SelectedItem; if ($p) { Start-LeftoverSearch $p } else { [void][System.Windows.MessageBox]::Show('Sélectionner d''abord un programme.', $AppName) } })
$Ui.BtnProgSettings.Add_Click({ Start-Process 'ms-settings:appsfeatures' })
$Ui.GridProgs.Add_MouseDoubleClick({ Start-ProgramUninstall })

# ===========================================================================
#  SÉCURITÉ : antivirus Microsoft Defender (base de signatures en ligne) et points suspects
# ===========================================================================
$script:SecStatus = $null

function Show-SecurityState {
    param($s, $threats)
    $script:SecStatus = $s
    $L = New-Object System.Collections.Generic.List[string]
    $bad = $false; $warn = $false
    if ($s.Error -and -not $s.SigVer) {
        $L.Add("Microsoft Defender n'est pas disponible ($($s.Error)).")
        if ($s.Others.Count) { $L.Add("Antivirus installé : $($s.Others -join ', '). Lancer les analyses depuis cet antivirus, ou utiliser Microsoft Safety Scanner (bouton ci-dessous, indépendant de l'antivirus installé).") } else { $L.Add('⛔ Aucun antivirus détecté : réactiver Microsoft Defender dans Sécurité Windows.'); $bad = $true }
    } else {
        if ($s.Mode -match 'Passive|Passif|SxS') { $L.Add("Microsoft Defender est en mode passif : l'antivirus principal est $(if ($s.Others.Count) { $s.Others -join ', ' } else { 'un autre produit' }). Les analyses ci-dessous peuvent ne pas fonctionner : utiliser votre antivirus ou Microsoft Safety Scanner.") }
        elseif ($s.RealTime) { $L.Add('✔ Microsoft Defender actif, protection en temps réel activée.') }
        else { $L.Add('⛔ Protection en temps réel DÉSACTIVÉE : la réactiver dans Sécurité Windows > Protection contre les virus et menaces.'); $bad = $true }
        if ($s.SigDate) {
            $age = ((Get-Date) - $s.SigDate).TotalDays
            $txt = "Base de signatures : version $($s.SigVer) du $($s.SigDate.ToString('dd/MM/yyyy HH:mm'))"
            if ($age -gt 3) { $L.Add("⚠ $txt : plus de $([int]$age) jours, cliquer sur « Mettre à jour la base antivirus »."); $warn = $true } else { $L.Add("✔ $txt (à jour).") }
        }
        if ($s.Pua -eq 1) { $L.Add('✔ Blocage des logiciels potentiellement indésirables (adwares, barres d''outils…) activé.') }
        elseif ($null -ne $s.Pua) { $L.Add('⚠ Blocage des adwares et logiciels indésirables (PUA) désactivé : cliquer sur « Bloquer les adwares (PUA) ».'); $warn = $true }
        if ($s.FullEnd) { $L.Add("Dernière analyse complète : $($s.FullEnd.ToString('dd/MM/yyyy'))$(if ($s.QuickEnd) { " · dernière analyse rapide : $($s.QuickEnd.ToString('dd/MM/yyyy'))" }).") }
        elseif ($s.QuickEnd) { $L.Add("Dernière analyse rapide : $($s.QuickEnd.ToString('dd/MM/yyyy')) · aucune analyse complète enregistrée.") }
    }
    $Ui.TxtSecStatus.Text = $L -join "`n"
    $Ui.TxtSecStatus.Foreground = if ($bad) { '#B91C1C' } elseif ($warn) { '#B45309' } else { '#15803D' }
    if ($null -ne $threats) {
        $Ui.GridThreats.ItemsSource = @($threats)
        $act = @($threats | Where-Object { $_.Gravite -eq 'Critique' }).Count
        $Ui.TxtThreats.Text = if (@($threats).Count -eq 0) { '✔ Aucune menace détectée ces 90 derniers jours.' } elseif ($act) { "⛔ $act menace(s) active(s) : cliquer sur « Supprimer les menaces actives »." } else { "$(@($threats).Count) menace(s) détectée(s) ces 90 derniers jours, toutes traitées (quarantaine ou suppression)." }
        $Ui.TxtThreats.Foreground = if ($act) { '#B91C1C' } else { '#15803D' }
    }
}

function Start-SecurityStatus {
    Start-Background -Status '' -Work { [pscustomobject]@{ S = (Get-SecurityState); T = (Get-ThreatList) } } -OnDone { param($r) if ($r) { Show-SecurityState $r.S $r.T } }
}

function Start-DefenderAction {
    param([string]$Label, [hashtable]$Arg, [string]$Done)
    foreach ($b in 'BtnSecUpdate', 'BtnSecQuick', 'BtnSecFull', 'BtnSecFolder') { $Ui[$b].IsEnabled = $false }
    $Ui.TxtThreats.Text = "$Label en cours… (le logiciel reste utilisable)"
    $script:DefDone = $Done
    Start-Background -Status "$Label en cours…" -Arg $Arg -Work {
        $err = $null
        try {
            switch ($JobArg.Op) {
                'update' { Update-MpSignature -ErrorAction Stop }
                'scan'   { if ($JobArg.Path) { Start-MpScan -ScanType CustomScan -ScanPath $JobArg.Path -ErrorAction Stop } else { Start-MpScan -ScanType $JobArg.Type -ErrorAction Stop } }
                'remove' { Remove-MpThreat -ErrorAction Stop }
            }
        } catch { $err = $_.Exception.Message }
        [pscustomobject]@{ Error = $err; S = (Get-SecurityState); T = (Get-ThreatList) }
    } -OnDone {
        param($r)
        foreach ($b in 'BtnSecUpdate', 'BtnSecQuick', 'BtnSecFull', 'BtnSecFolder') { $Ui[$b].IsEnabled = $true }
        if (-not $r) { return }
        Show-SecurityState $r.S $r.T
        if ($r.Error) {
            [void][System.Windows.MessageBox]::Show("L'opération n'a pas abouti :`n$($r.Error)`n`nSi un autre antivirus est installé, Microsoft Defender est désactivé : utiliser cet antivirus ou Microsoft Safety Scanner.", $AppName, 'OK', 'Warning')
            Set-Status 'Opération antivirus en échec.'
        } else {
            Set-Status $script:DefDone
            $act = @($r.T | Where-Object { $_.Gravite -eq 'Critique' }).Count
            if ($script:DefDone -like 'Analyse*') { [void][System.Windows.MessageBox]::Show($(if ($act) { "$($script:DefDone)`n`n⛔ $act menace(s) active(s) : cliquer sur « Supprimer les menaces actives »." } else { "$($script:DefDone)`n`n✔ Aucune menace active." }), $AppName) }
        }
    }
}

$Ui.BtnSecUpdate.Add_Click({ Start-DefenderAction 'Mise à jour de la base antivirus (téléchargement depuis Microsoft)' @{ Op = 'update' } 'Base antivirus mise à jour.' })
$Ui.BtnSecQuick.Add_Click({ Start-DefenderAction 'Analyse rapide (5 à 15 min)' @{ Op = 'scan'; Type = 'QuickScan' } 'Analyse rapide terminée.' })
$Ui.BtnSecFull.Add_Click({
    $a = [System.Windows.MessageBox]::Show("L'analyse complète examine tous les fichiers : elle peut durer de 30 minutes à plusieurs heures. Le PC reste utilisable mais peut être ralenti.`n`nLancer l'analyse complète ?", $AppName, 'YesNo', 'Question')
    if ("$a" -eq 'Yes') { Start-DefenderAction 'Analyse complète' @{ Op = 'scan'; Type = 'FullScan' } 'Analyse complète terminée.' }
})
$Ui.BtnSecFolder.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Dossier ou clé USB à analyser'
    if ($dlg.ShowDialog() -eq 'OK') { Start-DefenderAction "Analyse de $($dlg.SelectedPath)" @{ Op = 'scan'; Path = $dlg.SelectedPath } "Analyse de $($dlg.SelectedPath) terminée." }
})
$Ui.BtnThreatRemove.Add_Click({ Start-DefenderAction 'Suppression des menaces' @{ Op = 'remove' } 'Menaces actives traitées.' })
$Ui.BtnSecOffline.Add_Click({
    $a = [System.Windows.MessageBox]::Show("L'analyse hors ligne redémarre le PC dans un environnement spécial pour trouver les malwares qui se cachent quand Windows tourne (rootkits). Elle dure environ 15 minutes, puis Windows redémarre normalement.`n`nEnregistrez votre travail. Redémarrer maintenant pour l'analyse hors ligne ?", $AppName, 'YesNo', 'Warning')
    if ("$a" -eq 'Yes') { try { Start-MpWDOScan -ErrorAction Stop } catch { [void][System.Windows.MessageBox]::Show("Impossible de lancer l'analyse hors ligne :`n$($_.Exception.Message)", $AppName) } }
})
$Ui.BtnSecPua.Add_Click({
    try { Set-MpPreference -PUAProtection Enabled -ErrorAction Stop; Set-Status 'Blocage des adwares et logiciels indésirables activé.'; Start-SecurityStatus }
    catch { [void][System.Windows.MessageBox]::Show("Activation impossible (droits administrateur, autre antivirus ou réglage géré par une organisation) :`n$($_.Exception.Message)", $AppName) }
})
$Ui.BtnSecWin.Add_Click({ Start-Process 'windowsdefender://threat' })
$Ui.BtnSecMsert.Add_Click({
    $a = [System.Windows.MessageBox]::Show("Microsoft Safety Scanner est le scanner gratuit de Microsoft, avec une base de signatures du jour. Il fonctionne même si un autre antivirus est installé.`n`nTéléchargement d'environ 200 Mo depuis le site de Microsoft, puis lancement. Continuer ?", $AppName, 'YesNo', 'Question')
    if ("$a" -ne 'Yes') { return }
    $out = Join-Path $env:LOCALAPPDATA 'PCInspecteur\msert.exe'
    $url = if ([Environment]::Is64BitOperatingSystem) { 'https://go.microsoft.com/fwlink/?LinkId=212732' } else { 'https://go.microsoft.com/fwlink/?LinkId=212733' }
    $Ui.BtnSecMsert.IsEnabled = $false
    Start-Background -Status 'Téléchargement de Microsoft Safety Scanner (environ 200 Mo)…' -Arg @{ Url = $url; Out = $out } -Work {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -Uri $JobArg.Url -OutFile $JobArg.Out -UseBasicParsing -TimeoutSec 1800
            $sig = Get-AuthenticodeSignature $JobArg.Out
            if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') { Remove-Item $JobArg.Out -Force; return [pscustomobject]@{ Ok = $false; Error = 'Signature Microsoft invalide : fichier supprimé par sécurité.' } }
            [pscustomobject]@{ Ok = $true }
        } catch { [pscustomobject]@{ Ok = $false; Error = $_.Exception.Message } }
    } -OnDone {
        param($r)
        $Ui.BtnSecMsert.IsEnabled = $true
        if ($r -and $r.Ok) { Start-Process (Join-Path $env:LOCALAPPDATA 'PCInspecteur\msert.exe'); Set-Status 'Microsoft Safety Scanner lancé : choisir « Analyse rapide » ou « Analyse complète ».' }
        else { [void][System.Windows.MessageBox]::Show("Téléchargement impossible :`n$(if ($r) { $r.Error })", $AppName) }
    }
})

# ---------------------------------------------------------------- Points suspects
function Start-SuspectScan {
    $Ui.BtnSusScan.IsEnabled = $false
    $Ui.TxtSuspects.Text = 'Recherche des points suspects… (vérification des signatures numériques, 10 à 60 s)'
    Start-Background -Status 'Recherche des points suspects…' -Work {
        ,@(Get-SuspectReport)
    } -OnDone {
        param($r)
        $Ui.BtnSusScan.IsEnabled = $true
        $script:Suspects = @($r | Where-Object { $_ })
        $Ui.GridSuspects.ItemsSource = $script:Suspects
        $c = @($script:Suspects | Where-Object { $_.Gravite -eq 'Critique' }).Count
        $w = @($script:Suspects | Where-Object { $_.Gravite -eq 'Avertissement' }).Count
        $Ui.TxtSuspects.Text = if (-not $script:Suspects.Count) { '✔ Aucun point suspect : démarrage, tâches planifiées, navigateurs, hosts, proxy et exclusions antivirus sont propres.' } else { "$c point(s) très suspect(s), $w à vérifier. Sélectionner une ligne puis « Vérifier sur VirusTotal » ou « Désactiver / corriger la sélection »." }
        $Ui.TxtSuspects.Foreground = if ($c) { '#B91C1C' } elseif ($w) { '#B45309' } else { '#15803D' }
        Set-Status 'Recherche des points suspects terminée.'
    }
}

function Disable-Suspect {
    $sel = @($Ui.GridSuspects.SelectedItems)
    if (-not $sel.Count) { [void][System.Windows.MessageBox]::Show('Sélectionner d''abord une ou plusieurs lignes.', $AppName); return }
    $a = [System.Windows.MessageBox]::Show("Désactiver ou corriger $($sel.Count) élément(s) ?`n`n$(($sel | ForEach-Object { "- [$($_.Type)] $($_.Element)" }) -join "`n")`n`nTout est sauvegardé avant modification (registre en .reg, raccourcis déplacés, tâches seulement désactivées) : on peut revenir en arrière.", $AppName, 'YesNo', 'Warning')
    if ("$a" -ne 'Yes') { return }
    New-Item -ItemType Directory -Path $RegBackupDir -Force | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'; $i = 0; $ok = 0; $err = @()
    function Backup-Key($psPath) {
        $script:BkI++
        $regPath = ($psPath -replace '^HKCU:\\?', 'HKEY_CURRENT_USER\' -replace '^HKLM:\\?', 'HKEY_LOCAL_MACHINE\')
        $bak = Join-Path $RegBackupDir "$stamp-securite-$($script:BkI).reg"
        $pr = Start-Process reg.exe -ArgumentList "export `"$regPath`" `"$bak`" /y" -Wait -PassThru -WindowStyle Hidden
        if ($pr.ExitCode -ne 0) { throw 'sauvegarde du registre impossible, rien n''a été modifié' }
    }
    $script:BkI = 0
    foreach ($s in $sel) {
        try {
            switch ($s.Action) {
                'runkey' { Backup-Key $s.Data.Key; Remove-ItemProperty -Path $s.Data.Key -Name $s.Data.Name -ErrorAction Stop }
                'startup' {
                    $dst = Join-Path $env:LOCALAPPDATA 'PCInspecteur\demarrage-desactive'
                    New-Item -ItemType Directory -Path $dst -Force | Out-Null
                    Move-Item -LiteralPath $s.Data.File -Destination $dst -Force -ErrorAction Stop
                }
                'task' { Disable-ScheduledTask -TaskPath $s.Data.Path -TaskName $s.Data.Name -ErrorAction Stop | Out-Null }
                'hosts' {
                    $h = Join-Path $env:windir 'System32\drivers\etc\hosts'
                    Copy-Item $h (Join-Path $env:LOCALAPPDATA "PCInspecteur\hosts-$stamp.bak") -Force
                    Set-Content -Path $h -Value "# Fichier hosts par défaut (restauré par PC Inspecteur)`r`n# 127.0.0.1       localhost`r`n# ::1             localhost" -Encoding ASCII -ErrorAction Stop
                    ipconfig /flushdns | Out-Null
                }
                'proxy' {
                    Backup-Key 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
                    Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -Name ProxyEnable -Value 0 -ErrorAction Stop
                    Remove-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -Name AutoConfigURL -ErrorAction SilentlyContinue
                }
                'policy' { Backup-Key $s.Data.Key; Remove-Item -Path $s.Data.Key -Recurse -Force -ErrorAction Stop }
                'exclusion' {
                    switch ($s.Data.Kind) { 'Path' { Remove-MpPreference -ExclusionPath $s.Data.Value -ErrorAction Stop } 'Process' { Remove-MpPreference -ExclusionProcess $s.Data.Value -ErrorAction Stop } 'Extension' { Remove-MpPreference -ExclusionExtension $s.Data.Value -ErrorAction Stop } }
                }
            }
            $ok++
        } catch { $err += "$($s.Element) : $($_.Exception.Message)" }
    }
    $m = "$ok élément(s) désactivé(s) ou corrigé(s). Sauvegardes : $RegBackupDir (registre) et $(Join-Path $env:LOCALAPPDATA 'PCInspecteur') (hosts, raccourcis)."
    if ($err.Count) { $m += "`n`nÉchecs :`n$($err -join "`n")" }
    $m += "`n`nConseil : lancer ensuite une analyse rapide de l'antivirus."
    [void][System.Windows.MessageBox]::Show($m, $AppName)
    Start-SuspectScan
}

$Ui.BtnSusScan.Add_Click({ Start-SuspectScan })
$Ui.BtnSusDisable.Add_Click({ Disable-Suspect })
$Ui.BtnSusOpen.Add_Click({ $s = $Ui.GridSuspects.SelectedItem; if ($s -and $s.Fichier -and (Test-Path -LiteralPath $s.Fichier)) { Start-Process explorer.exe -ArgumentList "/select,`"$($s.Fichier)`"" } elseif ($s -and $s.Data.Key) { Set-Status "Emplacement dans le registre : $($s.Data.Key)" } })
$Ui.BtnSusVT.Add_Click({
    $s = $Ui.GridSuspects.SelectedItem
    if (-not $s -or -not $s.Fichier -or -not (Test-Path -LiteralPath $s.Fichier -PathType Leaf)) { [void][System.Windows.MessageBox]::Show('Sélectionner une ligne qui désigne un fichier existant.', $AppName); return }
    # Seule l'empreinte SHA-256 est envoyée (pas le fichier) : VirusTotal compare avec plus de 70 antivirus
    $h = (Get-FileHash -LiteralPath $s.Fichier -Algorithm SHA256).Hash
    Start-Process "https://www.virustotal.com/gui/file/$h"
    Set-Status "Empreinte de $($s.Fichier) envoyée à VirusTotal. « Item not found » = fichier inconnu de VirusTotal (ni sain ni malveillant connu)."
})
$Ui.BtnSusWeb.Add_Click({ $s = $Ui.GridSuspects.SelectedItem; if ($s) { $n = if ($s.Fichier) { Split-Path $s.Fichier -Leaf } else { $s.Element }; Start-Process ('https://www.bing.com/search?q=' + [uri]::EscapeDataString("$n malware ou sûr")) } })


# ---------------------------------------------------------------- Assistant Claude
# Deux modes : compte Claude (gratuit ou Pro) dans le navigateur, ou clé API Anthropic (réponses dans le logiciel).
# Clé chiffrée par Windows (DPAPI) : lisible seulement par cet utilisateur sur ce PC, donc rangée sur le PC et pas sur la clé USB
$ClaudeKeyDir = Join-Path $env:LOCALAPPDATA 'PCInspecteur'
if (-not (Test-Path $ClaudeKeyDir)) { New-Item -ItemType Directory -Path $ClaudeKeyDir -Force | Out-Null }
$ClaudeKeyPath = Join-Path $ClaudeKeyDir 'claude-cle.dat'
$ClaudeModel = 'claude-opus-5-5'
$script:ClaudeHistory = New-Object System.Collections.ArrayList

function Get-ClaudeKey {
    if (-not (Test-Path $ClaudeKeyPath)) { return $null }
    try {
        $sec = Get-Content $ClaudeKeyPath -Raw | ConvertTo-SecureString
        [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
    } catch { $null }
}

function Set-ClaudeKey {
    param([string]$Key)
    if ($Key) { ConvertTo-SecureString $Key.Trim() -AsPlainText -Force | ConvertFrom-SecureString | Set-Content $ClaudeKeyPath -Encoding ASCII }
    elseif (Test-Path $ClaudeKeyPath) { Remove-Item $ClaudeKeyPath -Force }
}

function Get-DiagnosticContext {
    $L = New-Object System.Collections.Generic.List[string]
    $inv = $script:Inventory
    if ($inv) {
        $L.Add("PC : $($inv.System.Maker) $($inv.System.Model) - Windows : $($inv.OS.Caption) $($inv.OS.Version)")
        $L.Add("Processeur : $($inv.Cpu.Name)")
        $L.Add("Carte mère : $($inv.Board.Maker) $($inv.Board.Product) - BIOS $($inv.BIOS.Version)")
        $L.Add("RAM : $($inv.RamTotalGB) Go ($(@($inv.RamModules).Count) barrette(s))")
        foreach ($g in @($inv.Gpus)) { $L.Add("Carte graphique : $($g.Name) (pilote $($g.DriverVersion))") }
        foreach ($d in @($inv.Disks)) { $L.Add("Disque : $($d.Name) $($d.SizeGB) Go $($d.Media) - santé : $($d.Health)") }
        $L.Add("Firmware : $($inv.Firmware), Secure Boot : $($inv.SecureBoot), TPM : $($inv.TpmVersion)")
    }
    $add = {
        param($title, $rows, $fmt)
        $bad = @($rows | Where-Object { $_ -and $_.Gravite -in 'Critique', 'Avertissement' } | Select-Object -First 15)
        if ($bad.Count) { $L.Add(''); $L.Add("$title :"); foreach ($r in $bad) { $L.Add('- [' + $r.Gravite + '] ' + (& $fmt $r)) } }
    }
    & $add 'Santé des composants' $script:Health { param($r) "$($r.Composant) : $($r.Details)" }
    & $add 'Défauts de compatibilité' $script:Issues { param($r) "$($r.Categorie) : $($r.Probleme)" }
    if ($script:Logs) { & $add "Journaux Windows ($($script:Logs.Days) j)" $script:Logs.Rows { param($r) "$($r.Source) ID $($r.Id) (x$($r.Nombre)) : $($r.Diagnostic)" } }
    & $add 'Pilotes' $script:Drivers { param($r) "$($r.Peripherique) : $($r.Remarque)" }
    $txt = $L -join "`n"
    if (-not $txt) { $txt = "(l'analyse du PC n'est pas encore terminée)" }
    $txt
}

function New-ClaudePrompt {
    param([string]$Question, [switch]$WithContext)
    $p = "Tu es un technicien informatique expert. Réponds en français, simplement, avec des étapes numérotées et concrètes, pour un utilisateur de Windows.`n"
    if ($WithContext) { $p += "`nDiagnostic de mon PC (outil PC Inspecteur) :`n" + (Get-DiagnosticContext) + "`n" }
    $p + "`nMa question : $Question"
}

[xml]$ClaudeXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Assistant Claude" Width="760" Height="680" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" FontSize="13" Background="White">
  <DockPanel Margin="14">
    <StackPanel DockPanel.Dock="Top">
      <TextBlock Text="Assistant Claude" FontSize="19" FontWeight="SemiBold"/>
      <TextBlock TextWrapping="Wrap" Foreground="#475569" Margin="0,4,0,8"
        Text="Posez une question sur votre PC : le diagnostic de PC Inspecteur (composants, défauts, journaux, pilotes) peut être joint automatiquement pour une réponse adaptée."/>
      <WrapPanel>
        <RadioButton x:Name="RbWeb" GroupName="Mode" IsChecked="True" Margin="0,0,16,4" Content="Mon compte Claude, gratuit ou Pro (navigateur)"/>
        <RadioButton x:Name="RbApi" GroupName="Mode" Margin="0,0,16,4" Content="Clé API Anthropic (réponse ici)"/>
      </WrapPanel>
      <StackPanel x:Name="PanelKey" Orientation="Horizontal" Margin="0,2,0,4" Visibility="Collapsed">
        <TextBlock Text="Clé API :" VerticalAlignment="Center" Margin="0,0,6,0"/>
        <PasswordBox x:Name="PwKey" Width="300" Padding="3"/>
        <Button x:Name="BtnKeySave" Content="Enregistrer" Margin="6,0" Padding="8,3"/>
        <Button x:Name="BtnKeyGet" Content="Obtenir une clé" Margin="0,0,6,0" Padding="8,3"/>
        <Button x:Name="BtnKeyDel" Content="Oublier" Padding="8,3"/>
      </StackPanel>
      <TextBlock x:Name="TxtMode" TextWrapping="Wrap" Foreground="#64748B" Margin="0,0,0,8"/>
    </StackPanel>
    <StackPanel DockPanel.Dock="Bottom">
      <CheckBox x:Name="ChkCtx" IsChecked="True" Margin="0,6,0,4" Content="Joindre le diagnostic de ce PC (aucun nom ni fichier personnel, seulement le matériel et les défauts)"/>
      <TextBox x:Name="TxtAsk" Height="70" TextWrapping="Wrap" AcceptsReturn="True" VerticalScrollBarVisibility="Auto" Padding="4"/>
      <WrapPanel HorizontalAlignment="Right" Margin="0,6,0,0">
        <Button x:Name="BtnAskSend" Content="Envoyer" Padding="16,6" Margin="4" Background="#D97757" Foreground="White" BorderThickness="0" FontWeight="SemiBold"/>
        <Button x:Name="BtnAskCopy" Content="Copier la conversation" Padding="10,6" Margin="4"/>
        <Button x:Name="BtnAskNew" Content="Nouvelle conversation" Padding="10,6" Margin="4"/>
      </WrapPanel>
    </StackPanel>
    <TextBox x:Name="TxtChat" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Background="#F8FAFC" Padding="8" FontSize="13"/>
  </DockPanel>
</Window>
'@

function Update-ClaudeMode {
    $c = $script:ClaudeUi
    if ($c.RbApi.IsChecked) {
        $c.PanelKey.Visibility = 'Visible'
        $has = [bool](Get-ClaudeKey)
        $c.TxtMode.Text = if ($has) { "Clé enregistrée (chiffrée sur ce PC). Les réponses s'affichent ici. Facturation à l'usage sur votre compte de la Console Anthropic (quelques centimes par question) : c'est un compte distinct de l'abonnement Claude Pro." }
                          else { "Il faut une clé API Anthropic (console.anthropic.com, compte distinct de Claude Pro, facturé à l'usage). Collez-la puis « Enregistrer »." }
        $c.BtnAskSend.Content = 'Envoyer'
    } else {
        $c.PanelKey.Visibility = 'Collapsed'
        $c.TxtMode.Text = "Gratuit avec un compte Claude gratuit, ou avec vos limites Pro/Max. La question et le diagnostic sont copiés, puis claude.ai s'ouvre (connectez-vous si besoin). Si la zone de message est vide, faites Ctrl+V puis Entrée."
        $c.BtnAskSend.Content = 'Ouvrir dans Claude.ai'
    }
}

function Add-ChatLine {
    param([string]$Who, [string]$Text)
    $c = $script:ClaudeUi
    $c.TxtChat.AppendText("$Who :`r`n$($Text.Trim() -replace "`r?`n", "`r`n")`r`n`r`n")
    $c.TxtChat.ScrollToEnd()
}

function Send-ClaudeQuestion {
    $c = $script:ClaudeUi
    $q = $c.TxtAsk.Text.Trim()
    if (-not $q) { return }
    $withCtx = [bool]$c.ChkCtx.IsChecked
    if ($c.RbWeb.IsChecked) {
        $prompt = New-ClaudePrompt $q -WithContext:$withCtx
        [System.Windows.Clipboard]::SetText($prompt)
        $u = if ($prompt.Length -lt 6000) { 'https://claude.ai/new?q=' + [uri]::EscapeDataString($prompt) } else { 'https://claude.ai/new' }
        Start-Process $u
        Add-ChatLine 'Vous (envoyé à claude.ai)' $q
        $c.TxtAsk.Text = ''
        Set-Status 'Question copiée et claude.ai ouvert dans le navigateur (Ctrl+V si le message est vide).'
        return
    }
    $key = Get-ClaudeKey
    if (-not $key) { [void][System.Windows.MessageBox]::Show("Enregistrez d'abord une clé API Anthropic, ou choisissez le mode « Mon compte Claude ».", $AppName); return }
    # Le diagnostic n'est joint qu'à la première question de la conversation
    $content = if ($script:ClaudeHistory.Count -eq 0) { New-ClaudePrompt $q -WithContext:$withCtx } else { $q }
    [void]$script:ClaudeHistory.Add(@{ role = 'user'; content = $content })
    Add-ChatLine 'Vous' $q
    $c.TxtAsk.Text = ''
    $c.BtnAskSend.IsEnabled = $false
    $c.TxtChat.AppendText("Claude réfléchit…`r`n")
    $arg = @{ Key = $key; Model = $ClaudeModel; Messages = @($script:ClaudeHistory) }
    Start-Background -Status 'Claude réfléchit…' -Arg $arg -Work {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $body = @{ model = $JobArg.Model; max_tokens = 16000; fallbacks = 'default'
                system = "Tu es l'assistant intégré au logiciel Windows PC Inspecteur. Tu aides à diagnostiquer et réparer des PC. Réponds en français, de façon claire et concrète, avec des étapes numérotées. Signale les manipulations risquées et conseille un point de restauration avant toute modification du système."
                messages = @($JobArg.Messages) } | ConvertTo-Json -Depth 8
            $hdr = @{ 'x-api-key' = $JobArg.Key; 'anthropic-version' = '2023-06-01'; 'anthropic-beta' = 'server-side-fallback-2026-07-01' }
            $resp = Invoke-WebRequest -Uri 'https://api.anthropic.com/v1/messages' -Method Post -Headers $hdr -UseBasicParsing -TimeoutSec 300 `
                     -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body))
            $raw = New-Object IO.StreamReader($resp.RawContentStream, [Text.Encoding]::UTF8)
            $j = $raw.ReadToEnd() | ConvertFrom-Json
            $text = (@($j.content) | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join "`n"
            if ($j.stop_reason -eq 'refusal') { $text = "Claude a refusé de répondre à cette demande. Reformulez la question." }
            elseif ($j.stop_reason -eq 'max_tokens') { $text += "`n(réponse tronquée)" }
            [pscustomobject]@{ Ok = $true; Text = $text }
        } catch {
            $msg = $_.Exception.Message
            try {
                $sr = New-Object IO.StreamReader($_.Exception.Response.GetResponseStream(), [Text.Encoding]::UTF8)
                $e = $sr.ReadToEnd() | ConvertFrom-Json
                if ($e.error.message) { $msg = $e.error.message }
                $code = [int]$_.Exception.Response.StatusCode
                if ($code -eq 401) { $msg = "Clé API refusée : vérifiez-la ou créez-en une nouvelle. ($msg)" }
                elseif ($code -eq 429) { $msg = "Trop de demandes ou limite atteinte : réessayez dans un instant. ($msg)" }
                elseif ($code -eq 400 -and $msg -match 'credit') { $msg = "Crédit API épuisé : ajoutez du crédit sur console.anthropic.com. ($msg)" }
            } catch { }
            [pscustomobject]@{ Ok = $false; Text = $msg }
        }
    } -OnDone {
        param($r)
        $c = $script:ClaudeUi
        $c.BtnAskSend.IsEnabled = $true
        $t = $c.TxtChat.Text; $i = $t.LastIndexOf("Claude réfléchit…`r`n")
        if ($i -ge 0) { $c.TxtChat.Text = $t.Remove($i) }
        if ($r -and $r.Ok) {
            [void]$script:ClaudeHistory.Add(@{ role = 'assistant'; content = $r.Text })
            Add-ChatLine 'Claude' $r.Text
            Set-Status 'Réponse de Claude reçue.'
        } else {
            $script:ClaudeHistory.RemoveAt($script:ClaudeHistory.Count - 1)
            Add-ChatLine 'Erreur' "$(if ($r) { $r.Text } else { 'pas de réponse' })"
            Set-Status 'Claude : échec de la demande.'
        }
    }
}

function Show-Claude {
    param([string]$Question)
    if (-not $script:ClaudeWin -or -not $script:ClaudeWin.IsLoaded) {
        $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $ClaudeXaml))
        $w.Owner = $Window
        try { $w.Icon = $Window.Icon } catch { }
        $c = @{}
        foreach ($n in 'RbWeb', 'RbApi', 'PanelKey', 'PwKey', 'BtnKeySave', 'BtnKeyGet', 'BtnKeyDel', 'TxtMode', 'ChkCtx', 'TxtAsk', 'BtnAskSend', 'BtnAskCopy', 'BtnAskNew', 'TxtChat') { $c[$n] = $w.FindName($n) }
        $script:ClaudeUi = $c
        $script:ClaudeWin = $w
        if (Get-ClaudeKey) { $c.RbApi.IsChecked = $true }
        $c.RbWeb.Add_Checked({ Update-ClaudeMode })
        $c.RbApi.Add_Checked({ Update-ClaudeMode })
        $c.BtnKeySave.Add_Click({
            $k = $script:ClaudeUi.PwKey.Password.Trim()
            if ($k -notmatch '^sk-ant-') { [void][System.Windows.MessageBox]::Show("Une clé API Anthropic commence par « sk-ant- ».", $AppName); return }
            Set-ClaudeKey $k; $script:ClaudeUi.PwKey.Password = ''; Update-ClaudeMode; Set-Status 'Clé API enregistrée (chiffrée).'
        })
        $c.BtnKeyGet.Add_Click({ Start-Process 'https://console.anthropic.com/settings/keys' })
        $c.BtnKeyDel.Add_Click({ Set-ClaudeKey ''; Update-ClaudeMode; Set-Status 'Clé API supprimée de ce PC.' })
        $c.BtnAskSend.Add_Click({ Send-ClaudeQuestion })
        $c.TxtAsk.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return' -and -not ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Shift)) { $e.Handled = $true; Send-ClaudeQuestion } })
        $c.BtnAskCopy.Add_Click({ if ($script:ClaudeUi.TxtChat.Text) { [System.Windows.Clipboard]::SetText($script:ClaudeUi.TxtChat.Text); Set-Status 'Conversation copiée.' } })
        $c.BtnAskNew.Add_Click({ $script:ClaudeHistory.Clear(); $script:ClaudeUi.TxtChat.Text = ''; Set-Status 'Nouvelle conversation.' })
        Update-ClaudeMode
        $w.Show()
    }
    if ($Question) { $script:ClaudeUi.TxtAsk.Text = $Question }
    $script:ClaudeWin.Activate() | Out-Null
    $script:ClaudeUi.TxtAsk.Focus() | Out-Null
}
$Ui.BtnClaude.Add_Click({ Show-Claude })

# Capture de la fenêtre du logiciel (sans droit particulier : rendu WPF interne, pas de capture de l'écran entier)
function Save-WindowShot {
    try {
        $src = $Window.Content
        $dpi = [System.Windows.Media.VisualTreeHelper]::GetDpi($Window)
        $w = [int]($src.ActualWidth * $dpi.DpiScaleX); $h = [int]($src.ActualHeight * $dpi.DpiScaleY)
        $bmp = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96 * $dpi.DpiScaleX, 96 * $dpi.DpiScaleY, [System.Windows.Media.PixelFormats]::Pbgra32)
        $bmp.Render($src)
        [System.Windows.Clipboard]::SetImage($bmp)
        $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bmp))
        $f = Join-Path ([Environment]::GetFolderPath('Desktop')) ("PC Inspecteur {0:yyyy-MM-dd HH-mm-ss}.png" -f (Get-Date))
        $fs = [IO.File]::Create($f); try { $enc.Save($fs) } finally { $fs.Close() }
        Set-Status "Capture copiée (Ctrl+V pour la coller) et enregistrée sur le Bureau : $(Split-Path $f -Leaf)"
    } catch { Set-Status "Capture impossible : $($_.Exception.Message). Utilisez Windows+Maj+S." }
}
$Ui.BtnShot.Add_Click({ Save-WindowShot })

# ---------- Redémarrage sur le BIOS / UEFI ----------
function Get-FirmwareType {
    # PEFirmwareType : 1 = BIOS ancien (Legacy), 2 = UEFI
    try { $v = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name PEFirmwareType -ErrorAction Stop).PEFirmwareType } catch { $v = 0 }
    switch ($v) { 2 { 'UEFI' } 1 { 'Legacy' } default { 'Inconnu' } }
}

function Invoke-ShutdownCmd([string]$ArgsLine) {
    if ($IsAdmin) { Start-Process shutdown.exe -ArgumentList $ArgsLine -WindowStyle Hidden }
    else { Start-Process shutdown.exe -ArgumentList $ArgsLine -Verb RunAs -WindowStyle Hidden }
}

function Get-BiosBootState {
    # -1 = impossible depuis Windows, 0 = pas programmé, 1 = programmé, $null = outil indisponible
    $t = 'PCInspecteurFirmware' -as [type]
    if (-not $t -or -not $IsAdmin) { return $null }
    try { return [int]$t::GetState() } catch { return $null }
}

function Set-BiosBoot([bool]$On) {
    $t = 'PCInspecteurFirmware' -as [type]
    if (-not $t) { throw 'Fonction disponible uniquement dans PC Inspecteur.exe.' }
    if (-not $IsAdmin) { throw 'Droits administrateur nécessaires.' }
    $t::SetBootToFirmware($On)
}

function Restart-ToBios {
    if ((Get-FirmwareType) -eq 'Legacy') {
        $r = [System.Windows.MessageBox]::Show("Ce PC démarre en mode BIOS ancien (Legacy) : Windows ne peut pas ouvrir le BIOS directement.`n`nPour y entrer : allumer ou redémarrer le PC et appuyer plusieurs fois sur Suppr (Del) ou F2 dès que l'écran s'allume.`n`nRedémarrer maintenant ?", $AppName, 'YesNo', 'Information')
        if ($r -eq 'Yes') { Invoke-ShutdownCmd '/r /t 5'; Set-Status 'Redémarrage dans 5 secondes : appuyer sur Suppr ou F2.' }
        return
    }
    $state = Get-BiosBootState
    if ($state -eq -1) {
        [void][System.Windows.MessageBox]::Show("Ce PC ne permet pas d'ouvrir le BIOS depuis Windows.`n`nPour y entrer : allumer le PC et appuyer plusieurs fois sur Suppr (Del) ou F2 dès que l'écran s'allume.", $AppName)
        return
    }
    $canPlan = ($state -ne $null)

    $w = New-Object System.Windows.Window
    $w.Title = 'Démarrer sur le BIOS / UEFI'; $w.Width = 560; $w.SizeToContent = 'Height'; $w.ResizeMode = 'NoResize'
    $w.Owner = $Window; $w.WindowStartupLocation = 'CenterOwner'; $w.FontFamily = 'Segoe UI'; $w.FontSize = 13; try { $w.Icon = $Window.Icon } catch { }
    $sp = New-Object System.Windows.Controls.StackPanel; $sp.Margin = '16'
    $t = New-Object System.Windows.Controls.TextBlock; $t.TextWrapping = 'Wrap'; $t.Margin = '0,0,0,12'
    $t.Text = if (-not $canPlan) { "Mode limité (non administrateur) : seul le redémarrage immédiat est possible, Windows demandera l'autorisation." }
              elseif ($state -eq 1) { "✔ Le BIOS est déjà programmé : il s'ouvrira au prochain démarrage du PC, qu'il soit redémarré ou éteint puis rallumé." }
              else { "La consigne est enregistrée dans la carte mère : le BIOS s'ouvre au prochain démarrage, même si le PC est éteint puis rallumé plus tard. Elle ne sert qu'une fois." }
    [void]$sp.Children.Add($t)
    $script:BiosCtx = @{ W = $w; Choice = $null }
    $mk = {
        param($txt, $tag, $color, $enabled)
        $bt = New-Object System.Windows.Controls.Button
        $bt.Content = $txt; $bt.Tag = $tag; $bt.Background = $color; $bt.Foreground = 'White'
        $bt.Padding = '12,8'; $bt.Margin = '0,3'; $bt.HorizontalContentAlignment = 'Left'; $bt.IsEnabled = $enabled
        $bt.Add_Click({ param($sn, $e) $script:BiosCtx.Choice = $sn.Tag; $script:BiosCtx.W.Close() })
        [void]$sp.Children.Add($bt)
    }
    & $mk '🔄  Redémarrer maintenant sur le BIOS' 'restart' '#7C3AED' $true
    & $mk '⏻  Éteindre le PC (le BIOS s''ouvrira au rallumage)' 'off' '#6D28D9' $true
    & $mk '📌  Programmer seulement (BIOS au prochain démarrage, quel qu''il soit)' 'plan' '#0F766E' ($canPlan -and $state -ne 1)
    & $mk '✖  Annuler la programmation' 'unplan' '#B91C1C' ($canPlan -and $state -eq 1)
    & $mk '🛠  Démarrage avancé de Windows (mode sans échec, dépannage)' 'advanced' '#475569' $true
    & $mk 'Fermer' $null '#64748B' $true
    $w.Content = $sp
    [void]$w.ShowDialog()
    $c = $script:BiosCtx.Choice
    if (-not $c) { return }
    try {
        switch ($c) {
            'plan'     { Set-BiosBoot $true; Set-Status 'BIOS programmé pour le prochain démarrage (redémarrage ou arrêt puis rallumage).'
                         [void][System.Windows.MessageBox]::Show("C'est programmé : le BIOS s'ouvrira au prochain démarrage du PC, que tu redémarres ou que tu éteignes puis rallumes.`n`nSi ce n'est pas le cas (certaines cartes mères avec le démarrage rapide de Windows), éteindre avec « Éteindre le PC » dans cette fenêtre.", $AppName) }
            'unplan'   { Set-BiosBoot $false; Set-Status 'Programmation du BIOS annulée : le PC démarrera normalement.' }
            'restart'  { if ($canPlan) { Set-BiosBoot $true; Invoke-ShutdownCmd '/r /f /t 5' } else { Invoke-ShutdownCmd '/r /fw /f /t 5' }
                         Set-Status 'Redémarrage sur le BIOS dans 5 secondes...' }
            'off'      { if ($canPlan) { Set-BiosBoot $true; Invoke-ShutdownCmd '/s /f /t 5' } else { Invoke-ShutdownCmd '/s /fw /f /t 5' }
                         Set-Status 'Arrêt dans 5 secondes : le BIOS s''ouvrira au rallumage.' }
            'advanced' { Invoke-ShutdownCmd '/r /o /f /t 5'; Set-Status 'Redémarrage vers le démarrage avancé dans 5 secondes...' }
        }
    } catch {
        [void][System.Windows.MessageBox]::Show("Opération impossible : $($_.Exception.Message)`n`nAutre méthode : Paramètres > Système > Récupération > Démarrage avancé > Redémarrer maintenant, puis Dépannage > Options avancées > Changer les paramètres du microprogramme UEFI.", $AppName)
    }
}
$Ui.BtnBios.Add_Click({ Restart-ToBios })


# ---------------------------------------------------------------- Défauts déjà vus (masqués)
# Propre à chaque PC (les journaux sont ceux de ce PC) : %LOCALAPPDATA%\PCInspecteur\vus.json
$SeenPath = Join-Path $env:LOCALAPPDATA 'PCInspecteur\vus.json'
$script:Seen = @{ LogsSince = $null; Hidden = @{} }
try {
    if (Test-Path $SeenPath) {
        $j = Get-Content $SeenPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($j.LogsSince) { $script:Seen.LogsSince = [datetime]::Parse($j.LogsSince, [Globalization.CultureInfo]::InvariantCulture) }
        if ($j.Hidden) { foreach ($p in $j.Hidden.PSObject.Properties) { $script:Seen.Hidden[$p.Name] = [datetime]::Parse($p.Value, [Globalization.CultureInfo]::InvariantCulture) } }
    }
} catch { }

function Save-Seen {
    $h = [ordered]@{}
    foreach ($k in $script:Seen.Hidden.Keys) { $h[$k] = $script:Seen.Hidden[$k].ToString('o') }
    $o = [ordered]@{ LogsSince = $(if ($script:Seen.LogsSince) { $script:Seen.LogsSince.ToString('o') } else { $null }); Hidden = $h }
    try { New-Item -ItemType Directory -Path (Split-Path $SeenPath) -Force | Out-Null; $o | ConvertTo-Json -Depth 4 | Set-Content $SeenPath -Encoding UTF8 } catch { }
}

function Get-SeenKey {
    param($Row, [string]$Kind)
    switch ($Kind) {
        'compat'  { "compat|$($Row.Categorie)|$($Row.Probleme)" }
        'health'  { "health|$($Row.Composant)|$($Row.Gravite)" }   # réapparaît si l'état du composant change
        'logs'    { "logs|$($Row.Source)|$($Row.Id)|$(if ($Row.Source -eq 'Application Error') { $Row.Diagnostic })" }
        'drivers' { "drivers|$($Row.Peripherique)|$($Row.Remarque)" }
    }
}

function Test-RowHidden {
    param($Row, [string]$Kind)
    if ($Row.Gravite -eq 'OK') { return $false }
    $k = Get-SeenKey $Row $Kind
    if (-not $script:Seen.Hidden.ContainsKey($k)) { return $false }
    # Journaux : une nouvelle occurrence après le masquage fait réapparaître la ligne
    if ($Kind -eq 'logs' -and $Row.Quand -and $Row.Quand -gt $script:Seen.Hidden[$k]) { return $false }
    $true
}

function Select-Visible {
    param($Rows, [string]$Kind)
    $all = @($Rows | Where-Object { $_ })
    foreach ($r in $all) { $r | Add-Member -NotePropertyName SeenKind -NotePropertyValue $Kind -Force }
    if ($Ui.ChkShowHidden.IsChecked) { return , $all }
    , @($all | Where-Object { -not (Test-RowHidden $_ $Kind) })
}

function Get-HiddenCount {
    param($Rows, [string]$Kind)
    @($Rows | Where-Object { $_ -and (Test-RowHidden $_ $Kind) }).Count
}

function Hide-Row {
    param($Row)
    if (-not $Row.SeenKind) { return }
    $script:Seen.Hidden[(Get-SeenKey $Row $Row.SeenKind)] = Get-Date
    Save-Seen
    Update-AllGrids
    Set-Status 'Défaut masqué. Cocher « Afficher les masqués » pour le revoir.'
}

function Show-Row {
    param($Row)
    [void]$script:Seen.Hidden.Remove((Get-SeenKey $Row $Row.SeenKind))
    Save-Seen
    Update-AllGrids
}

function Update-AllGrids {
    if ($script:Issues) { Show-Compat $script:Issues }
    Update-Health
    if ($script:Logs) { Show-Logs $script:Logs }
    if ($script:Drivers) { Show-Drivers $script:Drivers }
}

$Ui.ChkShowHidden.Add_Click({ Update-AllGrids; if ($script:Seen.LogsSince) { Start-LogScan } })
$Ui.BtnLogsSeen.Add_Click({
    $a = [System.Windows.MessageBox]::Show("Marquer toutes les erreurs actuelles des journaux comme vues ?`n`nElles ne seront plus affichées ni comptées dans l'onglet Santé (écrans bleus, coupures…) : seules les nouvelles erreurs apparaîtront.`nLes journaux de Windows ne sont pas effacés.", $AppName, 'YesNo', 'Question')
    if ("$a" -ne 'Yes') { return }
    $script:Seen.LogsSince = Get-Date
    Save-Seen
    Start-LogScan
})
$Ui.BtnLogsAll.Add_Click({
    $script:Seen.LogsSince = $null
    foreach ($k in @($script:Seen.Hidden.Keys)) { [void]$script:Seen.Hidden.Remove($k) }
    Save-Seen
    Start-LogScan
    Update-AllGrids
    Set-Status 'Tous les défauts masqués sont de nouveau affichés.'
})


# ---------------------------------------------------------------- Solutions : un remède pour chaque défaut
function Invoke-RepairById {
    param([string]$Id, [switch]$WithRestore)
    $r = $Repairs | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    if (-not $r) { return }
    $r = $r.Clone()
    if ($WithRestore -and $r.C) { $r.C = (($Repairs | Where-Object { $_.Id -eq 'restore' } | Select-Object -First 1).C) + "`n" + $r.C }
    Invoke-Repair $r -NoConfirm
}

function Invoke-Console {
    param([string]$Title, [string]$Cmd, [switch]$WithRestore)
    $r = @{ T = $Title; C = $Cmd }
    if ($WithRestore) { $r.C = (($Repairs | Where-Object { $_.Id -eq 'restore' } | Select-Object -First 1).C) + "`n" + $Cmd }
    Invoke-Repair $r -NoConfirm
}

function Restart-ToFirmware {
    $a = [System.Windows.MessageBox]::Show("Le PC va redémarrer directement dans le BIOS/UEFI dans 5 secondes.`nEnregistrez votre travail avant de continuer.`n`nRedémarrer maintenant ?", $AppName, 'YesNo', 'Warning')
    if ("$a" -ne 'Yes') { return }
    $p = Start-Process shutdown.exe -ArgumentList '/r /fw /t 5' -PassThru -Wait -WindowStyle Hidden
    if ($p.ExitCode -ne 0) {
        [void][System.Windows.MessageBox]::Show("Le redémarrage direct dans le BIOS n'est pas possible sur ce PC (BIOS ancien ou droits insuffisants).`n`nRedémarrez et appuyez plusieurs fois sur la touche du BIOS dès l'allumage : Suppr (Del) ou F2 sur la plupart des PC, F10 sur HP, F1 sur Lenovo.", $AppName)
    }
}

function Restart-Now {
    $a = [System.Windows.MessageBox]::Show("Le PC va redémarrer dans 5 secondes. Enregistrez votre travail.`n`nRedémarrer maintenant ?", $AppName, 'YesNo', 'Warning')
    if ("$a" -eq 'Yes') { Start-Process shutdown.exe -ArgumentList '/r /t 5' -WindowStyle Hidden }
}

# Btn : texte du bouton d'action ; Restore : proposer un point de restauration avant ; Run : param($item, $withRestore)
$Fixes = @{
    'none'        = @{ }
    'guide'       = @{ }
    'websearch'   = @{ Btn = 'Rechercher cette erreur sur le web'; Run = { param($i, $r) Start-Process ('https://www.bing.com/search?q=' + [uri]::EscapeDataString("Windows observateur événements $($i.Source) ID $($i.Id)")) } }
    'win11'       = @{ Btn = 'Ouvrir Windows Update'; Run = { param($i, $r) Start-Process 'ms-settings:windowsupdate' } }
    'wu'          = @{ Btn = 'Rechercher les mises à jour'; Run = { param($i, $r) $Ui.Tabs.SelectedItem = $Ui.TabDrivers; Start-WuSearch } }
    'wu-drivers'  = @{ Btn = 'Rechercher pilotes et mises à jour'; Run = { param($i, $r) $Ui.Tabs.SelectedItem = $Ui.TabDrivers; Start-WuSearch } }
    'drivers'     = @{ Btn = 'Analyser les pilotes'; Run = { param($i, $r) $Ui.Tabs.SelectedItem = $Ui.TabDrivers; Start-DriverScan } }
    'gpu-driver'  = @{ Btn = 'Télécharger le pilote graphique officiel'; Run = { param($i, $r) Open-GpuDriverSite } }
    'board-site'  = @{ Btn = 'Site du fabricant (BIOS, firmware, pilotes)'; Run = { param($i, $r) Open-BoardSite } }
    'devmgr'      = @{ Btn = 'Ouvrir le Gestionnaire de périphériques'; Run = { param($i, $r) Start-Process devmgmt.msc } }
    'device-enable'    = @{ Btn = 'Réactiver le périphérique'; Run = { param($i, $r) Invoke-Console 'Réactivation du périphérique' "pnputil /enable-device `"$($i.Target)`"" } }
    'device-reinstall' = @{ Btn = 'Réinstaller le périphérique et son pilote'; Restore = $true
                            Run = { param($i, $r) Invoke-Console 'Réinstallation du périphérique' "pnputil /remove-device `"$($i.Target)`"`nStart-Sleep -Seconds 2`npnputil /scan-devices`nWrite-Host 'Si le problème persiste : redémarrer le PC, puis installer le pilote du fabricant.' -ForegroundColor Yellow" -WithRestore:$r } }
    'uefi'        = @{ Btn = 'Redémarrer dans le BIOS/UEFI'; Run = { param($i, $r) Restart-ToFirmware } }
    'tpm'         = @{ Btn = 'Ouvrir la gestion du TPM'; Run = { param($i, $r) Start-Process tpm.msc } }
    'builder'     = @{ Btn = 'Ouvrir le configurateur PC'; Run = { param($i, $r) $Ui.Tabs.SelectedItem = $Ui.TabBuilder } }
    'reboot'      = @{ Btn = 'Redémarrer maintenant'; Run = { param($i, $r) Restart-Now } }
    'backup'      = @{ Btn = 'Ouvrir la sauvegarde Windows'; Run = { param($i, $r) Start-Process 'ms-settings:backup' } }
    'temp'        = @{ Btn = 'Nettoyer le disque'; Run = { param($i, $r) Invoke-RepairById 'temp'; Start-Process 'ms-settings:storagesense' } }
    'mdsched'     = @{ Btn = 'Lancer le test de la mémoire'; Run = { param($i, $r) Invoke-RepairById 'mdsched' } }
    'battery'     = @{ Btn = 'Générer le rapport de batterie'; Run = { param($i, $r) Invoke-RepairById 'battery' } }
    'reliability' = @{ Btn = 'Ouvrir le moniteur de fiabilité'; Run = { param($i, $r) Invoke-RepairById 'reliability' } }
    'dismsfc'     = @{ Btn = 'Réparer Windows (DISM + SFC)'; Restore = $true; Run = { param($i, $r) Invoke-RepairById 'dismsfc' -WithRestore:$r } }
    'chkscan'     = @{ Btn = 'Vérifier le disque'; Run = { param($i, $r) Invoke-RepairById 'chkscan' } }
    'chkfull'     = @{ Btn = 'Planifier la réparation du disque'; Restore = $true; Run = { param($i, $r) Invoke-RepairById 'chkfull' -WithRestore:$r } }
    'resetwu'     = @{ Btn = 'Réparer Windows Update'; Restore = $true; Run = { param($i, $r) Invoke-RepairById 'resetwu' -WithRestore:$r } }
    'network'     = @{ Btn = 'Réparer le réseau'; Restore = $true; Run = { param($i, $r) Invoke-RepairById 'network' -WithRestore:$r } }
    'aspm'        = @{ Btn = 'Désactiver l''économie d''énergie PCI Express'; Restore = $true
                       Run = { param($i, $r) Invoke-Console 'Économie d''énergie PCI Express' "powercfg /setacvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM 0`npowercfg /setdcvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM 0`npowercfg /setactive SCHEME_CURRENT`nWrite-Host 'Gestion d''alimentation PCI Express désactivée.' -ForegroundColor Green" -WithRestore:$r } }
    'apps-update' = @{ Btn = 'Mettre à jour les applications'; Run = { param($i, $r) Invoke-WingetUpdate } }
    'power'       = @{ Btn = 'Ouvrir les options d''alimentation'; Run = { param($i, $r) Start-Process powercfg.cpl } }
    'claude'      = @{ Btn = 'Demander à Claude'; Run = { param($i, $r) Show-Claude ("J'ai cette erreur : $($i.Source)`n$($i.Probleme)`nLignes concernées :`n$($i.Message)`n`nExplique la cause probable et la solution pas à pas.") } }
    'codesearch'  = @{ Btn = 'Rechercher ce code sur le web'; Run = { param($i, $r) $q = if ($i.Code -and $i.Code -ne '—') { "$($i.Code) $($i.Type) solution" } else { ($i.Message -split "`n")[0] }; Start-Process ('https://www.bing.com/search?q=' + [uri]::EscapeDataString($q)) } }
    'time'        = @{ Btn = 'Ouvrir Date et heure'; Run = { param($i, $r) Start-Process 'ms-settings:dateandtime' } }
    'programs'    = @{ Btn = 'Ouvrir Applications installées'; Run = { param($i, $r) Start-Process 'ms-settings:appsfeatures' } }
    'activation'  = @{ Btn = 'Ouvrir l''activation de Windows'; Run = { param($i, $r) Start-Process 'ms-settings:activation' } }
    'vcredist'    = @{ Btn = 'Télécharger Visual C++ Redistributable'; Run = { param($i, $r) Start-Process 'https://learn.microsoft.com/fr-fr/cpp/windows/latest-supported-vc-redist' } }
    'dotnet'      = @{ Btn = 'Télécharger .NET'; Run = { param($i, $r) Start-Process 'https://dotnet.microsoft.com/fr-fr/download/dotnet-framework' } }
    'store'       = @{ Btn = 'Réinitialiser le Microsoft Store'; Run = { param($i, $r) Start-Process wsreset.exe } }
    'printer'     = @{ Btn = 'Ouvrir les imprimantes'; Run = { param($i, $r) Start-Process 'ms-settings:printers' } }
    'services'    = @{ Btn = 'Ouvrir les services'; Run = { param($i, $r) Start-Process services.msc } }
    'verifier'    = @{ Btn = 'Désactiver le vérificateur de pilotes'; Run = { param($i, $r) Invoke-Console 'Vérificateur de pilotes' "verifier /reset`nWrite-Host 'Vérificateur de pilotes désactivé : redémarrer le PC.' -ForegroundColor Green" } }
    'rstrui'      = @{ Btn = 'Restaurer un point de restauration'; Run = { param($i, $r) Invoke-RepairById 'rstrui' } }
}

function Get-DeviceFix {
    param([int]$Code)
    switch ($Code) { 22 { 'device-enable' } 28 { 'wu-drivers' } 14 { 'reboot' } 29 { 'uefi' } default { 'device-reinstall' } }
}

function Find-DeviceId {
    param([string]$Text)
    if (-not $script:Inventory) { return '' }
    $cands = @($script:Inventory.Problems) + @($script:Inventory.Gpus | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Id = $_.PnpId } })
    $d = $cands | Where-Object { $_.Name -and $_.Id -and $Text -like "*$($_.Name)*" } | Select-Object -First 1
    if ($d) { $d.Id } else { '' }
}

function Get-FixAction {
    param($Row, [string]$Kind)
    if ($Row.Gravite -eq 'OK') { return @{ A = 'none' } }
    switch ($Kind) {
        'compat' {
            $t = "$($Row.Probleme)"; $c = "$($Row.Categorie)"
            if ($c -eq 'Périphériques' -or ($c -eq 'Carte graphique' -and $t -match '\(code \d+\)')) {
                $code = if ($t -match '\(code (\d+)\)') { [int]$matches[1] } else { 0 }
                return @{ A = (Get-DeviceFix $code); T = (Find-DeviceId $t) }
            }
            if ($t -match "plus pris en charge") { return @{ A = 'win11' } }
            if ($t -match 'Legacy|BIOS hérité|TPM 2.0 absent|Secure Boot|XMP|EXPO|vitesse de base|JEDEC|tourne à|tournent à|Virtualisation') { return @{ A = 'uefi' } }
            if ($t -match 'TPM non lisible') { return @{ A = 'tpm' } }
            if ($t -match 'Processeur probablement non pris en charge') { return @{ A = 'builder' } }
            if ($t -match 'modèles ou vitesses différents') { return @{ A = 'mdsched' } }
            if ($t -match 'générique|Pilote de ') { return @{ A = 'gpu-driver' } }
            if ($t -match 'Aucune carte graphique') { return @{ A = 'devmgr' } }
            if ($c -eq 'Stockage' -and $t -match 'santé|erreur\(s\) de lecture|usure') { return @{ A = 'backup' } }
            if ($t -match 'presque plein') { return @{ A = 'temp' } }
            if ($c -eq 'BIOS') { return @{ A = 'board-site' } }
            if ($c -eq 'Batterie') { return @{ A = 'battery' } }
            if ($t -match 'redémarrage est en attente|redémarré depuis') { return @{ A = 'reboot' } }
            if ($t -match 'Version de Windows 11 ancienne') { return @{ A = 'wu' } }
        }
        'health' {
            $t = "$($Row.Details)"; $c = "$($Row.Composant)"
            if ($c -eq 'Processeur') { if ($t -match 'erreur|écran') { return @{ A = 'uefi' } } else { return @{ A = 'guide' } } }
            if ($c -like 'Mémoire*') { return @{ A = 'mdsched' } }
            if ($c -eq 'Carte graphique') {
                if ($t -match '\(code \d+\)') { return @{ A = 'device-reinstall'; T = (Find-DeviceId $t) } }
                if ($t -match 'générique|plantage|écran') { return @{ A = 'gpu-driver' } }
                return @{ A = 'guide' }
            }
            if ($c -like 'Disque*') { if ($t -match 'Santé : (?!bonne)|erreur|Usure') { return @{ A = 'backup' } } else { return @{ A = 'guide' } } }
            if ($c -like 'Stockage*') { if ($t -match 'secteur|corruption') { return @{ A = 'chkfull' } } else { return @{ A = 'chkscan' } } }
            if ($c -like 'Alimentation*') { return @{ A = 'reliability' } }
            if ($c -like 'Carte mère*') { if ($t -match 'PCI Express') { return @{ A = 'aspm' } } else { return @{ A = 'board-site' } } }
            if ($c -eq 'Batterie') { return @{ A = 'battery' } }
            if ($c -like 'Windows*') {
                if ($t -match 'périphérique') { return @{ A = 'drivers' } }
                if ($t -match 'échec') { return @{ A = 'resetwu' } }
                if ($t -match 'plantages') { return @{ A = 'dismsfc' } }
                if ($t -match 'plein') { return @{ A = 'temp' } }
                if ($t -match 'Redémarrage') { return @{ A = 'reboot' } }
            }
        }
        'logs' {
            $k = "$($Row.Source)|$($Row.Id)"
            if ($Row.Source -eq 'Écran bleu') {
                $h = "$($Row.Id)".ToLower() -replace '^0x0*', '0x'
                if ($h -in '0x1a', '0x50', '0xa', '0x139', '0x19', '0x1e') { return @{ A = 'mdsched' } }
                if ($h -in '0x116', '0x117') { return @{ A = 'gpu-driver' } }
                if ($h -in '0xef', '0xc000021a') { return @{ A = 'dismsfc' } }
                if ($h -in '0x133', '0x7a', '0x154', '0x77') { return @{ A = 'chkscan' } }
                if ($h -in '0x124', '0x101', '0x9c') { return @{ A = 'uefi' } }
                return @{ A = 'wu-drivers' }
            }
            $map = @{
                'Microsoft-Windows-Kernel-Power|41' = 'reliability'; 'EventLog|6008' = 'reliability'
                'Microsoft-Windows-WER-SystemErrorReporting|1001' = 'reliability'; 'BugCheck|1001' = 'reliability'
                'Microsoft-Windows-WHEA-Logger|17' = 'aspm'; 'Microsoft-Windows-WHEA-Logger|18' = 'uefi'; 'Microsoft-Windows-WHEA-Logger|1' = 'uefi'
                'Microsoft-Windows-WHEA-Logger|19' = 'uefi'; 'Microsoft-Windows-WHEA-Logger|47' = 'mdsched'
                'disk|7' = 'backup'; 'disk|51' = 'chkscan'; 'disk|153' = 'chkscan'; 'disk|11' = 'chkscan'
                'Ntfs|55' = 'chkfull'; 'Ntfs|98' = 'chkfull'; 'Microsoft-Windows-Ntfs|55' = 'chkfull'; 'Microsoft-Windows-Ntfs|98' = 'chkfull'
                'storahci|129' = 'board-site'; 'stornvme|129' = 'board-site'; 'stornvme|11' = 'board-site'
                'Display|4101' = 'gpu-driver'; 'Microsoft-Windows-WindowsUpdateClient|20' = 'resetwu'
                'Microsoft-Windows-Kernel-Processor-Power|37' = 'power'; 'Microsoft-Windows-Kernel-PnP|219' = 'drivers'
                'Microsoft-Windows-DistributedCOM|10016' = 'none'; 'Microsoft-Windows-DNS-Client|1014' = 'network'; 'Tcpip|4199' = 'network'
                'Application Error|1000' = 'apps-update'; 'Application Hang|1002' = 'apps-update'
                'Service Control Manager|7031' = 'dismsfc'; 'Service Control Manager|7034' = 'dismsfc'
            }
            if ($map.ContainsKey($k)) { return @{ A = $map[$k] } }
            if ($Row.Source -match '^(nvlddmkm|amdkmdag|amdwddmg)') { return @{ A = 'gpu-driver' } }
            if ($Row.Source -match '^(e1[dirc]express|Netwtw|rt640x64|rtwlan|Realtek)') { return @{ A = 'wu-drivers' } }
            if ($Row.Source -eq 'volmgr') { return @{ A = 'guide' } }
            if ($Row.Diagnostic -like 'Erreur non répertoriée*') { return @{ A = 'websearch' } }
        }
        'drivers' {
            if ($Row.DeviceId) { return @{ A = (Get-DeviceFix ([int]$Row.Code)); T = $Row.DeviceId } }
            if ($Row.Classe -eq 'DISPLAY') { return @{ A = 'gpu-driver' } }
            if ($Row.Classe -in 'SYSTEM', 'HDC', 'SCSIADAPTER', 'USB') { return @{ A = 'board-site' } }
            return @{ A = 'wu-drivers' }
        }
    }
    @{ A = 'guide' }
}

function Add-FixInfo {
    param($Rows, [string]$Kind)
    foreach ($r in @($Rows)) {
        if (-not $r) { continue }
        $f = Get-FixAction $r $Kind
        $a = $f.A; $tg = "$($f.T)"
        if ($a -in 'device-enable', 'device-reinstall' -and -not $tg) { $a = 'devmgr' }
        $fix = $Fixes[$a]
        $lbl = if ($a -eq 'none') { '—' } elseif ($fix -and $fix.Run) { '🔧 Corriger' } else { '📋 Comment faire' }
        $r | Add-Member -NotePropertyName Action -NotePropertyValue $a -Force
        $r | Add-Member -NotePropertyName Target -NotePropertyValue $tg -Force
        $r | Add-Member -NotePropertyName ActionLabel -NotePropertyValue $lbl -Force
        $r | Add-Member -NotePropertyName HasAction -NotePropertyValue ($a -ne 'none') -Force
    }
}

[xml]$SolutionXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Solution" Width="640" SizeToContent="Height" MaxHeight="760" WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        FontFamily="Segoe UI" FontSize="13" Background="White" ShowInTaskbar="False">
  <ScrollViewer VerticalScrollBarVisibility="Auto">
    <StackPanel Margin="20">
      <TextBlock x:Name="STitle" FontSize="18" FontWeight="SemiBold" TextWrapping="Wrap" Margin="0,0,0,10"/>
      <TextBlock Text="Problème" FontWeight="SemiBold" Foreground="#B91C1C"/>
      <TextBlock x:Name="SProb" TextWrapping="Wrap" Margin="0,2,0,12"/>
      <TextBlock Text="Solution" FontWeight="SemiBold" Foreground="#15803D"/>
      <TextBlock x:Name="SSol" TextWrapping="Wrap" Margin="0,2,0,12"/>
      <TextBlock x:Name="SAuto" TextWrapping="Wrap" Foreground="#475569" Margin="0,0,0,10"/>
      <TextBox x:Name="SMsg" IsReadOnly="True" TextWrapping="Wrap" MaxHeight="160" VerticalScrollBarVisibility="Auto" Foreground="#475569" Margin="0,0,0,10"/>
      <CheckBox x:Name="SRestore" IsChecked="True" Margin="0,0,0,12" Content="Créer d'abord un point de restauration (conseillé)"/>
      <WrapPanel HorizontalAlignment="Right">
        <Button x:Name="SRun" Padding="14,7" Margin="4" Background="#16A34A" Foreground="White" BorderThickness="0" FontWeight="SemiBold"/>
        <Button x:Name="SHide" Padding="12,7" Margin="4"/>
        <Button x:Name="SAsk" Content="🤖 Demander à Claude" Padding="12,7" Margin="4"/>
        <Button x:Name="SCopy" Content="Copier la solution" Padding="12,7" Margin="4"/>
        <Button x:Name="SClose" Content="Fermer" Padding="12,7" Margin="4" IsCancel="True"/>
      </WrapPanel>
    </StackPanel>
  </ScrollViewer>
</Window>
'@

function Show-Solution {
    param($Item)
    if (-not $Item) { return }
    $key = if ($Item.Action) { $Item.Action } else { 'guide' }
    $fix = $Fixes[$key]; if (-not $fix) { $fix = $Fixes['guide'] }
    $title = @($Item.Composant, $Item.Categorie, $Item.Peripherique, $Item.Source) | Where-Object { $_ } | Select-Object -First 1
    $prob = @($Item.Probleme, $Item.Diagnostic, $Item.Details, $Item.Remarque) | Where-Object { $_ } | Select-Object -First 1
    if ($Item.Etat -and $Item.Details) { $prob = "$($Item.Etat) : $($Item.Details)" }
    $sol = @($Item.Solution, $Item.Conseil, $Item.Remarque) | Where-Object { $_ -and $_ -ne '-' } | Select-Object -First 1
    if (-not $sol) { $sol = 'Aucune action nécessaire.' }

    $dlg = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $SolutionXaml))
    $dlg.Owner = $Window
    if (Test-Path $IconPath) { try { $dlg.Icon = $Window.Icon } catch { } }
    $f = @{}; foreach ($n in 'STitle', 'SProb', 'SSol', 'SAuto', 'SMsg', 'SRestore', 'SRun', 'SHide', 'SAsk', 'SCopy', 'SClose') { $f[$n] = $dlg.FindName($n) }
    $f.STitle.Text = "$title"
    $f.SProb.Text = "$prob"
    $f.SSol.Text = "$sol"
    if ($Item.Message) { $f.SMsg.Text = "Message d'origine :`n" + $Item.Message.Substring(0, [math]::Min(2500, $Item.Message.Length)) } else { $f.SMsg.Visibility = 'Collapsed' }
    if ($fix.Run) {
        $f.SRun.Content = $fix.Btn
        $f.SAuto.Text = "Le bouton vert applique la correction pour vous$(if ($fix.Restore) { ' (une fenêtre montre la progression)' } else { '' })."
    } else {
        $f.SRun.Visibility = 'Collapsed'
        $f.SAuto.Text = "Cette correction demande une intervention de votre part : suivez la solution ci-dessus."
    }
    if (-not $fix.Restore) { $f.SRestore.Visibility = 'Collapsed' }
    if (-not $IsAdmin -and $fix.Restore) { $f.SAuto.Text += ' Les droits administrateur seront demandés.' }
    $script:SolCtx = @{ Fix = $fix; Item = $Item; Dlg = $dlg; F = $f; Text = "$title`r`nProblème : $prob`r`nSolution : $sol" }
    $f.SCopy.Add_Click({ [System.Windows.Clipboard]::SetText($script:SolCtx.Text); Set-Status 'Solution copiée dans le presse-papiers.' })
    $f.SClose.Add_Click({ $script:SolCtx.Dlg.Close() })
    if ($Item.SeenKind -and $Item.Gravite -ne 'OK') {
        $f.SHide.Content = if (Test-RowHidden $Item $Item.SeenKind) { '👁 Réafficher ce défaut' } else { '✔ Masquer ce défaut (déjà vu)' }
        $f.SHide.Add_Click({
            $it = $script:SolCtx.Item
            $script:SolCtx.Dlg.Close()
            if (Test-RowHidden $it $it.SeenKind) { Show-Row $it } else { Hide-Row $it }
        })
    } else { $f.SHide.Visibility = 'Collapsed' }
    $f.SAsk.Add_Click({
        $q = "J'ai ce problème : $($script:SolCtx.Text -replace "`r`n", ' - '). Peux-tu m'expliquer la cause probable et comment le résoudre pas à pas ?"
        $script:SolCtx.Dlg.Close(); Show-Claude $q
    })
    $f.SRun.Add_Click({
        $ctx = $script:SolCtx
        $withRestore = [bool]($ctx.Fix.Restore -and $ctx.F.SRestore.IsChecked)
        $ctx.Dlg.Close()
        try { & $ctx.Fix.Run $ctx.Item $withRestore } catch { Set-Status "Correction impossible : $($_.Exception.Message)" }
    })
    [void]$dlg.ShowDialog()
}

foreach ($gn in 'GridCompat', 'GridHealth', 'GridLogs', 'GridDrivers') {
    $Ui[$gn].AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler]{
        param($s, $e)
        $it = $e.OriginalSource.DataContext
        if ($it -and $it.HasAction) { Show-Solution $it }
    })
    $Ui[$gn].Add_MouseDoubleClick({ param($s, $e) $it = $s.SelectedItem; if ($it -and $it.HasAction) { Show-Solution $it } })
}

# ---------- Codes erreur : explication et solution ----------
# Une ligne par code : clé | gravité (C/A/I) | type | signification | solution | correction directe ($Fixes)
$CodeDb = @{}
function Add-CodeDb([string]$Kind, [string[]]$Lines) {
    foreach ($l in $Lines) {
        $p = $l -split '\|'
        $e = [pscustomobject]@{ Sev = $p[1]; Type = $p[2]; Sens = $p[3]; Sol = $p[4]; Fix = $p[5] }
        foreach ($k in ($p[0] -split ',')) { $CodeDb["$Kind|$($k.Trim().ToLower())"] = $e }
    }
}

Add-CodeDb 'hex' @(
    '0x80070005|A|Windows|Accès refusé.|Relancer l''opération en administrateur. Si c''est Windows Update : réparer Windows Update. Vérifier aussi que l''antivirus ne bloque pas.|resetwu'
    '0x80070002,0x80070003|A|Windows|Fichier ou chemin introuvable (souvent Windows Update).|Réparer Windows Update puis relancer la recherche de mises à jour.|resetwu'
    '0x8007000d|A|Windows Update|Données de mise à jour non valides ou corrompues.|Réparer Windows Update (vide le cache de téléchargement).|resetwu'
    '0x80070020|A|Windows|Fichier utilisé par un autre programme.|Redémarrer le PC ; si ça revient, désactiver l''antivirus tiers le temps de l''opération.|reboot'
    '0x80070057|A|Windows|Paramètre incorrect.|Réparer les fichiers système (DISM + SFC). Pour une sauvegarde ou un formatage : vérifier le disque.|dismsfc'
    '0x80070015|A|Disque|Le périphérique n''est pas prêt (disque, clé USB).|Rebrancher le périphérique, changer de port ou de câble, puis vérifier le disque.|chkscan'
    '0x80070017|A|Disque|Erreur de données (CRC) : lecture impossible.|Vérifier le disque ; si c''est une clé USB ou un DVD d''installation, en refaire un.|chkscan'
    '0x8007045d|A|Disque|Erreur d''entrée/sortie : lecture ou écriture impossible.|Vérifier le disque, changer de câble ou de port USB, sauvegarder les données importantes.|chkscan'
    '0x80070570|A|Disque|Fichier ou dossier corrompu et illisible.|Vérifier et réparer le disque ; si c''est une copie, retélécharger ou recopier le fichier.|chkscan'
    '0x8007025d|A|Installation|Données corrompues pendant la copie (souvent clé USB ou RAM).|Refaire la clé d''installation sur une autre clé, puis tester la mémoire.|mdsched'
    '0x80070070|A|Disque|Espace disque insuffisant.|Libérer de la place (onglet Espace disque) puis recommencer.|temp'
    '0x80070422|A|Windows|Un service nécessaire est désactivé (souvent Windows Update).|Réparer Windows Update : les services sont remis en démarrage automatique.|resetwu'
    '0x80070643|A|Installation|Échec d''installation (MSI, .NET, Defender).|Réparer Windows Update puis relancer ; pour .NET, installer la dernière version depuis Microsoft.|resetwu'
    '0x80070652|A|Installation|Une autre installation est déjà en cours.|Attendre la fin de l''autre installation ou redémarrer le PC.|reboot'
    '0x80070bc2,0x80070bc9,0x80240017|I|Windows Update|Un redémarrage est nécessaire pour terminer.|Redémarrer le PC puis relancer Windows Update.|reboot'
    '0x8007007e|A|Windows|Module (DLL) introuvable.|Réinstaller le programme concerné ; sinon réparer Windows (DISM + SFC).|dismsfc'
    '0x800700c1|A|Windows|Ce n''est pas une application valide (32/64 bits ou fichier abîmé).|Retélécharger le programme dans la bonne version (32 ou 64 bits).|codesearch'
    '0x80004005|A|Windows|Erreur non spécifiée.|Le message qui l''accompagne donne la cause ; essayer de réparer Windows (DISM + SFC).|dismsfc'
    '0x80073712|A|Windows Update|Composants de Windows endommagés.|Réparer Windows (DISM + SFC) puis relancer Windows Update.|dismsfc'
    '0x800f081f,0x800f0906,0x800f0907|A|Windows|Fichiers sources introuvables (DISM, .NET 3.5).|Réparer Windows (DISM + SFC) avec Internet branché, puis réessayer.|dismsfc'
    '0x800f0922|A|Windows Update|Mise à jour impossible (connexion ou partition système pleine).|Vérifier Internet, désactiver le VPN, puis réparer Windows Update.|resetwu'
    '0x800f0831,0x800f0988,0x800f0986|A|Windows Update|Paquet de mise à jour manquant ou abîmé.|Réparer Windows (DISM + SFC) puis Windows Update.|dismsfc'
    '0x8024402c,0x8024401c,0x80244017|A|Windows Update|Serveurs de mise à jour injoignables (proxy, DNS).|Réparer le réseau, désactiver le proxy/VPN, puis relancer.|network'
    '0x80244022,0x8024402f|I|Windows Update|Serveur de mise à jour momentanément indisponible.|Réessayer plus tard.|wu'
    '0x80240034,0x8024a105,0x80240fff,0x8024200d,0x80246008,0x800705b4|A|Windows Update|Téléchargement ou installation de la mise à jour échoué.|Réparer Windows Update puis relancer la recherche.|resetwu'
    '0x80072efe,0x80072ee2,0x80072ee7,0x80072efd|A|Réseau|Connexion interrompue ou délai dépassé.|Vérifier Internet, désactiver le VPN/proxy, réparer le réseau.|network'
    '0x80072f8f|A|Réseau|Erreur de certificat (souvent date et heure fausses).|Régler la date et l''heure automatiquement, puis réessayer.|time'
    '0x80070035,0x800704cf,0x80070079|A|Réseau|Chemin réseau introuvable ou réseau inaccessible.|Vérifier le câble ou le Wi-Fi, le nom du partage, puis réparer le réseau.|network'
    '0xc1900101,0xc1900200,0xc1900223|A|Mise à niveau Windows|Mise à niveau annulée (souvent un pilote ou un périphérique USB).|Débrancher les périphériques USB inutiles, mettre à jour les pilotes, libérer 30 Go, puis réessayer.|drivers'
    '0xc1900208|A|Mise à niveau Windows|Une application incompatible bloque la mise à niveau.|Désinstaller l''antivirus tiers ou l''application signalée, puis réessayer.|programs'
    '0xc004f074,0xc004c003,0x803f7001,0xc004f213,0xc004c008|A|Activation|Windows n''est pas activé (licence ou serveur introuvable).|Ouvrir l''activation : Résolution des problèmes, ou saisir une clé valide.|activation'
    '0xc0000005|A|Application|Violation d''accès : le programme a planté.|Mettre à jour le programme ; si plusieurs programmes plantent, réparer Windows et tester la mémoire.|dismsfc'
    '0xc000007b|A|Application|Mauvais format : DLL 32/64 bits mélangées (Visual C++ ou DirectX manquant).|Installer les Visual C++ Redistributable (x86 et x64) puis réessayer.|vcredist'
    '0xc0000135|A|Application|.NET Framework ou une DLL manquant.|Installer .NET (le programme indique souvent la version) depuis Microsoft.|dotnet'
    '0xc0000142|A|Application|Échec d''initialisation d''une DLL.|Réparer Windows (DISM + SFC) puis réinstaller le programme.|dismsfc'
    '0xc000021a|C|Démarrage|Erreur système fatale au démarrage (Winlogon/CSRSS).|Restaurer un point de restauration ; sinon réparation du démarrage depuis une clé d''installation.|rstrui'
    '0xc0000225,0xc0000098,0xc0000034|C|Démarrage|Fichier de démarrage (BCD) manquant ou abîmé.|Démarrer sur une clé d''installation Windows > Réparer l''ordinateur > Réparation du démarrage.|guide'
    '0xc000000e|C|Démarrage|Disque de démarrage introuvable.|Vérifier l''ordre de démarrage dans le BIOS et le branchement du disque.|uefi'
    '0xc0000185|C|Démarrage|Erreur de lecture du disque au démarrage.|Vérifier le câble et le disque ; sauvegarder vite les données.|chkscan'
    '0x80131500,0x80073cf3,0x80073d02,0x803f8001|A|Microsoft Store|Erreur du Microsoft Store ou d''installation d''application.|Réinitialiser le cache du Store (wsreset), puis réessayer.|store'
    '0x887a0005,0x887a0006,0x887a0007|A|Carte graphique|DXGI : la carte graphique a planté ou cessé de répondre.|Réinstaller le pilote graphique officiel, retirer l''overclocking, vérifier l''alimentation.|gpu-driver'
    '0x11b,0x709,0xbcb|A|Imprimante|Imprimante partagée ou par défaut impossible à utiliser.|Ouvrir les imprimantes, supprimer puis réinstaller l''imprimante avec le pilote du fabricant.|printer'
)

Add-CodeDb 'bsod' @(
    '0xa,IRQL_NOT_LESS_OR_EQUAL|C|Écran bleu|Un pilote a accédé à une mauvaise zone mémoire (pilote ou RAM).|Mettre à jour les pilotes, retirer l''overclocking/XMP, tester la mémoire.|drivers'
    '0xd1,DRIVER_IRQL_NOT_LESS_OR_EQUAL|C|Écran bleu|Pilote défectueux (souvent réseau, Wi-Fi ou carte graphique).|Mettre à jour les pilotes réseau et graphique.|drivers'
    '0x1a,MEMORY_MANAGEMENT|C|Écran bleu|Erreur de gestion de la mémoire (RAM souvent).|Tester la mémoire ; désactiver XMP/EXPO ; tester les barrettes une par une.|mdsched'
    '0x50,PAGE_FAULT_IN_NONPAGED_AREA|C|Écran bleu|Accès à une mémoire invalide (RAM, pilote ou antivirus).|Tester la mémoire, mettre à jour les pilotes, désinstaller l''antivirus tiers.|mdsched'
    '0x3b,SYSTEM_SERVICE_EXCEPTION|C|Écran bleu|Exception dans un service système (souvent pilote graphique).|Mettre à jour les pilotes, surtout le graphique ; réparer Windows.|drivers'
    '0x7e,SYSTEM_THREAD_EXCEPTION_NOT_HANDLED|C|Écran bleu|Un pilote a planté.|Mettre à jour les pilotes ; le nom du fichier .sys indique le pilote fautif.|drivers'
    '0x1e,KMODE_EXCEPTION_NOT_HANDLED|C|Écran bleu|Erreur d''un pilote en mode noyau.|Mettre à jour les pilotes et le BIOS.|drivers'
    '0xef,CRITICAL_PROCESS_DIED|C|Écran bleu|Un processus essentiel de Windows s''est arrêté.|Réparer Windows (DISM + SFC) et vérifier le disque.|dismsfc'
    '0x7b,INACCESSIBLE_BOOT_DEVICE|C|Écran bleu|Le disque de démarrage est inaccessible (mode SATA changé, pilote, disque).|Remettre le mode SATA d''origine (AHCI/RAID) dans le BIOS ; vérifier le disque.|uefi'
    '0xed,UNMOUNTABLE_BOOT_VOLUME|C|Écran bleu|Volume de démarrage illisible.|Réparer le disque (chkdsk au redémarrage).|chkfull'
    '0x124,WHEA_UNCORRECTABLE_ERROR|C|Écran bleu|Erreur matérielle (processeur, température, alimentation, overclocking).|Retirer l''overclocking, remettre le BIOS par défaut, vérifier températures et alimentation.|uefi'
    '0x101,CLOCK_WATCHDOG_TIMEOUT|C|Écran bleu|Le processeur ne répond plus (instabilité, BIOS).|Mettre à jour le BIOS, retirer l''overclocking.|board-site'
    '0x9c,MACHINE_CHECK_EXCEPTION|C|Écran bleu|Erreur matérielle grave du processeur.|BIOS par défaut, vérifier refroidissement et alimentation.|uefi'
    '0x133,DPC_WATCHDOG_VIOLATION|C|Écran bleu|Un pilote bloque le système (souvent SSD/stockage).|Mettre à jour le firmware du SSD et les pilotes de stockage/chipset.|drivers'
    '0x9f,DRIVER_POWER_STATE_FAILURE|C|Écran bleu|Pilote bloqué lors de la mise en veille.|Mettre à jour les pilotes ; désactiver le démarrage rapide.|drivers'
    '0x116,VIDEO_TDR_FAILURE|C|Écran bleu|La carte graphique ne répond plus.|Réinstaller le pilote graphique, retirer l''overclocking GPU, vérifier l''alimentation.|gpu-driver'
    '0x119,VIDEO_SCHEDULER_INTERNAL_ERROR|C|Écran bleu|Erreur du pilote graphique.|Réinstaller le pilote graphique officiel.|gpu-driver'
    '0x139,KERNEL_SECURITY_CHECK_FAILURE|C|Écran bleu|Corruption détectée (pilote ou RAM).|Mettre à jour les pilotes, tester la mémoire.|drivers'
    '0x19,BAD_POOL_HEADER|C|Écran bleu|Corruption de la mémoire (pilote, RAM, antivirus).|Tester la mémoire, désinstaller l''antivirus tiers, mettre à jour les pilotes.|mdsched'
    '0xc2,BAD_POOL_CALLER|C|Écran bleu|Un pilote a mal utilisé la mémoire.|Mettre à jour les pilotes.|drivers'
    '0xc5,DRIVER_CORRUPTED_EXPOOL|C|Écran bleu|Un pilote a corrompu la mémoire.|Mettre à jour les pilotes.|drivers'
    '0xd5,DRIVER_PAGE_FAULT_IN_FREED_SPECIAL_POOL|C|Écran bleu|Un pilote a utilisé une mémoire déjà libérée.|Mettre à jour les pilotes.|drivers'
    '0xfc,ATTEMPTED_EXECUTE_OF_NOEXECUTE_MEMORY|C|Écran bleu|Un pilote a exécuté une zone mémoire interdite.|Mettre à jour les pilotes, analyser le PC (onglet Sécurité).|drivers'
    '0x24,NTFS_FILE_SYSTEM|C|Écran bleu|Erreur du système de fichiers NTFS.|Réparer le disque (chkdsk au redémarrage).|chkfull'
    '0x7a,KERNEL_DATA_INPAGE_ERROR|C|Écran bleu|Lecture impossible depuis le disque (disque, câble, RAM).|Vérifier le disque et son câble, tester la mémoire.|chkfull'
    '0xf4,CRITICAL_OBJECT_TERMINATION|C|Écran bleu|Processus critique arrêté (souvent le disque).|Vérifier le disque et son câble.|chkscan'
    '0x154,UNEXPECTED_STORE_EXCEPTION|C|Écran bleu|Erreur du stockage (SSD/disque).|Vérifier le disque, mettre à jour le firmware du SSD.|chkscan'
    '0x7f,UNEXPECTED_KERNEL_MODE_TRAP|C|Écran bleu|Erreur matérielle ou overclocking.|Retirer l''overclocking, tester la mémoire.|mdsched'
    '0x109,CRITICAL_STRUCTURE_CORRUPTION|C|Écran bleu|Structure du noyau corrompue (RAM ou pilote).|Tester la mémoire, mettre à jour les pilotes.|mdsched'
    '0xc4,DRIVER_VERIFIER_DETECTED_VIOLATION|C|Écran bleu|Le vérificateur de pilotes est activé et a détecté un pilote fautif.|Désactiver le vérificateur de pilotes (verifier /reset) puis mettre à jour le pilote.|verifier'
    '0xe2,MANUALLY_INITIATED_CRASH|I|Écran bleu|Plantage provoqué volontairement (clavier ou outil).|Rien à faire.|none'
)

Add-CodeDb 'device' @(
    '1|A|Gestionnaire de périphériques|Périphérique mal configuré (pilote absent ou incorrect).|Réinstaller le pilote du périphérique.|drivers'
    '3|A|Gestionnaire de périphériques|Pilote corrompu ou mémoire insuffisante.|Désinstaller le périphérique puis rechercher les pilotes.|drivers'
    '10|A|Gestionnaire de périphériques|Le périphérique ne peut pas démarrer.|Mettre à jour ou réinstaller le pilote (site du fabricant).|drivers'
    '12|A|Gestionnaire de périphériques|Ressources insuffisantes (conflit).|Désactiver un périphérique en conflit ; mettre à jour le BIOS.|devmgr'
    '14|I|Gestionnaire de périphériques|Redémarrage nécessaire.|Redémarrer le PC.|reboot'
    '18|A|Gestionnaire de périphériques|Pilotes à réinstaller.|Réinstaller le pilote.|drivers'
    '19|A|Gestionnaire de périphériques|Informations du registre incomplètes ou abîmées.|Désinstaller le périphérique puis rechercher les modifications ; réparer Windows.|devmgr'
    '21|I|Gestionnaire de périphériques|Windows est en train de retirer le périphérique.|Attendre puis redémarrer.|reboot'
    '22|I|Gestionnaire de périphériques|Périphérique désactivé.|Clic droit > Activer le périphérique.|devmgr'
    '24|A|Gestionnaire de périphériques|Périphérique absent ou mal branché.|Vérifier le branchement ; débrancher puis rebrancher.|devmgr'
    '28|A|Gestionnaire de périphériques|Pilote non installé.|Rechercher les pilotes (Windows Update ou site du fabricant).|wu-drivers'
    '29|A|Gestionnaire de périphériques|Désactivé dans le BIOS.|Activer le périphérique dans le BIOS.|uefi'
    '31|A|Gestionnaire de périphériques|Windows ne peut pas charger le pilote.|Réinstaller le pilote.|drivers'
    '32|A|Gestionnaire de périphériques|Service du pilote désactivé.|Réinstaller le pilote.|drivers'
    '33,34,35,36|A|Gestionnaire de périphériques|Problème de ressources ou de BIOS.|Mettre à jour le BIOS de la carte mère.|board-site'
    '37,38,39,40,41|A|Gestionnaire de périphériques|Le pilote ne se charge pas ou est abîmé.|Désinstaller le périphérique puis réinstaller le pilote du fabricant.|drivers'
    '42|I|Gestionnaire de périphériques|Périphérique en double.|Redémarrer le PC.|reboot'
    '43|A|Gestionnaire de périphériques|Windows a arrêté le périphérique car il a signalé un problème.|Réinstaller le pilote ; pour une carte graphique : pilote officiel, câble, alimentation ; pour l''USB : autre port.|drivers'
    '44,47|I|Gestionnaire de périphériques|Périphérique arrêté ou préparé pour le retrait.|Débrancher puis rebrancher, ou redémarrer.|reboot'
    '45|I|Gestionnaire de périphériques|Périphérique non connecté actuellement.|Normal s''il est débranché.|none'
    '48|A|Gestionnaire de périphériques|Pilote bloqué car incompatible.|Installer un pilote récent compatible avec cette version de Windows.|wu-drivers'
    '49|A|Gestionnaire de périphériques|Registre système trop volumineux.|Réparer Windows (DISM + SFC).|dismsfc'
    '52|A|Gestionnaire de périphériques|Signature numérique du pilote non valide.|Installer le pilote signé depuis Windows Update ou le site du fabricant.|wu-drivers'
)

Add-CodeDb 'event' @(
    '41|C|Événement (Kernel-Power)|Le PC s''est arrêté brutalement (coupure, plantage, alimentation).|Voir le moniteur de fiabilité ; vérifier l''alimentation et la température.|reliability'
    '6008|A|Événement (EventLog)|L''arrêt précédent était inattendu.|Voir le moniteur de fiabilité pour la cause.|reliability'
    '1001|A|Événement (BugCheck / WER)|Écran bleu ou rapport de plantage enregistré.|Ouvrir le moniteur de fiabilité ; le code d''arrêt indique la cause.|reliability'
    '1000,1002|A|Événement (Application)|Une application a planté ou ne répondait plus.|Mettre à jour les applications.|apps-update'
    '7000,7009,7011,7023,7024,7031,7034|A|Événement (Services)|Un service n''a pas démarré ou s''est arrêté.|Ouvrir les services et vérifier celui indiqué ; mettre à jour ou réinstaller le programme associé.|services'
    '10016,10010|I|Événement (DCOM)|Avertissement interne de Windows sans conséquence.|Rien à faire : à ignorer.|none'
    '129,153|A|Événement (stockage)|Le disque a mis trop de temps à répondre.|Mettre à jour le firmware du SSD et les pilotes de stockage ; désactiver l''économie d''énergie PCI Express.|aspm'
    '7,11,51,157|C|Événement (disque)|Erreur de lecture/écriture sur le disque.|Sauvegarder les données, vérifier le disque et son câble.|chkscan'
    '55,98|A|Événement (NTFS)|Système de fichiers abîmé.|Réparer le disque (chkdsk au redémarrage).|chkfull'
    '4101|A|Événement (Display)|Le pilote graphique a cessé de répondre puis a récupéré.|Réinstaller le pilote graphique officiel, retirer l''overclocking.|gpu-driver'
    '17,18,19,47|A|Événement (WHEA)|Erreur matérielle signalée (processeur, mémoire, PCI Express).|Retirer l''overclocking, mettre à jour le BIOS, tester la mémoire.|uefi'
    '37|I|Événement (processeur)|Fréquence du processeur limitée (souvent chaleur).|Dépoussiérer, vérifier le refroidissement et le mode d''alimentation.|power'
    '1014|I|Événement (DNS)|Délai de résolution DNS dépassé.|Réparer le réseau si c''est fréquent.|network'
    '219|A|Événement (Kernel-PnP)|Un pilote ne s''est pas chargé.|Analyser les pilotes.|drivers'
    '4625|A|Événement (sécurité)|Échec d''ouverture de session (mauvais mot de passe).|Normal si c''est une erreur de saisie ; s''il y en a beaucoup, vérifier les accès à distance.|none'
)

Add-CodeDb 'mysql' @(
    '1045|A|MySQL / MariaDB|Accès refusé : utilisateur ou mot de passe incorrect.|Vérifier l''utilisateur et le mot de passe dans la configuration du programme.|none'
    '1049|A|MySQL / MariaDB|Base de données inconnue.|Créer la base ou corriger son nom dans la configuration.|none'
    '1054|A|MySQL / MariaDB|Colonne inconnue : la base n''est pas à la même version que le programme.|Appliquer les mises à jour SQL correspondant à la version du programme.|claude'
    '1062|I|MySQL / MariaDB|Entrée en double : la ligne existe déjà (clé primaire).|Sans gravité si c''est au démarrage. Sinon supprimer le doublon ou utiliser INSERT IGNORE / REPLACE.|claude'
    '1064|A|MySQL / MariaDB|Erreur de syntaxe SQL : la requête ne correspond pas à la base (version différente, fichier .sql abîmé).|Mettre la base et le programme à la même version (appliquer les mises à jour SQL), ou corriger le fichier .sql.|claude'
    '1146|A|MySQL / MariaDB|Table inexistante : base incomplète ou pas à jour.|Importer les fichiers SQL de base puis les mises à jour.|claude'
    '1215,1216,1217,1451,1452|A|MySQL / MariaDB|Contrainte de clé étrangère non respectée.|Insérer d''abord les lignes parentes, ou vérifier l''ordre d''import.|claude'
    '1205,1213|A|MySQL / MariaDB|Verrou : délai dépassé ou interblocage.|Relancer l''opération ; éviter les traitements simultanés.|none'
    '1366,1292,1067,1406|A|MySQL / MariaDB|Valeur refusée (mode strict, date, encodage ou longueur).|Corriger la donnée ou adapter sql_mode du serveur.|claude'
    '1040|A|MySQL / MariaDB|Trop de connexions.|Augmenter max_connections ou fermer les connexions inutiles.|none'
    '1153,2006|A|MySQL / MariaDB|Paquet trop gros ou connexion perdue.|Augmenter max_allowed_packet dans my.ini puis redémarrer le service MySQL.|services'
    '2002,2003,2013|A|MySQL / MariaDB|Serveur MySQL injoignable (service arrêté, port 3306 bloqué).|Démarrer le service MySQL/MariaDB et vérifier le pare-feu.|services'
)

Add-CodeDb 'http' @(
    '400|A|Web (HTTP)|Requête incorrecte.|Vérifier l''adresse ou les paramètres envoyés.|none'
    '401,403|A|Web (HTTP)|Accès refusé (identifiants ou droits).|Se reconnecter ou vérifier la clé/le compte.|none'
    '404|A|Web (HTTP)|Page ou fichier introuvable.|Vérifier l''adresse.|none'
    '408,504|A|Web (HTTP)|Délai dépassé.|Réessayer ; vérifier la connexion.|network'
    '429|I|Web (HTTP)|Trop de requêtes.|Patienter avant de réessayer.|none'
    '500,502,503|I|Web (HTTP)|Erreur du serveur distant.|Réessayer plus tard : le problème vient du site.|none'
)

# Messages sans code : motif → explication
$MsgPatterns = @(
    @{ R = 'Duplicate entry'; Sev = 'I'; T = 'Base de données'; S = 'Entrée en double : la ligne existe déjà.'; F = 'Sans gravité au démarrage ; sinon supprimer le doublon.'; A = 'claude' }
    @{ R = 'SQL syntax|parsing SQL|syntax error'; Sev = 'A'; T = 'Base de données'; S = 'Requête SQL refusée : la base et le programme ne sont pas à la même version.'; F = 'Mettre la base de données à jour avec les fichiers SQL de la version du programme.'; A = 'claude' }
    @{ R = "does ?n[o']t exist|not exist|n'existe pas|doesn't exist"; Sev = 'I'; T = 'Donnée manquante'; S = 'Référence vers une donnée absente (table, fichier ou identifiant).'; F = 'En général un avertissement sans gravité. Pour le faire disparaître : mettre les données (base, fichiers) à la même version que le programme.'; A = 'claude' }
    @{ R = 'access (is )?denied|accès refusé|permission denied|unauthorized'; Sev = 'A'; T = 'Droits'; S = 'Accès refusé.'; F = 'Lancer en administrateur, vérifier les droits du dossier ou les identifiants.'; A = 'claude' }
    @{ R = 'timed? ?out|délai d.attente|time-out'; Sev = 'A'; T = 'Délai dépassé'; S = 'Une opération a pris trop de temps (réseau, disque ou serveur).'; F = 'Vérifier la connexion et que le serveur/service visé fonctionne.'; A = 'network' }
    @{ R = 'out of memory|mémoire insuffisante|OutOfMemory|cannot allocate'; Sev = 'C'; T = 'Mémoire'; S = 'Mémoire insuffisante.'; F = 'Fermer des programmes, augmenter le fichier d''échange, tester la RAM.'; A = 'mdsched' }
    @{ R = 'no space left|disk full|espace disque insuffisant|not enough (disk )?space'; Sev = 'C'; T = 'Disque'; S = 'Disque plein.'; F = 'Libérer de la place (onglet Espace disque).'; A = 'temp' }
    @{ R = 'connection refused|actively refused|refusé la connexion|could not connect|unable to connect|can.t connect'; Sev = 'A'; T = 'Connexion'; S = 'Connexion impossible : le service visé n''est pas démarré ou est bloqué.'; F = 'Démarrer le service (ex. MySQL), vérifier le port et le pare-feu.'; A = 'services' }
    @{ R = 'certificate|certificat|SSL|TLS handshake'; Sev = 'A'; T = 'Sécurité'; S = 'Erreur de certificat.'; F = 'Mettre la date et l''heure à jour automatiquement ; mettre le programme à jour.'; A = 'time' }
    @{ R = '\.dll|failed to load|could not load|unable to load|module introuvable'; Sev = 'A'; T = 'Fichier manquant'; S = 'Un composant (DLL ou module) n''a pas pu être chargé.'; F = 'Installer les Visual C++ Redistributable, puis réinstaller le programme.'; A = 'vcredist' }
    @{ R = 'corrupt|corrompu|endommagé'; Sev = 'A'; T = 'Fichier abîmé'; S = 'Données ou fichier corrompu.'; F = 'Réparer Windows (DISM + SFC) et vérifier le disque ; réinstaller le programme concerné.'; A = 'dismsfc' }
    @{ R = 'crash|segmentation fault|access violation|stack overflow|unhandled exception|plantage'; Sev = 'C'; T = 'Plantage'; S = 'Le programme a planté.'; F = 'Mettre le programme à jour ; donner le message à Claude pour une analyse détaillée.'; A = 'claude' }
    @{ R = 'not found|introuvable|missing|manquant'; Sev = 'A'; T = 'Élément introuvable'; S = 'Un fichier, réglage ou élément attendu est introuvable.'; F = 'Vérifier le chemin et l''installation du programme.'; A = 'claude' }
    @{ R = 'wrong|ignored|ignoré|incompatible|non-existing|not be triggered|probably needs|is required|but no |incohérent'; Sev = 'I'; T = 'Donnée incohérente'; S = 'Donnée incohérente ou incomplète : le programme l''ignore.'; F = 'Sans gravité en général. Pour la faire disparaître : mettre les données (base de données, fichiers) à la même version que le programme.'; A = 'claude' }
    @{ R = 'deprecated|obsolète'; Sev = 'I'; T = 'Avertissement'; S = 'Fonction ou réglage obsolète.'; F = 'Sans conséquence immédiate ; mettre à jour la configuration à l''occasion.'; A = 'none' }
)

function ConvertTo-Int32([long]$v) { if ($v -gt 0x7FFFFFFF) { [int]($v - 0x100000000) } else { [int]$v } }

function Get-WinMessage([long]$Code) {
    try { $m = (New-Object ComponentModel.Win32Exception (ConvertTo-Int32 $Code)).Message } catch { return '' }
    if (-not $m -or $m -match 'Unknown error|Erreur inconnue|inconnue \(0x') { '' } else { $m.Trim() }
}

function Get-CodeEntry([string]$Kind, [string]$Key) { $CodeDb["$Kind|$($Key.ToLower())"] }

function Get-ErrorAnalysis {
    param([string]$Text)
    $found = [ordered]@{}
    $lines = @($Text -split "`r?`n" | Where-Object { $_.Trim() })
    if ($lines.Count -gt 50000) { $lines = $lines[-50000..-1] }
    $single = ($lines.Count -eq 1 -and $lines[0].Trim().Length -le 40)

    $add = {
        param($Key, $Code, $E, [string]$Line, [string]$SensOverride)
        if (-not $found.Contains($Key)) {
            $found[$Key] = [pscustomobject]@{ Code = $Code; E = $E; Sens = $(if ($SensOverride) { $SensOverride } else { $E.Sens }); Nb = 0; Lignes = (New-Object System.Collections.ArrayList) }
        }
        $f = $found[$Key]; $f.Nb++
        if ($f.Lignes.Count -lt 5 -and $Line) { [void]$f.Lignes.Add($Line.Trim().Substring(0, [math]::Min(400, $Line.Trim().Length))) }
    }

    foreach ($line in $lines) {
        $hit = $false
        # Codes hexadécimaux : 0x80070005, 0xC000021A, 0x0000007E, ou 80070005 isolé
        $hexes = @([regex]::Matches($line, '(?i)\b0x([0-9a-f]{1,8})\b') | ForEach-Object { $_.Groups[1].Value })
        if ($single -or $line -match '(?i)code|erreur|error|échec|fail|hresult|status') {
            $hexes += @([regex]::Matches($line, '(?i)(?<![\w-])([8c][0-9a-f]{7})(?![\w-])') | ForEach-Object { $_.Groups[1].Value })
        }
        foreach ($h in ($hexes | Select-Object -Unique)) {
            $v = [Convert]::ToInt64($h, 16)
            if (($v -band 0xF0000000L) -eq 0x10000000 -and $v -lt 0x10001000) { $v = $v -band 0x0FFFFFFF }  # 0x1000007E = 0x7E
            $k = '0x' + $v.ToString('x')
            $e = $null
            if ($v -lt 0x1000) { $e = Get-CodeEntry 'bsod' $k }
            if (-not $e) { $e = Get-CodeEntry 'hex' $k }
            if ($e) { & $add "hex|$k" $k.ToUpper().Replace('0X', '0x') $e $line; $hit = $true; continue }
            if ($v -ge 0x80000000L) {
                $msg = if (($v -band 0xFFFF0000L) -eq 0x80070000L) { Get-WinMessage ($v -band 0xFFFF) } else { Get-WinMessage $v }
                $type = if (($v -band 0xF0000000L) -eq 0xC0000000L) { 'Windows (NTSTATUS)' } else { 'Windows (HRESULT)' }
                $e = [pscustomobject]@{ Sev = 'A'; Type = $type; Sens = $(if ($msg) { $msg } else { 'Code non répertorié dans la base de PC Inspecteur.' }); Sol = 'Rechercher ce code sur le web ou demander à Claude avec le message complet.'; Fix = 'codesearch' }
                & $add "hex|$k" $k.ToUpper().Replace('0X', '0x') $e $line; $hit = $true
            }
        }
        # Noms d'écran bleu : IRQL_NOT_LESS_OR_EQUAL…
        $nameSrc = if ($single) { $line.ToUpper() } else { $line }
        foreach ($m in [regex]::Matches($nameSrc, '\b[A-Z][A-Z0-9_]{7,}\b')) {
            $e = Get-CodeEntry 'bsod' $m.Value
            if ($e) { & $add "bsod|$($m.Value)" $m.Value $e $line; $hit = $true }
        }
        # Gestionnaire de périphériques : « Code 43 »
        $devCtx = ($single -or $line -match '(?i)périph|device|gestionnaire|pilote|driver|usb|carte')
        if ($devCtx -and $line -match '(?i)\bcode\s*\(?\s*(\d{1,2})\b') {
            $e = Get-CodeEntry 'device' $matches[1]
            if ($e) { & $add "device|$($matches[1])" "Code $($matches[1])" $e $line; $hit = $true }
        }
        # Observateur d'événements : « ID d'événement 41 », « Event ID 41 »
        if ($line -match "(?i)(?:event\s*id|eventid|id\s+(?:d'|de l')\s*événement|événement\s*(?:id)?)\s*[:=#]?\s*(\d{1,5})\b") {
            $e = Get-CodeEntry 'event' $matches[1]
            if ($e) { & $add "event|$($matches[1])" "Événement $($matches[1])" $e $line; $hit = $true }
        }
        # MySQL / MariaDB : « [1062] », « ERROR 1064 »
        foreach ($m in [regex]::Matches($line, '(?i)(?:\[(\d{4})\]|\berror\s*:?\s*(\d{4})\b)')) {
            $n = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
            $e = Get-CodeEntry 'mysql' $n
            if ($e) { & $add "mysql|$n" "MySQL $n" $e $line; $hit = $true }
        }
        # HTTP : « HTTP 404 », « status 503 »
        if ($line -match '(?i)\b(?:http(?:/\d\.\d)?|status(?:\s*code)?)\s*[:=]?\s*([45]\d\d)\b') {
            $e = Get-CodeEntry 'http' $matches[1]
            if ($e) { & $add "http|$($matches[1])" "HTTP $($matches[1])" $e $line; $hit = $true }
        }
        # Erreur Win32 en décimal : « erreur 5 », « error code 87 »
        if (-not $hit -and $line -match "(?i)(?:code d'erreur|error code|erreur|error)\s*[:=#]?\s*(\d{1,5})\b") {
            $n = [int]$matches[1]; $msg = Get-WinMessage $n
            if ($msg) {
                $e = [pscustomobject]@{ Sev = 'A'; Type = 'Windows (Win32)'; Sens = $msg; Sol = 'Le message indique la cause ; rechercher le code avec le nom du programme ou demander à Claude.'; Fix = 'codesearch' }
                & $add "win32|$n" "Erreur $n" $e $line; $hit = $true
            }
        }
        # Nombre seul tapé dans la zone : toutes les interprétations possibles
        if ($single -and $line.Trim() -match '^\d{1,5}$') {
            $n = $line.Trim()
            foreach ($kind in 'device', 'event', 'mysql', 'http') {
                $e = Get-CodeEntry $kind $n
                if ($e -and -not $found.Contains("$kind|$n")) { & $add "$kind|$n" "$n" $e $line; $hit = $true }
            }
            $msg = if ($hit) { '' } else { Get-WinMessage ([int]$n) }
            if ($msg) { & $add "win32|$n" "$n" ([pscustomobject]@{ Sev = 'A'; Type = 'Windows (Win32)'; Sens = $msg; Sol = 'Rechercher le code avec le nom du programme ou demander à Claude.'; Fix = 'codesearch' }) $line; $hit = $true }
        }
        if ($hit) { continue }

        # Lignes sans code : regroupées par modèle (les nombres sont remplacés par #)
        $tpl = ($line.Trim() -replace '\d+', '#' -replace '\s+', ' ')
        if ($tpl.Length -gt 160) { $tpl = $tpl.Substring(0, 160) }
        $p = $MsgPatterns | Where-Object { $line -match "(?i)$($_.R)" } | Select-Object -First 1
        if ($p) {
            $e = [pscustomobject]@{ Sev = $p.Sev; Type = $p.T; Sens = $p.S; Sol = $p.F; Fix = $p.A }
            & $add "msg|$tpl" '—' $e $line $tpl
        } else {
            $isErr = $line -match '(?i)error|erreur|fail|échec|exception|fatal|critical|critique|warn|avertissement|invalid|non valide|unable|impossible'
            $e = [pscustomobject]@{ Sev = $(if ($isErr) { 'A' } else { 'I' }); Type = 'Message'; Sens = 'Message non reconnu.'; Sol = 'Demander à Claude : le message lui est envoyé pour analyse.'; Fix = 'claude' }
            & $add "msg|$tpl" '—' $e $line $tpl
        }
    }

    $sevName = @{ C = 'Critique'; A = 'Avertissement'; I = 'Info' }
    $rows = foreach ($f in $found.Values) {
        $sev = $sevName["$($f.E.Sev)"]; if (-not $sev) { $sev = 'Avertissement' }
        $fixKey = if ($f.E.Fix -and $Fixes.ContainsKey($f.E.Fix)) { $f.E.Fix } else { 'claude' }
        $title = if ($f.Code -ne '—') { "$($f.Code) · $($f.E.Type)" } else { $f.E.Type }
        $lbl = switch ($fixKey) { 'none' { '—' } 'claude' { '🤖 Analyser' } 'codesearch' { '🔎 Rechercher' } default { if ($Fixes[$fixKey].Run) { '🔧 Corriger' } else { '📋 Comment faire' } } }
        [pscustomobject]@{
            Icone = $SevIcon[$sev]; Gravite = $sev; Code = $f.Code; Type = $f.E.Type
            Signification = $(if ($f.Code -eq '—') { "$($f.E.Sens)`n« $($f.Sens) »" } else { $f.Sens })
            Solution = $f.E.Sol; Nb = $f.Nb
            Source = $title; Probleme = $f.Sens; Message = ($f.Lignes -join "`n")
            Action = $fixKey; Target = ''; ActionLabel = $lbl; HasAction = ($fixKey -ne 'none')
            Rang = @{ Critique = 0; Avertissement = 1; Info = 2 }[$sev]; Connu = [int]($f.Code -ne '—')
        }
    }
    @($rows | Sort-Object Rang, @{ Expression = 'Connu'; Descending = $true }, @{ Expression = 'Nb'; Descending = $true } | Select-Object -First 300)
}

function Start-CodeAnalysis {
    $t = $Ui.TxtCodeInput.Text
    if (-not $t.Trim()) { Set-Status 'Coller ou taper un code d''erreur (ex. 0x80070005, Code 43, IRQL_NOT_LESS_OR_EQUAL) ou un journal.'; return }
    $Window.Cursor = 'Wait'
    try { $rows = @(Get-ErrorAnalysis $t) } finally { $Window.Cursor = $null }
    $script:CodeRows = $rows
    $Ui.GridCodes.ItemsSource = $rows
    $nLines = @($t -split "`r?`n" | Where-Object { $_.Trim() }).Count
    $known = @($rows | Where-Object { $_.Connu }).Count
    $Ui.TxtCodeSummary.Text = if ($rows.Count) {
        "$nLines ligne(s) analysée(s) : $known code(s) reconnu(s), $($rows.Count - $known) type(s) de message. Cliquer sur « Solution directe » pour le détail, ou « Demander à Claude » pour une analyse complète."
    } else { "Aucun code ni message d'erreur reconnu dans ces $nLines ligne(s). Essayer « Demander à Claude » ou « Rechercher sur le web »." }
    Set-Status 'Analyse des codes erreur terminée.'
}

function Get-CodeSummaryText {
    $t = $Ui.TxtCodeInput.Text.Trim()
    if ($script:CodeRows -and @($script:CodeRows).Count -gt 0) {
        $s = (@($script:CodeRows) | Select-Object -First 40 | ForEach-Object { "- [$($_.Nb) fois] $($_.Code) $($_.Type) : $(($_.Message -split "`n")[0])" }) -join "`n"
    } else { $s = $t }
    if ($s.Length -gt 5500) { $s = $s.Substring(0, 5500) + "`n[…]" }
    $s
}

$Ui.BtnCodeAnalyze.Add_Click({ Start-CodeAnalysis })
$Ui.TxtCodeInput.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return' -and ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control)) { $e.Handled = $true; Start-CodeAnalysis } })
$Ui.BtnCodePaste.Add_Click({ if ([System.Windows.Clipboard]::ContainsText()) { $Ui.TxtCodeInput.Text = [System.Windows.Clipboard]::GetText(); Start-CodeAnalysis } else { Set-Status 'Le presse-papiers ne contient pas de texte.' } })
$Ui.BtnCodeFile.Add_Click({
    $d = New-Object Microsoft.Win32.OpenFileDialog
    $d.Title = 'Ouvrir un fichier journal'; $d.Filter = 'Journaux et textes (*.log;*.txt;*.err;*.out;*.csv)|*.log;*.txt;*.err;*.out;*.csv|Tous les fichiers (*.*)|*.*'
    if ($d.ShowDialog($Window)) {
        try {
            $fs = [IO.File]::Open($d.FileName, 'Open', 'Read', 'ReadWrite')
            try {
                $max = 8MB; if ($fs.Length -gt $max) { [void]$fs.Seek(-$max, 'End') }
                $txt = (New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8, $true)).ReadToEnd()
            } finally { $fs.Dispose() }
            $Ui.TxtCodeInput.Text = $txt
            Start-CodeAnalysis
            if ((Get-Item -LiteralPath $d.FileName).Length -gt 8MB) { Set-Status 'Fichier volumineux : seule la fin (8 Mo, les erreurs les plus récentes) a été analysée.' }
        } catch { Set-Status "Lecture impossible : $($_.Exception.Message)" }
    }
})
$Ui.BtnCodeClear.Add_Click({ $Ui.TxtCodeInput.Text = ''; $Ui.GridCodes.ItemsSource = $null; $script:CodeRows = $null; $Ui.TxtCodeSummary.Text = '' })
$Ui.BtnCodeClaude.Add_Click({
    if (-not $Ui.TxtCodeInput.Text.Trim()) { Set-Status 'Rien à analyser.'; return }
    if (-not $script:CodeRows) { Start-CodeAnalysis }
    Show-Claude ("Voici des codes ou messages d'erreur (regroupés, avec leur nombre d'apparitions) :`n" + (Get-CodeSummaryText) + "`n`nExplique ce que signifient ces erreurs, lesquelles sont graves et lesquelles sont sans importance, et donne la solution pas à pas pour chacune.")
})
$Ui.BtnCodeWeb.Add_Click({
    $it = $Ui.GridCodes.SelectedItem
    $q = if ($it) { if ($it.Code -ne '—') { "$($it.Code) $($it.Type) solution" } else { ($it.Message -split "`n")[0] } } else { $Ui.TxtCodeInput.Text.Trim() -split "`r?`n" | Select-Object -First 1 }
    if ($q) { Start-Process ('https://www.bing.com/search?q=' + [uri]::EscapeDataString($q.Substring(0, [math]::Min(200, $q.Length)))) }
})
$Ui.GridCodes.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler]{
    param($s, $e)
    $it = $e.OriginalSource.DataContext
    if ($it -and $it.HasAction) { Show-Solution $it }
})
$Ui.GridCodes.Add_MouseDoubleClick({ param($s, $e) $it = $s.SelectedItem; if ($it) { Show-Solution $it } })


# ---------------------------------------------------------------- Mise à jour du logiciel
# version.json (dans le dépôt GitHub) : { "version": "1.2", "sha256": "...", "notes": "..." }
$UpdateBase = 'https://raw.githubusercontent.com/tdominique51100-hue/Pc-inspecteur/main/'
$UpdatePage = 'https://github.com/tdominique51100-hue/Pc-inspecteur'
$script:UpdateInfo = $null

function Start-UpdateCheck {
    param([switch]$Manual)
    if ($Manual) { $Ui.BtnUpdate.IsEnabled = $false }
    Start-Background -Status $(if ($Manual) { 'Recherche d''une mise à jour de PC Inspecteur…' } else { '' }) -Arg @{ Url = $UpdateBase + 'version.json'; Manual = [bool]$Manual } -Work {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $r = Invoke-WebRequest -Uri ($JobArg.Url + '?t=' + [DateTime]::Now.Ticks) -UseBasicParsing -TimeoutSec 20
            $raw = New-Object IO.StreamReader($r.RawContentStream, [Text.Encoding]::UTF8)
            $j = $raw.ReadToEnd() | ConvertFrom-Json
            [pscustomobject]@{ Ok = $true; Version = "$($j.version)"; Sha = "$($j.sha256)"; Notes = "$($j.notes)"; Manual = $JobArg.Manual }
        } catch { [pscustomobject]@{ Ok = $false; Error = $_.Exception.Message; Manual = $JobArg.Manual } }
    } -OnDone {
        param($r)
        $Ui.BtnUpdate.IsEnabled = $true
        if (-not $r -or -not $r.Ok) {
            if ($r -and $r.Manual) {
                $m = "$($r.Error)"
                if ($m -match '404|introuvable|Not Found') { $m = "Le dépôt GitHub n'est pas accessible publiquement (dépôt privé ?)." }
                [void][System.Windows.MessageBox]::Show("Impossible de vérifier les mises à jour :`n$m", $AppName)
                Set-Status 'Vérification des mises à jour impossible.'
            }
            return
        }
        $new = $null; $cur = $null
        if (-not [version]::TryParse($r.Version, [ref]$new) -or -not [version]::TryParse($AppVersion, [ref]$cur)) { return }
        if ($new -gt $cur) {
            $script:UpdateInfo = $r
            $Ui.BtnUpdate.Content = "⬆ Mise à jour $($r.Version)"
            $Ui.BtnUpdate.Background = '#16A34A'
            Set-Status "Une nouvelle version de PC Inspecteur est disponible : $($r.Version). Cliquer sur « Mise à jour » pour l'installer."
            if ($r.Manual) { Install-Update }
        } elseif ($r.Manual) {
            Set-Status "PC Inspecteur est à jour (version $AppVersion)."
            [void][System.Windows.MessageBox]::Show("PC Inspecteur est à jour (version $AppVersion).", $AppName)
        }
    }
}

function Install-Update {
    $u = $script:UpdateInfo
    if (-not $u) { Start-UpdateCheck -Manual; return }
    if (-not $ExePath -or -not (Test-Path $ExePath)) {
        [void][System.Windows.MessageBox]::Show("Version $($u.Version) disponible.`n`nPC Inspecteur a été lancé sans l'exe : téléchargez la nouvelle version sur GitHub.", $AppName)
        Start-Process $UpdatePage; return
    }
    $msg = "Installer la version $($u.Version) de PC Inspecteur (version actuelle : $AppVersion) ?"
    if ($u.Notes) { $msg += "`n`nNouveautés :`n$($u.Notes)" }
    $msg += "`n`nLe fichier « $(Split-Path $ExePath -Leaf) » sera remplacé. Vos configurations et prix enregistrés sont conservés."
    if ("$([System.Windows.MessageBox]::Show($msg, $AppName, 'YesNo', 'Question'))" -ne 'Yes') { return }
    $Ui.BtnUpdate.IsEnabled = $false
    Start-Background -Status "Téléchargement de la version $($u.Version)…" -Arg @{ Url = $UpdateBase + 'PC%20Inspecteur.exe'; Out = "$ExePath.nouveau"; Sha = $u.Sha } -Work {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            if (Test-Path $JobArg.Out) { Remove-Item $JobArg.Out -Force }
            Invoke-WebRequest -Uri ($JobArg.Url + '?t=' + [DateTime]::Now.Ticks) -OutFile $JobArg.Out -UseBasicParsing -TimeoutSec 300
            $h = (Get-FileHash $JobArg.Out -Algorithm SHA256).Hash
            if ($JobArg.Sha -and $h -ne $JobArg.Sha.ToUpper()) {
                Remove-Item $JobArg.Out -Force -ErrorAction SilentlyContinue
                return [pscustomobject]@{ Ok = $false; Error = 'Le fichier téléchargé est incomplet ou différent de la version publiée (empreinte SHA-256 incorrecte). Réessayez plus tard.' }
            }
            [pscustomobject]@{ Ok = $true }
        } catch { [pscustomobject]@{ Ok = $false; Error = $_.Exception.Message } }
    } -OnDone {
        param($r)
        $Ui.BtnUpdate.IsEnabled = $true
        if (-not $r -or -not $r.Ok) {
            [void][System.Windows.MessageBox]::Show("Échec du téléchargement de la mise à jour :`n$(if ($r) { $r.Error })", $AppName)
            Set-Status 'Mise à jour non installée.'; return
        }
        # Windows autorise à renommer un exe en cours d'exécution : l'ancien est mis de côté (supprimé au prochain lancement)
        $old = Join-Path (Split-Path $ExePath) 'PC Inspecteur.ancien.exe'
        try {
            if (Test-Path $old) { Remove-Item $old -Force -ErrorAction Stop }
            [IO.File]::Move($ExePath, $old)
            try { (Get-Item $old -Force).Attributes = 'Hidden' } catch { }
            [IO.File]::Move("$ExePath.nouveau", $ExePath)
        } catch {
            if (-not (Test-Path $ExePath) -and (Test-Path $old)) { try { [IO.File]::Move($old, $ExePath) } catch { } }
            [void][System.Windows.MessageBox]::Show("La nouvelle version est téléchargée mais n'a pas pu remplacer l'ancienne :`n$($_.Exception.Message)`n`nFermez PC Inspecteur, supprimez « $(Split-Path $ExePath -Leaf) » puis renommez « $(Split-Path $ExePath -Leaf).nouveau » en « $(Split-Path $ExePath -Leaf) ».", $AppName)
            Start-Process explorer.exe -ArgumentList "/select,`"$ExePath.nouveau`""
            return
        }
        Set-Status "Version $($script:UpdateInfo.Version) installée."
        if ("$([System.Windows.MessageBox]::Show("Version $($script:UpdateInfo.Version) installée. Redémarrer PC Inspecteur maintenant ?", $AppName, 'YesNo', 'Question'))" -eq 'Yes') {
            Start-Process $ExePath
            $Window.Close()
        }
    }
}
$Ui.BtnUpdate.Add_Click({ if ($script:UpdateInfo) { Install-Update } else { Start-UpdateCheck -Manual } })


# ---------------------------------------------------------------- Démarrage
Initialize-Builder
$Window.Add_ContentRendered({ Start-InventoryScan; Start-LogScan; Start-UpdateCheck; Start-SecurityStatus; Update-ProgList })
$Window.Add_Closed({ $JobTimer.Stop(); foreach ($j in @($script:Jobs)) { try { $j.PS.Stop(); $j.RS.Close() } catch { } } })
if ($Window) { [void]$Window.ShowDialog() }
else {
    $m = if (Test-Path $StartupLog) { (Get-Content $StartupLog -Encoding UTF8 | Select-Object -Last 5) -join "`r`n`r`n" } else { 'Erreur inconnue.' }
    [void][System.Windows.Forms.MessageBox]::Show("PC Inspecteur n'a pas pu ouvrir sa fenêtre :`r`n`r`n$m`r`n`r`nDétails : $StartupLog", 'PC Inspecteur', 'OK', 'Error')
    exit 2
}
