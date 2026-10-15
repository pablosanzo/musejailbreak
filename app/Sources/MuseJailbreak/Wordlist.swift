import Foundation

/// Palabras para los códigos de emparejamiento `<dígito>-<palabra>-<palabra>`.
/// ASCII a propósito: el código viaja en el path del WebSocket.
enum Wordlist {
    static let words: [String] = [
        "lumen", "velero", "luna", "mar", "sol", "rio", "lago", "monte",
        "valle", "nube", "viento", "fuego", "piedra", "bosque", "campo",
        "playa", "isla", "puente", "camino", "faro", "tren", "barco",
        "avion", "carta", "libro", "mesa", "puerta", "llave", "reloj",
        "espejo", "jardin", "flor", "arbol", "hoja", "raiz", "trueno",
        "rayo", "estrella", "cometa", "marea", "ola", "espuma", "arena",
        "duna", "oasis", "desierto", "selva", "pradera", "colina", "cumbre",
        "glaciar", "volcan", "cueva", "cascada", "sendero", "vereda",
        "atajo", "mirador", "plaza", "mercado", "taller", "horno", "fragua",
        "molino", "granero", "castillo", "torre", "muralla", "arco",
        "cupula", "vitral", "campana", "tambor", "flauta", "cuerda",
        "lienzo", "pincel", "tinta", "papel", "pluma", "brujula", "mapa",
        "bitacora", "ancla", "vela", "remo", "timon", "proa", "popa",
        "quilla", "mastil", "niebla", "rocio", "escarcha", "alba", "ocaso",
        "lucero", "candil", "farol", "brezo", "tomillo",
    ]
}
