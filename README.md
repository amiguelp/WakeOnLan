# wakeonlan

Script de PowerShell con ventana para encender otro PC por Wake-on-LAN y conectarse a él por Escritorio remoto.

- **Encender (WOL)**: envía el paquete mágico a la MAC configurada.
- **Conectar (RDP)**: si el equipo responde en el puerto RDP, abre `mstsc`. Si no responde, envía WOL, espera a que arranque (reenviando WOL cada 30 s) y entonces abre `mstsc`. Mientras espera, el botón pasa a **Cancelar espera**. Mientras haya una sesión de Escritorio remoto abierta con el equipo, el botón queda desactivado (**Conectado (RDP)**).
- **Apagar**: solo está activo si el equipo acepta conexiones en el puerto 445 (el que usa `shutdown /m`). Pide confirmación y apaga el equipo con `shutdown /s /f /t 0 /m \\<equipo>`. Los programas abiertos se cierran sin guardar. Si hay una sesión de Escritorio remoto abierta con ese equipo, la cierra antes, para que no salga el aviso de conexión perdida. Ver [Apagado remoto](#apagado-remoto).

El indicador de estado comprueba cada 5 s si el puerto RDP (3389) del equipo responde.

## Uso

Haz doble clic en `WakeOnLan.cmd`. Lo abre con `conhost --headless`, sin ventana de consola: en Windows 11, con Windows Terminal como terminal predeterminado, `-WindowStyle Hidden` no basta para ocultarla.

Para no ver ni siquiera el destello de la ventana de `WakeOnLan.cmd`, ejecuta una vez `CrearAccesoDirecto.cmd`: crea en el escritorio un acceso directo **Wake-on-LAN**, con el icono `WakeOnLan.ico`, que abre el script directamente sin consola. Si mueves la carpeta del script, vuelve a ejecutarlo.

También se puede ejecutar a mano:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\WakeOnLan.ps1
```

Rellena:

| Campo | Qué es |
|---|---|
| Equipo | Nombre o IP del PC remoto. Una IP fija es más fiable: con el PC apagado el nombre puede no resolverse. |
| Dirección MAC | MAC de la tarjeta de red del PC remoto. Con el PC encendido, el botón **Detectar** la obtiene de la tabla ARP. |
| Usuario remoto | Cuenta del PC remoto con la que conectar por Escritorio remoto y apagarlo. Cuenta local: `usuario`. Cuenta de Microsoft: `MicrosoftAccount\correo@ejemplo.com`. Vacío: el script no gestiona credenciales (mstsc pide las suyas). |
| Enviar WOL a | **Solo IP**: a la IP del equipo. **Solo broadcast**: al broadcast de la red del equipo, suponiendo máscara /24 (para 192.168.1.102, `192.168.1.255`). **IP y broadcast** (por defecto): a los dos. En todos los casos el equipo tiene que poder resolverse a una IP; mejor indicarlo por IP. |
| Espera máxima | Segundos que se espera a que arranque antes de dar el aviso. |

La configuración se guarda en `config.json`, junto al script (no se sube al repositorio). En ese fichero también se pueden cambiar `PuertoWol` (9) y `PuertoRdp` (3389).

## Actualizaciones

Al arrancar, el script consulta las etiquetas `vX.Y.Z` de este repositorio en GitHub. Si hay una mayor que su `$Version`, pregunta si se quiere actualizar: descarga el código de esa etiqueta, sobrescribe los ficheros (conserva `config.json`) y se reinicia. También se puede buscar a mano con el enlace **Buscar actualizaciones**.

Si la carpeta del script es un clon de git (tiene `.git`), en lugar de sobrescribir los ficheros actualiza con `git pull --ff-only`. Necesita `git.exe` en el PATH y no actualiza si hay cambios sin confirmar en ficheros del repositorio, para no pisarlos.

### Publicar una versión

1. Sube `$Version` al principio de `WakeOnLan.ps1` (por ejemplo `'1.16.0'`).
2. Haz commit y push a `main`.

El workflow `.github/workflows/etiquetar-version.yml` crea entonces la etiqueta `v1.16.0` (si no existe) y las copias del script ofrecen la actualización. También se puede lanzar a mano desde la pestaña **Actions** de GitHub. Si prefieres crearla tú:

```bash
git tag v1.16.0
git push origin v1.16.0
```

La etiqueta tiene que coincidir con `$Version`: si la etiqueta es mayor que la versión del código que contiene, el script la instala, ve que la versión no ha cambiado, avisa y ya no la vuelve a ofrecer (lo guarda en `config.json` como `EtiquetaIgnorada`).

## Requisitos en el PC remoto

- Wake-on-LAN activado en la BIOS/UEFI y en las propiedades de la tarjeta de red (*Activar con Magic Packet*). Conviene desactivar el *Inicio rápido* de Windows, que en algunos equipos impide el WOL desde el apagado.
- Escritorio remoto habilitado (Windows Pro o superior) y el puerto 3389 permitido en el firewall.
- WOL está pensado para la misma red local: el paquete de broadcast no atraviesa routers.

### Credenciales

Si hay **Usuario remoto**, al pulsar **Conectar (RDP)** o **Apagar** el script comprueba (con la API `CredRead` de Windows) si tiene guardada la contraseña de ese equipo. Si no, la pide y la guarda en el Administrador de credenciales de Windows como `TERMSRV/<equipo>`, de tipo genérico (API `CredWrite`, sin pasar por ninguna línea de órdenes ni por `config.json`). Esa única credencial sirve para las dos cosas:

- **Escritorio remoto** la usa directamente, así que no pide contraseña. Si en tu PC está activa la política *No permitir que se guarden contraseñas* (`DisablePasswordSaving`), la ignora y la pedirá siempre.
- **Apagar**: el script lee la contraseña de esa credencial, abre él mismo una conexión con `\\<equipo>\IPC$` con ese usuario y contraseña (como `net use`), lanza `shutdown /m` y cierra la conexión. Así no depende de que Windows use por su cuenta las credenciales guardadas, que en algunos equipos no lo hace.

Si la guarda Escritorio remoto con *Recordar mis credenciales*, es de tipo dominio y el script no puede leerla, así que para apagar pedirá la contraseña. El botón **Contraseña…** permite cambiarla. Para borrarla: `cmdkey /delete:TERMSRV/<equipo>`.

### Apagado remoto

`shutdown /m` necesita que el equipo remoto acepte la orden:

- El **Usuario remoto** tiene que ser **administrador** en el equipo remoto (ver [Credenciales](#credenciales)).
- Con **cuentas locales** (no de Microsoft ni de dominio), Windows quita los permisos de administrador a las conexiones remotas. En el equipo remoto, en PowerShell como administrador:

  ```powershell
  New-ItemProperty -Path HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System `
      -Name LocalAccountTokenFilterPolicy -Value 1 -PropertyType DWord -Force
  ```

- El firewall del equipo remoto tiene que permitir **Compartir archivos e impresoras** en la red privada, y la red tiene que estar marcada como privada.

Si falla, el registro muestra el mensaje de `shutdown` (código 5: acceso denegado; 53: no se encuentra la ruta de red).

### Si el equipo está en otra red

Pasa, por ejemplo, si tu PC está detrás de un mesh en modo router (192.168.68.x) y el equipo a encender está en el router principal (192.168.1.x). Un broadcast de tu red no llegaría a la otra, por eso el script envía el paquete a la IP del equipo y al broadcast de su red. Que lleguen depende del router que tiene una pata en la red del equipo (en el ejemplo, el mesh, cuyo lado WAN está en 192.168.1.x):

- Al broadcast de su red (`192.168.1.255`), solo si el router deja pasar *broadcasts dirigidos*. La mayoría de routers domésticos no lo hacen.
- A la IP del equipo, solo mientras el router recuerde su MAC (unos minutos después de apagarlo), o siempre si el router permite fijar la pareja IP–MAC (*ARP estático*).

Para saber cuál de los dos funciona en tu red, prueba por separado con **Enviar WOL a: Solo broadcast** y con **Solo IP**, justo después de apagar el equipo y otra vez cuando lleve apagado al menos media hora.

Si nada de eso funciona, las alternativas son poner el mesh en modo punto de acceso, para que todo quede en la misma red, o tener en la red del equipo un aparato siempre encendido (un ESP32, una Raspberry Pi) que reenvíe el paquete como broadcast. Para todo esto conviene indicar el equipo por **IP**: apagado, su nombre puede no resolverse.
