import Foundation

/// Genera códigos de emparejamiento estilo wormhole: `<dígito>-<palabra>-<palabra>`.
/// Espacio: 10 × 101 × 100 ≈ 101.000 combinaciones; el relay limita intentos por IP.
enum CodeGenerator {
    static func makeCode() -> String {
        var rng = SystemRandomNumberGenerator()
        let digit = Int.random(in: 0...9, using: &rng)
        let words = Wordlist.words
        let w1 = words.randomElement(using: &rng)!
        var w2 = words.randomElement(using: &rng)!
        while w2 == w1 {
            w2 = words.randomElement(using: &rng)!
        }
        return "\(digit)-\(w1)-\(w2)"
    }
}
