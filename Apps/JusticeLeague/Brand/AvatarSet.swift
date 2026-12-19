import SwiftUI

// The selectable G.I. Joe (1983) avatars, each a character portrait image with a
// clown variant (shown while the member is clowned in trivia).
enum Avatars {
    static let all: [AvatarOption] = [
        AvatarOption(id: "duke",          name: "Duke",          image: "Duke",         clownImage: "DukeClown",         hex: 0xC79A3B),
        AvatarOption(id: "flint",         name: "Flint",         image: "Flint",        clownImage: "FlintClown",        hex: 0x6B7B3A),
        AvatarOption(id: "sgt_slaughter", name: "SGT Slaughter", image: "SgtSlaughter", clownImage: "SGTSlaughterClown", hex: 0x7B241C),
        AvatarOption(id: "roadblock",     name: "Roadblock",     image: "Roadblock",    clownImage: "RoadblockClown",    hex: 0xC0651D),
        AvatarOption(id: "destro",        name: "Destro",        image: "Destro",       clownImage: "DestroClown",       hex: 0x566573),
        AvatarOption(id: "cobra",         name: "Cobra",         image: "Cobra",        clownImage: "CobraClown",        hex: 0x922B21),
        AvatarOption(id: "snake_eyes",    name: "Snake Eyes",    image: "SnakeEyes",    clownImage: "SnakeEyesClown",    hex: 0x26262B),
    ]

    // Every avatar shares one field-drab green (Stalker's) for a cohesive look.
    static let badgeGreen     = Color(hex: 0x4E6B2F)
    static let badgeGreenTop  = Color(hex: 0x5E7F3A)   // slightly lit top for depth
    static let badgeGreenEdge = Color(hex: 0x374B20)   // thin darker rim
}
