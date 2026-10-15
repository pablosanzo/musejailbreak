# Computer Use: cómo operar el Chrome remoto

## La regla de oro

**Vision-first: opera el Chrome remoto como una persona, no con scripts.**

No uses `document.querySelector(...).click()` ni `dispatchEvent`. Esos son eventos
sintéticos de JavaScript y los frameworks modernos (React, etc.) los ignoran.
En su lugar: **mira la pantalla, localiza visualmente el objetivo y haz clic
como un humano** con eventos reales de ratón.

**El DOM miente; la vista no.** (Lección: hay sitios con dos botones con
el mismo ID, uno de ellos oculto. `getElementById` cogía el oculto y el
clic real fallaba silenciosamente. Con visión esto no pasa.)

## Estrategia: vision-first, brute-force como fallback

1. **Vision-first (siempre primero):** captura → grounding visual → clic real.
   Es el camino robusto; no depende de la estructura DOM.
2. **Si la visión falla** (no localiza el elemento, coordenadas ambiguas):
   revertir a brute-force see-and-click: reintentar con una descripción
   diferente, hacer scroll para traer el elemento al centro del viewport,
   o como último recurso usar un selector DOM pero **verificando visualmente**
   después que el clic tuvo efecto (captura + comprobar el cambio esperado).
3. **El DOM solo para leer estado**, nunca para apuntar clics:
   - Leer: contador del carrito, títulos, precios, URLs → DOM OK.
   - Clicar: siempre por coordenadas visuales → nunca por selector DOM.

## El flujo (siempre en este orden)

### 1. Ver — captura de pantalla
```
Page.captureScreenshot {"format": "png"}
```
Mira la imagen con tu visión. Como una persona.

### 2. Localizar — coordenadas visuales
Usa `muse.visual_grounding` con `format_type: "point"` sobre la captura.
Describe el objetivo como lo haría una persona:
- "the yellow 'Buy now' button"
- "the saved card option ending in 1234"
- "the 'Use this payment method' button at the top"

Devuelve coordenadas normalizadas 0–1000. Conviértelas al viewport real:
```
x_browser = (x_norm / 1000) * window.innerWidth
y_browser = (y_norm / 1000) * window.innerHeight
```

### 3. Clic humano — secuencia realista con pausas
```
Input.dispatchMouseEvent {"type": "mouseMoved", "x": x, "y": y}
espera 0.5–0.6 s
Input.dispatchMouseEvent {"type": "mousePressed", "x": x, "y": y, "button": "left", "clickCount": 1}
espera 0.3 s
Input.dispatchMouseEvent {"type": "mouseReleased", "x": x, "y": y, "button": "left", "clickCount": 1}
```

Las pausas importan. Un humano no mueve y pulsa en el mismo milisegundo.
Sin pausas, algunos componentes no registran el clic.

### 4. Verificar — otra captura
Toma otra captura y comprueba visualmente que la acción tuvo efecto
(botón habilitado, página cambiada, etc.). No confíes en el DOM.

## Para teclado

Igual: no uses JS para rellenar campos. Haz clic visual en el campo y luego:
```
Input.dispatchKeyEvent {"type": "keyDown", ...}
Input.dispatchKeyEvent {"type": "char", "text": "a", ...}   # o "type": "keyUp"
```
O mejor: `Input.insertText {"text": "..."}` tras enfocar el campo con clic visual.

## Qué NO hacer

- ❌ `element.click()` por JavaScript
- ❌ `dispatchEvent(new MouseEvent(...))` — sigue siendo sintético (`isTrusted: false`)
- ❌ Confiar en `getBoundingClientRect()` para coordenadas — usa visión
- ❌ Clics instantáneos sin pausas
- ❌ Asumir que un selector CSS es estable — la web cambia, tu visión no
- ❌ **Navegar por URL directa** — escribe la URL en la barra o navega clicando
  por la interfaz. Algunos sitios (grandes tiendas, bancos) marcan la
  navegación directa vía `Page.navigate` como automatismo y piden
  re-autenticación en páginas sensibles; los clics por la UI pasan como humanos.

## Por qué funciona

CDP `Input.dispatchMouseEvent` genera eventos **confiables** (`isTrusted: true`)
a nivel de navegador, indistinguibles de un ratón físico. React y otros
frameworks los procesan con normalidad. Los eventos creados por JavaScript
dentro de la página llevan `isTrusted: false` y muchos handlers los ignoran
silenciosamente (sin errores en consola, simplemente no pasa nada).

## Excepción: formularios HTML clásicos

Si el botón está dentro de un `<form>` tradicional (no React) y el clic visual
no avanza, `form.submit()` por JS es aceptable como último recurso.
Verificado en la práctica: el botón final de compra de un checkout estaba en
un form y `form.submit()` completó la compra cuando el clic visual no la
disparaba.

## Resumen en una frase

**Screenshot → ojos → coordenadas → clic humano con pausas → verificar con ojos.**

---

## Disciplina de conexión (para el agente Muse)

El `bridge_client.py` es tu cordón umbilical con el Mac del usuario.
Sin él no ves ni tocas nada.

1. **Conéctate una vez y quédate.** El cliente no tiene timeout ni
   desconexión automática: si lo matas, el usuario ve el punto pasar
   de verde a amarillo y pierde la confianza. No lo mates para
   "probar" — las pruebas se hacen con la conexión viva.
2. **Si la conexión cae** (el túnel Quick Tunnel puede rotar), el
   cliente reintenta solo. No hace falta intervención.
3. **Nunca abras un segundo cliente** contra el mismo túnel sin matar
   el primero: el puerto local queda ocupado (`address already in use`)
   y el segundo falla.
4. **Al terminar tu turno**, deja el cliente corriendo. Otro turno u
   otro agente lo heredará. Solo desconecta si el usuario te lo pide
   explícitamente o si apaga el puente en su Mac.
