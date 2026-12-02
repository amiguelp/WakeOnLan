#Requires -Version 5.1
<#
.SYNOPSIS
    Enciende otro PC por Wake-on-LAN y abre Escritorio remoto contra él.

.DESCRIPTION
    Ventana con dos botones:
      - Encender (WOL): envía el paquete mágico a la MAC configurada.
      - Conectar (RDP): si el equipo responde en el puerto RDP lanza mstsc.
        Si no responde, envía WOL, espera a que arranque y entonces lanza mstsc.

    La configuración (equipo, MAC, broadcast, espera máxima) se guarda en
    config.json, junto al script.

    Al arrancar comprueba si en GitHub hay una etiqueta vX.Y.Z mayor que
    $Version y, si la hay, ofrece descargarla e instalarla.
#>

# Versión del script. Al publicar una nueva, súbela aquí y crea la etiqueta
# git "v<versión>" (ver README).
$Version = '1.17.0'
$RepoGitHub = 'amiguelp/WakeOnLan'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$ScriptPath = $PSCommandPath
$ConfigPath = Join-Path $PSScriptRoot 'config.json'

# Cada cuánto se comprueba si el equipo está encendido, en segundos.
$IntervaloComprobacion = 5
$IntervaloComprobacionEsperando = 3
# Tiempo máximo para que responda el puerto RDP, en milisegundos.
$TimeoutConexionMs = 2000
# Puerto por el que shutdown /m habla con el equipo (SMB, tubería InitShutdown).
$PuertoApagado = 445
# Cada cuánto se repite el paquete WOL mientras se espera el arranque, en segundos.
$IntervaloReenvioWol = 30

# ---------------------------------------------------------------------------
# Configuración
# ---------------------------------------------------------------------------

function Read-Config {
    $cfg = [ordered]@{
        Equipo    = ''
        Mac       = ''
        Usuario   = ''      # cuenta del equipo remoto (RDP y apagado)
        ModoWol   = 'Ambos' # Ambos, IP o Broadcast: a dónde se envía el WOL
        PuertoWol = 9
        PuertoRdp = 3389
        EsperaMax = 180     # segundos
        EtiquetaIgnorada = ''  # etiqueta que no contenía una versión nueva
    }
    if (Test-Path $ConfigPath) {
        try {
            $leido = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $leido.PSObject.Properties) {
                if ($cfg.Contains($p.Name)) { $cfg[$p.Name] = $p.Value }
            }
            # Configuración de versiones anteriores (casilla "Usar broadcast").
            if ($null -eq $leido.ModoWol -and $leido.UsarBroadcast -eq $false) { $cfg.ModoWol = 'IP' }
        } catch {
            [System.Windows.Forms.MessageBox]::Show(
                "No se ha podido leer config.json:`n$($_.Exception.Message)",
                'Wake-on-LAN', 'OK', 'Warning') | Out-Null
        }
    }
    return $cfg
}

function Save-Config($cfg) {
    try {
        $cfg | ConvertTo-Json | Set-Content -Path $ConfigPath -Encoding UTF8
    } catch {
        Write-Log "No se ha podido guardar config.json: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------------------------
# Wake-on-LAN
# ---------------------------------------------------------------------------

function Test-Mac([string]$Mac) {
    return $Mac -match '^\s*([0-9A-Fa-f]{2}[-:. ]?){5}[0-9A-Fa-f]{2}\s*$'
}

function ConvertTo-MacBytes([string]$Mac) {
    $hex = $Mac -replace '[^0-9A-Fa-f]', ''
    $bytes = New-Object byte[] 6
    for ($i = 0; $i -lt 6; $i++) {
        $bytes[$i] = [Convert]::ToByte($hex.Substring($i * 2, 2), 16)
    }
    return , $bytes
}

# IPv4 del equipo remoto, o $null si no se puede resolver (con el PC apagado
# es normal que su nombre no resuelva; por eso es mejor usar la IP).
function Resolve-IPv4([string]$Equipo) {
    if ([string]::IsNullOrWhiteSpace($Equipo)) { return $null }
    $ip = $null
    if ([System.Net.IPAddress]::TryParse($Equipo.Trim(), [ref]$ip)) {
        if ($ip.AddressFamily -eq 'InterNetwork') { return $ip }
        return $null
    }
    try {
        return [System.Net.Dns]::GetHostAddresses($Equipo.Trim()) |
            Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
            Select-Object -First 1
    } catch {
        return $null
    }
}

# Modos de envío del WOL, en el orden en que aparecen en la lista.
$ModosWol = [ordered]@{
    Ambos     = 'IP y broadcast'
    IP        = 'Solo IP'
    Broadcast = 'Solo broadcast'
}

# Destinos del paquete mágico según el modo:
#  - IP: la IP del equipo. Llega aunque esté en otra red mientras el router
#    que lo entrega recuerde su MAC (unos minutos tras apagarlo).
#  - Broadcast: el broadcast de la red del equipo (suponiendo /24, p. ej.
#    192.168.1.255). Si está en otra red, solo llega si el router deja pasar
#    broadcasts dirigidos.
#  - Ambos: las dos cosas.
function Get-WolDestinations([string]$Equipo, [string]$Modo = 'Ambos') {
    $ip = Resolve-IPv4 $Equipo
    if (-not $ip) {
        throw "No se puede resolver '$Equipo' a una IPv4, y hace falta para enviar el WOL. Indica el equipo por IP."
    }
    $destinos = @()
    if ($Modo -ne 'IP') {
        $b = $ip.GetAddressBytes()
        $b[3] = 255
        $destinos += (New-Object System.Net.IPAddress (, $b)).ToString()
    }
    if ($Modo -ne 'Broadcast') { $destinos += $ip.ToString() }
    return $destinos
}

function Send-WakeOnLan([string]$Mac, [string[]]$Destinos, [int]$Puerto) {
    # Ojo: no llamar a esta variable $mac, que es el mismo nombre que el parámetro
    # [string]$Mac y convertiría los bytes en texto.
    $macBytes = ConvertTo-MacBytes $Mac
    # Paquete mágico: 6 bytes 0xFF seguidos de la MAC repetida 16 veces.
    $paquete = New-Object byte[] 102
    for ($i = 0; $i -lt 6; $i++) { $paquete[$i] = 0xFF }
    for ($r = 0; $r -lt 16; $r++) { [Array]::Copy($macBytes, 0, $paquete, 6 + $r * 6, 6) }

    $destinos = @($Destinos)
    $fallos = New-Object System.Collections.Generic.List[string]

    $udp = New-Object System.Net.Sockets.UdpClient
    try {
        $udp.EnableBroadcast = $true
        foreach ($d in $destinos) {
            # Un destino que falle (por ejemplo sin ruta) no impide enviar a los demás.
            try {
                $ep = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Parse($d)), $Puerto
                [void]$udp.Send($paquete, $paquete.Length, $ep)
            } catch {
                $fallos.Add("$d ($($_.Exception.GetBaseException().Message))")
            }
        }
    } finally {
        $udp.Close()
    }
    if ($fallos.Count -eq @($destinos).Count) { throw "No se ha podido enviar a ningún destino: $($fallos -join '; ')" }
    return $fallos
}

# ---------------------------------------------------------------------------
# Comprobación de estado (asíncrona, para no bloquear la ventana)
# ---------------------------------------------------------------------------

# Resultado de una comprobación: $null si sigue en curso, $true/$false si ha
# terminado (y entonces cierra la conexión).
function Read-Probe($Sonda) {
    $terminada = $Sonda.Tarea -and $Sonda.Tarea.IsCompleted
    $caducada = ([DateTime]::Now - $Sonda.Inicio).TotalMilliseconds -gt $TimeoutConexionMs
    if (-not ($terminada -or $caducada -or $Sonda.Error)) { return $null }
    $ok = $terminada -and -not $Sonda.Tarea.IsFaulted -and -not $Sonda.Tarea.IsCanceled -and $Sonda.Cliente.Connected
    try { $Sonda.Cliente.Close() } catch { }
    return [bool]$ok
}

function Start-Probe([string]$Equipo, [int]$Puerto) {
    $sonda = [pscustomobject]@{
        Equipo  = $Equipo
        Cliente = New-Object System.Net.Sockets.TcpClient
        Tarea   = $null
        Inicio  = [DateTime]::Now
        Error   = $false
    }
    try {
        $sonda.Tarea = $sonda.Cliente.ConnectAsync($Equipo, $Puerto)
    } catch {
        $sonda.Error = $true
    }
    return $sonda
}

# ---------------------------------------------------------------------------
# Actualizaciones desde GitHub
# ---------------------------------------------------------------------------

function New-GitHubClient {
    # Windows PowerShell 5.1 no activa TLS 1.2 por defecto y GitHub lo exige.
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $wc = New-Object System.Net.WebClient
    $wc.Encoding = [Text.Encoding]::UTF8
    $wc.Headers['User-Agent'] = 'WakeOnLan-ps1'
    $wc.Headers['Accept'] = 'application/vnd.github+json'
    return $wc
}

# Devuelve la etiqueta vX.Y.Z más alta de la respuesta de /tags, o $null.
function Get-LatestTag([string]$Json) {
    $mejor = $null
    foreach ($t in (ConvertFrom-Json $Json)) {
        if ($t.name -match '^v?(\d+\.\d+\.\d+)$') {
            $v = [version]$Matches[1]
            if (-not $mejor -or $v -gt $mejor.Version) {
                $mejor = [pscustomobject]@{ Tag = $t.name; Version = $v }
            }
        }
    }
    return $mejor
}

# Descarga el código de la etiqueta y sobrescribe los ficheros del script
# (config.json no está en el repositorio, así que se conserva).
function Install-Update([string]$Tag, [string]$Destino) {
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('WakeOnLan-' + [guid]::NewGuid().ToString('N'))
    $zip = "$temp.zip"
    try {
        $wc = New-GitHubClient
        try {
            $wc.DownloadFile("https://api.github.com/repos/$RepoGitHub/zipball/$Tag", $zip)
        } finally {
            $wc.Dispose()
        }
        Expand-Archive -Path $zip -DestinationPath $temp -Force
        # El zip de GitHub contiene una única carpeta "<usuario>-<repo>-<commit>".
        $origen = Get-ChildItem $temp -Directory | Select-Object -First 1
        $nuevo = Join-Path $origen.FullName 'WakeOnLan.ps1'
        if (-not (Test-Path $nuevo)) { throw 'El paquete descargado no contiene WakeOnLan.ps1.' }
        $errores = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($nuevo, [ref]$null, [ref]$errores)
        if ($errores.Count) { throw "WakeOnLan.ps1 de $Tag tiene errores: $($errores[0].Message)" }
        Get-ChildItem $origen.FullName -Force |
            Where-Object { $_.Name -ne 'config.json' } |
            Copy-Item -Destination $Destino -Recurse -Force
    } finally {
        Remove-Item $zip, $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Actualiza una copia que es un clon de git con "git pull --ff-only".
# Se niega si hay cambios locales, para no pisar nada.
function Update-GitClone([string]$Carpeta) {
    $git = Get-Command git.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) { throw 'Esta copia es un repositorio git, pero no se encuentra git.exe en el PATH.' }
    $env:GIT_TERMINAL_PROMPT = '0'   # que no se quede esperando credenciales

    $cambios = & $git.Source -C $Carpeta status --porcelain --untracked-files=no 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git status ha fallado:`n$($cambios -join "`n")" }
    if ($cambios) {
        throw "Hay cambios sin confirmar en la carpeta. Guárdalos o descártalos y actualiza con git pull:`n$($cambios -join "`n")"
    }

    $salida = & $git.Source -C $Carpeta pull --ff-only 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git pull ha fallado:`n$($salida -join "`n")" }
}

# ---------------------------------------------------------------------------
# Interfaz
# ---------------------------------------------------------------------------

$State = @{
    Sonda          = $null
    SondaApagado   = $null      # comprobación del puerto 445 (apagado remoto)
    AdmiteApagado  = $null      # $true, $false o $null (desconocido)
    UltimaSonda    = [DateTime]::MinValue
    Encendido      = $null      # $true, $false o $null (desconocido)
    Esperando      = $false
    InicioEspera   = [DateTime]::MinValue
    UltimoWol      = [DateTime]::MinValue
    Comprobacion   = $null      # consulta de actualizaciones en curso
    Apagando       = $null      # proceso shutdown.exe en curso
    SesionRdp      = $false     # hay una sesión de Escritorio remoto abierta
    CacheIp        = $null
    UltimaSesion   = [DateTime]::MinValue
}

$Config = Read-Config

$form = New-Object System.Windows.Forms.Form
$form.Text = "Wake-on-LAN + Escritorio remoto $Version"
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.ClientSize = New-Object System.Drawing.Size(460, 472)
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
try {
    $icono = Join-Path $PSScriptRoot 'WakeOnLan.ico'
    $form.Icon = if (Test-Path $icono) { New-Object System.Drawing.Icon $icono } else {
        [System.Drawing.Icon]::ExtractAssociatedIcon("$env:windir\System32\mstsc.exe")
    }
} catch { }

function Add-Label([string]$Texto, [int]$Y) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Texto
    $l.Location = New-Object System.Drawing.Point(15, ($Y + 3))
    $l.Size = New-Object System.Drawing.Size(135, 20)
    $form.Controls.Add($l)
}

function Add-TextBox([string]$Valor, [int]$Y, [int]$Ancho = 200) {
    $t = New-Object System.Windows.Forms.TextBox
    $t.Text = $Valor
    $t.Location = New-Object System.Drawing.Point(150, $Y)
    $t.Size = New-Object System.Drawing.Size($Ancho, 23)
    $form.Controls.Add($t)
    return $t
}

Add-Label 'Equipo (nombre o IP):' 15
$txtEquipo = Add-TextBox $Config.Equipo 15 295

Add-Label 'Dirección MAC:' 47
$txtMac = Add-TextBox $Config.Mac 47 200
$btnDetectar = New-Object System.Windows.Forms.Button
$btnDetectar.Text = 'Detectar'
$btnDetectar.Location = New-Object System.Drawing.Point(358, 46)
$btnDetectar.Size = New-Object System.Drawing.Size(87, 25)
$form.Controls.Add($btnDetectar)

Add-Label 'Usuario remoto:' 79
$txtUsuario = Add-TextBox $Config.Usuario 79 200
$btnClave = New-Object System.Windows.Forms.Button
$btnClave.Text = 'Contraseña…'
$btnClave.Location = New-Object System.Drawing.Point(358, 78)
$btnClave.Size = New-Object System.Drawing.Size(87, 25)
$form.Controls.Add($btnClave)

Add-Label 'Enviar WOL a:' 111
$cmbModo = New-Object System.Windows.Forms.ComboBox
$cmbModo.DropDownStyle = 'DropDownList'
foreach ($texto in $ModosWol.Values) { [void]$cmbModo.Items.Add($texto) }
$indiceModo = @($ModosWol.Keys).IndexOf([string]$Config.ModoWol)
$cmbModo.SelectedIndex = [Math]::Max(0, $indiceModo)
$cmbModo.Location = New-Object System.Drawing.Point(150, 111)
$cmbModo.Size = New-Object System.Drawing.Size(200, 23)
$form.Controls.Add($cmbModo)
$ayuda = New-Object System.Windows.Forms.ToolTip
$ayuda.SetToolTip($txtUsuario,
    "Cuenta del equipo remoto.`nEscritorio remoto se abre con este usuario ya escrito; la contraseña se escribe allí.`nApagar usa la contraseña guardada con el botón Contraseña….`nCuenta local: usuario.  Cuenta de Microsoft: MicrosoftAccount\correo@ejemplo.com")
$ayuda.SetToolTip($btnClave,
    'Guarda (o cambia) la contraseña para Apagar en el Administrador de credenciales de Windows.')
$ayuda.SetToolTip($cmbModo,
    "Solo IP: a la IP del equipo.`nSolo broadcast: al broadcast de la red del equipo (por ejemplo 192.168.1.255).`nIP y broadcast: a los dos.")

Add-Label 'Espera máxima (s):' 143
$numEspera = New-Object System.Windows.Forms.NumericUpDown
$numEspera.Minimum = 30
$numEspera.Maximum = 900
$numEspera.Increment = 30
$numEspera.Value = [Math]::Min(900, [Math]::Max(30, [int]$Config.EsperaMax))
$numEspera.Location = New-Object System.Drawing.Point(150, 143)
$numEspera.Size = New-Object System.Drawing.Size(80, 23)
$form.Controls.Add($numEspera)

# Indicador de estado
$pnlLed = New-Object System.Windows.Forms.Panel
$pnlLed.Location = New-Object System.Drawing.Point(17, 184)
$pnlLed.Size = New-Object System.Drawing.Size(14, 14)
$pnlLed.BackColor = [System.Drawing.Color]::Gray
$form.Controls.Add($pnlLed)

$lblEstado = New-Object System.Windows.Forms.Label
$lblEstado.Location = New-Object System.Drawing.Point(38, 181)
$lblEstado.Size = New-Object System.Drawing.Size(410, 20)
$lblEstado.Text = 'Comprobando…'
$form.Controls.Add($lblEstado)

# Botones principales
$fuenteBoton = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)

$btnWol = New-Object System.Windows.Forms.Button
$btnWol.Text = 'Encender (WOL)'
$btnWol.Font = $fuenteBoton
$btnWol.Location = New-Object System.Drawing.Point(15, 212)
$btnWol.Size = New-Object System.Drawing.Size(139, 45)
$form.Controls.Add($btnWol)

$btnRdp = New-Object System.Windows.Forms.Button
$btnRdp.Text = 'Conectar (RDP)'
$btnRdp.Font = $fuenteBoton
$btnRdp.Location = New-Object System.Drawing.Point(160, 212)
$btnRdp.Size = New-Object System.Drawing.Size(139, 45)
$form.Controls.Add($btnRdp)

$btnApagar = New-Object System.Windows.Forms.Button
$btnApagar.Text = 'Apagar'
$btnApagar.Font = $fuenteBoton
$btnApagar.Location = New-Object System.Drawing.Point(305, 212)
$btnApagar.Size = New-Object System.Drawing.Size(140, 45)
$btnApagar.Enabled = $false     # hasta saber si el equipo admite el apagado
$form.Controls.Add($btnApagar)
$ayuda.SetToolTip($btnApagar,
    "Apaga el equipo con 'shutdown /s /m'. Necesita una cuenta con permisos de administrador en él (ver README).`nSolo se activa si el equipo acepta conexiones en el puerto $PuertoApagado.")

$lblEspera = New-Object System.Windows.Forms.Label
$lblEspera.Location = New-Object System.Drawing.Point(15, 264)
$lblEspera.Size = New-Object System.Drawing.Size(430, 20)
$lblEspera.ForeColor = [System.Drawing.Color]::DarkOrange
$form.Controls.Add($lblEspera)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.BackColor = [System.Drawing.SystemColors]::Window
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtLog.Location = New-Object System.Drawing.Point(15, 289)
$txtLog.Size = New-Object System.Drawing.Size(430, 148)
$form.Controls.Add($txtLog)

$lblVersion = New-Object System.Windows.Forms.Label
$lblVersion.Text = "Versión $Version"
$lblVersion.ForeColor = [System.Drawing.Color]::Gray
$lblVersion.Location = New-Object System.Drawing.Point(15, 446)
$lblVersion.Size = New-Object System.Drawing.Size(200, 20)
$form.Controls.Add($lblVersion)

$lnkActualizar = New-Object System.Windows.Forms.LinkLabel
$lnkActualizar.Text = 'Buscar actualizaciones'
$lnkActualizar.TextAlign = 'TopRight'
$lnkActualizar.Location = New-Object System.Drawing.Point(215, 446)
$lnkActualizar.Size = New-Object System.Drawing.Size(230, 20)
$form.Controls.Add($lnkActualizar)

$form.AcceptButton = $btnRdp

# ---------------------------------------------------------------------------
# Lógica de la interfaz
# ---------------------------------------------------------------------------

function Write-Log([string]$Mensaje) {
    $txtLog.AppendText(('[{0:HH:mm:ss}] {1}' -f [DateTime]::Now, $Mensaje) + "`r`n")
}

function Show-Aviso([string]$Mensaje) {
    [System.Windows.Forms.MessageBox]::Show($form, $Mensaje, 'Wake-on-LAN', 'OK', 'Warning') | Out-Null
}

function Get-FormConfig {
    $Config.Equipo = $txtEquipo.Text.Trim()
    $Config.Mac = $txtMac.Text.Trim()
    $Config.Usuario = $txtUsuario.Text.Trim()
    $Config.ModoWol = @($ModosWol.Keys)[$cmbModo.SelectedIndex]
    $Config.EsperaMax = [int]$numEspera.Value
    return $Config
}

function Set-Estado($Encendido) {
    $anterior = $State.Encendido
    $State.Encendido = $Encendido
    # Encender no tiene sentido con el equipo encendido; durante la espera ya
    # está desactivado.
    if (-not $State.Esperando) { $btnWol.Enabled = $Encendido -ne $true }
    if ($null -eq $Encendido) {
        $pnlLed.BackColor = [System.Drawing.Color]::Gray
        $lblEstado.Text = 'Comprobando…'
    } elseif ($Encendido) {
        $pnlLed.BackColor = [System.Drawing.Color]::LimeGreen
        $lblEstado.Text = 'Encendido: Escritorio remoto disponible'
    } else {
        $pnlLed.BackColor = [System.Drawing.Color]::Firebrick
        $lblEstado.Text = 'Apagado o sin respuesta en el puerto RDP'
    }
    if ($null -ne $anterior -and $null -ne $Encendido -and $anterior -ne $Encendido) {
        if ($Encendido) { Write-Log 'El equipo responde.' } else { Write-Log 'El equipo ha dejado de responder.' }
    }
}

function Invoke-Wol($cfg, [switch]$Silencioso) {
    if (-not (Test-Mac $cfg.Mac)) {
        Show-Aviso 'Indica una dirección MAC válida (por ejemplo 00-11-22-33-44-55).'
        return $false
    }
    try {
        $destinos = @(Get-WolDestinations $cfg.Equipo ([string]$cfg.ModoWol))
    } catch {
        Write-Log "Error al enviar WOL: $($_.Exception.Message)"
        if (-not $Silencioso) { Show-Aviso $_.Exception.Message }
        return $false
    }
    try {
        $fallos = Send-WakeOnLan $cfg.Mac $destinos ([int]$cfg.PuertoWol)
        $State.UltimoWol = [DateTime]::Now
        Write-Log "WOL enviado a $($cfg.Mac) ($($destinos -join ', '))."
        foreach ($f in $fallos) { Write-Log "  No se ha podido enviar a $f." }
        return $true
    } catch {
        Write-Log "Error al enviar WOL: $($_.Exception.Message)"
        return $false
    }
}

# ---------------------------------------------------------------------------
# Credenciales (Administrador de credenciales de Windows, API Cred*)
#   <equipo>          la usa shutdown /m (conexión SMB/RPC).
# Para Escritorio remoto no se guarda contraseña: en algunos equipos (p. ej.
# con políticas de empresa) mstsc rechaza la credencial guardada con "The
# credentials supplied to the package were not recognized", y en cambio
# funciona escribiéndola. Se abre mstsc con el usuario ya escrito.
# La contraseña va directamente a CredWrite: no pasa por ninguna línea de
# órdenes ni por config.json.
# ---------------------------------------------------------------------------

$CredGeneric = 1          # CRED_TYPE_GENERIC
$CredDomainPassword = 2   # CRED_TYPE_DOMAIN_PASSWORD

# Se compila la primera vez que hace falta, para no retrasar el arranque.
function Initialize-CredApi {
    if ('WolCredApi' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using FILETIME = System.Runtime.InteropServices.ComTypes.FILETIME;

public static class WolCredApi {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct CREDENTIAL {
        public int Flags;
        public int Type;
        public string TargetName;
        public string Comment;
        public FILETIME LastWritten;
        public int CredentialBlobSize;
        public IntPtr CredentialBlob;
        public int Persist;
        public int AttributeCount;
        public IntPtr Attributes;
        public string TargetAlias;
        public string UserName;
    }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "CredReadW")]
    private static extern bool CredRead(string target, int type, int flags, out IntPtr credential);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "CredWriteW")]
    private static extern bool CredWrite(ref CREDENTIAL credential, int flags);

    [DllImport("advapi32.dll")]
    private static extern void CredFree(IntPtr buffer);

    private const int CRED_PERSIST_LOCAL_MACHINE = 2;

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "CredDeleteW")]
    private static extern bool CredDelete(string target, int type, int flags);

    public static bool Delete(string target, int type) {
        return CredDelete(target, type, 0);
    }

    // Devuelve { usuario, contraseña } o null si no existe. Solo sirve para
    // credenciales genéricas: Windows no deja leer la contraseña de las de
    // dominio.
    public static string[] Read(string target, int type) {
        IntPtr p;
        if (!CredRead(target, type, 0, out p)) return null;
        try {
            CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
            string clave = c.CredentialBlobSize > 0
                ? Marshal.PtrToStringUni(c.CredentialBlob, c.CredentialBlobSize / 2) : "";
            return new string[] { c.UserName, clave };
        } finally {
            CredFree(p);
        }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private class NETRESOURCE {
        public int dwScope;
        public int dwType;
        public int dwDisplayType;
        public int dwUsage;
        public string lpLocalName;
        public string lpRemoteName;
        public string lpComment;
        public string lpProvider;
    }

    [DllImport("mpr.dll", CharSet = CharSet.Unicode, EntryPoint = "WNetAddConnection2W")]
    private static extern int WNetAddConnection2(NETRESOURCE recurso, string clave, string usuario, int flags);

    [DllImport("mpr.dll", CharSet = CharSet.Unicode, EntryPoint = "WNetCancelConnection2W")]
    private static extern int WNetCancelConnection2(string nombre, int flags, bool forzar);

    // Abre una conexión SMB a \\equipo\IPC$ con usuario y contraseña
    // explícitos (como "net use"). Lanza Win32Exception si falla.
    public static void Connect(string remoto, string usuario, string clave) {
        WNetCancelConnection2(remoto, 0, true);   // por si quedó otra con otro usuario
        NETRESOURCE r = new NETRESOURCE();
        r.lpRemoteName = remoto;
        int e = WNetAddConnection2(r, clave, usuario, 0);
        if (e != 0) throw new Win32Exception(e);
    }

    public static void Disconnect(string remoto) {
        WNetCancelConnection2(remoto, 0, true);
    }

    public static bool Exists(string target, int type) {
        IntPtr p;
        if (!CredRead(target, type, 0, out p)) return false;
        CredFree(p);
        return true;
    }

    public static void Write(string target, int type, string user, string password) {
        IntPtr blob = Marshal.StringToCoTaskMemUni(password);
        try {
            CREDENTIAL c = new CREDENTIAL();
            c.Type = type;
            c.TargetName = target;
            c.UserName = user;
            c.CredentialBlob = blob;
            c.CredentialBlobSize = password.Length * 2;
            c.Persist = CRED_PERSIST_LOCAL_MACHINE;
            if (!CredWrite(ref c, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());
        } finally {
            Marshal.ZeroFreeCoTaskMemUnicode(blob);
        }
    }
}
'@
}

# Credencial del script para apagar: genérica, para poder leer la contraseña
# y pasarla explícitamente al abrir la conexión con el equipo. Windows no la
# usa por su cuenta (en el portátil del usuario las credenciales guardadas
# que Windows usa solo dejaron de funcionar; escritas en el momento, sí).
function Get-DestinoCredencial([string]$Equipo) { "WakeOnLan/$Equipo" }

function Test-Credencial([string]$Destino) {
    Initialize-CredApi
    return [WolCredApi]::Exists($Destino, $CredGeneric)
}

# Guarda usuario y contraseña para el apagado. Borra además la credencial
# genérica TERMSRV/<equipo> que guardaban versiones anteriores para RDP: si
# existe, mstsc la usa en vez de preguntar, y es la que falla.
function Save-Credenciales([string]$Equipo, [string]$Usuario, [string]$Clave) {
    Initialize-CredApi
    [WolCredApi]::Write((Get-DestinoCredencial $Equipo), $CredGeneric, $Usuario, $Clave)
    if ([WolCredApi]::Delete("TERMSRV/$Equipo", $CredGeneric)) {
        Write-Log "Borrada la contraseña de Escritorio remoto que guardaban versiones anteriores (TERMSRV/$Equipo)."
    }
}

# Abre la conexión con \\<equipo>\IPC$ con la contraseña guardada, para que
# shutdown /m la use. Devuelve el nombre de la conexión, para cerrarla luego.
function Connect-Equipo([string]$Equipo) {
    Initialize-CredApi
    $cred = [WolCredApi]::Read((Get-DestinoCredencial $Equipo), $CredGeneric)
    if (-not $cred) { throw 'No hay contraseña guardada para apagar (botón Contraseña…).' }
    $remoto = "\\$Equipo\IPC$"
    try {
        [WolCredApi]::Connect($remoto, $cred[0], $cred[1])
    } catch {
        $e = $_.Exception.GetBaseException()
        $pista = switch ($e.NativeErrorCode) {
            1326    { 'Usuario o contraseña incorrectos (cámbiala con Contraseña…).' }
            5       { 'Acceso denegado.' }
            1219    { 'Ya hay otra conexión con ese equipo con otro usuario; ciérrala (net use * /delete) y vuelve a probar.' }
            default { '' }
        }
        throw ("No se ha podido conectar con $Equipo como $($cred[0]): $($e.Message) $pista").Trim()
    } finally {
        $cred[1] = $null
    }
    return $remoto
}

# Ventana para pedir la contraseña. Devuelve $null si se cancela.
function Read-Clave([string]$Equipo, [string]$Usuario) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'Contraseña del equipo remoto'
    $f.StartPosition = 'CenterParent'
    $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false
    $f.MinimizeBox = $false
    $f.ShowInTaskbar = $false
    $f.Font = $form.Font
    $f.ClientSize = New-Object System.Drawing.Size(360, 125)

    $l = New-Object System.Windows.Forms.Label
    $l.Text = "Contraseña de $Usuario en $Equipo, para apagarlo.`nSe guardará en el Administrador de credenciales de Windows."
    $l.Location = New-Object System.Drawing.Point(12, 10)
    $l.Size = New-Object System.Drawing.Size(340, 36)
    $f.Controls.Add($l)

    $t = New-Object System.Windows.Forms.TextBox
    $t.UseSystemPasswordChar = $true
    $t.Location = New-Object System.Drawing.Point(12, 52)
    $t.Size = New-Object System.Drawing.Size(336, 23)
    $f.Controls.Add($t)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Guardar'
    $ok.DialogResult = 'OK'
    $ok.Location = New-Object System.Drawing.Point(192, 88)
    $ok.Size = New-Object System.Drawing.Size(75, 26)
    $f.Controls.Add($ok)
    $cancelar = New-Object System.Windows.Forms.Button
    $cancelar.Text = 'Cancelar'
    $cancelar.DialogResult = 'Cancel'
    $cancelar.Location = New-Object System.Drawing.Point(273, 88)
    $cancelar.Size = New-Object System.Drawing.Size(75, 26)
    $f.Controls.Add($cancelar)
    $f.AcceptButton = $ok
    $f.CancelButton = $cancelar

    try {
        if ($f.ShowDialog($form) -ne 'OK') { return $null }
        return $t.Text
    } finally {
        $f.Dispose()
    }
}

# Pide la contraseña y guarda las credenciales. Devuelve $true si se guardan.
function Request-Credenciales([string]$Equipo, [string]$Usuario) {
    $clave = Read-Clave $Equipo $Usuario
    if ($null -eq $clave) {
        Write-Log 'No se han guardado credenciales.'
        return $false
    }
    try {
        Save-Credenciales $Equipo $Usuario $clave
        Write-Log "Credenciales de $Usuario guardadas para $Equipo."
        return $true
    } catch {
        Write-Log "Error al guardar las credenciales: $($_.Exception.Message)"
        Show-Aviso "No se han podido guardar las credenciales:`n$($_.Exception.Message)"
        return $false
    } finally {
        $clave = $null
    }
}

# Si hay usuario configurado y falta la credencial de ese destino, la pide.
# Devuelve $false solo si el usuario cancela o falla el guardado.
function Confirm-Credencial($cfg, [string]$Destino) {
    if (-not $cfg.Usuario) {
        Write-Log 'Sin usuario remoto: no se usan credenciales guardadas.'
        return $true
    }
    try {
        if (Test-Credencial $Destino) {
            Write-Log "Hay credenciales guardadas para $Destino (si fallan, cámbialas con Contraseña…)."
            return $true
        }
    } catch {
        Write-Log "No se han podido consultar las credenciales: $($_.Exception.Message)"
        return $true
    }
    Write-Log "No hay credenciales guardadas para $Destino."
    return (Request-Credenciales $cfg.Equipo $cfg.Usuario)
}

# IPv4 del equipo con caché de un minuto, para no consultar el DNS cada medio
# segundo cuando se indica por nombre.
function Get-IPv4Cacheada([string]$Equipo) {
    $c = $State.CacheIp
    if ($c -and $c.Equipo -eq $Equipo -and ([DateTime]::Now - $c.Hora).TotalSeconds -lt 60) { return $c.Ip }
    $ip = Resolve-IPv4 $Equipo
    $State.CacheIp = [pscustomobject]@{ Equipo = $Equipo; Ip = $ip; Hora = [DateTime]::Now }
    return $ip
}

# ¿Hay una conexión TCP establecida desde este PC al puerto RDP del equipo?
# Es lo que mantiene abierta una sesión de Escritorio remoto.
function Test-SesionRdp([string]$Equipo, [int]$Puerto) {
    if (-not $Equipo) { return $false }
    $ip = Get-IPv4Cacheada $Equipo
    if (-not $ip) { return $false }
    foreach ($c in [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpConnections()) {
        if ($c.State -eq 'Established' -and $c.RemoteEndPoint.Port -eq $Puerto -and $c.RemoteEndPoint.Address.Equals($ip)) {
            return $true
        }
    }
    return $false
}

# Desactiva Conectar (RDP) mientras haya una sesión abierta. Durante la espera
# el botón es "Cancelar espera" y no se toca.
function Update-BotonRdp([bool]$Conectado) {
    if ($State.Esperando) { return }
    if ($State.SesionRdp -ne $Conectado) {
        $State.SesionRdp = $Conectado
        Write-Log $(if ($Conectado) { 'Sesión de Escritorio remoto abierta.' } else { 'Sesión de Escritorio remoto cerrada.' })
    }
    $btnRdp.Enabled = -not $Conectado
    $btnRdp.Text = if ($Conectado) { 'Conectado (RDP)' } else { 'Conectar (RDP)' }
}

# Cierra los clientes de Escritorio remoto conectados al equipo, para que al
# apagarlo no salga el aviso de conexión perdida. Se busca qué proceso tiene
# la conexión TCP al puerto RDP y solo se cierra si es mstsc (o msrdc, el de
# la aplicación Windows App / Escritorio remoto de la tienda).
function Close-SesionesRdp([string]$Equipo, [int]$Puerto) {
    $ip = Resolve-IPv4 $Equipo
    if (-not $ip) { return }
    try {
        $pids = Get-NetTCPConnection -RemoteAddress $ip.ToString() -RemotePort $Puerto -State Established -ErrorAction Stop |
            Select-Object -ExpandProperty OwningProcess -Unique
    } catch {
        return      # sin conexiones (o sin el módulo NetTCPIP): nada que cerrar
    }
    foreach ($id in $pids) {
        $p = Get-Process -Id $id -ErrorAction SilentlyContinue
        if (-not $p -or $p.ProcessName -notin @('mstsc', 'msrdc')) { continue }
        try {
            # Cerrar la ventana de mstsc pregunta "¿Desconectar?"; se termina
            # el proceso, que equivale a desconectar la sesión.
            $p.Kill()
            [void]$p.WaitForExit(3000)
            Write-Log "Sesión de Escritorio remoto cerrada antes de apagar ($($p.ProcessName), PID $id)."
        } catch {
            Write-Log "No se ha podido cerrar el Escritorio remoto (PID $id): $($_.Exception.Message)"
        } finally {
            $p.Dispose()
        }
    }
}

function Start-Rdp($cfg) {
    if ($cfg.Usuario) {
        # mstsc rellena el usuario con UsernameHint de este equipo, y como no
        # hay contraseña guardada, solo pide la contraseña.
        try {
            $clave = "HKCU:\Software\Microsoft\Terminal Server Client\Servers\$($cfg.Equipo)"
            if (-not (Test-Path $clave)) { [void](New-Item -Path $clave -Force) }
            Set-ItemProperty -Path $clave -Name UsernameHint -Value $cfg.Usuario
        } catch {
            Write-Log "No se ha podido indicar el usuario a Escritorio remoto: $($_.Exception.Message)"
        }
        # Quitar la credencial genérica que guardaban versiones anteriores.
        try {
            Initialize-CredApi
            if ([WolCredApi]::Delete("TERMSRV/$($cfg.Equipo)", $CredGeneric)) {
                Write-Log "Borrada la contraseña de Escritorio remoto que guardaban versiones anteriores (TERMSRV/$($cfg.Equipo))."
            }
        } catch { }
    }
    $destino = $cfg.Equipo
    if ([int]$cfg.PuertoRdp -ne 3389) { $destino = '{0}:{1}' -f $cfg.Equipo, $cfg.PuertoRdp }
    Write-Log "Abriendo Escritorio remoto con $destino."
    Start-Process -FilePath "$env:windir\System32\mstsc.exe" -ArgumentList "/v:$destino"
}

# Apagar solo está disponible si el equipo acepta conexiones en el puerto que
# usa shutdown /m, y no hay un apagado ni una espera en curso.
function Update-BotonApagar {
    $btnApagar.Enabled = ($State.AdmiteApagado -eq $true) -and -not $State.Apagando -and -not $State.Esperando
}

function Set-EstadoApagado($Admite) {
    $anterior = $State.AdmiteApagado
    $State.AdmiteApagado = $Admite
    Update-BotonApagar
    # Avisar solo si responde a RDP pero no al apagado: es un problema de
    # configuración (firewall), no que esté apagado.
    if ($Admite -eq $false -and $anterior -ne $false -and $State.Encendido -eq $true) {
        Write-Log "El equipo no acepta conexiones en el puerto ${PuertoApagado}: no se puede apagar en remoto (revisa en su firewall 'Compartir archivos e impresoras')."
    }
}

function Start-Espera {
    $State.Esperando = $true
    $State.InicioEspera = [DateTime]::Now
    $State.UltimaSonda = [DateTime]::MinValue
    $btnRdp.Text = 'Cancelar espera'
    $btnWol.Enabled = $false
    Update-BotonApagar
    $txtEquipo.Enabled = $false
    $lblEspera.Text = 'Esperando a que arranque…'
}

function Stop-Espera {
    $State.Esperando = $false
    $btnRdp.Text = 'Conectar (RDP)'
    $btnWol.Enabled = $State.Encendido -ne $true
    Update-BotonApagar
    $txtEquipo.Enabled = $true
    $lblEspera.Text = ''
}

# Lanza shutdown.exe contra el equipo sin bloquear la ventana; el resultado
# lo recoge el temporizador con Complete-Apagado.
function Start-Apagado([string]$Equipo) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "$env:windir\System32\shutdown.exe"
    $psi.Arguments = "/s /f /t 0 /m \\$Equipo"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    # shutdown.exe escribe en la página de códigos OEM de la consola (850 en español).
    $oem = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
    $psi.StandardOutputEncoding = $oem
    $psi.StandardErrorEncoding = $oem
    $p = [System.Diagnostics.Process]::Start($psi)
    $State.Apagando = [pscustomobject]@{
        Proceso = $p
        Salida  = $p.StandardOutput.ReadToEndAsync()
        Error   = $p.StandardError.ReadToEndAsync()
        Equipo  = $Equipo
        Conexion = $null
    }
    Update-BotonApagar
    $btnApagar.Text = 'Apagando…'
}

function Complete-Apagado($Apagado) {
    $btnApagar.Text = 'Apagar'
    Update-BotonApagar
    $codigo = $Apagado.Proceso.ExitCode
    $texto = (($Apagado.Error.Result, $Apagado.Salida.Result) -join ' ').Trim()
    $Apagado.Proceso.Dispose()
    if ($Apagado.Conexion) { try { [WolCredApi]::Disconnect($Apagado.Conexion) } catch { } }
    if ($codigo -eq 0) {
        Write-Log "Orden de apagado enviada a $($Apagado.Equipo)."
        $State.UltimaSonda = [DateTime]::MinValue
        return
    }
    Write-Log "No se ha podido apagar $($Apagado.Equipo) (código $codigo): $texto"
    $pista = switch ($codigo) {
        5       { "Acceso denegado. Comprueba el usuario remoto y su contraseña (botón Contraseña…), que sea administrador en ese equipo y, si es una cuenta local, el valor LocalAccountTokenFilterPolicy (ver README)." }
        53      { "No se encuentra la ruta de red. Comprueba que el equipo está encendido y que su firewall permite 'Compartir archivos e impresoras'." }
        1115    { "Ya había un apagado en curso." }
        default { '' }
    }
    $mensaje = "No se ha podido apagar el equipo:`n$texto`n`n$pista"
    Show-Aviso $mensaje.Trim()
}

function Start-UpdateCheck([bool]$Manual) {
    if ($State.Comprobacion) { return }
    try {
        $wc = New-GitHubClient
        $State.Comprobacion = [pscustomobject]@{
            Cliente = $wc
            Tarea   = $wc.DownloadStringTaskAsync("https://api.github.com/repos/$RepoGitHub/tags?per_page=100")
            Manual  = $Manual
        }
        if ($Manual) { $lnkActualizar.Text = 'Buscando…' }
    } catch {
        Write-Log "No se han podido buscar actualizaciones: $($_.Exception.Message)"
    }
}

function Complete-UpdateCheck($Comprobacion) {
    $lnkActualizar.Text = 'Buscar actualizaciones'
    $tarea = $Comprobacion.Tarea
    if ($tarea.IsFaulted -or $tarea.IsCanceled) {
        $motivo = if ($tarea.Exception) { $tarea.Exception.GetBaseException().Message } else { 'cancelada' }
        Write-Log "No se han podido buscar actualizaciones: $motivo"
        if ($Comprobacion.Manual) { Show-Aviso "No se han podido buscar actualizaciones:`n$motivo" }
        return
    }

    $ultima = Get-LatestTag $tarea.Result
    # Una etiqueta que ya se instaló y no subió la versión (etiqueta puesta en
    # un commit con $Version más baja) no se vuelve a ofrecer.
    if ($ultima -and $ultima.Tag -eq $Config.EtiquetaIgnorada) {
        if ($Comprobacion.Manual) { Write-Log "Se ignora $($ultima.Tag): su código no tiene una versión nueva." }
        $ultima = $null
    }
    if (-not $ultima -or $ultima.Version -le [version]$Version) {
        if ($Comprobacion.Manual) {
            Write-Log "Tienes la última versión ($Version)."
            [System.Windows.Forms.MessageBox]::Show($form, "Tienes la última versión ($Version).",
                'Wake-on-LAN', 'OK', 'Information') | Out-Null
        }
        return
    }

    Write-Log "Hay una versión nueva: $($ultima.Tag) (tienes la $Version)."
    $lblVersion.Text = "Versión $Version ($($ultima.Tag) disponible)"
    $lblVersion.ForeColor = [System.Drawing.Color]::DarkOrange

    if ($State.Esperando) {
        Write-Log 'Se puede actualizar desde "Buscar actualizaciones" cuando termine la espera.'
        return
    }

    # Una copia que es un clon de git se actualiza con git pull, para no dejar
    # los ficheros modificados respecto al repositorio.
    $esGit = Test-Path (Join-Path $PSScriptRoot '.git')
    $como = if ($esGit) { "`n`nEsta copia es un clon de git: se actualizará con git pull." } else { '' }
    $respuesta = [System.Windows.Forms.MessageBox]::Show($form,
        "Hay una versión nueva: $($ultima.Tag). Tienes la $Version.$como`n`n¿Quieres actualizar ahora? El programa se reiniciará.",
        'Actualización disponible', 'YesNo', 'Question')
    if ($respuesta -ne 'Yes') { return }

    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    try {
        if ($esGit) {
            Write-Log 'Actualizando con git pull…'
            Update-GitClone $PSScriptRoot
        } else {
            Write-Log "Descargando $($ultima.Tag)…"
            Install-Update $ultima.Tag $PSScriptRoot
        }
    } catch {
        Write-Log "Error al actualizar: $($_.Exception.Message)"
        Show-Aviso "No se ha podido actualizar:`n$($_.Exception.Message)"
        return
    } finally {
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
    }

    # Comprobar que el código instalado tiene de verdad la versión de la
    # etiqueta; si no, ofrecerla otra vez al reiniciar sería un bucle.
    $instalada = $null
    $linea = Select-String -Path $ScriptPath -Pattern "^\`$Version = '([\d.]+)'" | Select-Object -First 1
    if ($linea) { $instalada = [version]$linea.Matches[0].Groups[1].Value }
    if ($instalada -and $instalada -lt $ultima.Version) {
        $Config.EtiquetaIgnorada = $ultima.Tag
        Save-Config (Get-FormConfig)
        Write-Log "La etiqueta $($ultima.Tag) contiene la versión $instalada; no se volverá a ofrecer."
        Show-Aviso ("La etiqueta $($ultima.Tag) apunta a un código con la versión $instalada, no a la $($ultima.Version).`n`n" +
            "No se volverá a ofrecer. Al publicar, sube `$Version en WakeOnLan.ps1 antes de crear la etiqueta (ver README).")
    }

    Write-Log "Actualizado a $($ultima.Tag). Reiniciando…"
    Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$ScriptPath`"")
    $form.Close()
}

$lnkActualizar.Add_LinkClicked({ Start-UpdateCheck $true })

$btnWol.Add_Click({
    $cfg = Get-FormConfig
    Save-Config $cfg
    if (Invoke-Wol $cfg) {
        # Comprobar pronto para ver cuándo arranca.
        $State.UltimaSonda = [DateTime]::MinValue
    }
})

$btnApagar.Add_Click({
    if ($State.Apagando) { return }
    $equipo = $txtEquipo.Text.Trim()
    if (-not $equipo) {
        Show-Aviso 'Indica el nombre o la IP del equipo.'
        return
    }
    $respuesta = [System.Windows.Forms.MessageBox]::Show($form,
        "¿Apagar $equipo ahora?`n`nSe cerrarán sus programas sin guardar los cambios, y también la sesión de Escritorio remoto si está abierta.",
        'Apagar equipo', 'YesNo', 'Warning', 'Button2')
    if ($respuesta -ne 'Yes') { return }
    $cfg = Get-FormConfig
    Save-Config $cfg
    if (-not (Confirm-Credencial $cfg (Get-DestinoCredencial $equipo))) { return }
    Close-SesionesRdp $equipo ([int]$cfg.PuertoRdp)
    $conexion = $null
    try {
        if ($cfg.Usuario) { $conexion = Connect-Equipo $equipo }
        Start-Apagado $equipo
        $State.Apagando.Conexion = $conexion
        Write-Log "Apagando $equipo…"
    } catch {
        if ($conexion) { try { [WolCredApi]::Disconnect($conexion) } catch { } }
        Write-Log "Error al apagar: $($_.Exception.Message)"
        Show-Aviso "No se ha podido lanzar el apagado:`n$($_.Exception.Message)"
    }
})

$btnClave.Add_Click({
    $cfg = Get-FormConfig
    if (-not $cfg.Equipo -or -not $cfg.Usuario) {
        Show-Aviso 'Indica el equipo y el usuario remoto.'
        return
    }
    Save-Config $cfg
    [void](Request-Credenciales $cfg.Equipo $cfg.Usuario)
})

$btnRdp.Add_Click({
    if ($State.Esperando) {
        Stop-Espera
        Write-Log 'Espera cancelada.'
        return
    }
    $cfg = Get-FormConfig
    if (-not $cfg.Equipo) {
        Show-Aviso 'Indica el nombre o la IP del equipo.'
        return
    }
    Save-Config $cfg

    if ($State.Encendido -eq $true) {
        Start-Rdp $cfg
        return
    }

    Write-Log 'El equipo no responde: se envía WOL antes de conectar.'
    if (Invoke-Wol $cfg) {
        Start-Espera
    }
})

$btnDetectar.Add_Click({
    $equipo = $txtEquipo.Text.Trim()
    if (-not $equipo) {
        Show-Aviso 'Indica primero el nombre o la IP del equipo (tiene que estar encendido).'
        return
    }
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    try {
        $ip = [System.Net.Dns]::GetHostAddresses($equipo) |
            Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
            Select-Object -First 1
        if (-not $ip) { throw "No se ha podido resolver '$equipo' a una IPv4." }
        $ip = $ip.ToString()
        # Un ping llena la tabla ARP con la MAC del equipo.
        [void](Test-Connection -ComputerName $ip -Count 1 -Quiet -ErrorAction SilentlyContinue)
        $vecino = Get-NetNeighbor -IPAddress $ip -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.LinkLayerAddress -and $_.LinkLayerAddress -ne '00-00-00-00-00-00' } |
            Select-Object -First 1
        if (-not $vecino) {
            throw "No se ha encontrado la MAC de $ip. El equipo tiene que estar encendido y en la misma red local."
        }
        $txtMac.Text = $vecino.LinkLayerAddress
        Write-Log "MAC de $ip detectada: $($vecino.LinkLayerAddress)."
        Save-Config (Get-FormConfig)
    } catch {
        Show-Aviso $_.Exception.Message
    } finally {
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
    }
})

$txtEquipo.Add_TextChanged({
    Set-Estado $null
    Set-EstadoApagado $null
    # Esperar un poco antes de comprobar, mientras se escribe.
    $State.UltimaSonda = [DateTime]::Now.AddSeconds(1 - $IntervaloComprobacion)
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({
    $equipo = $txtEquipo.Text.Trim()
    $ahora = [DateTime]::Now

    # Resultado de la búsqueda de actualizaciones. Se limpia antes de procesarlo
    # porque puede abrir un diálogo y el temporizador sigue disparándose debajo.
    $comp = $State.Comprobacion
    if ($comp -and $comp.Tarea.IsCompleted) {
        $State.Comprobacion = $null
        $comp.Cliente.Dispose()
        Complete-UpdateCheck $comp
        if ($form.IsDisposed -or -not $form.Visible) { return }
    }

    # Resultado del apagado.
    $apagado = $State.Apagando
    if ($apagado -and $apagado.Proceso.HasExited) {
        $State.Apagando = $null
        Complete-Apagado $apagado
    }

    # Recoger el resultado de la comprobación en curso.
    $sonda = $State.Sonda
    if ($sonda) {
        $ok = Read-Probe $sonda
        if ($null -ne $ok) {
            $State.Sonda = $null
            $State.UltimaSonda = $ahora
            if ($sonda.Equipo -eq $equipo) { Set-Estado $ok }
        }
    }
    $sonda = $State.SondaApagado
    if ($sonda) {
        $ok = Read-Probe $sonda
        if ($null -ne $ok) {
            $State.SondaApagado = $null
            if ($sonda.Equipo -eq $equipo) { Set-EstadoApagado $ok }
        }
    }

    # Esperando a que arranque para lanzar RDP.
    if ($State.Esperando) {
        $transcurrido = ($ahora - $State.InicioEspera).TotalSeconds
        if ($State.Encendido -eq $true) {
            Stop-Espera
            Write-Log ('El equipo ha arrancado en {0:N0} s.' -f $transcurrido)
            Start-Rdp (Get-FormConfig)
        } elseif ($transcurrido -ge $numEspera.Value) {
            Stop-Espera
            Write-Log 'El equipo no ha arrancado a tiempo.'
            Show-Aviso ("El equipo no ha respondido en {0} s.`n`nComprueba que Wake-on-LAN está activado en la BIOS y en la tarjeta de red, y que Escritorio remoto está habilitado." -f $numEspera.Value)
        } else {
            if (($ahora - $State.UltimoWol).TotalSeconds -ge $IntervaloReenvioWol) {
                [void](Invoke-Wol (Get-FormConfig) -Silencioso)
            }
            $lblEspera.Text = 'Esperando a que arranque… {0:N0} s de {1} s' -f $transcurrido, $numEspera.Value
        }
    }

    # Sesión de Escritorio remoto abierta (cada segundo).
    if (($ahora - $State.UltimaSesion).TotalSeconds -ge 1) {
        $State.UltimaSesion = $ahora
        try {
            Update-BotonRdp (Test-SesionRdp $equipo ([int]$Config.PuertoRdp))
        } catch { }
    }

    # Lanzar una nueva comprobación si toca.
    if (-not $State.Sonda -and -not $State.SondaApagado -and $equipo) {
        $intervalo = if ($State.Esperando) { $IntervaloComprobacionEsperando } else { $IntervaloComprobacion }
        if (($ahora - $State.UltimaSonda).TotalSeconds -ge $intervalo) {
            $State.Sonda = Start-Probe $equipo ([int]$Config.PuertoRdp)
            $State.SondaApagado = Start-Probe $equipo $PuertoApagado
        }
    }
})

$form.Add_Shown({
    Write-Log 'Listo.'
    if (-not $txtEquipo.Text) { $txtEquipo.Focus() } else { $btnRdp.Focus() }
    $timer.Start()
    Start-UpdateCheck $false
})

$form.Add_FormClosing({
    $timer.Stop()
    Save-Config (Get-FormConfig)
})

[void]$form.ShowDialog()
$timer.Dispose()
$form.Dispose()
