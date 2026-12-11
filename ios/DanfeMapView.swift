import SwiftUI
import AVFoundation

/// Danfe's Map of Nepal (Phase 5.4) — the app's native map.
/// Mirrors the website's map.html: a real Nepal map (province shapes
/// converted from the website's SVG, same 1000x560 space), 6 pins +
/// 21 hidden landmarks, +5 XP per place found, a passport that stamps
/// each province when its 3 landmarks are found, and the Nepal
/// Explorer badge + Mystery treasure + 25 XP when every place is found.
/// Free tier: Kathmandu + Pokhara pins only; the other 4 pins and all
/// 21 hidden places need Premium. Danfe lives in Khaptad (D10).
/// Found places + the Explorer award sync to the server (GET/POST
/// /accounts/children/{id}/map) so they survive across devices.
struct MapProvince: Identifiable {
    let id: String
    let name: String
    let nepali: String
    let capital: String
    let capitalNepali: String
    let terrain: String
    let colorHex: String
}

struct MapPlace: Identifiable, Equatable {
    let id: String
    let visual: String
    let name: String
    let nepali: String
    let province: String
    let fact: String
    let isPin: Bool
    let free: Bool
    // Equatable is required because DanfeMapView watches
    // .onChange(of: selectedPlace), and selectedPlace is a
    // MapPlace? — Optional only conforms when the wrapped type
    // does. All fields are Equatable, so the compiler
    // synthesises ==. (Same one-word class of miss as LeagueInfo
    // needing Codable for the cached-players encode.)
}
// MARK: - Map data (from the website's data/map-data.js).
// Facts are copied EXACTLY as written in the research pack
// (Som-approved Oct 25, 2026). Do not edit the facts here;
// fix them in the research pack and re-copy.

let MAP_PROVINCES: [MapProvince] = [
    MapProvince(id: "sudurpashchim", name: "Sudurpashchim", nepali: "सुदूरपश्चिम प्रदेश", capital: "Godawari", capitalNepali: "गोदावरी", terrain: "Mountains, hills and Terai plains", colorHex: "#F9D5A7"),
    MapProvince(id: "karnali", name: "Karnali", nepali: "कर्णाली प्रदेश", capital: "Birendranagar", capitalNepali: "वीरेन्द्रनगर", terrain: "Mountains and mid-hills", colorHex: "#A8D8EA"),
    MapProvince(id: "lumbini", name: "Lumbini", nepali: "लुम्बिनी प्रदेश", capital: "Deukhuri", capitalNepali: "देउखुरी", terrain: "Hills and Terai plains", colorHex: "#B5EAD7"),
    MapProvince(id: "gandaki", name: "Gandaki", nepali: "गण्डकी प्रदेश", capital: "Pokhara", capitalNepali: "पोखरा", terrain: "Hills, Himalaya and a little Terai", colorHex: "#C7CEEA"),
    MapProvince(id: "bagmati", name: "Bagmati", nepali: "बागमती प्रदेश", capital: "Hetauda", capitalNepali: "हेटौंडा", terrain: "Himalaya, hills and Terai", colorHex: "#FFDAC1"),
    MapProvince(id: "madhesh", name: "Madhesh", nepali: "मधेश प्रदेश", capital: "Janakpur", capitalNepali: "जनकपुर", terrain: "Flat Terai plains", colorHex: "#FDE2A8"),
    MapProvince(id: "koshi", name: "Koshi", nepali: "कोशी प्रदेश", capital: "Biratnagar", capitalNepali: "विराटनगर", terrain: "Himalaya, hills and Terai", colorHex: "#E2F0CB"),
]

let MAP_PINS: [MapPlace] = [
    MapPlace(id: "kathmandu", visual: "🛕", name: "Kathmandu", nepali: "काठमाडौं", province: "bagmati", fact: "Nepal's capital city, in a valley in the hills, and the country's largest city.", isPin: true, free: true),
    MapPlace(id: "pokhara", visual: "🏞️", name: "Pokhara", nepali: "पोखरा", province: "gandaki", fact: "A lakeside city in the hills, and Gandaki's capital, with mountain views all around.", isPin: true, free: true),
    MapPlace(id: "chitwan", visual: "🦏", name: "Chitwan National Park", nepali: "चितवन", province: "bagmati", fact: "Nepal's first national park (1973) and a UNESCO site, famous as a home of the one-horned rhinoceros and the Bengal tiger.", isPin: true, free: false),
    MapPlace(id: "rara", visual: "💧", name: "Rara Lake", nepali: "रारा ताल", province: "karnali", fact: "Nepal's largest lake, a deep blue lake high in the mountains (about 2,990 m) inside Rara National Park.", isPin: true, free: false),
    MapPlace(id: "janaki", visual: "🛕", name: "Janaki Mandir", nepali: "जानकी मन्दिर", province: "madhesh", fact: "A big, bright white temple in Janakpur honouring Sita, also called Janaki, from the Ramayana story.", isPin: true, free: false),
    MapPlace(id: "sagarmatha", visual: "🏔️", name: "Sagarmatha / Mount Everest", nepali: "सगरमाथा", province: "koshi", fact: "The highest mountain on Earth, 8,848.86 m, stands on Nepal's border with China; in Nepali it is called Sagarmatha.", isPin: true, free: false),
]

let MAP_LANDMARKS: [MapPlace] = [
    MapPlace(id: "kanchenjunga", visual: "🏔️", name: "Kanchenjunga", nepali: "कञ्चनजङ्घा", province: "koshi", fact: "The world's third-highest mountain (8,586 m) sits on Koshi's north-eastern border with India.", isPin: false, free: false),
    MapPlace(id: "ilam", visual: "🍃", name: "Ilam Tea Gardens", nepali: "इलाम चिया बगान", province: "koshi", fact: "Rolling green hills in Ilam grow famous Nepali tea, and the area is sometimes called the 'Queen of Hills.'", isPin: false, free: false),
    MapPlace(id: "koshitappu", visual: "🦆", name: "Koshi Tappu Wildlife Reserve", nepali: "कोशी टप्पु वन्यजन्तु आरक्ष", province: "koshi", fact: "A wetland on the Koshi River where hundreds of bird species stop, and wild water buffalo called arna live.", isPin: false, free: false),
    MapPlace(id: "janakpurponds", visual: "🪷", name: "Janakpur's Ponds and Vivah Mandap", nepali: "जनकपुरका पोखरी र विवाह मण्डप", province: "madhesh", fact: "Next to the temple are holy ponds, and a wedding pavilion where the marriage of Rama and Sita is celebrated each year at Vivah Panchami.", isPin: false, free: false),
    MapPlace(id: "parsa", visual: "🌳", name: "Parsa National Park", nepali: "पर्सा राष्ट्रिय निकुञ्ज", province: "madhesh", fact: "A green forest park in the west of Madhesh, next to Chitwan, where wild animals live in the Terai jungle.", isPin: false, free: false),
    MapPlace(id: "saptari", visual: "🦆", name: "Koshi Tappu (Saptari side)", nepali: "सप्तरी कोशी टप्पु", province: "madhesh", fact: "A wetland on the Koshi River where hundreds of bird species stop, and wild water buffalo called arna live.", isPin: false, free: false),
    MapPlace(id: "swayambhu", visual: "🐒", name: "Swayambhunath (Monkey Temple)", nepali: "स्वयम्भूनाथ", province: "bagmati", fact: "A hilltop stupa above Kathmandu with big painted Buddha eyes, where monkeys play and prayer flags flutter.", isPin: false, free: false),
    MapPlace(id: "pashupatinath", visual: "🛕", name: "Pashupatinath Temple", nepali: "पशुपतिनाथ मन्दिर", province: "bagmati", fact: "A very holy Hindu temple to Shiva on the Bagmati River in Kathmandu.", isPin: false, free: false),
    MapPlace(id: "bhaktapur", visual: "🏛️", name: "Bhaktapur Durbar Square", nepali: "भक्तपुर दरबार क्षेत्र", province: "bagmati", fact: "Another old royal square nearby, famous for its tall Nyatapola Temple and pottery makers.", isPin: false, free: false),
    MapPlace(id: "phewa", visual: "🚣", name: "Phewa Lake", nepali: "फेवा ताल", province: "gandaki", fact: "Pokhara's big lake, where you can ride a boat to a small island temple, and snowy mountains reflect in the water.", isPin: false, free: false),
    MapPlace(id: "annapurna", visual: "🏔️", name: "Annapurna", nepali: "अन्नपूर्ण", province: "gandaki", fact: "A giant snowy mountain range; its highest peak reaches 8,091 m, one of the world's great 8,000-metre peaks.", isPin: false, free: false),
    MapPlace(id: "muktinath", visual: "🛕", name: "Muktinath Temple", nepali: "मुक्तिनाथ मन्दिर", province: "gandaki", fact: "A high mountain temple (about 3,762–3,800 m) that is holy to both Hindus and Buddhists.", isPin: false, free: false),
    MapPlace(id: "lumbini", visual: "🌸", name: "Lumbini Garden (Sacred Garden)", nepali: "लुम्बिनी बगैंचा", province: "lumbini", fact: "The peaceful garden where, Buddhists believe, Prince Siddhartha Gautama, who became the Buddha, was born.", isPin: false, free: false),
    MapPlace(id: "mayadevi", visual: "🪷", name: "Maya Devi Temple and Ashoka Pillar", nepali: "मायादेवी मन्दिर", province: "lumbini", fact: "Inside the garden, a temple marks the Buddha's birthplace, and an old stone pillar was put up by Emperor Ashoka in 249 BC.", isPin: false, free: false),
    MapPlace(id: "bardiya", visual: "🐅", name: "Bardiya National Park", nepali: "बर्दिया राष्ट्रिय निकुञ्ज", province: "lumbini", fact: "A wild jungle park in the Terai where rhinos, tigers, elephants and dolphins in the Karnali River can be found.", isPin: false, free: false),
    MapPlace(id: "phoksundo", visual: "💧", name: "Shey Phoksundo Lake", nepali: "शे-फोक्सुण्डो ताल", province: "karnali", fact: "A bright turquoise lake in Dolpa, Nepal's deepest lake, inside Shey Phoksundo National Park, Nepal's largest national park.", isPin: false, free: false),
    MapPlace(id: "karnaliriver", visual: "🌊", name: "Karnali River", nepali: "कर्णाली नदी", province: "karnali", fact: "Nepal's longest river, flowing south through deep gorges from the high mountains.", isPin: false, free: false),
    MapPlace(id: "sinja", visual: "🏛️", name: "Sinja Valley, Jumla", nepali: "सिन्जा उपत्यका", province: "karnali", fact: "An old valley with ancient temples, once the centre of the old Khasa kingdom.", isPin: false, free: false),
    MapPlace(id: "khaptad", visual: "🦚", name: "Khaptad National Park", nepali: "खप्तड राष्ट्रिय निकुञ्ज", province: "sudurpashchim", fact: "Rolling green hill meadows on a high plateau (about 3,000 m) where the Danfe bird itself lives.", isPin: false, free: false),
    MapPlace(id: "shuklaphanta", visual: "🦌", name: "Shuklaphanta National Park", nepali: "शुक्लाफाँटा राष्ट्रिय निकुञ्ज", province: "sudurpashchim", fact: "Wide open grasslands in Kanchanpur, famous for herds of swamp deer.", isPin: false, free: false),
    MapPlace(id: "ghodaghodi", visual: "🦢", name: "Ghodaghodi Lake", nepali: "घोडाघोडी ताल", province: "sudurpashchim", fact: "A chain of shallow lakes in Kailali, a Ramsar wetland where many birds and animals live.", isPin: false, free: false),
]

// Positions in the 1000x560 map space (website map.html POS).
let MAP_POS: [String: CGPoint] = [
    "kathmandu": CGPoint(x: 641, y: 369),
    "pokhara": CGPoint(x: 476, y: 304),
    "chitwan": CGPoint(x: 542, y: 395),
    "rara": CGPoint(x: 251, y: 140),
    "janaki": CGPoint(x: 713, y: 493),
    "sagarmatha": CGPoint(x: 835, y: 332),
    "kanchenjunga": CGPoint(x: 955, y: 365),
    "ilam": CGPoint(x: 950, y: 465),
    "koshitappu": CGPoint(x: 845, y: 500),
    "janakpurponds": CGPoint(x: 690, y: 515),
    "parsa": CGPoint(x: 590, y: 425),
    "saptari": CGPoint(x: 800, y: 520),
    "swayambhu": CGPoint(x: 618, y: 348),
    "pashupatinath": CGPoint(x: 662, y: 352),
    "bhaktapur": CGPoint(x: 668, y: 392),
    "phewa": CGPoint(x: 455, y: 328),
    "annapurna": CGPoint(x: 467, y: 255),
    "muktinath": CGPoint(x: 495, y: 228),
    "lumbini": CGPoint(x: 395, y: 384),
    "mayadevi": CGPoint(x: 418, y: 402),
    "bardiya": CGPoint(x: 169, y: 282),
    "phoksundo": CGPoint(x: 323, y: 177),
    "karnaliriver": CGPoint(x: 217, y: 200),
    "sinja": CGPoint(x: 193, y: 167),
    "khaptad": CGPoint(x: 139, y: 185),
    "shuklaphanta": CGPoint(x: 60, y: 211),
    "ghodaghodi": CGPoint(x: 108, y: 255),
]
// Province outlines, converted from the website's Nepal SVG
// (map.html, viewBox 0 0 1000 560). Points are in that 1000x560
// space; DanfeMapView scales them to fit the board.
let PROVINCE_PATHS: [String: [CGPoint]] = [
    "sudurpashchim": [CGPoint(x: 153.5, y: 70.6), CGPoint(x: 135.6, y: 73.8), CGPoint(x: 123.4, y: 45.0), CGPoint(x: 66.2, y: 19.9), CGPoint(x: 106.0, y: 59.9), CGPoint(x: 44.3, y: 108.5), CGPoint(x: 49.4, y: 127.9), CGPoint(x: 29.5, y: 147.2), CGPoint(x: 36.0, y: 177.5), CGPoint(x: 17.6, y: 190.5), CGPoint(x: 9.2, y: 226.0), CGPoint(x: 62.6, y: 260.7), CGPoint(x: 60.9, y: 246.3), CGPoint(x: 68.7, y: 243.4), CGPoint(x: 128.8, y: 280.7), CGPoint(x: 155.3, y: 246.5), CGPoint(x: 145.6, y: 221.3), CGPoint(x: 133.0, y: 223.4), CGPoint(x: 120.5, y: 209.4), CGPoint(x: 172.7, y: 215.0), CGPoint(x: 190.5, y: 234.6), CGPoint(x: 170.1, y: 204.0), CGPoint(x: 188.8, y: 187.6), CGPoint(x: 179.4, y: 181.6), CGPoint(x: 181.9, y: 163.6), CGPoint(x: 194.6, y: 156.5), CGPoint(x: 209.8, y: 161.1), CGPoint(x: 216.8, y: 151.9), CGPoint(x: 216.9, y: 130.3), CGPoint(x: 204.7, y: 117.3), CGPoint(x: 217.0, y: 89.0), CGPoint(x: 198.5, y: 83.0), CGPoint(x: 177.4, y: 90.4), CGPoint(x: 175.8, y: 76.2), CGPoint(x: 153.5, y: 70.6)],
    "karnali": [CGPoint(x: 443.6, y: 187.9), CGPoint(x: 417.4, y: 168.4), CGPoint(x: 395.2, y: 131.2), CGPoint(x: 340.8, y: 115.8), CGPoint(x: 307.4, y: 81.0), CGPoint(x: 261.9, y: 68.1), CGPoint(x: 266.0, y: 56.8), CGPoint(x: 253.0, y: 45.9), CGPoint(x: 253.9, y: 31.9), CGPoint(x: 239.8, y: 35.5), CGPoint(x: 195.4, y: 19.4), CGPoint(x: 187.2, y: 29.3), CGPoint(x: 169.9, y: 22.8), CGPoint(x: 168.5, y: 49.8), CGPoint(x: 151.6, y: 57.7), CGPoint(x: 153.5, y: 70.6), CGPoint(x: 176.5, y: 76.9), CGPoint(x: 177.4, y: 90.4), CGPoint(x: 198.5, y: 83.0), CGPoint(x: 217.0, y: 89.0), CGPoint(x: 204.7, y: 117.3), CGPoint(x: 216.9, y: 130.3), CGPoint(x: 216.8, y: 151.9), CGPoint(x: 209.8, y: 161.1), CGPoint(x: 194.6, y: 156.5), CGPoint(x: 181.9, y: 163.6), CGPoint(x: 179.4, y: 181.6), CGPoint(x: 188.8, y: 187.6), CGPoint(x: 170.1, y: 204.0), CGPoint(x: 190.7, y: 234.3), CGPoint(x: 183.4, y: 235.6), CGPoint(x: 172.7, y: 215.0), CGPoint(x: 118.4, y: 211.4), CGPoint(x: 133.0, y: 223.4), CGPoint(x: 145.5, y: 221.2), CGPoint(x: 158.8, y: 249.8), CGPoint(x: 242.1, y: 311.7), CGPoint(x: 253.3, y: 298.0), CGPoint(x: 289.0, y: 309.4), CGPoint(x: 293.9, y: 299.5), CGPoint(x: 283.4, y: 277.2), CGPoint(x: 311.1, y: 256.3), CGPoint(x: 300.2, y: 247.0), CGPoint(x: 315.4, y: 243.1), CGPoint(x: 308.9, y: 233.2), CGPoint(x: 318.7, y: 220.6), CGPoint(x: 405.3, y: 237.5), CGPoint(x: 419.9, y: 231.3), CGPoint(x: 443.6, y: 187.9)],
    "lumbini": [CGPoint(x: 379.2, y: 235.8), CGPoint(x: 318.7, y: 220.6), CGPoint(x: 308.9, y: 233.2), CGPoint(x: 315.4, y: 243.1), CGPoint(x: 300.2, y: 247.0), CGPoint(x: 311.1, y: 256.3), CGPoint(x: 283.4, y: 277.2), CGPoint(x: 293.9, y: 299.5), CGPoint(x: 289.0, y: 309.4), CGPoint(x: 253.3, y: 298.0), CGPoint(x: 242.1, y: 311.7), CGPoint(x: 157.7, y: 245.3), CGPoint(x: 127.8, y: 279.0), CGPoint(x: 146.4, y: 285.3), CGPoint(x: 159.0, y: 313.9), CGPoint(x: 174.4, y: 310.4), CGPoint(x: 227.4, y: 349.1), CGPoint(x: 249.7, y: 340.8), CGPoint(x: 295.3, y: 371.8), CGPoint(x: 326.5, y: 366.3), CGPoint(x: 329.8, y: 394.2), CGPoint(x: 384.3, y: 400.4), CGPoint(x: 398.4, y: 416.0), CGPoint(x: 411.0, y: 405.7), CGPoint(x: 408.5, y: 397.2), CGPoint(x: 435.8, y: 398.4), CGPoint(x: 466.0, y: 414.0), CGPoint(x: 469.8, y: 394.5), CGPoint(x: 459.5, y: 373.9), CGPoint(x: 443.3, y: 366.7), CGPoint(x: 481.0, y: 362.8), CGPoint(x: 485.6, y: 349.2), CGPoint(x: 415.7, y: 340.0), CGPoint(x: 434.4, y: 331.3), CGPoint(x: 428.5, y: 316.0), CGPoint(x: 356.2, y: 285.1), CGPoint(x: 346.9, y: 265.3), CGPoint(x: 359.0, y: 261.4), CGPoint(x: 358.9, y: 250.9), CGPoint(x: 375.6, y: 250.6), CGPoint(x: 379.2, y: 235.8)],
    "gandaki": [CGPoint(x: 609.3, y: 289.1), CGPoint(x: 625.4, y: 249.3), CGPoint(x: 609.7, y: 244.1), CGPoint(x: 585.5, y: 258.3), CGPoint(x: 557.7, y: 237.2), CGPoint(x: 537.7, y: 235.3), CGPoint(x: 531.5, y: 222.3), CGPoint(x: 509.4, y: 217.1), CGPoint(x: 506.4, y: 173.1), CGPoint(x: 477.7, y: 161.5), CGPoint(x: 440.7, y: 177.7), CGPoint(x: 443.7, y: 187.9), CGPoint(x: 419.9, y: 231.3), CGPoint(x: 379.2, y: 235.8), CGPoint(x: 375.6, y: 250.6), CGPoint(x: 358.9, y: 250.9), CGPoint(x: 359.0, y: 261.4), CGPoint(x: 346.9, y: 265.3), CGPoint(x: 373.0, y: 298.2), CGPoint(x: 428.5, y: 316.0), CGPoint(x: 434.4, y: 331.3), CGPoint(x: 414.7, y: 339.5), CGPoint(x: 485.6, y: 349.2), CGPoint(x: 481.0, y: 362.8), CGPoint(x: 443.3, y: 366.7), CGPoint(x: 459.5, y: 373.9), CGPoint(x: 469.6, y: 402.5), CGPoint(x: 478.4, y: 393.2), CGPoint(x: 473.1, y: 388.9), CGPoint(x: 496.0, y: 387.8), CGPoint(x: 533.9, y: 368.5), CGPoint(x: 535.8, y: 353.5), CGPoint(x: 557.0, y: 346.1), CGPoint(x: 576.4, y: 354.7), CGPoint(x: 572.1, y: 336.0), CGPoint(x: 583.8, y: 316.1), CGPoint(x: 597.5, y: 314.8), CGPoint(x: 609.3, y: 289.1)],
    "bagmati": [CGPoint(x: 785.3, y: 336.5), CGPoint(x: 772.7, y: 342.8), CGPoint(x: 751.3, y: 334.2), CGPoint(x: 745.7, y: 308.8), CGPoint(x: 733.1, y: 319.4), CGPoint(x: 738.1, y: 340.2), CGPoint(x: 721.8, y: 341.4), CGPoint(x: 688.4, y: 281.8), CGPoint(x: 676.0, y: 298.2), CGPoint(x: 663.7, y: 288.4), CGPoint(x: 648.2, y: 295.5), CGPoint(x: 612.4, y: 286.9), CGPoint(x: 597.5, y: 314.8), CGPoint(x: 583.8, y: 316.1), CGPoint(x: 572.1, y: 336.0), CGPoint(x: 576.4, y: 354.7), CGPoint(x: 557.0, y: 346.1), CGPoint(x: 535.8, y: 353.5), CGPoint(x: 534.0, y: 368.5), CGPoint(x: 496.0, y: 387.8), CGPoint(x: 473.1, y: 388.9), CGPoint(x: 473.9, y: 401.0), CGPoint(x: 499.7, y: 392.2), CGPoint(x: 517.3, y: 409.2), CGPoint(x: 538.9, y: 413.0), CGPoint(x: 549.9, y: 399.3), CGPoint(x: 577.5, y: 402.5), CGPoint(x: 663.0, y: 440.0), CGPoint(x: 702.8, y: 436.9), CGPoint(x: 754.5, y: 468.5), CGPoint(x: 767.2, y: 460.8), CGPoint(x: 760.1, y: 444.4), CGPoint(x: 770.1, y: 435.3), CGPoint(x: 747.7, y: 426.4), CGPoint(x: 749.9, y: 409.6), CGPoint(x: 788.0, y: 372.9), CGPoint(x: 785.3, y: 336.5)],
    "madhesh": [CGPoint(x: 624.5, y: 425.8), CGPoint(x: 613.2, y: 412.3), CGPoint(x: 577.5, y: 402.5), CGPoint(x: 549.9, y: 399.3), CGPoint(x: 540.5, y: 411.6), CGPoint(x: 557.2, y: 415.4), CGPoint(x: 565.3, y: 429.8), CGPoint(x: 559.6, y: 452.3), CGPoint(x: 598.1, y: 463.2), CGPoint(x: 605.3, y: 476.7), CGPoint(x: 625.6, y: 474.8), CGPoint(x: 628.2, y: 489.0), CGPoint(x: 643.0, y: 491.1), CGPoint(x: 679.1, y: 474.5), CGPoint(x: 705.0, y: 513.1), CGPoint(x: 726.4, y: 500.6), CGPoint(x: 749.4, y: 510.6), CGPoint(x: 763.3, y: 506.7), CGPoint(x: 811.2, y: 531.7), CGPoint(x: 842.7, y: 512.7), CGPoint(x: 844.9, y: 495.0), CGPoint(x: 834.2, y: 487.9), CGPoint(x: 825.4, y: 497.5), CGPoint(x: 796.7, y: 497.8), CGPoint(x: 781.0, y: 472.4), CGPoint(x: 752.6, y: 475.4), CGPoint(x: 742.0, y: 468.5), CGPoint(x: 750.0, y: 472.4), CGPoint(x: 751.4, y: 464.6), CGPoint(x: 722.2, y: 455.1), CGPoint(x: 709.5, y: 439.7), CGPoint(x: 689.9, y: 433.4), CGPoint(x: 663.0, y: 440.0), CGPoint(x: 624.5, y: 425.8)],
    "koshi": [CGPoint(x: 832.1, y: 523.4), CGPoint(x: 852.3, y: 510.9), CGPoint(x: 854.7, y: 528.2), CGPoint(x: 884.8, y: 541.2), CGPoint(x: 899.8, y: 529.5), CGPoint(x: 916.5, y: 537.0), CGPoint(x: 950.7, y: 523.5), CGPoint(x: 965.0, y: 539.5), CGPoint(x: 972.8, y: 533.6), CGPoint(x: 986.8, y: 487.3), CGPoint(x: 980.5, y: 460.1), CGPoint(x: 962.7, y: 443.0), CGPoint(x: 987.8, y: 349.5), CGPoint(x: 943.9, y: 336.9), CGPoint(x: 931.1, y: 355.7), CGPoint(x: 911.4, y: 347.9), CGPoint(x: 864.4, y: 353.7), CGPoint(x: 812.1, y: 317.7), CGPoint(x: 791.0, y: 317.2), CGPoint(x: 788.0, y: 372.9), CGPoint(x: 749.9, y: 409.6), CGPoint(x: 747.7, y: 426.4), CGPoint(x: 770.1, y: 435.3), CGPoint(x: 760.1, y: 444.4), CGPoint(x: 767.2, y: 460.6), CGPoint(x: 749.9, y: 472.4), CGPoint(x: 742.0, y: 468.5), CGPoint(x: 781.0, y: 472.4), CGPoint(x: 796.7, y: 497.8), CGPoint(x: 825.4, y: 497.5), CGPoint(x: 834.3, y: 488.0), CGPoint(x: 845.3, y: 500.0), CGPoint(x: 832.1, y: 523.4)],
]
// Province label spots (centroid of each outline, 1000x560 space).
let PROVINCE_LABELS: [String: CGPoint] = [
    "sudurpashchim": CGPoint(x: 134, y: 157),
    "karnali": CGPoint(x: 245, y: 161),
    "lumbini": CGPoint(x: 336, y: 317),
    "gandaki": CGPoint(x: 492, y: 293),
    "bagmati": CGPoint(x: 652, y: 367),
    "madhesh": CGPoint(x: 690, y: 465),
    "koshi": CGPoint(x: 857, y: 455),
]

// The great peaks, as labelled on the website map (decorative).
let MAP_PEAKS: [(name: String, height: String, x: Double, y: Double)] = [
    (name: "Api", height: "7,132 m", x: 120, y: 72),
    (name: "Annapurna", height: "8,091 m", x: 330, y: 64),
    (name: "Manaslu", height: "8,163 m", x: 420, y: 62),
    (name: "Dhaulagiri", height: "8,167 m", x: 480, y: 64),
    (name: "Cho Oyu", height: "8,188 m", x: 700, y: 60),
    (name: "Makalu", height: "8,485 m", x: 760, y: 58),
    (name: "Everest", height: "8,848 m", x: 800, y: 56),
    (name: "Lhotse", height: "8,516 m", x: 830, y: 60),
    (name: "Kanchenjunga", height: "8,586 m", x: 950, y: 64),
]

/// All 27 places (6 pins + 21 landmarks), the pool the Places Quiz draws from.
let MAP_PLACES: [MapPlace] = MAP_PINS + MAP_LANDMARKS

/// One labelled peak: name, height as printed ("8,848 m"), and its spot on the map.
typealias MapPeak = (name: String, height: String, x: Double, y: Double)

/// Build a province's outline Path from its points (1000x560 space).
/// Shared by the map and the Places Quiz mini-map.
func provincePath(_ prov: MapProvince) -> Path {
    var path = Path()
    guard let pts = PROVINCE_PATHS[prov.id], let first = pts.first else { return path }
    path.move(to: first)
    for pt in pts.dropFirst() { path.addLine(to: pt) }
    path.closeSubpath()
    return path
}

// MARK: - The map view

struct DanfeMapView: View {
    @AppStorage("ghar.xp.total") private var totalXP = 0
    @AppStorage("ghar.premium.unlocked") private var isUnlocked = false
    @AppStorage("ghar.map.completed") private var mapCompleted = ""
    @AppStorage("ghar.account.childId") private var activeChildId = ""

    @State private var found: Set<String> = []
    @State private var selectedPlace: MapPlace?
    @State private var flyTarget: MapPlace?
    @State private var danfePos = CGPoint(x: 500, y: 70)
    // The real Danfe art (bundled Content/images/danfe/). Resting =
    // perched; flying = wings flapping; landing = the landing pose.
    // Falls back to the 🦚 emoji only if the art isn't bundled yet.
    @State private var danfeImageName = "danfe_perched.png"
    @State private var danfeFlightTask: Task<Void, Never>?
    @State private var provinceInfo: MapProvince?
    // A tapped peak with no MapPlace of its own (Api, Manaslu,
    // Dhaulagiri, Cho Oyu, Makalu, Lhotse) — shown in an alert
    // with its height instead of the fact sheet (audit R14).
    @State private var peakInfo: MapPeak?
    @State private var showingPaywall = false
    @State private var showingCompletion = false
    @State private var pendingCompletion = false
    @State private var ttsFallbackWork: DispatchWorkItem?
    @State private var completionTreasure: String?
    @State private var player: AVQueuePlayer?
    @State private var mapZoom: CGFloat = 1.0
    @State private var lastMapZoom: CGFloat = 1.0
    @State private var mapPan: CGSize = .zero
    @State private var lastMapPan: CGSize = .zero

    /// Preloaded Danfe flight PNGs so wing-flap animation never flickers to 🦚.
    private static let danfeSprites: [String: UIImage] = {
        let names = ["danfe_perched.png", "danfe_wings_up.png", "danfe_wings_down.png", "danfe_landing.png"]
        var dict: [String: UIImage] = [:]
        for name in names {
            if let url = URL(string: GharAPI.baseURLString + "/images/danfe/" + name),
               url.isFileURL,
               let img = UIImage(contentsOfFile: url.path) {
                dict[name] = img
            }
        }
        return dict
    }()

    private var allPlaces: [MapPlace] { MAP_PINS + MAP_LANDMARKS }
    private var totalPlaces: Int { allPlaces.count }
    private var explorerAwarded: Bool { mapCompleted == "1" }

    private func landmarks(in province: String) -> [MapPlace] {
        MAP_LANDMARKS.filter { $0.province == province }
    }
    private func isStamped(_ province: String) -> Bool {
        landmarks(in: province).allSatisfy { found.contains($0.id) }
    }
    private var stampedCount: Int {
        MAP_PROVINCES.filter { isStamped($0.id) }.count
    }
    private var allStamped: Bool { stampedCount == MAP_PROVINCES.count }

    private func canVisit(_ place: MapPlace) -> Bool {
        if place.isPin && place.free { return true }
        return isUnlocked
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("🗺️ Danfe's Map of Nepal")
                        .font(.title2).bold()
                    Spacer()
                    Text("⭐ \(totalXP) XP")
                        .font(.subheadline).bold()
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.orange.opacity(0.15))
                        .clipShape(Capsule())
                }
                Text("Tap a pin and Danfe will fly you there! Find the hidden ? places, stamp every province in your passport, and earn the Nepal Explorer badge.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                // The map fits the screen (no sideways scroll — it
                // went off the edge). It breaks out of the VStack's
                // side padding so it uses the full width, the biggest
                // a landscape map can be on a portrait phone. The
                // shapes scale to fit; the words and pins stay at a
                // fixed readable size instead of shrinking with it.
                mapBoard
                    .padding(.horizontal, -16)

                if !isUnlocked {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("🔒 Premium needed!")
                            .font(.headline)
                            .foregroundStyle(.orange)
                        Text("Kathmandu and Pokhara are free to explore — unlock Premium to fly Danfe to the other 4 pins and find all 21 hidden places!")
                            .font(.subheadline)
                        Button("Unlock Ghar Premium") { showingPaywall = true }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .background(Color.yellow.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.orange.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
                }

                passportSection

                if allStamped {
                    VStack(spacing: 6) {
                        Text("🏔️").font(.system(size: 44))
                        Text("Nepal Explorer!")
                            .font(.title2).bold()
                        Text("You stamped all 7 provinces and found every hidden place. Danfe is so proud of you!")
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.green.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }

            }
            .padding()
        }
        .navigationTitle("Danfe's Map")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $selectedPlace) { place in
            MapFactSheet(place: place, isFound: found.contains(place.id), onHear: { playPlaceAudio(place) }, onClose: { stopAudio(); selectedPlace = nil })
                .presentationDetents([.medium])
        }
        // Closing the fact sheet — Close button OR a swipe down — stops
        // the voice. The player outlives the sheet otherwise, so the
        // clip kept talking after the card was gone.
        .onChange(of: selectedPlace) { _, newValue in
            if newValue == nil {
                stopAudio()
                // The completion alert is queued until the fact sheet is gone —
                // an alert fired while a sheet is presenting is silently dropped.
                if pendingCompletion {
                    pendingCompletion = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        showingCompletion = true
                    }
                }
            }
        }
        .alert("🏔️ \(provinceInfo?.name ?? "") Province", isPresented: Binding(
            get: { provinceInfo != nil },
            set: { if !$0 { provinceInfo = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            if let prov = provinceInfo {
                let marks = landmarks(in: prov.id)
                let n = marks.filter { found.contains($0.id) }.count
                Text("\(prov.nepali) • Capital: \(prov.capital) (\(prov.capitalNepali))\n\(prov.terrain)\n\(n) / \(marks.count) hidden places found")
            }
        }
        .alert("🏔️ \(peakInfo?.name ?? "")", isPresented: Binding(
            get: { peakInfo != nil },
            set: { if !$0 { peakInfo = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            if let peak = peakInfo {
                Text("\(peak.height) — one of the highest mountains on Earth, standing on Nepal's northern border.")
            }
        }
        .sheet(isPresented: $showingPaywall) { PaywallView() }
        .onDisappear {
            danfeFlightTask?.cancel()
            danfeFlightTask = nil
            flyTarget = nil
            ttsFallbackWork?.cancel()
            ttsFallbackWork = nil
            stopAudio()
        }
        .alert("🎉 Congratulations!", isPresented: $showingCompletion) {
            Button("Keep exploring", role: .cancel) {}
        } message: {
            Text("You explored all of Nepal — every pin and every hidden place! Danfe is so proud of you!\n\n🏔️ Nepal Explorer badge\n⭐ +\(totalPlaces * 5) XP for \(totalPlaces) places\n⭐ +25 XP Explorer bonus\(completionTreasure.map { "\n🎁 Mystery treasure: \($0) — find it on the shelf in My Ghar!" } ?? "")")
        }
        .onAppear {
            loadFound()
            Task { await pullMapState() }
        }
    }

    // MARK: - The map board

    private var mapBoard: some View {
        ZStack {
            GeometryReader { geo in
                let scale = geo.size.width / 1000
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 16)
                        .fill(Color(red: 0.87, green: 0.94, blue: 0.88))
                    ForEach(MAP_PROVINCES) { prov in
                        provincePath(prov)
                            .transform(CGAffineTransform(scaleX: scale, y: scale))
                            .fill(Color(hex: prov.colorHex))
                            .overlay(
                                provincePath(prov)
                                    .transform(CGAffineTransform(scaleX: scale, y: scale))
                                    .stroke(Color.white, lineWidth: 2)
                            )
                            .onTapGesture {
                                provinceInfo = prov
                                playProvinceAudio(prov)
                            }
                        if let label = PROVINCE_LABELS[prov.id] {
                            // Fixed size, not scaled with the map — at
                            // fit-width the map shrinks to ~39% and a
                            // scaled label turns to mush.
                            Text(prov.name)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Color(red: 0.36, green: 0.25, blue: 0.22).opacity(0.85))
                                .position(x: label.x * scale, y: label.y * scale)
                        }
                    }
                    ForEach(Array(MAP_PEAKS.enumerated()), id: \.element.name) { index, peak in
                        // Name + height, like the website (Everest
                        // 8,848 m — the heights are right, they were
                        // just unreadable). The eastern giants sit
                        // shoulder to shoulder (Makalu 760, Everest
                        // 800, Lhotse 830), so neighbours' labels sat
                        // on the same line and ran together into
                        // gibberish. Alternating the label above and
                        // below the marker puts neighbours on different
                        // rows, and a white pill keeps the text
                        // readable against the map.
                        let yOffset: CGFloat = index % 2 == 0 ? -16 : 14
                        VStack(spacing: 0) {
                            Text(peak.name)
                                .font(.system(size: 10, weight: .bold))
                            Text(peak.height)
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(Color(red: 0.55, green: 0.43, blue: 0.35))
                        }
                        .foregroundStyle(Color(red: 0.36, green: 0.25, blue: 0.22))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.white.opacity(0.85))
                        .clipShape(Capsule())
                        .position(x: peak.x * scale, y: peak.y * scale + yOffset)
                        .onTapGesture { onPeakTap(peak) }
                    }
                    ForEach(allPlaces) { place in
                        if let pos = MAP_POS[place.id] {
                            marker(for: place)
                                .position(x: pos.x * scale, y: pos.y * scale)
                                .onTapGesture { onPlaceTap(place) }
                        }
                    }
                    // Danfe himself — preloaded UIImages so wing flaps never flicker.
                    Group {
                        if let uiImage = Self.danfeSprites[danfeImageName] {
                            Image(uiImage: uiImage)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 64, height: 64)
                                .shadow(color: .black.opacity(0.25), radius: 4, x: 0, y: 2)
                        } else {
                            Text("🦚").font(.system(size: 44))
                        }
                    }
                    .position(x: danfePos.x * scale, y: danfePos.y * scale)
                    .animation(.easeInOut(duration: 1.1), value: danfePos)
                }
                .scaleEffect(mapZoom)
                .offset(mapPan)
            }
        }
        .aspectRatio(CGSize(width: 1000, height: 560), contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .contentShape(Rectangle())
        .gesture(
            MagnifyGesture()
                .onChanged { value in
                    mapZoom = min(max(lastMapZoom * value.magnification, 1.0), 3.0)
                    if mapZoom <= 1.01 { mapPan = .zero; lastMapPan = .zero }
                }
                .onEnded { _ in
                    lastMapZoom = mapZoom
                }
        )
        .simultaneousGesture(
            DragGesture()
                .onChanged { value in
                    guard mapZoom > 1.01 else { return }
                    mapPan = CGSize(
                        width: lastMapPan.width + value.translation.width,
                        height: lastMapPan.height + value.translation.height
                    )
                }
                .onEnded { _ in
                    if mapZoom > 1.01 { lastMapPan = mapPan }
                }
        )
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 6) {
                if mapZoom > 1.05 {
                    Button("Reset") {
                        withAnimation(.spring(response: 0.3)) {
                            mapZoom = 1.0; lastMapZoom = 1.0
                            mapPan = .zero; lastMapPan = .zero
                        }
                    }
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial)
                    .clipShape(Capsule())
                }
                Button {
                    withAnimation(.spring(response: 0.3)) {
                        let next = mapZoom < 1.8 ? 2.0 : 1.0
                        mapZoom = next; lastMapZoom = next
                        if next == 1.0 { mapPan = .zero; lastMapPan = .zero }
                    }
                } label: {
                    Image(systemName: mapZoom > 1.05 ? "minus.magnifyingglass" : "plus.magnifyingglass")
                        .font(.caption.bold())
                        .padding(6)
                        .background(.ultraThinMaterial)
                        .clipShape(Circle())
                }
            }
            .buttonStyle(.plain)
            .padding(8)
        }
        .shadow(radius: 4)
    }


    private func marker(for place: MapPlace) -> some View {
        let isFound = found.contains(place.id)
        let locked = !canVisit(place)
        let bg: Color = isFound ? .green : (locked ? .gray : (place.isPin ? .red : .orange))
        let symbol = isFound ? "✓" : (locked ? "🔒" : (place.isPin ? "📍" : "?"))
        return ZStack {
            Circle()
                .fill(bg)
                .frame(width: place.isPin ? 36 : 28, height: place.isPin ? 36 : 28)
                .overlay(Circle().stroke(Color.white, lineWidth: 2.5))
                .shadow(color: .black.opacity(0.2), radius: 3, x: 0, y: 1)
            Text(symbol)
                .font(.system(size: place.isPin ? 16 : 14, weight: .bold))
                .foregroundStyle(.white)
        }
    }

    // MARK: - Passport

    private var passportSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("🛂 My Passport")
                .font(.title3).bold()
            Text("Find all 3 hidden places in a province to stamp it. Stamp all 7 provinces to earn the Nepal Explorer badge!")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 10)], spacing: 10) {
                ForEach(MAP_PROVINCES) { prov in
                    let marks = landmarks(in: prov.id)
                    let n = marks.filter { found.contains($0.id) }.count
                    let stamped = isStamped(prov.id)
                    VStack(spacing: 3) {
                        Text(stamped ? "✅" : "🛂").font(.system(size: 26))
                        Text(prov.name).font(.caption).bold()
                        Text("\(n) / \(marks.count) found")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(stamped ? Color.green.opacity(0.12) : Color(.systemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(stamped ? Color.green : Color.gray.opacity(0.25), lineWidth: stamped ? 2 : 1)
                    )
                }
            }
        }
    }

    // MARK: - Taps + rewards

    /// A tap on a labelled peak (audit R14 — the labels were dead
    /// taps). Peaks that are also map places (Everest, Kanchenjunga,
    /// Annapurna) open the same fact sheet as their pin; the other
    /// six peaks have no place of their own, so they show an alert
    /// with the name + height instead of doing nothing.
    private func onPeakTap(_ peak: MapPeak) {
        let placeID: String?
        switch peak.name {
        case "Everest": placeID = "sagarmatha"
        case "Kanchenjunga": placeID = "kanchenjunga"
        case "Annapurna": placeID = "annapurna"
        default: placeID = nil
        }
        if let placeID, let place = allPlaces.first(where: { $0.id == placeID }) {
            onPlaceTap(place)
        } else {
            peakInfo = peak
        }
    }

    private func onPlaceTap(_ place: MapPlace) {
        guard canVisit(place) else {
            showingPaywall = true
            return
        }
        if let pos = MAP_POS[place.id] {
            flyDanfe(to: pos)
        }
        flyTarget = place
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.15) {
            guard flyTarget?.id == place.id else { return }
            selectedPlace = place
            onFactShown(place)
        }
    }

    /// Danfe flies: wings flap for the 1.1s flight, then the landing
    /// pose, then back to perched. A new tap cancels the old flight.
    private func flyDanfe(to pos: CGPoint) {
        danfeFlightTask?.cancel()
        danfePos = pos
        danfeFlightTask = Task { @MainActor in
            let start = Date()
            var up = true
            while Date().timeIntervalSince(start) < 1.1 {
                if Task.isCancelled { return }
                danfeImageName = up ? "danfe_wings_up.png" : "danfe_wings_down.png"
                up.toggle()
                try? await Task.sleep(nanoseconds: 160_000_000)
            }
            if Task.isCancelled { return }
            danfeImageName = "danfe_landing.png"
            try? await Task.sleep(nanoseconds: 450_000_000)
            if Task.isCancelled { return }
            danfeImageName = "danfe_perched.png"
        }
    }

    private func onFactShown(_ place: MapPlace) {
        if !found.contains(place.id) {
            found.insert(place.id)
            saveFound()
            totalXP += 5
            pushMapPlace(place.id)
            if found.count >= totalPlaces && !explorerAwarded {
                awardExplorer()
            }
        }
        playPlaceAudio(place)
    }

    private func awardExplorer() {
        mapCompleted = "1"
        totalXP += 25
        // Mystery treasure: a random one not owned yet; if all 6 are
        // owned, the box pays +10 XP instead (same rule as the website).
        // ghar.shop.owned is a Data-encoded Set<String>.
        let owned: Set<String> = {
            if let data = UserDefaults.standard.data(forKey: "ghar.shop.owned"),
               let set = try? JSONDecoder().decode(Set<String>.self, from: data) {
                return set
            }
            return []
        }()
        let treasures: [(id: String, label: String)] = [
            ("guleyli", "🏏 गुलेली (Slingshot)"),
            ("nanglo", "🧺 नाङ्लो (Winnowing tray)"),
            ("charkha", "🪕 चर्खा (Spinning wheel)"),
            ("khukuri", "⚔️ खुकुरी (Khukuri)"),
            ("sarangi", "🎸 सारंगी (Sarangi)"),
            ("karuwa", "🏺 करुवा (Water vessel)"),
        ]
        let remaining = treasures.filter { !owned.contains($0.id) }
        if remaining.isEmpty {
            totalXP += 10
            completionTreasure = nil
        } else {
            let pick = remaining.randomElement()!
            completionTreasure = pick.label
            // Grant it LOCALLY first (audit R16): the old code only
            // posted it to the server, so a failed POST at the
            // once-ever map-completion moment lost the promised
            // treasure silently. A locally owned item is pushed to
            // the server by the next shop sync, so the grant now
            // survives an offline moment; the /mystery POST below
            // still records it server-side when it can.
            var newOwned = owned
            newOwned.insert(pick.id)
            UserDefaults.standard.set(
                (try? JSONEncoder().encode(newOwned)) ?? Data(),
                forKey: "ghar.shop.owned")
            Task { await postMystery(pick.id) }
        }
        pushMapExplorer()
        if selectedPlace != nil {
            pendingCompletion = true
        } else {
            showingCompletion = true
        }
    }

    // MARK: - Audio (recorded clips when bundled, phone voice otherwise)

    /// Stop whatever is playing (fact clip, province clip, or the
    /// phone-voice fallback) and drop the player. Called on close
    /// and before starting a new clip, so a tap never overlaps the
    /// previous place's voice.
    private func stopAudio() {
        ttsFallbackWork?.cancel()
        ttsFallbackWork = nil
        player?.pause()
        player = nil
        NepaliSpeaker.stop()
    }

    private func bundledClip(_ name: String) -> URL? {
        guard let url = URL(string: GharAPI.baseURLString + "/audio/map/" + name),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private func playPlaceAudio(_ place: MapPlace) {
        stopAudio()
        let nameURL = bundledClip(place.id + "_name_np.m4a")
        let factURL = bundledClip(place.id + "_fact_np.m4a")
        if let nameURL, let factURL {
            player = AVQueuePlayer(items: [AVPlayerItem(url: nameURL), AVPlayerItem(url: factURL)])
            player?.play()
        } else {
            NepaliSpeaker.say(nepali: place.nepali, romanized: place.name)
            let work = DispatchWorkItem {
                NepaliSpeaker.say(nepali: place.fact, romanized: place.fact)
            }
            ttsFallbackWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
        }
    }

    private func playProvinceAudio(_ prov: MapProvince) {
        stopAudio()
        if let url = bundledClip(prov.id + "_province_np.m4a") {
            player = AVQueuePlayer(items: [AVPlayerItem(url: url)])
            player?.play()
        } else {
            NepaliSpeaker.say(nepali: prov.nepali, romanized: prov.name)
        }
    }

    // MARK: - Local state + server sync

    private func loadFound() {
        if let data = UserDefaults.standard.data(forKey: "ghar.map.found"),
           let set = try? JSONDecoder().decode(Set<String>.self, from: data) {
            found = set
        }
    }

    private func saveFound() {
        if let data = try? JSONEncoder().encode(found) {
            UserDefaults.standard.set(data, forKey: "ghar.map.found")
        }
    }

    private func childId() -> String? {
        let id = activeChildId
        return id.isEmpty ? nil : id
    }

    private func pullMapState() async {
        guard let id = childId(), KeychainStore.loadSessionToken() != nil else { return }
        do {
            struct ServerMap: Decodable {
                var found: [String]?
                var explorerAwarded: Bool?
            }
            let m: ServerMap = try await AuthService.shared.authorizedData(
                path: "/accounts/children/\(id)/map", method: "GET", jsonBody: nil
            ).decoded()
            var changed = false
            for pid in m.found ?? [] where !found.contains(pid) {
                found.insert(pid)
                changed = true
            }
            if changed { saveFound() }
            if m.explorerAwarded == true && !explorerAwarded {
                mapCompleted = "1"
            }
            // First-sync upload: places found locally before sync existed.
            for pid in found where !(m.found ?? []).contains(pid) {
                pushMapPlace(pid)
            }
            if explorerAwarded && m.explorerAwarded != true {
                pushMapExplorer()
            }
        } catch {
            // Offline or unsigned — the local found set still works.
        }
    }

    private func pushMapPlace(_ placeId: String) {
        guard let id = childId(), KeychainStore.loadSessionToken() != nil else { return }
        Task {
            do {
                let body = try JSONSerialization.data(withJSONObject: ["place_id": placeId])
                _ = try await AuthService.shared.authorizedData(
                    path: "/accounts/children/\(id)/map", method: "POST", jsonBody: body)
            } catch { }
        }
    }

    private func pushMapExplorer() {
        guard let id = childId(), KeychainStore.loadSessionToken() != nil else { return }
        Task {
            do {
                let body = try JSONSerialization.data(withJSONObject: ["explorer_awarded": true])
                _ = try await AuthService.shared.authorizedData(
                    path: "/accounts/children/\(id)/map", method: "POST", jsonBody: body)
            } catch { }
        }
    }

    private func postMystery(_ treasureId: String) async {
        guard let id = childId(), KeychainStore.loadSessionToken() != nil else { return }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["item_id": treasureId])
            _ = try await AuthService.shared.authorizedData(
                path: "/accounts/children/\(id)/mystery", method: "POST", jsonBody: body)
        } catch { }
    }
}

// MARK: - Fact sheet

private struct MapFactSheet: View {
    let place: MapPlace
    let isFound: Bool
    let onHear: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text(place.visual).font(.system(size: 72))
            Text((place.isPin ? "📍 " : "✨ ") + place.name)
                .font(.title2).bold()
                .multilineTextAlignment(.center)
            Text(place.nepali)
                .font(.title3)
                .foregroundStyle(.purple)
            Text(place.fact)
                .font(.body)
                .multilineTextAlignment(.center)
            Text(isFound ? "✓ Found — +5 XP earned" : "+5 XP when found")
                .font(.subheadline).bold()
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(isFound ? Color.orange.opacity(0.15) : Color.green.opacity(0.15))
                .foregroundStyle(isFound ? Color.orange : Color.green)
                .clipShape(Capsule())
            HStack(spacing: 12) {
                Button("🔊 Hear it", action: onHear)
                    .buttonStyle(.borderedProminent)
                Button("Close", action: onClose)
                    .buttonStyle(.bordered)
            }
            Spacer()
        }
        .padding()
    }
}

// MARK: - Small helpers

private extension Data {
    /// Decode a JSON body into a Decodable value.
    func decoded<T: Decodable>() throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: self)
    }
}
