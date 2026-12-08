<#
    RoboGestion - Gestionnaire de scripts Robocopy sans droits administrateur
    ---------------------------------------------------------------------------
    - Rédige automatiquement des scripts .cmd Robocopy à partir d'un formulaire
    - Liste les tâches enregistrées (planification, prochaine exécution, dernier résultat)
    - Planifie les tâches dans le Planificateur de tâches Windows sous le compte
      de l'utilisateur courant (aucun droit administrateur requis)
    Lancer via « Lancer RoboGestion.cmd ».
#>

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# --------------------------------------------------------------------------
#  Emplacements
# --------------------------------------------------------------------------
$Root       = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$ScriptsDir = Join-Path $Root 'Scripts'
$LogsDir    = Join-Path $Root 'Journaux'
$HistFile   = Join-Path $LogsDir 'historique.csv'
$Launcher   = Join-Path $ScriptsDir '_lanceur_invisible.vbs'
$TaskPrefix = 'RoboGestion - '
$Utf8NoBom  = New-Object System.Text.UTF8Encoding($false)

foreach ($d in @($ScriptsDir, $LogsDir)) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d | Out-Null }
}
if (-not (Test-Path -LiteralPath $Launcher)) {
    # Petit lanceur qui exécute le .cmd sans afficher de fenêtre
    $vbs = 'Set sh = CreateObject("WScript.Shell")' + "`r`n" +
           'sh.Run "cmd.exe /c """ & WScript.Arguments(0) & """", 0, True' + "`r`n"
    [IO.File]::WriteAllText($Launcher, $vbs, [Text.Encoding]::ASCII)
}

$ManualHelper = Join-Path $ScriptsDir '_execution_manuelle.ps1'
$helperCode = @'
# Généré par RoboGestion : exécution manuelle d'une copie avec progression
param([string]$CmdPath, [string]$Titre)
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
try { $Host.UI.RawUI.WindowTitle = "RoboGestion - $Titre (copie en cours)" } catch { }
# Désactive le mode « Édition rapide » : un clic dans la fenêtre ne met plus la copie en pause
try {
    Add-Type -Namespace RoboGestion -Name ConsoleMode -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
"@
    $h = [RoboGestion.ConsoleMode]::GetStdHandle(-10)
    $m = [uint32]0
    if ([RoboGestion.ConsoleMode]::GetConsoleMode($h, [ref]$m)) {
        $n = $m
        if ($n -band 0x40) { $n = $n - 0x40 }     # retire ENABLE_QUICK_EDIT_MODE
        $n = $n -bor 0x80                          # ENABLE_EXTENDED_FLAGS
        [void][RoboGestion.ConsoleMode]::SetConsoleMode($h, [uint32]$n)
    }
} catch { }
& $CmdPath /progression
$rc = $LASTEXITCODE
try { $Host.UI.RawUI.WindowTitle = "RoboGestion - $Titre (terminée)" } catch { }
Write-Host ''
if ($rc -ge 8) { Write-Host "Copie terminée AVEC DES ERREURS ou non lancée (code $rc) : consultez le journal." -ForegroundColor Red }
else { Write-Host "Copie terminée sans erreur (code $rc)." -ForegroundColor Green }
[void](Read-Host 'Appuyez sur Entrée pour fermer cette fenêtre')
'@
[IO.File]::WriteAllText($ManualHelper, $helperCode, (New-Object System.Text.UTF8Encoding($true)))

$HasTaskModule = [bool](Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)

# --------------------------------------------------------------------------
#  Référentiels
# --------------------------------------------------------------------------
$Modes       = @('Copie', 'Miroir', 'Deplacement')
$ModeLabels  = @('Copie : ajoute et met à jour (ne supprime rien)',
                 'Miroir : copie exacte (SUPPRIME dans la destination)',
                 'Déplacement : copie puis supprime la source')
$PlanTypes   = @('Aucune', 'Quotidienne', 'Hebdomadaire', 'Horaire', 'Ouverture')
$PlanLabels  = @('Aucune (lancement manuel)', 'Tous les jours', 'Certains jours de la semaine',
                 'Toutes les X heures', "À l'ouverture de session")
$Days        = @('Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday')
$DaysFR      = @('Lun', 'Mar', 'Mer', 'Jeu', 'Ven', 'Sam', 'Dim')

# --------------------------------------------------------------------------
#  Fonctions utilitaires
# --------------------------------------------------------------------------
function ConvertTo-SafeName([string]$n) {
    # Supprime les caractères interdits dans un nom de fichier ou dangereux dans un .cmd
    $s = ($n -replace '[\\/:*?"<>|&%^!;=,()]', '_').Trim().TrimEnd('.')
    return ($s -replace '\s{2,}', ' ')
}

function Format-RoboPath([string]$p) {
    # Robocopy interprète "C:\dossier\" comme un guillemet échappé : on retire le \ final
    $p = $p.Trim().Trim('"').TrimEnd('\')
    if ($p -match '^[A-Za-z]:$') { $p += '\.' }
    return $p
}

function Split-List([string]$s) {
    if (-not $s) { return @() }
    return @($s -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Add-Quotes([string]$s) { return '"' + $s + '"' }

function Get-RoboArgs($j) {
    $a = New-Object System.Collections.Generic.List[string]
    $a.Add((Add-Quotes (Format-RoboPath $j.Source)))
    $a.Add((Add-Quotes (Format-RoboPath $j.Destination)))
    foreach ($f in (Split-List $j.Fichiers)) { if ($f -ne '*.*' -and $f -ne '*') { $a.Add((Add-Quotes $f)) } }
    switch ($j.Mode) {
        'Miroir'      { $a.Add('/MIR') }
        'Deplacement' { $a.Add('/MOVE'); if ($j.SousDossiers) { $a.Add('/E') } }
        default       { if ($j.SousDossiers) { $a.Add('/E') } }
    }
    # /COPY:DAT et /DCOPY:T : pas besoin de droits admin (contrairement à /COPYALL, /B, /SEC)
    $a.Add('/COPY:DAT'); $a.Add('/DCOPY:T')
    if ($j.PlusRecents)  { $a.Add('/XO') }
    if ($j.Redemarrable) { $a.Add('/Z') }
    if ($j.NAS)          { $a.Add('/FFT') }
    if ([int]$j.Threads -gt 1) { $a.Add("/MT:$([int]$j.Threads)") }
    $a.Add("/R:$([int]$j.Tentatives)")
    $a.Add("/W:$([int]$j.Attente)")
    $a.Add('/XJ')   # ignore les jonctions (évite les boucles dans les profils Windows)
    $xf = @(Split-List $j.ExclFichiers)
    if ($xf.Count -gt 0) { $a.Add('/XF'); foreach ($x in $xf) { $a.Add((Add-Quotes $x)) } }
    $xd = @(Split-List $j.ExclDossiers)
    if ($xd.Count -gt 0) { $a.Add('/XD'); foreach ($x in $xd) { $a.Add((Add-Quotes $x.TrimEnd('\'))) } }
    return ($a -join ' ')
}

function Get-Paths([string]$safe) {
    [pscustomobject]@{
        Cmd  = Join-Path $ScriptsDir "$safe.cmd"
        Json = Join-Path $ScriptsDir "$safe.robojob.json"
        Log  = Join-Path $LogsDir "$safe.log"
        Task = $TaskPrefix + $safe
        Lnk  = Join-Path ([Environment]::GetFolderPath('Startup')) "$TaskPrefix$safe.lnk"
    }
}

function Save-Job($j) {
    $p    = Get-Paths $j.Nom
    $robo = (Get-RoboArgs $j) -replace '%', '%%'
    $log  = $p.Log -replace '%', '%%'
    $hist = $HistFile -replace '%', '%%'
    $lines = @(
        '@echo off'
        'chcp 65001 >nul'
        "rem ==== Script RoboGestion : $($j.Nom) ===="
        "rem Genere le $(Get-Date -Format 'dd/MM/yyyy HH:mm'). Modifier via RoboGestion (sinon les changements seront ecrases)."
        'setlocal'
        "set `"LOG=$log`""
        "set `"HIST=$hist`""
        'set "LOCK=%LOG%.verrou"'
        'if not exist "%HIST%" >"%HIST%" echo Date;Heure;Tache;Code;Etat'
        'rem Verrou : le fichier reste ouvert pendant toute la copie, une 2e instance ne peut pas l''ouvrir'
        'rem /NP (pas de pourcentage) sauf lancement manuel avec progression'
        'set "NP=/NP"'
        'if /i "%~1"=="/progression" set "NP="'
        "title RoboGestion - $($j.Nom)"
        'set "RC="'
        '2>nul (9>"%LOCK%" call :copie)'
        'if not defined RC goto :deja'
        'set "ETAT=OK"'
        'if %RC% GEQ 8 set "ETAT=ERREUR"'
        ">>`"%HIST%`" echo %DATE%;%TIME:~0,8%;$($j.Nom);%RC%;%ETAT%"
        'endlocal & exit /b %RC%'
        ''
        ':deja'
        'echo.'
        'echo Cette copie est deja en cours d execution (autre fenetre ou tache planifiee). Rien n a ete lance.'
        ">>`"%HIST%`" echo %DATE%;%TIME:~0,8%;$($j.Nom);-;DEJA EN COURS"
        'endlocal & exit /b 16'
        ''
        ':copie'
        'rem Rotation du journal au-dela de 5 Mo'
        'if exist "%LOG%" for %%A in ("%LOG%") do if %%~zA GTR 5000000 move /y "%LOG%" "%LOG%.old" >nul'
        "robocopy $robo %NP% /TEE /UNILOG+:`"%LOG%`""
        'set "RC=%ERRORLEVEL%"'
        'exit /b 0'
    )
    [IO.File]::WriteAllText($p.Cmd, (($lines -join "`r`n") + "`r`n"), $Utf8NoBom)
    [IO.File]::WriteAllText($p.Json, ($j | ConvertTo-Json -Depth 5), $Utf8NoBom)
}

function Get-Jobs {
    $list = @()
    foreach ($f in (Get-ChildItem -LiteralPath $ScriptsDir -Filter '*.robojob.json' -ErrorAction SilentlyContinue)) {
        try {
            $j = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $list += $j
        } catch { }
    }
    return @($list | Sort-Object Nom)
}

function Remove-Planif([string]$safe) {
    $p = Get-Paths $safe
    if ($HasTaskModule) {
        try { Unregister-ScheduledTask -TaskName $p.Task -Confirm:$false -ErrorAction Stop } catch { }
    }
    if (Test-Path -LiteralPath $p.Lnk) { Remove-Item -LiteralPath $p.Lnk -Force }
}

function Get-Launch($j) {
    $p = Get-Paths $j.Nom
    if ($j.Planif.Invisible) {
        return @{ Exe = 'wscript.exe'; Arg = "`"$Launcher`" `"$($p.Cmd)`"" }
    }
    return @{ Exe = 'cmd.exe'; Arg = "/s /c `"`"$($p.Cmd)`"`"" }
}

function New-StartupLink($j) {
    $p = Get-Paths $j.Nom
    $l = Get-Launch $j
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($p.Lnk)
    $sc.TargetPath = $l.Exe
    $sc.Arguments = $l.Arg
    $sc.WorkingDirectory = $ScriptsDir
    $sc.WindowStyle = 7
    $sc.Description = "RoboGestion : $($j.Nom)"
    $sc.Save()
}

function Set-Planif($j) {
    Remove-Planif $j.Nom
    $pl = $j.Planif
    if (-not $pl -or $pl.Type -eq 'Aucune') { return 'Aucune planification (lancement manuel).' }

    if (-not $HasTaskModule) {
        if ($pl.Type -eq 'Ouverture') { New-StartupLink $j; return "Raccourci ajouté au dossier Démarrage de votre session." }
        throw "Le module ScheduledTasks n'est pas disponible sur ce poste : impossible de planifier."
    }

    $p   = Get-Paths $j.Nom
    $l   = Get-Launch $j
    $at  = [datetime]::Today.Add([TimeSpan]::Parse($pl.Heure))
    $usr = "$env:USERDOMAIN\$env:USERNAME"
    switch ($pl.Type) {
        'Quotidienne'  { $trig = New-ScheduledTaskTrigger -Daily -At $at }
        'Hebdomadaire' { $trig = New-ScheduledTaskTrigger -Weekly -DaysOfWeek ([System.DayOfWeek[]]@($pl.Jours)) -At $at }
        'Horaire'      { $trig = New-ScheduledTaskTrigger -Once -At $at -RepetitionInterval (New-TimeSpan -Hours ([int]$pl.Intervalle)) -RepetitionDuration (New-TimeSpan -Days 3650) }
        'Ouverture'    { $trig = New-ScheduledTaskTrigger -AtLogOn -User $usr; $trig.Delay = 'PT2M' }
    }
    try {
        $action    = New-ScheduledTaskAction -Execute $l.Exe -Argument $l.Arg -WorkingDirectory $ScriptsDir
        $principal = New-ScheduledTaskPrincipal -UserId $usr -LogonType Interactive -RunLevel Limited
        $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 12)
        Register-ScheduledTask -TaskName $p.Task -Action $action -Trigger $trig -Principal $principal `
            -Settings $settings -Description "Copie Robocopy générée par RoboGestion : $($j.Nom)" -Force | Out-Null
        return 'Tâche planifiée dans le Planificateur de tâches Windows (sous votre compte).'
    } catch {
        if ($pl.Type -eq 'Ouverture') {
            New-StartupLink $j
            return "Le Planificateur a refusé ; un raccourci a été placé dans le dossier Démarrage de votre session à la place."
        }
        throw "Le Planificateur de tâches a refusé la création : $($_.Exception.Message)"
    }
}

function Get-PlanifText($pl) {
    if (-not $pl) { return '-' }
    switch ($pl.Type) {
        'Quotidienne'  { return "Tous les jours à $($pl.Heure)" }
        'Hebdomadaire' {
            $names = @(); foreach ($d in @($pl.Jours)) { $i = [array]::IndexOf($Days, [string]$d); if ($i -ge 0) { $names += $DaysFR[$i] } }
            return (($names -join ', ') + " à $($pl.Heure)")
        }
        'Horaire'      { return "Toutes les $($pl.Intervalle) h (dès $($pl.Heure))" }
        'Ouverture'    { return "À l'ouverture de session" }
        default        { return 'Manuelle' }
    }
}

function Get-CodeText([int]$c) {
    if ($c -ge 8) { return 'échecs de copie' }
    switch ($c) {
        0 { 'rien à copier' }      1 { 'fichiers copiés' }
        2 { 'fichiers en trop' }   3 { 'copiés + en trop' }
        default { 'différences' }
    }
}

function Get-History {
    if (-not (Test-Path -LiteralPath $HistFile)) { return @() }
    try { return @(Import-Csv -LiteralPath $HistFile -Delimiter ';' -Encoding UTF8) } catch { return @() }
}

# --------------------------------------------------------------------------
#  Interface
# --------------------------------------------------------------------------
function New-Ctl([string]$type, [int]$x, [int]$y, [int]$w, [int]$h, $parent, [string]$text = '') {
    $c = New-Object "System.Windows.Forms.$type"
    $c.Location = New-Object System.Drawing.Point($x, $y)
    $c.Size = New-Object System.Drawing.Size($w, $h)
    if ($text) { $c.Text = $text }
    $parent.Controls.Add($c)
    return $c
}

function Show-Msg([string]$text, [string]$icon = 'Information') {
    [void][System.Windows.Forms.MessageBox]::Show($text, 'RoboGestion', 'OK', $icon)
}
function Ask-YesNo([string]$text) {
    return ([System.Windows.Forms.MessageBox]::Show($text, 'RoboGestion', 'YesNo', 'Warning') -eq 'Yes')
}
function Invoke-Safe([scriptblock]$sb) {
    try { & $sb } catch { Show-Msg $_.Exception.Message 'Error' }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'RoboGestion : scripts Robocopy et planification (sans droits administrateur)'
$form.ClientSize = New-Object System.Drawing.Size(1164, 690)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$bold = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)

# --- Liste des tâches ------------------------------------------------------
$lblList = New-Ctl Label 10 8 400 20 $form 'Tâches enregistrées'
$lblList.Font = $bold
$lv = New-Ctl ListView 10 30 1144 160 $form
$lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.GridLines = $true; $lv.MultiSelect = $false; $lv.HideSelection = $false
foreach ($col in @(@('Nom', 160), @('Source', 230), @('Destination', 230), @('Mode', 85),
                   @('Planification', 160), @('Prochaine exécution', 120), @('État / dernier résultat', 155))) {
    [void]$lv.Columns.Add($col[0], $col[1])
}

$bx = 10
$btnNew  = New-Ctl Button $bx 196 110 28 $form 'Nouvelle tâche';        $bx += 118
$btnDup  = New-Ctl Button $bx 196 90 28 $form 'Dupliquer';              $bx += 98
$btnDel  = New-Ctl Button $bx 196 90 28 $form 'Supprimer';              $bx += 98
$btnRef  = New-Ctl Button $bx 196 90 28 $form 'Actualiser';             $bx += 98
$btnExp  = New-Ctl Button $bx 196 160 28 $form 'Exporter la liste (CSV)'; $bx += 168
$btnDir  = New-Ctl Button $bx 196 190 28 $form 'Ouvrir le dossier RoboGestion'

# --- Paramètres de la copie -------------------------------------------------
$gb = New-Ctl GroupBox 10 232 720 318 $form 'Paramètres de la copie'

[void](New-Ctl Label 15 28 100 20 $gb 'Nom :')
$tbNom = New-Ctl TextBox 120 25 580 23 $gb

[void](New-Ctl Label 15 60 100 20 $gb 'Source :')
$tbSrc = New-Ctl TextBox 120 57 480 23 $gb
$btnSrc = New-Ctl Button 605 56 95 25 $gb 'Parcourir...'

[void](New-Ctl Label 15 92 100 20 $gb 'Destination :')
$tbDst = New-Ctl TextBox 120 89 480 23 $gb
$btnDst = New-Ctl Button 605 88 95 25 $gb 'Parcourir...'

[void](New-Ctl Label 15 124 100 20 $gb 'Mode :')
$cbMode = New-Ctl ComboBox 120 121 370 23 $gb
$cbMode.DropDownStyle = 'DropDownList'
foreach ($m in $ModeLabels) { [void]$cbMode.Items.Add($m) }
[void](New-Ctl Label 505 124 70 20 $gb 'Fichiers :')
$tbFiles = New-Ctl TextBox 575 121 125 23 $gb

$chkSub  = New-Ctl CheckBox 15 153 180 22 $gb 'Inclure les sous-dossiers (/E)'
$chkXO   = New-Ctl CheckBox 200 153 285 22 $gb 'Ne pas écraser un fichier plus récent (/XO)'
$chkZ    = New-Ctl CheckBox 490 153 210 22 $gb 'Reprise après coupure (/Z)'
$chkFFT  = New-Ctl CheckBox 15 181 180 22 $gb 'Partage NAS / Linux (/FFT)'
[void](New-Ctl Label 200 184 155 20 $gb 'Copie multithread (/MT) :')
$numMT   = New-Ctl NumericUpDown 355 181 55 23 $gb
$numMT.Minimum = 1; $numMT.Maximum = 64
[void](New-Ctl Label 415 184 150 20 $gb '(1 = désactivé)')

[void](New-Ctl Label 15 214 140 20 $gb 'Nombre de tentatives :')
$numR    = New-Ctl NumericUpDown 160 211 55 23 $gb
$numR.Minimum = 0; $numR.Maximum = 100
[void](New-Ctl Label 240 214 180 20 $gb 'Attente entre tentatives (s) :')
$numW    = New-Ctl NumericUpDown 425 211 55 23 $gb
$numW.Minimum = 0; $numW.Maximum = 600

[void](New-Ctl Label 15 246 105 20 $gb 'Exclure fichiers :')
$tbXF = New-Ctl TextBox 120 243 580 23 $gb
[void](New-Ctl Label 15 278 105 20 $gb 'Exclure dossiers :')
$tbXD = New-Ctl TextBox 120 275 580 23 $gb
$lblHint = New-Ctl Label 120 299 590 16 $gb 'Plusieurs éléments : séparer par « ; ». Chemins réseau acceptés (\\serveur\partage).'
$lblHint.ForeColor = [System.Drawing.Color]::DimGray

# --- Planification ------------------------------------------------------------
$gp = New-Ctl GroupBox 740 232 414 318 $form 'Planification automatique'

[void](New-Ctl Label 15 28 85 20 $gp 'Fréquence :')
$cbPlan = New-Ctl ComboBox 100 25 295 23 $gp
$cbPlan.DropDownStyle = 'DropDownList'
foreach ($pt in $PlanLabels) { [void]$cbPlan.Items.Add($pt) }

[void](New-Ctl Label 15 62 85 20 $gp 'Heure :')
$dtp = New-Ctl DateTimePicker 100 59 80 23 $gp
$dtp.Format = 'Custom'; $dtp.CustomFormat = 'HH:mm'; $dtp.ShowUpDown = $true

[void](New-Ctl Label 15 96 85 20 $gp 'Jours :')
$chkDays = @()
for ($i = 0; $i -lt 7; $i++) {
    $x = 100 + (($i % 4) * 62); $y = 94 + ([math]::Floor($i / 4) * 24)
    $chkDays += (New-Ctl CheckBox $x $y 58 22 $gp $DaysFR[$i])
}

[void](New-Ctl Label 15 152 85 20 $gp 'Intervalle :')
$numInt = New-Ctl NumericUpDown 100 149 55 23 $gp
$numInt.Minimum = 1; $numInt.Maximum = 23
[void](New-Ctl Label 160 152 80 20 $gp 'heure(s)')

$chkInv = New-Ctl CheckBox 15 184 390 22 $gp 'Exécuter en arrière-plan (sans fenêtre)'

$lblNote = New-Ctl Label 15 214 385 95 $gp ("La tâche est créée dans le Planificateur de tâches Windows, sous votre propre compte : " +
    "elle s'exécute uniquement lorsque votre session est ouverte (verrouillée ou non), sans droit administrateur. " +
    "Si l'ordinateur était éteint à l'heure prévue, elle est rattrapée au prochain démarrage.")
$lblNote.ForeColor = [System.Drawing.Color]::DimGray

# --- Aperçu de la commande --------------------------------------------------
$lblPrev = New-Ctl Label 10 556 300 18 $form 'Commande Robocopy générée'
$lblPrev.Font = $bold
$tbPrev = New-Ctl TextBox 10 574 1144 44 $form
$tbPrev.Multiline = $true; $tbPrev.ReadOnly = $true; $tbPrev.ScrollBars = 'Vertical'
$tbPrev.Font = New-Object System.Drawing.Font('Consolas', 9)
$tbPrev.BackColor = [System.Drawing.Color]::White

# --- Boutons d'action ---------------------------------------------------------
$bx = 10
$btnSave = New-Ctl Button $bx 626 190 30 $form 'Enregistrer et planifier'; $bx += 198
$btnSave.Font = $bold
$btnTest = New-Ctl Button $bx 626 160 30 $form 'Tester (simulation)';      $bx += 168
$btnRun  = New-Ctl Button $bx 626 150 30 $form 'Exécuter maintenant';      $bx += 158
$btnLog  = New-Ctl Button $bx 626 130 30 $form 'Ouvrir le journal';        $bx += 138
$btnHist = New-Ctl Button $bx 626 110 30 $form 'Historique';               $bx += 118
$btnCopy = New-Ctl Button $bx 626 150 30 $form 'Copier la commande'

$lblStatus = New-Ctl Label 10 664 1144 20 $form ''
$lblStatus.ForeColor = [System.Drawing.Color]::DarkGreen

$tip = New-Object System.Windows.Forms.ToolTip
$tip.SetToolTip($btnTest, "Lance Robocopy avec /L : affiche ce qui serait copié ou supprimé, sans rien modifier.")
$tip.SetToolTip($chkXO, "Un fichier de la destination plus récent que celui de la source n'est pas remplacé.")
$tip.SetToolTip($chkFFT, "À cocher pour un NAS ou un serveur non Windows (tolérance de 2 s sur les dates).")
$tip.SetToolTip($tbFiles, "Filtre des fichiers à copier, par ex. *.*  ou  *.xlsx;*.docx")

# --------------------------------------------------------------------------
#  Logique de l'interface
# --------------------------------------------------------------------------
$script:CurrentName = $null

function Set-Status([string]$t, [bool]$err = $false) {
    $lblStatus.ForeColor = if ($err) { [System.Drawing.Color]::Firebrick } else { [System.Drawing.Color]::DarkGreen }
    $lblStatus.Text = $t
}

function Get-FormJob {
    $jours = @(); for ($i = 0; $i -lt 7; $i++) { if ($chkDays[$i].Checked) { $jours += $Days[$i] } }
    [pscustomobject]@{
        Nom          = (ConvertTo-SafeName $tbNom.Text)
        Source       = $tbSrc.Text.Trim().Trim('"')
        Destination  = $tbDst.Text.Trim().Trim('"')
        Mode         = $Modes[[math]::Max(0, $cbMode.SelectedIndex)]
        Fichiers     = $tbFiles.Text.Trim()
        SousDossiers = $chkSub.Checked
        PlusRecents  = $chkXO.Checked
        Redemarrable = $chkZ.Checked
        NAS          = $chkFFT.Checked
        Threads      = [int]$numMT.Value
        Tentatives   = [int]$numR.Value
        Attente      = [int]$numW.Value
        ExclFichiers = $tbXF.Text.Trim()
        ExclDossiers = $tbXD.Text.Trim()
        Planif       = [pscustomobject]@{
            Type       = $PlanTypes[[math]::Max(0, $cbPlan.SelectedIndex)]
            Heure      = $dtp.Value.ToString('HH:mm')
            Jours      = $jours
            Intervalle = [int]$numInt.Value
            Invisible  = $chkInv.Checked
        }
    }
}

function Set-FormJob($j) {
    $tbNom.Text = $j.Nom; $tbSrc.Text = $j.Source; $tbDst.Text = $j.Destination
    $cbMode.SelectedIndex = [math]::Max(0, [array]::IndexOf($Modes, [string]$j.Mode))
    $tbFiles.Text = if ($j.Fichiers) { $j.Fichiers } else { '*.*' }
    $chkSub.Checked = [bool]$j.SousDossiers; $chkXO.Checked = [bool]$j.PlusRecents
    $chkZ.Checked = [bool]$j.Redemarrable;   $chkFFT.Checked = [bool]$j.NAS
    $numMT.Value = [math]::Min(64, [math]::Max(1, [int]$j.Threads))
    $numR.Value = [math]::Min(100, [math]::Max(0, [int]$j.Tentatives))
    $numW.Value = [math]::Min(600, [math]::Max(0, [int]$j.Attente))
    $tbXF.Text = $j.ExclFichiers; $tbXD.Text = $j.ExclDossiers
    $pl = $j.Planif
    $cbPlan.SelectedIndex = if ($pl) { [math]::Max(0, [array]::IndexOf($PlanTypes, [string]$pl.Type)) } else { 0 }
    $h = if ($pl -and $pl.Heure) { $pl.Heure } else { '12:30' }
    $dtp.Value = [datetime]::Today.Add([TimeSpan]::Parse($h))
    for ($i = 0; $i -lt 7; $i++) { $chkDays[$i].Checked = ($pl -and (@($pl.Jours) -contains $Days[$i])) }
    $numInt.Value = if ($pl -and $pl.Intervalle) { [math]::Min(23, [math]::Max(1, [int]$pl.Intervalle)) } else { 2 }
    $chkInv.Checked = if ($pl) { [bool]$pl.Invisible } else { $true }
}

function Reset-Form {
    $script:CurrentName = $null
    Set-FormJob ([pscustomobject]@{
        Nom = ''; Source = ''; Destination = ''; Mode = 'Copie'; Fichiers = '*.*'
        SousDossiers = $true; PlusRecents = $true; Redemarrable = $false; NAS = $false
        Threads = 1; Tentatives = 2; Attente = 5
        ExclFichiers = '*.tmp;~$*;Thumbs.db;desktop.ini'; ExclDossiers = ''
        Planif = [pscustomobject]@{ Type = 'Aucune'; Heure = '12:30'; Jours = @(); Intervalle = 2; Invisible = $true }
    })
    $lv.SelectedItems.Clear() | Out-Null
    Set-Status 'Nouvelle tâche : remplissez le formulaire puis cliquez sur « Enregistrer et planifier ».'
}

function Update-PlanControls {
    $t = $PlanTypes[[math]::Max(0, $cbPlan.SelectedIndex)]
    $dtp.Enabled = $t -in @('Quotidienne', 'Hebdomadaire', 'Horaire')
    foreach ($c in $chkDays) { $c.Enabled = ($t -eq 'Hebdomadaire') }
    $numInt.Enabled = ($t -eq 'Horaire')
    $chkInv.Enabled = ($t -ne 'Aucune')
}

function Update-Preview {
    $j = Get-FormJob
    $chkSub.Enabled = ($j.Mode -ne 'Miroir')
    if (-not $j.Source -or -not $j.Destination) {
        $tbPrev.Text = 'Renseignez la source et la destination pour voir la commande.'
        return
    }
    $log = (Get-Paths $(if ($j.Nom) { $j.Nom } else { 'NomDeLaTache' })).Log
    $tbPrev.Text = "robocopy $(Get-RoboArgs $j) /NP /TEE /UNILOG+:`"$log`""
}

function Test-Job($j, [bool]$forSave = $true) {
    if ($forSave -and -not $j.Nom) { return 'Donnez un nom à la tâche.' }
    if (-not $j.Source)      { return 'Indiquez le dossier source.' }
    if (-not $j.Destination) { return 'Indiquez le dossier de destination.' }
    $s = (Format-RoboPath $j.Source).TrimEnd('.').TrimEnd('\').ToLower()
    $d = (Format-RoboPath $j.Destination).TrimEnd('.').TrimEnd('\').ToLower()
    if ($s -eq $d) { return 'La source et la destination sont identiques.' }
    if ($d.StartsWith($s + '\') -and ($j.SousDossiers -or $j.Mode -eq 'Miroir')) {
        return "La destination se trouve à l'intérieur de la source : la copie tournerait en boucle."
    }
    if ($forSave -and $j.Planif.Type -eq 'Hebdomadaire' -and @($j.Planif.Jours).Count -eq 0) {
        return 'Cochez au moins un jour pour la planification hebdomadaire.'
    }
    return $null
}

function Get-HistMap {
    $m = @{}
    foreach ($h in (Get-History)) { $m[[string]$h.Tache] = $h }
    return $m
}

function Get-ResultInfo([string]$name, $hist) {
    if (-not $hist.ContainsKey($name)) { return @{ Text = 'Jamais exécutée'; Color = $null } }
    $h = $hist[$name]
    $heure = ([string]$h.Heure).Trim()
    $heure = $heure.Substring(0, [math]::Min(5, $heure.Length))
    $c = $null
    if ($h.Etat -eq 'ERREUR') { $c = [System.Drawing.Color]::Firebrick }
    elseif ($h.Etat -eq 'DEJA EN COURS') { $c = [System.Drawing.Color]::DarkOrange }
    return @{ Text = "$($h.Date) $heure : $($h.Etat)"; Color = $c }
}

# Copies Robocopy en cours : repérées par le chemin de leur journal dans la ligne de commande
function Get-RunningCopies {
    $r = @()
    try {
        foreach ($pr in (Get-CimInstance Win32_Process -Filter "Name='robocopy.exe'" -ErrorAction Stop)) {
            if ($pr.CommandLine) { $r += [pscustomobject]@{ Cmd = [string]$pr.CommandLine; Debut = $pr.CreationDate } }
        }
    } catch { }
    return $r
}

function Find-Running($running, [string]$name) {
    $log = (Get-Paths $name).Log
    foreach ($x in @($running)) {
        if ($x -and $x.Cmd.IndexOf($log, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            if ($x.Debut) { return $x.Debut } else { return (Get-Date) }
        }
    }
    return $null
}

$script:BaseColors = @{}
function Update-RunState {
    if ($lv.Items.Count -eq 0) { return }
    $running = @(Get-RunningCopies)
    $hist = $null
    foreach ($it in $lv.Items) {
        $name = [string]$it.Tag
        $debut = Find-Running $running $name
        if ($debut) {
            $txt = "En cours depuis $($debut.ToString('HH:mm'))"
            if ($it.SubItems[6].Text -ne $txt) {
                $it.SubItems[6].Text = $txt
                $it.ForeColor = [System.Drawing.Color]::RoyalBlue
            }
        } elseif ($it.SubItems[6].Text -like 'En cours depuis*') {
            if ($null -eq $hist) { $hist = Get-HistMap }
            $ri = Get-ResultInfo $name $hist
            $it.SubItems[6].Text = $ri.Text
            $it.ForeColor = if ($ri.Color) { $ri.Color } else { $script:BaseColors[$name] }
        }
    }
}

function Update-List([string]$select = $null) {
    $lv.BeginUpdate()
    $lv.Items.Clear()
    $hist = Get-HistMap
    $tasks = @{}
    if ($HasTaskModule) {
        try { Get-ScheduledTask -TaskPath '\' -ErrorAction Stop | Where-Object { $_.TaskName -like "$TaskPrefix*" } |
              ForEach-Object { $tasks[$_.TaskName] = $_ } } catch { }
    }
    foreach ($j in (Get-Jobs)) {
        $p = Get-Paths $j.Nom
        $item = New-Object System.Windows.Forms.ListViewItem([string]$j.Nom)
        [void]$item.SubItems.Add([string]$j.Source)
        [void]$item.SubItems.Add([string]$j.Destination)
        [void]$item.SubItems.Add($(if ($j.Mode -eq 'Deplacement') { 'Déplacement' } else { [string]$j.Mode }))
        [void]$item.SubItems.Add((Get-PlanifText $j.Planif))

        $next = '-'
        $type = if ($j.Planif) { $j.Planif.Type } else { 'Aucune' }
        if ($tasks.ContainsKey($p.Task)) {
            $t = $tasks[$p.Task]
            if ($t.State -eq 'Disabled') { $next = 'Tâche désactivée' }
            elseif ($type -eq 'Ouverture') { $next = 'À la connexion' }
            else {
                try {
                    $info = Get-ScheduledTaskInfo -InputObject $t -ErrorAction Stop
                    if ($info.NextRunTime) { $next = $info.NextRunTime.ToString('dd/MM HH:mm') }
                } catch { $next = 'Planifiée' }
            }
        } elseif (Test-Path -LiteralPath $p.Lnk) {
            $next = 'Dossier Démarrage'
        } elseif ($type -ne 'Aucune') {
            $next = 'Non installée'
            $item.ForeColor = [System.Drawing.Color]::DarkOrange
        }
        [void]$item.SubItems.Add($next)

        $script:BaseColors[[string]$j.Nom] = $item.ForeColor
        $ri = Get-ResultInfo ([string]$j.Nom) $hist
        if ($ri.Color) { $item.ForeColor = $ri.Color }
        [void]$item.SubItems.Add($ri.Text)
        $item.Tag = [string]$j.Nom
        [void]$lv.Items.Add($item)
        if ($select -and $j.Nom -eq $select) { $item.Selected = $true; $item.EnsureVisible() }
    }
    $lv.EndUpdate()
    Update-RunState
}

function Show-History {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'Historique des exécutions'
    $f.ClientSize = New-Object System.Drawing.Size(720, 460)
    $f.StartPosition = 'CenterParent'
    $f.Font = $form.Font
    $l = New-Ctl ListView 10 10 700 405 $f
    $l.View = 'Details'; $l.FullRowSelect = $true; $l.GridLines = $true
    $l.Anchor = 'Top, Bottom, Left, Right'
    foreach ($col in @(@('Date', 90), @('Heure', 70), @('Tâche', 220), @('Code', 50), @('État', 80), @('Signification', 160))) {
        [void]$l.Columns.Add($col[0], $col[1])
    }
    $rows = @(Get-History)
    [array]::Reverse($rows)
    foreach ($r in ($rows | Select-Object -First 1000)) {
        $it = New-Object System.Windows.Forms.ListViewItem([string]$r.Date)
        foreach ($v in @($r.Heure, $r.Tache, $r.Code, $r.Etat)) { [void]$it.SubItems.Add([string]$v) }
        $code = 0; [void][int]::TryParse([string]$r.Code, [ref]$code)
        [void]$it.SubItems.Add($(if ($r.Etat -eq 'DEJA EN COURS') { 'non lancée (déjà en cours)' } else { Get-CodeText $code }))
        if ($r.Etat -eq 'ERREUR') { $it.ForeColor = [System.Drawing.Color]::Firebrick }
        [void]$l.Items.Add($it)
    }
    $b = New-Ctl Button 600 422 110 28 $f 'Fermer'
    $b.Anchor = 'Bottom, Right'
    $b.DialogResult = 'OK'
    $f.AcceptButton = $b; $f.CancelButton = $b
    [void]$f.ShowDialog($form)
}

function Select-Folder($tb) {
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.ShowNewFolderButton = $true
    if ($tb.Text -and (Test-Path -LiteralPath $tb.Text)) { $dlg.SelectedPath = $tb.Text }
    if ($dlg.ShowDialog($form) -eq 'OK') { $tb.Text = $dlg.SelectedPath }
}

# --- Événements ---------------------------------------------------------------
foreach ($c in @($tbNom, $tbSrc, $tbDst, $tbFiles, $tbXF, $tbXD)) { $c.Add_TextChanged({ Update-Preview }) }
foreach ($c in @($chkSub, $chkXO, $chkZ, $chkFFT)) { $c.Add_CheckedChanged({ Update-Preview }) }
foreach ($c in @($numMT, $numR, $numW)) { $c.Add_ValueChanged({ Update-Preview }) }
$cbMode.Add_SelectedIndexChanged({
    Update-Preview
    if ($Modes[$cbMode.SelectedIndex] -eq 'Miroir') {
        Set-Status 'Mode miroir : les fichiers absents de la source seront SUPPRIMÉS de la destination.' $true
    } elseif ($Modes[$cbMode.SelectedIndex] -eq 'Deplacement') {
        Set-Status 'Mode déplacement : les fichiers seront SUPPRIMÉS de la source après copie.' $true
    } else { Set-Status '' }
})
$cbPlan.Add_SelectedIndexChanged({ Update-PlanControls })

$btnSrc.Add_Click({ Select-Folder $tbSrc })
$btnDst.Add_Click({ Select-Folder $tbDst })

$lv.Add_SelectedIndexChanged({
    Invoke-Safe {
        if ($lv.SelectedItems.Count -eq 0) { return }
        $name = [string]$lv.SelectedItems[0].Tag
        $p = Get-Paths $name
        $j = [IO.File]::ReadAllText($p.Json, [Text.Encoding]::UTF8) | ConvertFrom-Json
        Set-FormJob $j
        $script:CurrentName = $name
        Update-PlanControls; Update-Preview
        Set-Status "Tâche « $name » chargée. Script : $($p.Cmd)"
    }
})

$btnNew.Add_Click({ Reset-Form; Update-PlanControls; Update-Preview })

$btnDup.Add_Click({
    if (-not $script:CurrentName) { Show-Msg 'Sélectionnez d''abord une tâche à dupliquer.'; return }
    $script:CurrentName = $null
    $tbNom.Text = "$($tbNom.Text) - copie"
    $lv.SelectedItems.Clear() | Out-Null
    Set-Status 'Copie créée dans le formulaire : modifiez-la puis enregistrez.'
})

$btnSave.Add_Click({
    Invoke-Safe {
        $j = Get-FormJob
        $err = Test-Job $j
        if ($err) { Show-Msg $err 'Warning'; return }
        $tbNom.Text = $j.Nom
        if ($j.Mode -eq 'Miroir' -and -not (Ask-YesNo "Mode MIROIR : tout fichier présent dans la destination mais absent de la source sera SUPPRIMÉ.`n`nDestination : $($j.Destination)`n`nConfirmer ?")) { return }
        if ($j.Mode -eq 'Deplacement' -and -not (Ask-YesNo "Mode DÉPLACEMENT : les fichiers seront SUPPRIMÉS de la source après copie.`n`nSource : $($j.Source)`n`nConfirmer ?")) { return }
        if (-not (Test-Path -LiteralPath $j.Source)) {
            if (-not (Ask-YesNo "Le dossier source est introuvable pour l'instant :`n$($j.Source)`n`nEnregistrer quand même (ex. lecteur réseau non connecté) ?")) { return }
        }
        $p = Get-Paths $j.Nom
        if ($j.Nom -ne $script:CurrentName -and (Test-Path -LiteralPath $p.Json)) {
            if (-not (Ask-YesNo "Une tâche nommée « $($j.Nom) » existe déjà. La remplacer ?")) { return }
        }
        # Renommage : on retire l'ancien script et l'ancienne planification
        if ($script:CurrentName -and $script:CurrentName -ne $j.Nom) {
            $old = Get-Paths $script:CurrentName
            Remove-Planif $script:CurrentName
            foreach ($f in @($old.Cmd, $old.Json)) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force } }
        }
        Save-Job $j
        $script:CurrentName = $j.Nom
        try {
            $msg = Set-Planif $j
            Set-Status "Enregistré : $($p.Cmd). $msg"
        } catch {
            Set-Status "Script enregistré, mais la planification a échoué." $true
            Show-Msg ("Le script a bien été enregistré :`n$($p.Cmd)`n`nMais la planification a échoué :`n$($_.Exception.Message)`n`n" +
                      "Vous pouvez toujours le lancer avec « Exécuter maintenant ».") 'Warning'
        }
        Update-List $j.Nom
    }
})

$btnDel.Add_Click({
    Invoke-Safe {
        if (-not $script:CurrentName) { Show-Msg 'Sélectionnez une tâche dans la liste.'; return }
        $n = $script:CurrentName
        if (-not (Ask-YesNo "Supprimer la tâche « $n » (script et planification) ?`nLes journaux sont conservés.")) { return }
        Remove-Planif $n
        $p = Get-Paths $n
        foreach ($f in @($p.Cmd, $p.Json)) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force } }
        Reset-Form; Update-PlanControls; Update-Preview; Update-List
        Set-Status "Tâche « $n » supprimée."
    }
})

$btnRef.Add_Click({ Invoke-Safe { Update-List $script:CurrentName; Set-Status 'Liste actualisée.' } })

$btnTest.Add_Click({
    Invoke-Safe {
        $j = Get-FormJob
        $err = Test-Job $j $false
        if ($err) { Show-Msg $err 'Warning'; return }
        $cl = 'chcp 65001>nul & title Simulation RoboGestion & robocopy ' + (Get-RoboArgs $j) + ' /L /NJH' +
              ' & echo. & echo === SIMULATION (/L) : aucun fichier n a ete copie, deplace ni supprime ==='
        Start-Process -FilePath 'cmd.exe' -ArgumentList ('/s /k "' + $cl + '"')
    }
})

$btnRun.Add_Click({
    Invoke-Safe {
        if (-not $script:CurrentName) { Show-Msg 'Enregistrez d''abord la tâche (ou sélectionnez-la dans la liste).'; return }
        $p = Get-Paths $script:CurrentName
        if (-not (Test-Path -LiteralPath $p.Cmd)) { Show-Msg "Script introuvable : $($p.Cmd)" 'Error'; return }
        $debut = Find-Running (Get-RunningCopies) $script:CurrentName
        if ($debut) { Show-Msg "Cette copie est déjà en cours depuis $($debut.ToString('HH:mm')). Attendez qu'elle se termine."; return }
        Start-Process -FilePath 'powershell.exe' -WorkingDirectory $ScriptsDir -ArgumentList (
            '-NoProfile -ExecutionPolicy Bypass -File "' + $ManualHelper + '" -CmdPath "' + $p.Cmd + '" -Titre "' + $script:CurrentName + '"')
        Set-Status "Copie lancée : $($script:CurrentName). Son état s'affiche dans la liste et se met à jour tout seul."
    }
})

$btnLog.Add_Click({
    Invoke-Safe {
        if (-not $script:CurrentName) { Show-Msg 'Sélectionnez une tâche.'; return }
        $p = Get-Paths $script:CurrentName
        if (Test-Path -LiteralPath $p.Log) { Start-Process notepad.exe -ArgumentList ('"' + $p.Log + '"') }
        else { Show-Msg 'Aucun journal pour cette tâche (jamais exécutée).' }
    }
})

$btnHist.Add_Click({ Invoke-Safe { Show-History } })

$btnCopy.Add_Click({
    if ($tbPrev.Text) { [System.Windows.Forms.Clipboard]::SetText($tbPrev.Text); Set-Status 'Commande copiée dans le presse-papiers.' }
})

$btnExp.Add_Click({
    Invoke-Safe {
        $dlg = New-Object System.Windows.Forms.SaveFileDialog
        $dlg.Filter = 'Fichier CSV (*.csv)|*.csv'
        $dlg.FileName = "RoboGestion_liste_$(Get-Date -Format 'yyyy-MM-dd').csv"
        if ($dlg.ShowDialog($form) -ne 'OK') { return }
        $rows = foreach ($it in $lv.Items) {
            $j = [IO.File]::ReadAllText((Get-Paths ([string]$it.Tag)).Json, [Text.Encoding]::UTF8) | ConvertFrom-Json
            [pscustomobject]@{
                'Nom' = $j.Nom; 'Source' = $j.Source; 'Destination' = $j.Destination
                'Mode' = $it.SubItems[3].Text; 'Planification' = $it.SubItems[4].Text
                'Prochaine exécution' = $it.SubItems[5].Text; 'Dernier résultat' = $it.SubItems[6].Text
                'Script' = (Get-Paths $j.Nom).Cmd; 'Commande' = "robocopy $(Get-RoboArgs $j)"
            }
        }
        @($rows) | Export-Csv -LiteralPath $dlg.FileName -Delimiter ';' -Encoding UTF8 -NoTypeInformation
        Set-Status "Liste exportée : $($dlg.FileName)"
    }
})

$btnDir.Add_Click({ Start-Process explorer.exe -ArgumentList ('"' + $Root + '"') })

# --------------------------------------------------------------------------
#  Démarrage
# --------------------------------------------------------------------------
# Met à jour toutes les 4 secondes l'état « en cours » des copies, sans recharger le formulaire
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 4000
$timer.Add_Tick({ try { Update-RunState } catch { } })
$form.Add_FormClosing({ $timer.Stop() })

$form.Add_Shown({
    Invoke-Safe {
        # Régénère les scripts existants pour qu'ils profitent des corrections de la version actuelle
        foreach ($j in (Get-Jobs)) { try { Save-Job $j } catch { } }
        Reset-Form; Update-PlanControls; Update-Preview; Update-List
        $timer.Start()
        if (-not $HasTaskModule) { Set-Status 'Module de planification indisponible : seule l''option « À l''ouverture de session » fonctionnera.' $true }
        else { Set-Status "Prêt. Scripts enregistrés dans : $ScriptsDir" }
    }
})
[void]$form.ShowDialog()
