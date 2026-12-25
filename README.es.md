[English](README.md) | [简体中文](README.zh.md) | [日本語](README.ja.md) | **Español** | [Latina](README.la.md)

# Auto Hotspot Trigger

Módulo Android basado en **KernelSU** que enciende el punto de acceso automáticamente solo cuando se cumplen a la vez las condiciones de **estado de carga / nivel de batería**, **temperatura** y **geocerca**, y lo apaga en cuanto falla cualquiera de ellas. Solo se cierran los puntos de acceso abiertos por este módulo — **un punto de acceso abierto a mano no se toca nunca**.

- Probado en: OnePlus 15T (PLZ110) / Android 16 / KernelSU
- No requiere paquetes de Termux; en ejecución solo usa los binarios del propio sistema `sh`, `ip`, `dumpsys`, `cmd` y `app_process`
- La compartición de conexión pasa por **TetheringManager** (la misma ruta que usa la app de Ajustes), así que DHCP/NAT funcionan con normalidad y los equipos cliente obtienen acceso real a Internet
- El teléfono mantiene una dirección fija **`192.168.1.1`** dentro del punto de acceso, por lo que puedes entrar directamente por SSH

## Características

| Capacidad | Descripción |
| :--- | :--- |
| Vista de conexiones | La WebUI lista las conexiones recientes de más nueva a más antigua (dominio, puerto, protocolo, salida, bytes; origen: la API Clash de sing-box). Toca una para crear una regla de enrutamiento —bloquear, directo por datos móviles o forzar VPN— que se aplica por dominio, sufijo, puerto y protocolo. Las reglas viven en `rules.tsv` y se compilan en sing-box antes de la división CN integrada |
| Activación por condiciones | Se enciende al cargar, con batería > 50 %, temperatura dentro de los límites y dentro de la geocerca |
| Anti-oscilación | Las condiciones no térmicas deben fallar 2 rondas seguidas para cerrar el punto de acceso; los fallos térmicos lo cierran de inmediato |
| Puntos de acceso manuales intactos | Una bandera de estado distingue «abierto por el script» de «abierto por el usuario» |
| Puerta de enlace fija | Alias `192.168.1.1` + ruta `local_network`, mantenidos automáticamente junto con el punto de acceso. La MAC del AP se fija a un valor persistente, de modo que los detectores de suplantación ARP del lado cliente (Huorong / 360) ya no confunden la puerta de enlace con un atacante; si la subred entra en conflicto con otra interfaz, se omite el alias en lugar de disputársela |
| Lista de permitidos SSH | La subred del punto de acceso se inserta automáticamente en la lista de permitidos de `TERMUX_SSHD` |
| Ubicación reutilizable | `loc` / `loc --raw` devuelve las coordenadas actuales en cualquier momento |
| Modo forzado | `ah on` / `ah off`: mantiene el punto de acceso encendido sin importar las condiciones hasta que lo desactives |
| Protección del modo avión | Al activar el modo avión, este prevalece sobre el modo forzado: se cierra el punto de acceso y se apagan Wi-Fi, Bluetooth y los datos móviles. Antes se toma una instantánea del estado anterior (propietario del punto de acceso, modo forzado, Wi-Fi / Bluetooth / datos móviles) y se restaura al quitar el modo avión, incluso después de reiniciar el daemon |
| Punto de entrada único | Subcomandos de `ah`: status / on / off / restart / log / loc / clients / ap / pcip / vpn |
| Punto de acceso sobre VPN | Al detectar una VPN, el **tráfico y el DNS** de los clientes del punto de acceso se envían por el túnel, con bloqueo opcional de IPv6 para evitar fugas; se controla en cualquier momento con `ah vpn`; también cubre a los clientes conectados por USB |
| Relé del punto de acceso (sing-box) | Algunas VPN comerciales (Astrill 4.5.0) descartan los paquetes **reenviados** porque no tienen ningún uid propietario dentro del túnel. Relé opcional: el tráfico de los clientes entra en un tun de sing-box incluido (`sb0`), sing-box vuelve a crear los sockets como uid 0 y la VPN ascendente los acepta. Cubre Wi-Fi + USB, con uid de ejecución configurable (`SB_UID`), autocomprobación de salida (`SB_PATH_CHECK`) y fail-closed (`SB_REQUIRE_VPN`). Requiere `VPN_SHARE=auto` para que el DNS siga pasando por el túnel |
| Control de clientes | Lista de permitidos / límite de clientes / expulsión, todo implementado con `iptables -m mac`; **desactivado por defecto** (cualquiera que tenga la contraseña puede unirse): actívalo si quieres «solo mis dispositivos» |
| Página de aviso del portal cautivo | Con la lista de permitidos activada, los dispositivos no autorizados que soliciten cualquier página web (HTTP) se redirigen a una página de aviso local incluida con el módulo en lugar de cortarles el acceso en silencio; la sirve el propio `nc` del sistema, sin dependencias adicionales |
| Interfaz web | WebUI del módulo (Material 3): estado, control, configuración y registros, además de una pestaña «Dispositivos» (control de clientes, clientes en vivo con tráfico por cliente, reenvío de puertos, estadísticas de consumo) y copias de seguridad en la pestaña «Configuración» (control de clientes / reenvío de puertos / estadísticas / copia de seguridad); todo reutiliza los mismos scripts, no hay una segunda copia de la lógica de decisión |
| Icono del lanzador | Instalar el módulo añade una app complementaria de ~21 KB; su icono en el cajón de aplicaciones abre la WebUI directamente (no pide añadir un acceso directo a la pantalla de inicio: arrástralo tú mismo desde el cajón o ejecuta `tools/pin.sh`); concede root una vez en el gestor |
| Notificación persistente | Notificación nativa persistente (publicada por la app complementaria): estado, **número de clientes**, **velocidad de subida/bajada**, batería, VPN y «Abrir WebUI» / «Alternar forzado»; sustituye a la notificación del punto de acceso del sistema |
| Localización | Textos de la app y las notificaciones: chino simplificado / japonés / inglés; WebUI: chino simplificado / japonés / inglés / español (más una capa humorística en latín, `la`). La WebUI sigue inicialmente el idioma del sistema; el botón de idioma alterna chino → japonés → español → latín → inglés (se guarda en localStorage). |

## Inicio rápido

Todas las operaciones del día a día están concentradas en un único comando `ah` (ejecútalo en Termux):

```bash
ah status     # resumen: modo / daemon / batería / punto de acceso / dirección / clientes / ubicación
ah on         # forzar el punto de acceso (ignora todas las condiciones)
ah off        # salir del modo forzado
ah vpn status # ¿el tráfico del punto de acceso pasa por la VPN? (on / off / detect)
ah restart    # reiniciar el daemon tras editar la configuración
ah loc        # ubicación actual
ah help       # todos los subcomandos
```

Consulta [03 Operaciones](docs/03-operations.md) para más detalles. Si prefieres no escribir comandos, usa **KernelSU Manager → Módulos → Kioku Hotspot → WebUI** (uso de la WebUI y solución de problemas: § 6.2).

Instalar el módulo añade una app complementaria «Kioku Hotspot», por lo que aparece un icono en el cajón de aplicaciones; al tocarlo se abre la WebUI. **No** pide añadir un acceso directo a la pantalla de inicio: arrastra el icono fuera del cajón tú mismo o ejecuta `tools/pin.sh`. Si pide root, activa **Kioku Hotspot** en «Superusuario» del gestor y se abrirá al instante a partir de entonces. Consulta § 6.3.

> **Nota al instalar desde este repositorio**: `companion/AutoHotspot.apk` está excluido por `.gitignore`, por lo que un clon nuevo no lo contiene y el paso del icono en la pantalla de inicio se **omite en silencio** (el módulo funciona sin problemas). Compílalo una vez si quieres el icono: `cd companion && ./build.sh`. Consulta [05 Recompilar los componentes](docs/05-build.md) §9.

```bash
# 1) Edita la configuración: centro/radio de la geocerca, umbral de batería, umbral de temperatura
vi /data/adb/modules/auto_hotspot/config.conf

# 2) Reinicia el daemon (obligatorio tras editar la configuración)
su -c 'sh /data/adb/modules/auto_hotspot/tools/restart.sh'

# 3) Sigue el registro
tail -f /data/local/tmp/auto_hotspot.log

# 4) Inspecciona el estado (instancias / batería / punto de acceso / ubicación / registro reciente)
su -c 'sh /data/adb/modules/auto_hotspot/tools/status.sh'
```

Todo se inicia automáticamente al arrancar; no hace falta ninguna acción adicional.

## Documentación

El índice completo está en **[docs/README.md](docs/README.md)** (navega por propósito / por número / por ruta de lectura).

> Los documentos siguientes están escritos actualmente en chino simplificado.

| Documento | Contenido |
| :--- | :--- |
| [01 Arquitectura](docs/01-architecture.md) | Flujo de ejecución, árbol de archivos del módulo, archivos en tiempo de ejecución |
| [02 Configuración y lógica de decisión](docs/02-config.md) | Todas las opciones, algoritmos de carga/temperatura/ubicación, propiedad del punto de acceso |
| [03 Operaciones](docs/03-operations.md) | Reinicio, estado, prueba de ubicación, desinstalación, uso de la WebUI y solución de problemas |
| [04 Detalles internos y trampas](docs/04-internals.md) | 21 notas de implementación (anonimización de datos sensibles, uid 1000, tablas de enrutamiento, unidades de las zonas térmicas…) |
| [05 Recompilar los componentes](docs/05-build.md) | Código fuente y pasos de compilación de `GetLoc` / `StartTether`; descarga de sing-box, `sbwrap`, zip de publicación |
| [06 Preguntas frecuentes / privacidad / compatibilidad](docs/06-faq.md) | Tabla de fallos, notas de privacidad, compatibilidad de versiones |
| [07 Solución de problemas](docs/07-troubleshooting.md) | 15 fallos del mundo real: síntoma → diagnóstico → solución |
| [08 Comandos de diagnóstico](docs/08-commands.md) | Comandos habituales, tanto del teléfono como del PC |
| [09 Tabla de autocomprobación](docs/09-checklist.md) | Síntoma → qué comprobar primero → causa habitual |
| [12 Tráfico del punto de acceso por VPN](docs/12-vpn-share.md) | Cómo funciona, configuración, `ah vpn`, evidencia medida, solución de problemas |
| [14 Portabilidad entre ROM / dispositivos](docs/14-portability.md) | Capas de dependencias, matriz de compatibilidad, lista de adaptación a otros dispositivos |
| [15 Control de clientes / página de aviso del portal cautivo / reenvío de puertos / estadísticas / copias de seguridad](docs/15-advanced.md) | Lista de permitidos/límite/expulsión, página de redirección para dispositivos no autorizados, reenvío de puertos DNAT, estadísticas de consumo, copia de seguridad de la configuración, pestaña Dispositivos de la WebUI |
| [16 Relé del punto de acceso (sing-box)](docs/16-tunshare.md) | Por qué Astrill descarta los paquetes reenviados, arquitectura del relé `sb0`, `SB_UID` / autocomprobación de ruta / fail-closed, licencias |

**Documentos adicionales** (notas de investigación originales)

| Documento | Contenido |
| :--- | :--- |
| [10 Investigación de picos de latencia Wi-Fi](docs/10-latency-case.md) | Notas de campo: la causa raíz era el escaneo en segundo plano de Windows WLAN AutoConfig; tras `netsh wlan set autoconfig enabled=no`, el p90 bajó de 100 ms a 6 ms |
| [11 Manual de huellas de latencia](docs/11-latency-fingerprints.md) | Lista de referencia rápida «síntoma → sospechoso → comando de verificación» |

## Estructura del módulo

```
/data/adb/modules/auto_hotspot/
├── module.prop
├── README*.md           índice en inglés + traducciones al chino / japonés / español / latín
├── config.conf          configuración (coordenadas y contraseña — nunca publicar)
├── config.conf.example  plantilla de configuración
├── daemon.sh            bucle principal: evalúa las condiciones + activa o desactiva el punto de acceso
├── vpnshare.sh          enruta el tráfico del punto de acceso por la VPN (aplicar / revocar / estado / sondear)
├── tunshare.sh          retransmite el tráfico de los clientes por sing-box (sb0) para que la VPN ascendente lo acepte
├── conf/singbox.json    configuración de sing-box (tun de entrada, salida directa, sin auto_route)
├── bin/                 sing-box (no está en git; se descarga) + sbwrap (compilado desde src/sbwrap.c)
├── LICENSES/ THIRD-PARTY.md  avisos de terceros (sing-box, dnsmasq, bibliotecas de la WebUI)
├── service.sh           punto de entrada del arranque: prepara el entorno y lanza el daemon
├── customize.sh         hook de instalación: instala la app de icono/notificación + concede de antemano el permiso de notificaciones
├── uninstall.sh         hook de desinstalación: retira la notificación + elimina la app complementaria
├── companion/           app del icono del lanzador (código fuente + APK precompilada)
│   ├── AutoHotspot.apk  ~21 KB, toca el icono → abre la WebUI como root; también se encarga de la notificación nativa
│   ├── build.sh         compilación en un paso con aapt2 + d8 + apksigner
│   └── src/ res/        código Java y recursos
├── webroot/             WebUI tal como la sirven el gestor / el icono del lanzador (Material 3)
│   ├── index.html       página contenedora; carga el paquete de abajo
│   ├── assets/          index-<hash>.js + style-<hash>.css — salida de compilación de webui/
│   └── api.sh           backend: estado de solo lectura + reenvía acciones a los scripts existentes (sin reimplementar)
├── docs/                documentación (01–79; índice en docs/README.md)
├── portal/
│   └── index.html       página de aviso del portal cautivo (lo que ven los dispositivos no autorizados)
├── tools/
│   ├── ah.sh            todos los subcomandos de `ah`
│   ├── restart.sh       reinicia el daemon
│   ├── killdaemon.sh    mata todas las instancias con precisión
│   ├── status.sh        estado de un vistazo
│   ├── smoke.sh         prueba de humo antes y después del despliegue (sintaxis, archivos, coherencia en ejecución)
│   ├── forceap.sh       modo forzado: mantiene el punto de acceso encendido sin importar las condiciones (on/off/status)
│   ├── pcip.sh          consulta la IP actual de un cliente del punto de acceso por su MAC
│   ├── clients.sh       control de clientes: lista de permitidos / límite / expulsión / página de aviso
│   ├── portal.sh        servidor de la página de aviso del portal cautivo (toybox nc, un solo puerto)
│   ├── portfwd.sh       reenvío de puertos (nat DNAT + FORWARD accept)
│   ├── stats.sh         totales por día: duración / sesiones / pico / consumo / temperatura máxima
│   ├── netmon.sh        estadísticas de tráfico: bytes por cliente + ranking aproximado por dominio
│   ├── diy.sh           pila manual de punto de acceso software (sin system_server); `ah diy`
│   ├── backup.sh        copia de seguridad / restauración de la configuración
│   ├── notify.sh        notificación persistente (broadcast a la app) + suprime la notificación del punto de acceso del sistema
│   ├── ui.sh            abre la WebUI (equivale a tocar el icono del lanzador)
│   ├── pin.sh           añade manualmente un icono a la pantalla de inicio
│   ├── l10n.sh          detección de idioma / hace que la descripción de la tarjeta del módulo siga el idioma del sistema
│   ├── vpn.sh           entrada de línea de comandos para el punto de acceso sobre VPN
│   ├── build-sbwrap.sh  compila bin/sbwrap desde src/sbwrap.c (Termux / dispositivo)
│   ├── fetch-singbox.sh descarga el sing-box estático oficial a bin/
│   ├── build-release.sh zip de publicación: descarga + empaquetado + verificación + SHA256SUMS
│   └── package.sh       genera un zip instalable a partir de una lista blanca (lado desarrollo; ver 05 §11)
├── getloc/classes.dex   componente de ubicación
└── tether/classes.dex   componente de activación del punto de acceso (TetheringManager)
```

Código fuente que se conserva en este repositorio pero **no** se instala en `/data/adb/modules/auto_hotspot/`:

| Ruta | Contenido |
| :--- | :--- |
| `webui/` | Código fuente de la WebUI (Vite + Lit + `@material/web`); `npm run build:mod` regenera `webroot/` |
| `src/` | Código Java de `getloc/` y `tether/`, más `sbwrap.c` (lanzador que reduce privilegios para sing-box) |
| `legacy/` | La WebUI de archivo único anterior a 1.22, conservada solo como referencia |

`webroot/` es un **artefacto de compilación**: edita la interfaz en `webui/src/`, nunca en `webroot/assets/*.js`. Consulta [05 Recompilar los componentes](docs/05-build.md) §10.

## Registro de cambios

Solo las versiones recientes. Historial completo: [docs/CHANGELOG.md](docs/CHANGELOG.md) (inglés) · [Archivo en chino](docs/CHANGELOG.zh.md) · [Archivo en japonés](docs/CHANGELOG.ja.md); las notas de cada versión y la documentación actual están indexadas en [docs/README.md](docs/README.md).

| Versión | Cambios |
| :--- | :--- |
| 2.08 | **Programación de modo forzado + apagado automático**: nuevos ajustes avanzados permiten activar el modo forzado en varias franjas horarias locales (con cruce de medianoche; el modo manual no se toca) y preguntar por la duración al activarlo desde Estado: hasta manual, 1 h, 3 h u horas personalizadas, con «no volver a preguntar». La cuenta atrás aparece en Estado y notificación. Las reglas de reenvío se editan dentro del grupo Reenvío de puertos y se ocultan al desactivarlo. La notificación se actualiza como máximo cada 60 s con el punto de acceso activo y no se refresca en espera (estado estático con botones WebUI / Modo forzado).  En Estado, Disponibilidad y Estabilidad se pliegan y pasan después de Hotspot por VPN y Ubicación. [docs/80](docs/80-force-mode-schedule-auto-off-notify.md) |
| 2.07 | **Documentación y pulido multilingüe**: los README también están en Español y Latina (cinco idiomas), cada uno con notas recientes concisas; los historiales completos están archivados en `docs/CHANGELOG*.md`. La WebUI añade localización completa en español (`es`) para diccionario, reglas dinámicas, líneas de registro y unidades; el botón de idioma ahora alterna 中文 → 日本語 → Español → Latina → English sin duplicar el inglés del sistema. [docs/79](docs/79-multilingual-readmes-spanish-l10n-language-cycle.md) |
| 2.06 | **La recuperación de fail-open confirma la ruta del túnel; se separan las alertas de reinicio de DNS**: la recuperación entra ahora en una fase pendiente (`fail_open=0` pide a netctl que restaure las rutas mientras el latch sigue activado y el DNS permanece en el servidor ascendente de respaldo). Solo `path=relay` (20450→sb0) completa la recuperación y vuelve a conmutar el DNS; un tiempo de espera de 120 s aborta y vuelve a fail-open. Los nuevos contadores `dns_restarts_unexpected_1h` / `dns_restarts_switch_1h` separan los reinicios por fallos inesperados de los cambios normales de servidor ascendente en fail-open; las alertas solo contabilizan los primeros. |
| 2.05 | **Corregida la causa raíz del S-hang de DNS**: dnsmasq se ejecutaba en modo de depuración `--no-daemon`, que no hace fork para TCP y dejaba su único bucle de eventos bloqueado leyendo una respuesta TCP del servidor ascendente (la cola Recv-Q de UDP 5353 se iba acumulando). Ahora se ejecuta con `--keep-in-foreground`, el `--log-facility=-` incluido y un `--pid-file` explícito; 5354 se corrige de la misma forma. |
| 2.04 | **Migración de marca**: la app, el módulo y el paquete pasan a llamarse **Kioku Hotspot** / `com.kiokunominamo.autohotspot`; se actualizan el lanzador, la notificación, los accesos directos, la WebUI y la tarjeta «Acerca de». |
| 2.03 | **Reducido el sondeo de la notificación del punto de acceso**: `SOFTAP_NOTIFY_OPT` (activado por defecto) amplía de 3 s a 30 s el sondeo de la notificación del punto de acceso de ColorOS; configurable en WebUI → Avanzado → Notificaciones. |

Consulta [docs/78](docs/78-failopen-recovery-confirm-and-dns-alert-split.md), [docs/76](docs/76-dns-s-hang-tcp-no-daemon-fix.md), [docs/75](docs/75-companion-rebrand-kioku-hotspot.md) y [docs/73](docs/73-softap-notify-adv-config.md) para más detalles.

## Aviso de privacidad

`config.conf` contiene una **ubicación con 8 decimales de precisión** (a nivel de milímetros) y la **contraseña del punto de acceso**.

- Solo `config.conf.example` se incluye en el repositorio (coordenadas `0.0`, contraseña `CHANGE_ME`); `.gitignore` excluye `config.conf`
- Antes de compartir un registro de solución de problemas, elimina la línea `geofence ...` y la línea de coordenadas `✓ location ...`

## Notas de desarrollo

Este proyecto fue diseñado por el autor e implementado con la ayuda de un asistente de programación con IA.

- Arquitectura, lógica de decisión, depuración y solución de problemas: el autor
- Partes del código, limpieza de la documentación y refactorización: con ayuda de IA, revisadas y probadas por el autor
- Todo el código se ha ejecutado y verificado en un dispositivo real (OnePlus 15T / Android 16 / KernelSU)

La IA es una herramienta; la responsabilidad sigue siendo humana. El autor es responsable de la corrección y la seguridad del programa.

## Licencia

El **código propio** del proyecto se publica bajo la [Licencia MIT](LICENSE).

Los componentes de terceros conservan sus propias licencias: los ejecutables incluidos `sing-box` (GPL-3.0-or-later) y `dnsmasq` (GPL-2.0-or-later) son procesos independientes, y las bibliotecas frontend incluidas en la WebUI (Lit, Material Web, etc.) están bajo BSD-3-Clause, Apache-2.0, MIT y 0BSD. Consulta [THIRD-PARTY.md](THIRD-PARTY.md) y [LICENSES/](LICENSES/) para ver los detalles y los textos completos. Las versiones hasta `59cf6e3` (la corrección del S-hang de 2.05) siguen bajo GPL-3.0.

---

*Última actualización: 2026-12-25 (v2.08)*
