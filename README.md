# Nikon Z6 II Monitor (iOS — Pantalla Completa por USB)

Aplicación nativa en **Swift / SwiftUI** para usar tu iPhone como monitor externo a **pantalla completa** con tu **Nikon Z6 II** vía USB (`ImageCaptureCore` + comandos PTP de Nikon), diseñada para compilarse desde Windows sin Mac usando **GitHub Actions + Sideloadly** y pensada para que puedas modificar la interfaz a tu gusto.

## Características incluidas

* **Pantalla 100 % completa:** Sin barra de estado, sin barra inferior y con pantalla siempre encendida (`isIdleTimerDisabled = true`).
* **Modo monitor limpio:** Un toque en cualquier parte oculta o muestra todos los controles flotantes.
* **Baja latencia optimizada:** Renderizado directo en `CALayer` (`LiveViewCanvas.swift`), decodificación JPEG en hilo secundario, política *drop-old-frames* y petición automática de máxima calidad PTP (`0xD1AC` → XGA ~1024×680).
* **Herramientas de visualización:**
  * Modo **Llenar pantalla** o **Ajustar (sin recorte)**.
  * **Zoom táctil** (pellizco de 1x a 4x o doble toque 1x/2x) para comprobar foco.
  * **Espejo horizontal / vertical**.
  * **Guías editables:** Regla de tercios, cruz central y marcos de cine (`16:9`, `2.39:1`, `9:16`, `4:5`).
* **Controles básicos y diagnóstico:** Auto-foco (`0x90C1`), disparo (`0x9207`) y **consola de logs USB/PTP en vivo** dentro de Ajustes.

---

## Estructura del proyecto (dónde modificar cada cosa)

| Archivo | Qué controla |
| :--- | :--- |
| `Sources/Views/MonitorView.swift` | Diseño general de pantalla completa, gestos (toque, doble toque, zoom) y botones flotantes del HUD. |
| `Sources/Views/OverlayGuidesView.swift` | Colores, grosor y forma de las guías (tercios, cruz central y marcos de cine). |
| `Sources/Models/MonitorSettings.swift` | Valores por defecto al abrir la app (encuadre, espejo, guías activas, calidad PTP). |
| `Sources/Views/LiveViewCanvas.swift` | Lienzo `CALayer` de alta velocidad que dibuja cada fotograma. |
| `Sources/PTP/NikonPTP.swift` | Opcodes PTP de Nikon (`0x9201`, `0x9202`, `0x9203`, `0xD1AC`, `0x90C1`, `0x9207`) y extractor JPEG. |
| `Sources/PTP/NikonUSBCameraManager.swift` | Conexión USB con `ImageCaptureCore` y bucle asíncrono de Live View. |
| `project.yml` | Configuración del proyecto Xcode generada automáticamente con **XcodeGen**. |
| `.github/workflows/build-ipa.yml` | Flujo de **GitHub Actions** que compila el archivo `.ipa` en la nube. |

---

## Cómo compilar e instalar desde Windows (sin Mac)

### Paso 1: Subir el proyecto a GitHub
1. Crea un repositorio en GitHub (si es **público**, GitHub Actions en macOS es completamente gratuito).
2. Sube el contenido de esta carpeta al repositorio (`main`).

### Paso 2: Descargar el `.ipa` compilado
1. En tu repositorio de GitHub, abre la pestaña **Actions**.
2. Entra en la ejecución de **"Compilar IPA para iPhone (Sin Firma)"** (se dispara automáticamente al hacer `push`, o puedes darle a **Run workflow**).
3. Al terminar (tarda ~2–4 minutos), baja a la sección **Artifacts** y descarga **`NikonZ6Monitor-unsigned-ipa`**.
4. Descomprime el `.zip` para obtener `NikonZ6Monitor-unsigned.ipa`.

### Paso 3: Instalar en tu iPhone con Sideloadly
1. En Windows, instala **iTunes** e **iCloud** (versión directa de Apple, no Microsoft Store) y **Sideloadly**.
2. Conecta tu iPhone al PC por cable y confía en el equipo.
3. Abre **Sideloadly**, arrastra `NikonZ6Monitor-unsigned.ipa`, escribe tu **Apple ID** y pulsa **Start**.
4. En tu iPhone ve a **Ajustes → General → VPN y gestión de dispositivos**, selecciona tu Apple ID y pulsa **Confiar**.

> **Nota:** Con un Apple ID gratuito, el certificado dura **7 días** (Sideloadly puede refrescarlo automáticamente cuando el iPhone y el PC están en el mismo Wi-Fi).

---

## Configuración recomendada en la Nikon Z6 II

Antes de conectar el adaptador Lightning a USB:
1. **Menú de red / configuración → USB:** seleccionar **MTP/PTP** (no el modo *iPhone*).
2. **Suministro de energía USB (*USB Power Delivery*):** **Desactivado** (evita cortes por consumo en Lightning).
3. **Bluetooth y Wi-Fi:** **Desactivados** para que la cámara no pelee por otra sesión.
4. Tener una tarjeta de memoria insertada y la cámara encendida al conectar el cable.
