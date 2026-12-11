import SwiftUI
import AVFoundation
import ARKit
import SceneKit
import Vision
import CoreML
import CoreImage
import Accelerate

// MARK: - Closed-Set On-Device Nepali Vocabulary (SigLIP 2 + Perceptual Colors)

enum HouseHuntMode: String, CaseIterable {
    case identify = "identify"
    case hunt = "hunt"

    var label: String {
        switch self {
        case .identify: return "🔍 Scan"
        case .hunt: return "🎯 Hunt"
        }
    }
}

struct HouseHuntWord: Identifiable, Equatable {
    let id: String
    let emoji: String
    let english: String
    let devanagari: String
    let romanized: String
    let audioPath: String?         // Bundled Som / ElevenLabs clip when present, else NepaliSpeaker
    let isColor: Bool
}

/// Verified closed-set dictionary of 127 everyday household, office & kitchen objects + colors.
/// - Object recognition: Google SigLIP 2 (Apache 2.0, ViT-B-16-SigLIP2 8-bit CoreML)
///   with precomputed multi-prompt text embeddings (`house_hunt_siglip2.bin`),
///   running 100% on-device on the iPhone Neural Engine.
/// - Colors: Perceptual chroma + luminance analysis on the inner center patch.
private let closedHouseVocab: [HouseHuntWord] = [
    // --- 10 Colors (perceptual chroma + luminance on inner center patch) ---
    HouseHuntWord(id: "color_rato", emoji: "🔴", english: "Red", devanagari: "रातो", romanized: "rato", audioPath: "/audio/nepal-v1/colors_rato_np.m4a", isColor: true),
    HouseHuntWord(id: "color_nilo", emoji: "🔵", english: "Blue", devanagari: "निलो", romanized: "nilo", audioPath: "/audio/nepal-v1/colors_nilo_np.m4a", isColor: true),
    HouseHuntWord(id: "color_hariyo", emoji: "🟢", english: "Green", devanagari: "हरियो", romanized: "hariyo", audioPath: "/audio/nepal-v1/colors_hariyo_np.m4a", isColor: true),
    HouseHuntWord(id: "color_pahenlo", emoji: "🟡", english: "Yellow", devanagari: "पहेँलो", romanized: "pahenlo", audioPath: "/audio/nepal-v1/colors_pahenlo_np.m4a", isColor: true),
    HouseHuntWord(id: "color_kalo", emoji: "⚫", english: "Black", devanagari: "कालो", romanized: "kalo", audioPath: "/audio/nepal-v1/colors_kalo_np.m4a", isColor: true),
    HouseHuntWord(id: "color_seto", emoji: "⚪", english: "White", devanagari: "सेतो", romanized: "seto", audioPath: "/audio/nepal-v1/colors_seto_np.m4a", isColor: true),
    HouseHuntWord(id: "color_suntala", emoji: "🟠", english: "Orange", devanagari: "सुन्तला", romanized: "suntala", audioPath: "/audio/nepal-v1/colors_suntala_np.m4a", isColor: true),
    HouseHuntWord(id: "color_gulabi", emoji: "🩷", english: "Pink", devanagari: "गुलाबी", romanized: "gulabi", audioPath: "/audio/nepal-v1/colors_gulabi_np.m4a", isColor: true),
    HouseHuntWord(id: "color_pyaji", emoji: "🟣", english: "Purple", devanagari: "बैजनी", romanized: "baijani", audioPath: "/audio/nepal-v1/colors_baijani_np.m4a", isColor: true),
    HouseHuntWord(id: "color_khairo", emoji: "🟤", english: "Brown", devanagari: "खैरो", romanized: "khairo", audioPath: "/audio/nepal-v1/colors_khairo_np.m4a", isColor: true),

    // --- Living Room & Electronics ---
    HouseHuntWord(id: "hh_tv", emoji: "📺", english: "TV", devanagari: "टिभी", romanized: "tivi", audioPath: "/audio/nepal-v1/hh_tv_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_laptop", emoji: "💻", english: "Laptop", devanagari: "ल्यापटप", romanized: "laptop", audioPath: "/audio/nepal-v1/hh_laptop_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_tablet", emoji: "📲", english: "Tablet", devanagari: "ट्याब्लेट", romanized: "tablet", audioPath: "/audio/nepal-v1/hh_tablet_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_phone", emoji: "📱", english: "Phone", devanagari: "फोन", romanized: "phone", audioPath: "/audio/nepal-v1/hh_phone_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_remote", emoji: "🎛️", english: "Remote", devanagari: "रिमोट", romanized: "remote", audioPath: "/audio/nepal-v1/hh_remote_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_keyboard", emoji: "⌨️", english: "Keyboard", devanagari: "किबोर्ड", romanized: "keyboard", audioPath: "/audio/nepal-v1/hh_keyboard_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_mouse", emoji: "🖱️", english: "Mouse", devanagari: "माउस", romanized: "mouse", audioPath: "/audio/nepal-v1/hh_mouse_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_speaker", emoji: "🔊", english: "Speaker", devanagari: "स्पिकर", romanized: "speaker", audioPath: "/audio/nepal-v1/hh_speaker_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_charger", emoji: "🔌", english: "Charger", devanagari: "चार्जर", romanized: "charger", audioPath: "/audio/nepal-v1/hh_charger_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_table", emoji: "🪵", english: "Table", devanagari: "टेबल", romanized: "tebal", audioPath: "/audio/nepal-v1/hh_table_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_cabinet", emoji: "🗄️", english: "Cabinet", devanagari: "दराज", romanized: "daraaj", audioPath: "/audio/nepal-v1/hh_cabinet_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_shelf", emoji: "📚", english: "Shelf", devanagari: "किताब दराज", romanized: "kitaab daraaj", audioPath: "/audio/nepal-v1/hh_shelf_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_kursi", emoji: "🪑", english: "Chair", devanagari: "कुर्सी", romanized: "kursi", audioPath: "/audio/nepal-v1/myghar_kursi_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_sofa", emoji: "🛋️", english: "Sofa", devanagari: "सोफा", romanized: "sofa", audioPath: "/audio/nepal-v1/myghar_sofa_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_bed", emoji: "🛏️", english: "Bed", devanagari: "ओछ्यान", romanized: "ochhyaan", audioPath: "/audio/nepal-v1/myghar_bed_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_pillow", emoji: "🛏️", english: "Pillow", devanagari: "सिरानी", romanized: "siraani", audioPath: "/audio/nepal-v1/hh_pillow_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_blanket", emoji: "🧶", english: "Blanket", devanagari: "सिरक", romanized: "sirak", audioPath: "/audio/nepal-v1/hh_blanket_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_rug", emoji: "🟫", english: "Rug", devanagari: "गलैँचा", romanized: "galaincha", audioPath: "/audio/nepal-v1/hh_rug_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_curtain", emoji: "🪟", english: "Curtain", devanagari: "पर्दा", romanized: "parda", audioPath: "/audio/nepal-v1/hh_curtain_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_mirror", emoji: "🪞", english: "Mirror", devanagari: "ऐना", romanized: "aina", audioPath: "/audio/nepal-v1/hh_mirror_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_fan", emoji: "🌀", english: "Fan", devanagari: "पङ्खा", romanized: "pankha", audioPath: "/audio/nepal-v1/hh_fan_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_heater", emoji: "♨️", english: "Heater", devanagari: "हिटर", romanized: "heater", audioPath: "/audio/nepal-v1/hh_heater_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_light", emoji: "💡", english: "Lamp / Light", devanagari: "बत्ती", romanized: "batti", audioPath: "/audio/nepal-v1/hh_light_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_ghadi", emoji: "🕰️", english: "Clock", devanagari: "घडी", romanized: "ghadi", audioPath: "/audio/nepal-v1/myghar_ghadi_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_phool", emoji: "🪴", english: "Plant / Flower", devanagari: "फूल", romanized: "phool", audioPath: "/audio/nepal-v1/myghar_phool_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_vase", emoji: "🏺", english: "Vase", devanagari: "फूलदानी", romanized: "phooldaani", audioPath: "/audio/nepal-v1/hh_vase_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_door", emoji: "🚪", english: "Door", devanagari: "ढोका", romanized: "dhoka", audioPath: "/audio/nepal-v1/myghar_door_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_windows", emoji: "🪟", english: "Window", devanagari: "झ्याल", romanized: "jhyaal", audioPath: "/audio/nepal-v1/myghar_windows_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_tasbir", emoji: "🖼️", english: "Picture", devanagari: "तस्बिर", romanized: "tasbir", audioPath: "/audio/nepal-v1/myghar_tasbir_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_mainbatti", emoji: "🕯️", english: "Candle", devanagari: "मैनबत्ती", romanized: "mainbatti", audioPath: "/audio/nepal-v1/myghar_mainbatti_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_christmas_tree", emoji: "🎄", english: "Christmas Tree", devanagari: "क्रिसमस ट्री", romanized: "christmas tree", audioPath: "/audio/nepal-v1/hh_christmas_tree_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_gift", emoji: "🎁", english: "Gift Box", devanagari: "उपहार", romanized: "upahaar", audioPath: "/audio/nepal-v1/hh_gift_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_flags", emoji: "🎏", english: "Flags", devanagari: "झण्डा", romanized: "jhandaa", audioPath: "/audio/nepal-v1/myghar_flags_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_mandir", emoji: "🛕", english: "Shrine / Mandir", devanagari: "मन्दिर", romanized: "mandir", audioPath: "/audio/nepal-v1/myghar_mandir_np.m4a", isColor: false),

    // --- Office & Study ---
    HouseHuntWord(id: "hh_globe", emoji: "🌍", english: "Globe", devanagari: "ग्लोब", romanized: "globe", audioPath: "/audio/nepal-v1/hh_globe_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_map", emoji: "🗺️", english: "Map", devanagari: "नक्सा", romanized: "naksaa", audioPath: "/audio/nepal-v1/hh_map_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_printer", emoji: "🖨️", english: "Printer", devanagari: "प्रिन्टर", romanized: "printer", audioPath: "/audio/nepal-v1/hh_printer_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_stapler", emoji: "📎", english: "Stapler", devanagari: "स्टेपलर", romanized: "stapler", audioPath: "/audio/nepal-v1/hh_stapler_np.m4a", isColor: false),
    HouseHuntWord(id: "school_kapi", emoji: "📓", english: "Notebook", devanagari: "कापी", romanized: "kaapi", audioPath: "/audio/nepal-v1/school_kapi_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_calendar", emoji: "📅", english: "Calendar", devanagari: "पात्रो", romanized: "paatro", audioPath: "/audio/nepal-v1/hh_calendar_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_ruler", emoji: "📏", english: "Ruler", devanagari: "रुलर", romanized: "ruler", audioPath: "/audio/nepal-v1/hh_ruler_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_calculator", emoji: "🧮", english: "Calculator", devanagari: "क्याल्कुलेटर", romanized: "calculator", audioPath: "/audio/nepal-v1/hh_calculator_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_paper", emoji: "📄", english: "Paper", devanagari: "कागज", romanized: "kaagaj", audioPath: "/audio/nepal-v1/hh_paper_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_whiteboard", emoji: "🧑‍🏫", english: "Board", devanagari: "बोर्ड", romanized: "board", audioPath: "/audio/nepal-v1/hh_whiteboard_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_trophy", emoji: "🏆", english: "Trophy", devanagari: "ट्रफी", romanized: "trophy", audioPath: "/audio/nepal-v1/hh_trophy_np.m4a", isColor: false),

    // --- Kitchen, Appliances & Containers ---
    HouseHuntWord(id: "hh_fridge", emoji: "🧊", english: "Fridge", devanagari: "फ्रिज", romanized: "frij", audioPath: "/audio/nepal-v1/hh_fridge_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_coffee_maker", emoji: "☕", english: "Coffee Maker", devanagari: "कफी मेसिन", romanized: "coffee machine", audioPath: "/audio/nepal-v1/hh_coffee_maker_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_rice_cooker", emoji: "🍚", english: "Rice Cooker", devanagari: "राइस कुकर", romanized: "rice cooker", audioPath: "/audio/nepal-v1/hh_rice_cooker_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_blender", emoji: "🥤", english: "Blender", devanagari: "ब्लेन्डर", romanized: "blender", audioPath: "/audio/nepal-v1/hh_blender_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_air_fryer", emoji: "🍟", english: "Air Fryer", devanagari: "एयर फ्रायर", romanized: "air fryer", audioPath: "/audio/nepal-v1/hh_air_fryer_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_microwave", emoji: "📡", english: "Microwave", devanagari: "माइक्रोवेभ", romanized: "microwave", audioPath: "/audio/nepal-v1/hh_microwave_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_oven", emoji: "🔥", english: "Oven", devanagari: "ओभन", romanized: "oven", audioPath: "/audio/nepal-v1/hh_oven_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_stove", emoji: "🍳", english: "Stove", devanagari: "चुलो", romanized: "chulo", audioPath: "/audio/nepal-v1/hh_stove_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_toaster", emoji: "🍞", english: "Toaster", devanagari: "टोस्टर", romanized: "toaster", audioPath: "/audio/nepal-v1/hh_toaster_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_kettle", emoji: "🫖", english: "Kettle", devanagari: "केटली", romanized: "ketli", audioPath: "/audio/nepal-v1/hh_kettle_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_dishwasher", emoji: "🫧", english: "Dishwasher", devanagari: "डिसवासर", romanized: "dishwasher", audioPath: "/audio/nepal-v1/hh_dishwasher_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_washing_machine", emoji: "🧺", english: "Washing Machine", devanagari: "वासिङ मेसिन", romanized: "washing machine", audioPath: "/audio/nepal-v1/hh_washing_machine_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_vacuum", emoji: "🧹", english: "Vacuum", devanagari: "भ्याकुम", romanized: "vacuum", audioPath: "/audio/nepal-v1/hh_vacuum_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_iron", emoji: "👔", english: "Iron", devanagari: "इस्त्री", romanized: "istri", audioPath: "/audio/nepal-v1/hh_iron_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_sink", emoji: "🚰", english: "Sink / Tap", devanagari: "धारा", romanized: "dhaara", audioPath: "/audio/nepal-v1/hh_sink_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_cutting_board", emoji: "🔪", english: "Cutting Board", devanagari: "चपिङ बोर्ड", romanized: "chopping board", audioPath: "/audio/nepal-v1/hh_cutting_board_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_plate", emoji: "🍽️", english: "Plate", devanagari: "थाल", romanized: "thaal", audioPath: "/audio/nepal-v1/hh_plate_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_bowl", emoji: "🥣", english: "Bowl", devanagari: "कचौरा", romanized: "kachaura", audioPath: "/audio/nepal-v1/hh_bowl_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_cup", emoji: "☕", english: "Cup / Mug", devanagari: "कप", romanized: "kap", audioPath: "/audio/nepal-v1/hh_cup_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_glass", emoji: "🥛", english: "Glass", devanagari: "गिलास", romanized: "gilaas", audioPath: "/audio/nepal-v1/hh_glass_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_pitcher", emoji: "🫗", english: "Jug / Pitcher", devanagari: "जग", romanized: "jag", audioPath: "/audio/nepal-v1/hh_pitcher_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_jar", emoji: "🫙", english: "Jar", devanagari: "बट्टा", romanized: "batta", audioPath: "/audio/nepal-v1/hh_jar_np.m4a", isColor: false),
    HouseHuntWord(id: "pani", emoji: "💧", english: "Water Bottle", devanagari: "पानी", romanized: "pani", audioPath: "/audio/nepal-v1/food_pani_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_spoon", emoji: "🥄", english: "Spoon", devanagari: "चम्चा", romanized: "chamcha", audioPath: "/audio/nepal-v1/hh_spoon_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_fork", emoji: "🍴", english: "Fork", devanagari: "काँटा", romanized: "kaanta", audioPath: "/audio/nepal-v1/hh_fork_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_knife", emoji: "🔪", english: "Knife", devanagari: "चक्कु", romanized: "chakku", audioPath: "/audio/nepal-v1/hh_knife_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_pot", emoji: "🥘", english: "Pot / Pan", devanagari: "भाँडा", romanized: "bhaanda", audioPath: "/audio/nepal-v1/hh_pot_np.m4a", isColor: false),

    // --- Food & Fruits ---
    HouseHuntWord(id: "syau", emoji: "🍎", english: "Apple", devanagari: "स्याउ", romanized: "syau", audioPath: "/audio/nepal-v1/fruits_syau_np.m4a", isColor: false),
    HouseHuntWord(id: "kera", emoji: "🍌", english: "Banana", devanagari: "केरा", romanized: "kera", audioPath: "/audio/nepal-v1/fruits_kera_np.m4a", isColor: false),
    HouseHuntWord(id: "suntala", emoji: "🍊", english: "Orange", devanagari: "सुन्तला", romanized: "suntala", audioPath: "/audio/nepal-v1/fruits_suntala_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_carrot", emoji: "🥕", english: "Carrot", devanagari: "गाजर", romanized: "gaajar", audioPath: "/audio/nepal-v1/hh_carrot_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_broccoli", emoji: "🥦", english: "Broccoli", devanagari: "ब्रोकाउली", romanized: "broccoli", audioPath: "/audio/nepal-v1/hh_broccoli_np.m4a", isColor: false),
    HouseHuntWord(id: "mithai", emoji: "🍰", english: "Sweets / Cake", devanagari: "मिठाई", romanized: "mithai", audioPath: "/audio/nepal-v1/food_mithai_np.m4a", isColor: false),
    HouseHuntWord(id: "khana", emoji: "🍽️", english: "Food", devanagari: "खाना", romanized: "khana", audioPath: "/audio/nepal-v1/food_khana_np.m4a", isColor: false),

    // --- School, Toys, Clothing, Cleaning & Everyday ---
    HouseHuntWord(id: "kitab", emoji: "📖", english: "Book", devanagari: "किताब", romanized: "kitaab", audioPath: "/audio/nepal-v1/school_kitab_np.m4a", isColor: false),
    HouseHuntWord(id: "kalam", emoji: "🖊️", english: "Pen", devanagari: "कलम", romanized: "kalam", audioPath: "/audio/nepal-v1/school_kalam_np.m4a", isColor: false),
    HouseHuntWord(id: "jhola", emoji: "🎒", english: "Bag", devanagari: "झोला", romanized: "jholaa", audioPath: "/audio/nepal-v1/school_jhola_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_football", emoji: "⚽", english: "Ball", devanagari: "फुटबल", romanized: "football", audioPath: "/audio/nepal-v1/myghar_football_np.m4a", isColor: false),
    HouseHuntWord(id: "teenprize_basketball", emoji: "🏀", english: "Basketball", devanagari: "बास्केटबल", romanized: "basketball", audioPath: "/audio/nepal-v1/teenprize_basketball_np.m4a", isColor: false),
    HouseHuntWord(id: "teenprize_controller", emoji: "🎮", english: "Game Controller", devanagari: "कन्ट्रोलर", romanized: "controller", audioPath: "/audio/nepal-v1/teenprize_controller_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_board_game", emoji: "♟️", english: "Chess / Game", devanagari: "चेस", romanized: "chess", audioPath: "/audio/nepal-v1/hh_board_game_np.m4a", isColor: false),
    HouseHuntWord(id: "myghar_khelauna", emoji: "🧸", english: "Toy", devanagari: "खेलौना", romanized: "khelauna", audioPath: "/audio/nepal-v1/myghar_khelauna_np.m4a", isColor: false),
    HouseHuntWord(id: "teenprize_sneakers", emoji: "👟", english: "Shoes", devanagari: "जुत्ता", romanized: "jutta", audioPath: "/audio/nepal-v1/teenprize_sneakers_np.m4a", isColor: false),
    HouseHuntWord(id: "teenprize_headphones", emoji: "🎧", english: "Headphones", devanagari: "हेडफोन", romanized: "headphone", audioPath: "/audio/nepal-v1/teenprize_headphones_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_glasses", emoji: "👓", english: "Glasses", devanagari: "चस्मा", romanized: "chasma", audioPath: "/audio/nepal-v1/hh_glasses_np.m4a", isColor: false),
    HouseHuntWord(id: "teenprize_sunglasses", emoji: "🕶️", english: "Sunglasses", devanagari: "चस्मा", romanized: "chasma", audioPath: "/audio/nepal-v1/teenprize_sunglasses_np.m4a", isColor: false),
    HouseHuntWord(id: "teenprize_guitar", emoji: "🎸", english: "Guitar", devanagari: "गिटार", romanized: "guitar", audioPath: "/audio/nepal-v1/teenprize_guitar_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_piano", emoji: "🎹", english: "Piano", devanagari: "पियानो", romanized: "piano", audioPath: "/audio/nepal-v1/hh_piano_np.m4a", isColor: false),
    HouseHuntWord(id: "teenprize_camera", emoji: "📷", english: "Camera", devanagari: "क्यामेरा", romanized: "camera", audioPath: "/audio/nepal-v1/teenprize_camera_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_hat", emoji: "🧢", english: "Hat", devanagari: "टोपी", romanized: "topi", audioPath: "/audio/nepal-v1/hh_hat_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_jacket", emoji: "🧥", english: "Jacket", devanagari: "ज्याकेट", romanized: "jacket", audioPath: "/audio/nepal-v1/hh_jacket_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_shirt", emoji: "👕", english: "Shirt", devanagari: "सर्ट", romanized: "shirt", audioPath: "/audio/nepal-v1/hh_shirt_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_keys", emoji: "🔑", english: "Keys", devanagari: "साँचो", romanized: "saancho", audioPath: "/audio/nepal-v1/hh_keys_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_wallet", emoji: "👛", english: "Wallet", devanagari: "पर्स", romanized: "purse", audioPath: "/audio/nepal-v1/hh_wallet_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_box", emoji: "📦", english: "Box", devanagari: "बाकस", romanized: "baakas", audioPath: "/audio/nepal-v1/hh_box_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_basket", emoji: "🧺", english: "Basket", devanagari: "टोकरी", romanized: "tokari", audioPath: "/audio/nepal-v1/hh_basket_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_towel", emoji: "🧻", english: "Towel", devanagari: "तौलिया", romanized: "tauliya", audioPath: "/audio/nepal-v1/hh_towel_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_soap", emoji: "🧼", english: "Soap", devanagari: "साबुन", romanized: "saabun", audioPath: "/audio/nepal-v1/hh_soap_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_tissue", emoji: "🧻", english: "Tissue Box", devanagari: "टिस्यु", romanized: "tissue", audioPath: "/audio/nepal-v1/hh_tissue_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_toothbrush", emoji: "🪥", english: "Toothbrush", devanagari: "ब्रस", romanized: "brush", audioPath: "/audio/nepal-v1/hh_toothbrush_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_comb", emoji: "🪮", english: "Comb", devanagari: "काइँयो", romanized: "kainyo", audioPath: "/audio/nepal-v1/hh_comb_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_broom", emoji: "🧹", english: "Broom", devanagari: "कुचो", romanized: "kucho", audioPath: "/audio/nepal-v1/hh_broom_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_bucket", emoji: "🪣", english: "Bucket", devanagari: "बाल्टिन", romanized: "baaltin", audioPath: "/audio/nepal-v1/hh_bucket_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_umbrella", emoji: "☂️", english: "Umbrella", devanagari: "छाता", romanized: "chhaata", audioPath: "/audio/nepal-v1/hh_umbrella_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_scissors", emoji: "✂️", english: "Scissors", devanagari: "कैंची", romanized: "kainchi", audioPath: "/audio/nepal-v1/hh_scissors_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_stairs", emoji: "🪜", english: "Stairs", devanagari: "भर्‍याङ", romanized: "bharyaang", audioPath: "/audio/nepal-v1/hh_stairs_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_trash", emoji: "🗑️", english: "Trash Can", devanagari: "डस्टबिन", romanized: "dustbin", audioPath: "/audio/nepal-v1/hh_trash_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_bicycle", emoji: "🚲", english: "Bicycle", devanagari: "साइकल", romanized: "saikal", audioPath: "/audio/nepal-v1/hh_bicycle_np.m4a", isColor: false),
    HouseHuntWord(id: "hh_car", emoji: "🚗", english: "Car", devanagari: "गाडी", romanized: "gaadi", audioPath: "/audio/nepal-v1/hh_car_np.m4a", isColor: false),

    // --- Pets & Animals ---
    HouseHuntWord(id: "kukur", emoji: "🐶", english: "Dog", devanagari: "कुकुर", romanized: "kukur", audioPath: "/audio/nepal-v1/anim_kukur_np.m4a", isColor: false),
    HouseHuntWord(id: "biralo", emoji: "🐱", english: "Cat", devanagari: "बिरालो", romanized: "biralo", audioPath: "/audio/nepal-v1/anim_biralo_np.m4a", isColor: false),
    HouseHuntWord(id: "chara", emoji: "🐦", english: "Bird", devanagari: "चरा", romanized: "chara", audioPath: "/audio/nepal-v1/anim_chara_np.m4a", isColor: false),
]

private let closedHouseVocabByID: [String: HouseHuntWord] = Dictionary(
    uniqueKeysWithValues: closedHouseVocab.map { ($0.id, $0) }
)

/// Themed 10-item House Hunt packs so kids can replay endlessly across rooms.
/// Starter Mix is 100% free; themed packs & Random 10 unlock with Ghar Premium.
enum HouseHuntPack: String, CaseIterable, Identifiable {
    case starter
    case kitchen
    case living
    case office
    case random

    var id: String { rawValue }

    var label: String {
        switch self {
        case .starter: return "🏠 Starter"
        case .kitchen: return "🍳 Kitchen"
        case .living: return "🛋️ Living Room"
        case .office: return "💼 Office"
        case .random: return "🎲 Random 10"
        }
    }

    var nepaliName: String {
        switch self {
        case .starter: return "घर खोज"
        case .kitchen: return "भान्सा खोज"
        case .living: return "बैठक कोठा"
        case .office: return "अफिस र पढाइ"
        case .random: return "नयाँ १० खोज"
        }
    }

    var requiresPremium: Bool {
        self != .starter
    }

    var fixedTargetIDs: [String] {
        switch self {
        case .starter:
            return ["color_rato", "color_nilo", "color_hariyo", "color_pahenlo",
                    "myghar_kursi", "hh_tv", "hh_table", "hh_cabinet", "pani", "kitab"]
        case .kitchen:
            return ["hh_fridge", "hh_coffee_maker", "hh_rice_cooker", "hh_microwave",
                    "hh_stove", "hh_sink", "hh_plate", "hh_bowl", "hh_cup", "hh_spoon"]
        case .living:
            return ["myghar_sofa", "hh_tv", "hh_pillow", "hh_blanket", "hh_rug",
                    "hh_light", "myghar_ghadi", "myghar_phool", "hh_remote", "myghar_tasbir"]
        case .office:
            return ["hh_laptop", "hh_globe", "kitab", "school_kapi", "kalam",
                    "myghar_kursi", "hh_table", "hh_keyboard", "hh_printer", "hh_phone"]
        case .random:
            return []
        }
    }

    var storageKey: String {
        self == .starter ? "ghar.househunt.found" : "ghar.househunt.found.\(rawValue)"
    }
}

private enum WordbookCategory: String, CaseIterable, Identifiable {
    case all = "All"
    case found = "Found"
    case colors = "Colors"
    case living = "Living"
    case kitchen = "Kitchen"
    case office = "Office"
    case everyday = "Everyday"

    var id: String { rawValue }

    static func category(for word: HouseHuntWord) -> WordbookCategory {
        if word.isColor { return .colors }
        let officeIDs: Set<String> = [
            "hh_laptop", "hh_tablet", "hh_keyboard", "hh_mouse", "hh_speaker", "hh_charger",
            "hh_globe", "hh_map", "hh_printer", "hh_stapler", "school_kapi", "hh_calendar",
            "hh_ruler", "hh_calculator", "hh_paper", "hh_whiteboard", "hh_trophy", "kitab", "kalam"
        ]
        if officeIDs.contains(word.id) { return .office }
        let kitchenIDs: Set<String> = [
            "hh_fridge", "hh_coffee_maker", "hh_rice_cooker", "hh_blender", "hh_air_fryer",
            "hh_microwave", "hh_oven", "hh_stove", "hh_toaster", "hh_kettle", "hh_dishwasher",
            "hh_sink", "hh_cutting_board", "hh_plate", "hh_bowl", "hh_cup", "hh_glass",
            "hh_pitcher", "hh_jar", "pani", "hh_spoon", "hh_fork", "hh_knife", "hh_pot",
            "syau", "kera", "suntala", "hh_carrot", "hh_broccoli", "mithai", "khana"
        ]
        if kitchenIDs.contains(word.id) { return .kitchen }
        let livingIDs: Set<String> = [
            "hh_tv", "hh_phone", "hh_remote", "hh_table", "hh_cabinet", "hh_shelf",
            "myghar_kursi", "myghar_sofa", "myghar_bed", "hh_pillow", "hh_blanket",
            "hh_rug", "hh_curtain", "hh_mirror", "hh_fan", "hh_heater", "hh_light",
            "myghar_ghadi", "myghar_phool", "hh_vase", "myghar_door", "myghar_windows",
            "myghar_tasbir", "myghar_mainbatti", "hh_christmas_tree", "hh_gift",
            "myghar_flags", "myghar_mandir"
        ]
        if livingIDs.contains(word.id) { return .living }
        return .everyday
    }
}

private enum OnDeviceOutcome: Equatable {
    case recognized(word: HouseHuntWord, matchedTarget: Bool, messageNe: String, messageEn: String)
    case personPaused
    case lowLight
    case unknown
}

// MARK: - 100% On-Device SigLIP 2 (Apache 2.0) + Perceptual Color Recognizer

/// Runs strictly in RAM on the iPhone Neural Engine:
/// 1. Bundled Google SigLIP 2 (`SigLIP2Image.mlmodelc`, Apache 2.0) encodes the
///    camera frame into a 768-d L2-normalized embedding in ~15ms and scores it
///    against 71 precomputed household prototypes + 8 background distractors
///    (`house_hunt_siglip2.bin`) via Accelerate `vDSP_dotpr`.
/// 2. Person Pause: triggers ONLY for a real human face up close in the center
///    scanning zone (not hands, sleeves, tiny faces on book covers, wall photos,
///    or faces inside a TV/laptop screen). Zero face data is stored or sent.
/// 3. Perceptual chroma + luminance color classifier on the tight inner 26%
///    center core — distinguishes all 10 Nepali colors cleanly under warm bulbs.
private enum OnDeviceNepaliRecognizer {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let workQueue = DispatchQueue(label: "ghar.ondevice.vision", qos: .userInitiated)

    private struct EmbeddingBank {
        let dim: Int
        let ids: [String]
        let matrix: [Float]  // contiguous [ids.count * dim] unit vectors
    }

    private struct BankMeta: Decodable {
        let dim: Int
        let ids: [String]
    }

    private static let siglipModel: MLModel? = {
        guard let url = Bundle.main.url(forResource: "SigLIP2Image", withExtension: "mlmodelc") else {
            return nil
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        return try? MLModel(contentsOf: url, configuration: config)
    }()

    private static let embeddingBank: EmbeddingBank? = {
        guard let metaURL = Bundle.main.url(forResource: "house_hunt_siglip2", withExtension: "json"),
              let binURL = Bundle.main.url(forResource: "house_hunt_siglip2", withExtension: "bin"),
              let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(BankMeta.self, from: metaData),
              let binData = try? Data(contentsOf: binURL) else {
            return nil
        }
        let floats: [Float] = binData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard floats.count == meta.ids.count * meta.dim else { return nil }
        return EmbeddingBank(dim: meta.dim, ids: meta.ids, matrix: floats)
    }()

    /// Objects that frequently contain printed or displayed human faces
    /// (book covers, framed photos, TV/laptop screens) and should NOT false-trigger Person Pause.
    private static let faceBearingObjectIDs: Set<String> = [
        "hh_tv", "hh_laptop", "hh_phone", "kitab", "myghar_tasbir"
    ]

    /// Map the current UI orientation to the rear camera pixel-buffer orientation
    /// so Face Pause and SigLIP 2 work accurately in portrait AND landscape.
    @MainActor
    static func currentRearCameraOrientation() -> CGImagePropertyOrientation {
        let iface = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .interfaceOrientation ?? .portrait
        switch iface {
        case .landscapeLeft: return .down
        case .landscapeRight: return .up
        case .portraitUpsideDown: return .left
        default: return .right
        }
    }

    /// Synchronously detach a CGImage from ARKit's CVPixelBuffer so the
    /// underlying ARFrame is never retained across async hops (preventing
    /// ARKit frame-pool starvation / camera freezes).
    static func copyOrientedImage(
        from pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation
    ) -> CGImage? {
        let oriented = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        return ciContext.createCGImage(oriented, from: oriented.extent)
    }

    /// Quick live preview hint (called ~2x/sec on camera feed so the kid sees
    /// when Bhunte has locked onto an object before tapping).
    static func quickPreviewLabel(cgImage: CGImage) async -> String? {
        let img = CIImage(cgImage: cgImage)
        return await withCheckedContinuation { cont in
            workQueue.async {
                cont.resume(returning: runQuickPreviewSync(fullImage: img))
            }
        }
    }

    static func analyze(
        cgImage: CGImage,
        mode: HouseHuntMode,
        target: HouseHuntWord?
    ) async -> OnDeviceOutcome {
        let img = CIImage(cgImage: cgImage)
        return await withCheckedContinuation { continuation in
            workQueue.async {
                let result = runSync(fullImage: img, mode: mode, target: target)
                continuation.resume(returning: result)
            }
        }
    }

    private static func runQuickPreviewSync(fullImage: CIImage) -> String? {
        guard let scores = scoreImage(fullImage, cropFraction: 0.78) else { return nil }
        if scores.bestBgID == "_bg_person",
           scores.bestBgScore >= 0.085,
           scores.bestBgScore >= (scores.bestObject?.score ?? 0) {
            return "🙈 Point at an object"
        }
        guard let bestObj = scores.bestObject else { return nil }
        if bestObj.score >= 0.076 && bestObj.score >= scores.bestBgScore + 0.010,
           let word = closedHouseVocabByID[bestObj.id] {
            return "\(word.emoji) \(word.english)"
        }
        return nil
    }

    private static func runSync(
        fullImage: CIImage,
        mode: HouseHuntMode,
        target: HouseHuntWord?
    ) -> OnDeviceOutcome {
        let extent = fullImage.extent
        guard extent.width > 0, extent.height > 0 else { return .unknown }

        // 1. Tight inner 26% center crop for perceptual color + low-light check.
        let innerSize = min(extent.width, extent.height) * 0.26
        let innerRect = CGRect(
            x: extent.midX - innerSize / 2,
            y: extent.midY - innerSize / 2,
            width: innerSize,
            height: innerSize
        ).intersection(extent)
        let colorSample = samplePerceptualColors(fullImage.cropped(to: innerRect))
        if colorSample.averageLuma < 0.045 {
            return .lowLight
        }

        // 2. Run SigLIP 2 on two views (~18ms each on Neural Engine):
        //    - Center crop (65% of shorter side): locks onto the item inside the reticle
        //    - Context crop (95% of shorter side): captures full edges of large items
        //      (TV, kitchen cabinets, coffee table, sofa, fridge)
        let centerScores = scoreImage(fullImage, cropFraction: 0.65)
        let contextScores = scoreImage(fullImage, cropFraction: 0.96)
        let fused = fuseScores(center: centerScores, context: contextScores)

        // 3. Smart Person Pause:
        //    Only pause when a real, close-up human face is centered in the camera.
        //    Never false-trigger on hands, arms, tiny faces on book covers, wall
        //    pictures, or people appearing on a TV / laptop screen!
        if shouldPauseForPerson(fullImage: fullImage, fused: fused) {
            return .personPaused
        }

        // 4. HUNT MODE: targeting a Color
        if mode == .hunt, let target, target.isColor {
            let ratio = colorSample.colorRatios[target.id] ?? 0
            let needed = (target.id == "color_kalo" || target.id == "color_seto") ? 0.35 : 0.22
            if ratio >= needed {
                return .recognized(
                    word: target,
                    matchedTarget: true,
                    messageNe: "स्याबास! तिमीले \(target.devanagari) भेटायौ!",
                    messageEn: "Awesome! You found \(target.english.lowercased())!"
                )
            }
            if let dom = colorSample.dominantColorId,
               (colorSample.colorRatios[dom] ?? 0) >= 0.35,
               let domWord = closedHouseVocabByID[dom],
               domWord.id != target.id {
                return .recognized(
                    word: domWord,
                    matchedTarget: false,
                    messageNe: "त्यो त \(domWord.devanagari) जस्तो छ! अब \(target.devanagari) खोज है!",
                    messageEn: "That looks \(domWord.english.lowercased())! Keep looking for \(target.english.lowercased())!"
                )
            }
            return .unknown
        }

        // 5. HUNT MODE: targeting an Object
        if mode == .hunt, let target, !target.isColor {
            if let fused {
                let targetScore = fused.allScores[target.id] ?? 0
                let top3IDs = Set(fused.rankedObjects.prefix(3).map(\.id))
                if top3IDs.contains(target.id),
                   targetScore >= 0.068,
                   targetScore >= fused.bestBgScore - 0.004 {
                    return .recognized(
                        word: target,
                        matchedTarget: true,
                        messageNe: "स्याबास! तिमीले \(target.devanagari) भेटायौ!",
                        messageEn: "Great job! You found a \(target.english.lowercased())!"
                    )
                }
                if let best = fused.bestObject,
                   best.id != target.id,
                   best.score >= 0.078,
                   best.score >= fused.bestBgScore + 0.010,
                   let other = closedHouseVocabByID[best.id] {
                    return .recognized(
                        word: other,
                        matchedTarget: false,
                        messageNe: "त्यो त \(other.devanagari) हो! अब \(target.devanagari) खोज है!",
                        messageEn: "That's a \(other.english.lowercased())! Keep looking for \(target.english.lowercased())!"
                    )
                }
            }
            return .unknown
        }

        // 6. IDENTIFY MODE ("What's this?"):
        //    (a) Strong close-up center lock wins first (e.g. cup or laptop sitting on a table)
        if let c = centerScores, let cBest = c.bestObject,
           cBest.score >= 0.088,
           cBest.score >= c.bestBgScore + 0.014,
           let word = closedHouseVocabByID[cBest.id] {
            return .recognized(
                word: word,
                matchedTarget: true,
                messageNe: "वाह! यो \(word.devanagari) हो!",
                messageEn: "Whoa! That's a \(word.english.lowercased())!"
            )
        }

        //    (b) Multi-crop fused SigLIP 2 winner (catches big items like TV, cabinets, coffee table, sofa)
        if let fused, let best = fused.bestObject,
           best.score >= 0.072,
           best.score >= fused.bestBgScore + 0.008,
           let word = closedHouseVocabByID[best.id] {
            return .recognized(
                word: word,
                matchedTarget: true,
                messageNe: "वाह! यो \(word.devanagari) हो!",
                messageEn: "Whoa! That's a \(word.english.lowercased())!"
            )
        }

        //    (c) Perceptual center-core color (only when >= 44% of the inner core agrees
        //        AND SigLIP 2 didn't just see a human hand!)
        if (fused?.allScores["_bg_hand"] ?? 0) < 0.095,
           let domId = colorSample.dominantColorId,
           (colorSample.colorRatios[domId] ?? 0) >= 0.44,
           let colorWord = closedHouseVocabByID[domId] {
            return .recognized(
                word: colorWord,
                matchedTarget: true,
                messageNe: "यो \(colorWord.devanagari) रङ हो!",
                messageEn: "That's the color \(colorWord.english.lowercased())!"
            )
        }

        return .unknown
    }

    // MARK: - SigLIP 2 CoreML Inference + Smart Person Pause

    private struct ScoreResult {
        let allScores: [String: Float]
        let rankedObjects: [(id: String, score: Float)]
        let bestObject: (id: String, score: Float)?
        let bestBgID: String?
        let bestBgScore: Float
    }

    private static func scoreImage(_ fullImage: CIImage, cropFraction: CGFloat) -> ScoreResult? {
        guard let model = siglipModel, let bank = embeddingBank else { return nil }

        let extent = fullImage.extent
        let side = min(extent.width, extent.height) * cropFraction
        let cropRect = CGRect(
            x: extent.midX - side / 2,
            y: extent.midY - side / 2,
            width: side,
            height: side
        ).intersection(extent)
        let cropped = fullImage.cropped(to: cropRect)

        guard let pb = renderSquarePixelBuffer(from: cropped, size: 224),
              let input = try? MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: pb)]),
              let output = try? model.prediction(from: input),
              let arr = output.featureValue(for: "embedding")?.multiArrayValue else {
            return nil
        }

        let dim = bank.dim
        var vec = [Float](repeating: 0, count: dim)
        if arr.dataType == .float16 {
            let ptr = arr.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<dim { vec[i] = Float(ptr[i]) }
        } else if arr.dataType == .float32 {
            let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<dim { vec[i] = ptr[i] }
        } else {
            for i in 0..<dim { vec[i] = arr[i].floatValue }
        }

        // L2-normalize image vector
        var normSq: Float = 0
        vDSP_svesq(vec, 1, &normSq, vDSP_Length(dim))
        let invNorm = 1.0 / max(sqrt(normSq), 1e-8)
        vDSP_vsmul(vec, 1, [invNorm], &vec, 1, vDSP_Length(dim))

        var allScores: [String: Float] = [:]
        allScores.reserveCapacity(bank.ids.count)
        var objects: [(id: String, score: Float)] = []
        var bestBgID: String? = nil
        var bestBgScore: Float = -1

        bank.matrix.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for (idx, id) in bank.ids.enumerated() {
                var dot: Float = 0
                vDSP_dotpr(vec, 1, base + idx * dim, 1, &dot, vDSP_Length(dim))
                allScores[id] = dot
                if id.hasPrefix("_bg_") {
                    if dot > bestBgScore {
                        bestBgScore = dot
                        bestBgID = id
                    }
                } else {
                    objects.append((id, dot))
                }
            }
        }
        objects.sort { $0.score > $1.score }
        return ScoreResult(
            allScores: allScores,
            rankedObjects: objects,
            bestObject: objects.first,
            bestBgID: bestBgID,
            bestBgScore: bestBgScore
        )
    }

    private static func fuseScores(center: ScoreResult?, context: ScoreResult?) -> ScoreResult? {
        guard let center else { return context }
        guard let context else { return center }

        var blended: [String: Float] = [:]
        var objects: [(id: String, score: Float)] = []
        var bestBgID: String? = nil
        var bestBgScore: Float = -1

        for (id, cScore) in center.allScores {
            let fScore = context.allScores[id] ?? cScore
            // Take a weighted blend with a slight boost toward whichever crop framed the item best.
            let combined = 0.55 * max(cScore, fScore) + 0.45 * min(cScore, fScore)
            blended[id] = combined
            if id.hasPrefix("_bg_") {
                if combined > bestBgScore {
                    bestBgScore = combined
                    bestBgID = id
                }
            } else {
                objects.append((id, combined))
            }
        }
        objects.sort { $0.score > $1.score }
        return ScoreResult(
            allScores: blended,
            rankedObjects: objects,
            bestObject: objects.first,
            bestBgID: bestBgID,
            bestBgScore: bestBgScore
        )
    }

    private static func renderSquarePixelBuffer(from image: CIImage, size: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            size,
            size,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let pixelBuffer = pb else { return nil }
        let ext = image.extent
        let sx = CGFloat(size) / max(ext.width, 1)
        let sy = CGFloat(size) / max(ext.height, 1)
        let scaled = image
            .transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        ciContext.render(
            scaled,
            to: pixelBuffer,
            bounds: CGRect(x: 0, y: 0, width: size, height: size),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return pixelBuffer
    }

    /// Triggers Person Pause ONLY when a real human face is up close in the center
    /// scanning zone — ignoring hands, arms, tiny faces printed on book covers or
    /// framed wall photos, and faces displayed inside a TV/laptop screen.
    private static func shouldPauseForPerson(fullImage: CIImage, fused: ScoreResult?) -> Bool {
        // If SigLIP 2 clearly identified a TV, laptop, phone, book, or framed photo,
        // any face inside the frame is printed or on-screen — don't falsely pause!
        if let best = fused?.bestObject,
           faceBearingObjectIDs.contains(best.id),
           best.score >= 0.085,
           best.score >= (fused?.allScores["_bg_person"] ?? 0) + 0.008 {
            return false
        }

        let handler = VNImageRequestHandler(ciImage: fullImage, options: [:])
        let faceReq = VNDetectFaceRectanglesRequest()
        try? handler.perform([faceReq])
        let faces = faceReq.results ?? []

        // Require a real close-up face (>= 14% of frame width & height) in the center zone
        // so tiny book-cover faces and background wall photos never false-trigger.
        let hasRealCenteredFace = faces.contains { face in
            let box = face.boundingBox
            let largeEnough = box.width >= 0.14 && box.height >= 0.14
            let centered = box.midX >= 0.15 && box.midX <= 0.85 && box.midY >= 0.15 && box.midY <= 0.85
            return largeEnough && centered
        }
        if hasRealCenteredFace {
            return true
        }

        // Secondary check: if SigLIP 2 itself is very confident it's a portrait/selfie
        // AND Vision sees any face >= 9%, pause politely.
        if let personScore = fused?.allScores["_bg_person"],
           personScore >= 0.105,
           personScore >= (fused?.bestObject?.score ?? 0) + 0.015,
           faces.contains(where: { $0.boundingBox.width >= 0.09 && $0.boundingBox.height >= 0.09 }) {
            return true
        }

        return false
    }

    // MARK: - Perceptual Indoor-Safe Color Classifier

    private struct ColorSample {
        let averageLuma: Double
        let colorRatios: [String: Double]
        let dominantColorId: String?
    }

    /// Classifies the tight inner center patch using absolute chroma (`max - min`)
    /// and luminance so dark/black objects under warm indoor bulbs NEVER misread
    /// as orange, and true reds (bright or crimson) are recognized reliably.
    private static func samplePerceptualColors(_ image: CIImage) -> ColorSample {
        let side = 24
        let extent = image.extent
        let sx = CGFloat(side) / max(extent.width, 1)
        let sy = CGFloat(side) / max(extent.height, 1)
        let small = image
            .transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        ciContext.render(
            small,
            toBitmap: &rgba,
            rowBytes: side * 4,
            bounds: CGRect(x: 0, y: 0, width: side, height: side),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        var lumaSum = 0.0
        var counts: [String: Int] = [:]
        let total = side * side

        for i in 0..<total {
            let r = Double(rgba[i * 4]) / 255.0
            let g = Double(rgba[i * 4 + 1]) / 255.0
            let b = Double(rgba[i * 4 + 2]) / 255.0

            let luma = 0.299 * r + 0.587 * g + 0.114 * b
            lumaSum += luma

            let maxV = max(r, g, b)
            let minV = min(r, g, b)
            let chroma = maxV - minV  // Absolute color strength (immune to dark-shadow false saturation!)

            // 1. Achromatic first: Black, White, or neutral Gray (unclassified)
            if luma < 0.23 && chroma < 0.14 {
                counts["color_kalo", default: 0] += 1
                continue
            }
            if minV > 0.72 && chroma < 0.14 {
                counts["color_seto", default: 0] += 1
                continue
            }
            if chroma < 0.12 {
                // Mid-gray / beige shadow — don't vote for any chromatic color!
                continue
            }

            // 2. Compute hue for pixels with real perceptual chroma
            var hue = 0.0
            if maxV == r {
                hue = 60.0 * (((g - b) / chroma).truncatingRemainder(dividingBy: 6.0))
            } else if maxV == g {
                hue = 60.0 * (((b - r) / chroma) + 2.0)
            } else {
                hue = 60.0 * (((r - g) / chroma) + 4.0)
            }
            if hue < 0 { hue += 360.0 }

            // 3. Perceptual color buckets tuned for indoor warm lighting:
            if (hue < 14.0 || hue >= 330.0) && r > g + 0.11 && r > b + 0.09 {
                counts["color_rato", default: 0] += 1
            } else if hue >= 14.0 && hue < 36.0 {
                // Only bright, high-chroma orange counts as Orange; darker warm tones are Brown!
                if luma >= 0.44 && chroma >= 0.24 && r >= 0.65 && g >= 0.26 {
                    counts["color_suntala", default: 0] += 1
                } else if luma >= 0.14 && luma < 0.48 {
                    counts["color_khairo", default: 0] += 1
                }
            } else if hue >= 36.0 && hue < 70.0 {
                if luma >= 0.48 && chroma >= 0.18 {
                    counts["color_pahenlo", default: 0] += 1
                } else if luma < 0.44 {
                    counts["color_khairo", default: 0] += 1
                }
            } else if hue >= 70.0 && hue < 166.0 && g > r + 0.05 {
                counts["color_hariyo", default: 0] += 1
            } else if hue >= 166.0 && hue < 256.0 && b > r + 0.05 {
                counts["color_nilo", default: 0] += 1
            } else if hue >= 256.0 && hue < 304.0 {
                counts["color_pyaji", default: 0] += 1
            } else if hue >= 304.0 && hue < 330.0 {
                if luma >= 0.48 {
                    counts["color_gulabi", default: 0] += 1
                } else {
                    counts["color_rato", default: 0] += 1
                }
            }
        }

        var ratios: [String: Double] = [:]
        for (k, v) in counts {
            ratios[k] = Double(v) / Double(total)
        }
        let dom = ratios.max(by: { $0.value < $1.value })?.key
        return ColorSample(
            averageLuma: lumaSum / Double(total),
            colorRatios: ratios,
            dominantColorId: dom
        )
    }
}

// MARK: - AR Floor Camera Controller

/// Runs ARKit horizontal plane detection and projects Bhunte's floor anchor
/// into 2D SwiftUI screen coordinates so the live 3D Rive Bhunte stays pinned
/// on the real floor. Camera frames stay in RAM only and are never saved.
@MainActor
final class ARFloorController: NSObject, ObservableObject, ARSessionDelegate {
    @Published var bhuntePoint: CGPoint? = nil
    @Published var bhunteScale: CGFloat = 1.0
    @Published var floorDetected = false
    @Published var trackingLimited = false
    @Published var facingRight = true
    @Published var liveHint: String? = nil

    fileprivate weak var sceneView: ARSCNView?
    private var anchorPosition: SIMD3<Float>?
    private var walkTask: Task<Void, Never>?
    private var lastAutoPlaceAttempt: TimeInterval = 0
    private var lastLivePeek: TimeInterval = 0
    private var livePeekInFlight = false
    private let previewLock = NSLock()
    private nonisolated(unsafe) var previewOrientation: CGImagePropertyOrientation = .right
    private nonisolated(unsafe) var lastPreviewDispatch: TimeInterval = 0
    private nonisolated(unsafe) var previewBusy = false
    private nonisolated(unsafe) var lastUIUpdate: TimeInterval = 0

    func attach(_ view: ARSCNView) {
        sceneView = view
        view.session.delegate = self
        guard ARWorldTrackingConfiguration.isSupported else { return }
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal]
        config.isAutoFocusEnabled = true
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    func pause() {
        walkTask?.cancel()
        sceneView?.session.pause()
    }

    func currentDetachedImage() -> CGImage? {
        guard let buf = sceneView?.session.currentFrame?.capturedImage else { return nil }
        let orient = OnDeviceNepaliRecognizer.currentRearCameraOrientation()
        previewLock.lock()
        previewOrientation = orient
        previewLock.unlock()
        return OnDeviceNepaliRecognizer.copyOrientedImage(from: buf, orientation: orient)
    }

    func moveBhunte(to screenPoint: CGPoint, onWalkChange: @escaping (Bool) -> Void) {
        guard let view = sceneView else { return }
        guard let query = view.raycastQuery(from: screenPoint, allowing: .estimatedPlane, alignment: .horizontal),
              let hit = view.session.raycast(query).first else {
            return
        }
        let col = hit.worldTransform.columns.3
        let target = SIMD3<Float>(col.x, col.y, col.z)
        if let currentPoint = bhuntePoint {
            facingRight = screenPoint.x >= currentPoint.x
        }
        anchorPosition = target
        floorDetected = true
        onWalkChange(true)
        walkTask?.cancel()
        walkTask = Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            onWalkChange(false)
        }
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        // Extract lightweight value types synchronously so ARFrame / CVPixelBuffer
        // is NEVER retained across async hops (avoiding ARKit frame-pool stalls).
        let now = frame.timestamp
        let isLimited: Bool
        switch frame.camera.trackingState {
        case .normal: isLimited = false
        default: isLimited = true
        }
        let camCol = frame.camera.transform.columns.3
        let camPos = SIMD3<Float>(camCol.x, camCol.y, camCol.z)

        // Throttle live preview copy (~2x/sec) and detach CGImage synchronously
        // while ARFrame is still on the delegate stack.
        var detachedPreview: CGImage? = nil
        var shouldRunUI = false
        previewLock.lock()
        let orient = previewOrientation
        if !previewBusy && (now - lastPreviewDispatch) > 0.45 {
            previewBusy = true
            lastPreviewDispatch = now
            detachedPreview = OnDeviceNepaliRecognizer.copyOrientedImage(from: frame.capturedImage, orientation: orient)
            if detachedPreview == nil { previewBusy = false }
        }
        if (now - lastUIUpdate) >= (1.0 / 20.0) {
            lastUIUpdate = now
            shouldRunUI = true
        }
        previewLock.unlock()

        if let cg = detachedPreview {
            Task { [weak self] in
                let hint = await OnDeviceNepaliRecognizer.quickPreviewLabel(cgImage: cg)
                await MainActor.run {
                    guard let self else { return }
                    if self.liveHint != hint { self.liveHint = hint }
                    self.previewLock.lock()
                    self.previewBusy = false
                    self.previewLock.unlock()
                }
            }
        }

        guard shouldRunUI else { return }

        Task { @MainActor [weak self] in
            guard let self, let view = self.sceneView else { return }
            let bounds = view.bounds
            guard bounds.width > 0, bounds.height > 0 else { return }

            let curOrient = OnDeviceNepaliRecognizer.currentRearCameraOrientation()
            self.previewLock.lock()
            self.previewOrientation = curOrient
            self.previewLock.unlock()

            if self.trackingLimited != isLimited {
                self.trackingLimited = isLimited
            }

            if self.anchorPosition == nil && (now - self.lastAutoPlaceAttempt) > 0.35 {
                self.lastAutoPlaceAttempt = now
                let probe = CGPoint(x: bounds.midX, y: bounds.height * 0.68)
                if let query = view.raycastQuery(from: probe, allowing: .estimatedPlane, alignment: .horizontal),
                   let hit = view.session.raycast(query).first {
                    let col = hit.worldTransform.columns.3
                    self.anchorPosition = SIMD3<Float>(col.x, col.y, col.z)
                    if !self.floorDetected { self.floorDetected = true }
                }
            }

            guard let pos = self.anchorPosition else { return }
            let projected = view.projectPoint(SCNVector3(pos.x, pos.y, pos.z))
            guard projected.z < 1.0, projected.z > 0 else {
                if self.bhuntePoint != nil { self.bhuntePoint = nil }
                return
            }
            let dist = max(0.55, simd_distance(camPos, pos))
            let computedScale = CGFloat(min(max(1.35 / dist, 0.68), 1.38))
            let pt = CGPoint(x: CGFloat(projected.x), y: CGFloat(projected.y))
            if pt.x > -80 && pt.x < bounds.width + 80 && pt.y > 80 && pt.y < bounds.height + 60 {
                if let prev = self.bhuntePoint {
                    if hypot(prev.x - pt.x, prev.y - pt.y) > 1.5 {
                        self.bhuntePoint = pt
                    }
                } else {
                    self.bhuntePoint = pt
                }
                if abs(self.bhunteScale - computedScale) > 0.015 {
                    self.bhunteScale = computedScale
                }
            } else if self.bhuntePoint != nil {
                self.bhuntePoint = nil
            }
        }
    }
}

private struct ARFloorCameraView: UIViewRepresentable {
    @ObservedObject var controller: ARFloorController
    let onTapFloor: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapFloor: onTapFloor)
    }

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.automaticallyUpdatesLighting = true
        view.backgroundColor = .black
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        controller.attach(view)
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {}

    static func dismantleUIView(_ uiView: ARSCNView, coordinator: Coordinator) {
        uiView.session.pause()
    }

    final class Coordinator: NSObject {
        let onTapFloor: (CGPoint) -> Void
        init(onTapFloor: @escaping (CGPoint) -> Void) { self.onTapFloor = onTapFloor }
        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard let v = gr.view else { return }
            onTapFloor(gr.location(in: v))
        }
    }
}

// MARK: - Reviewer Demo Room Items

private struct DemoRoomObject: Identifiable {
    let id: String
    let emoji: String
    let label: String
    let wordId: String?   // nil = intentional unknown-object fallback test
    let xFrac: CGFloat
    let yFrac: CGFloat
}

private let demoRoomObjects: [DemoRoomObject] = [
    DemoRoomObject(id: "demo-laptop", emoji: "💻", label: "Laptop", wordId: "hh_laptop", xFrac: 0.22, yFrac: 0.30),
    DemoRoomObject(id: "demo-tv", emoji: "📺", label: "TV", wordId: "hh_tv", xFrac: 0.50, yFrac: 0.28),
    DemoRoomObject(id: "demo-coffee", emoji: "☕", label: "Coffee Maker", wordId: "hh_coffee_maker", xFrac: 0.78, yFrac: 0.30),
    DemoRoomObject(id: "demo-cabinet", emoji: "🗄️", label: "Cabinet", wordId: "hh_cabinet", xFrac: 0.20, yFrac: 0.50),
    DemoRoomObject(id: "demo-book", emoji: "📖", label: "Book", wordId: "kitab", xFrac: 0.42, yFrac: 0.50),
    DemoRoomObject(id: "demo-red", emoji: "🔴", label: "Red Cushion", wordId: "color_rato", xFrac: 0.64, yFrac: 0.50),
    DemoRoomObject(id: "demo-unknown", emoji: "🧩", label: "Mystery", wordId: nil, xFrac: 0.84, yFrac: 0.50),
]

// MARK: - HouseHuntView

/// "Bhunte's House Hunt" (घर खोज) — 100% On-Device SigLIP 2 Edition:
/// - Bundled Google SigLIP 2 CoreML image encoder (Apache 2.0) + precomputed
///   71-object household embeddings + perceptual indoor-safe color engine
///   (zero cloud calls, zero saved photos).
/// - Smart Person Pause via local close-up face check (ignores hands, book covers,
///   framed wall photos, and faces inside TV/laptop screens).
/// - ParentalGateView required before first camera enable.
/// - Built-in "Try without camera" Demo Room for App Review & Simulator.
struct HouseHuntView: View {
    let dogStage: Int
    let dogName: String

    @Environment(\.dismiss) private var dismiss
    @AppStorage("ghar.househunt.parentApproved") private var parentApproved = false
    @AppStorage("ghar.househunt.found") private var starterFoundData = Data()
    @AppStorage("ghar.househunt.discovered") private var discoveredData = Data()
    @AppStorage("ghar.househunt.completedCount") private var completedHunts = 0
    @AppStorage("ghar.househunt.trophyUnlocked") private var trophyUnlocked = false
    @AppStorage("ghar.househunt.freeScansDate") private var freeScansDate = ""
    @AppStorage("ghar.househunt.freeScansUsed") private var freeScansUsed = 0
    @AppStorage("ghar.premium.unlocked") private var isUnlocked = false
    @AppStorage("ghar.xp.total") private var totalXP = 0
    @AppStorage("ghar.dog.bones") private var dogBones = 0
    @AppStorage("ghar.last.win") private var lastWin = ""

    private static let dailyFreeScanLimit = 5

    @StateObject private var ar = ARFloorController()
    @StateObject private var huntBhunte = BhunteRiveDriver()
    @StateObject private var rewardBhunte = BhunteRiveDriver()

    @State private var mode: HouseHuntMode = .identify
    @State private var selectedPack: HouseHuntPack = .starter
    @AppStorage("ghar.househunt.randomTargets") private var randomTargetsData = Data()
    @State private var randomTargetIDs: [String] = []
    @State private var packFoundBump = 0
    @State private var huntIndex = 0
    @State private var demoRoomActive = false
    @State private var showingParentalGate = false
    @State private var showingSettingsGate = false
    @State private var showingWordbook = false
    @State private var showingPaywall = false
    @State private var showingGrandReward = false
    @State private var cameraAuthStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var isAnalyzing = false
    @State private var outcome: OnDeviceOutcome? = nil
    @State private var showConfetti = false
    @State private var xpToast: String? = nil
    @State private var demoDogXFrac: CGFloat = 0.5
    @State private var demoFacingRight = true
    @State private var audioPlayer: AVPlayer?

    private var activeTargets: [HouseHuntWord] {
        if selectedPack == .random {
            let saved = (try? JSONDecoder().decode([String].self, from: randomTargetsData)) ?? []
            let ids = !randomTargetIDs.isEmpty ? randomTargetIDs : (!saved.isEmpty ? saved : Self.makeRandomTargetIDs())
            return ids.compactMap { closedHouseVocabByID[$0] }
        }
        return selectedPack.fixedTargetIDs.compactMap { closedHouseVocabByID[$0] }
    }

    private func persistRandomTargetIDs(_ ids: [String]) {
        randomTargetIDs = ids
        randomTargetsData = (try? JSONEncoder().encode(ids)) ?? Data()
    }

    private var activeFoundCount: Int {
        let valid = Set(activeTargets.map(\.id))
        return foundIDs.intersection(valid).count
    }

    private static func makeRandomTargetIDs() -> [String] {
        Array(closedHouseVocab.map(\.id).shuffled().prefix(10))
    }

    private var foundIDs: Set<String> {
        _ = packFoundBump
        if selectedPack == .starter {
            return (try? JSONDecoder().decode(Set<String>.self, from: starterFoundData)) ?? []
        }
        guard let data = UserDefaults.standard.data(forKey: selectedPack.storageKey) else { return [] }
        return (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    private func saveFoundIDs(_ ids: Set<String>) {
        let data = (try? JSONEncoder().encode(ids)) ?? Data()
        if selectedPack == .starter {
            starterFoundData = data
        } else {
            UserDefaults.standard.set(data, forKey: selectedPack.storageKey)
            packFoundBump += 1
        }
    }

    private var discoveredIDs: Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: discoveredData)) ?? []
    }

    private func recordDiscovery(_ wordId: String) {
        var set = discoveredIDs
        if set.insert(wordId).inserted {
            discoveredData = (try? JSONEncoder().encode(set)) ?? Data()
        }
    }

    private var remainingFreeScansToday: Int {
        guard !isUnlocked else { return .max }
        let today = SoloGameRewards.todayEastern
        let used = (freeScansDate == today) ? freeScansUsed : 0
        return max(Self.dailyFreeScanLimit - used, 0)
    }

    private func hasLiveScanAllowance() -> Bool {
        if isUnlocked { return true }
        let today = SoloGameRewards.todayEastern
        if freeScansDate != today {
            freeScansDate = today
            freeScansUsed = 0
        }
        guard freeScansUsed < Self.dailyFreeScanLimit else {
            showingPaywall = true
            return false
        }
        return true
    }

    private func recordLiveScanUsed() {
        guard !isUnlocked else { return }
        let today = SoloGameRewards.todayEastern
        if freeScansDate != today {
            freeScansDate = today
            freeScansUsed = 0
        }
        freeScansUsed += 1
    }

    private var currentTarget: HouseHuntWord {
        let list = activeTargets
        return list[huntIndex % max(list.count, 1)]
    }

    private var isCameraSupported: Bool {
        ARWorldTrackingConfiguration.isSupported
    }

    var body: some View {
        ZStack {
            if demoRoomActive {
                demoRoomView
            } else if !parentApproved {
                parentIntroView
            } else if !isCameraSupported {
                unsupportedDeviceView
            } else if cameraAuthStatus == .denied || cameraAuthStatus == .restricted {
                cameraDeniedView
            } else {
                liveCameraView
            }

            if showingGrandReward {
                grandRewardOverlay
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    .zIndex(50)
            }
        }
        .sheet(isPresented: $showingParentalGate) {
            ParentalGateView(
                message: "Only a grown-up can enable the camera for \(dogName)'s House Hunt. All recognition stays 100% on this iPhone — no photos are saved or uploaded.",
                footer: "Camera permission is requested only after a grown-up's hold."
            ) {
                requestCameraAndApprove()
            }
        }
        .sheet(isPresented: $showingSettingsGate) {
            ParentalGateView(
                message: "Only a grown-up can open iOS Settings to change camera permissions.",
                footer: "You can also play the Demo Room without camera access."
            ) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
        }
        .sheet(isPresented: $showingWordbook) {
            HouseHuntWordbookSheet(
                discoveredIDs: discoveredIDs,
                onSpeak: { speakWord($0) }
            )
        }
        .sheet(isPresented: $showingPaywall) {
            PaywallView()
        }
        .onAppear {
            cameraAuthStatus = AVCaptureDevice.authorizationStatus(for: .video)
            advanceToNextUnfoundTarget()
        }
        .onDisappear {
            ar.pause()
            audioPlayer?.pause()
        }
    }

    // MARK: - Live On-Device CoreML + AR Camera View

    private var liveCameraView: some View {
        GeometryReader { geo in
            ZStack {
                ARFloorCameraView(controller: ar) { pt in
                    ar.moveBhunte(to: pt) { walking in
                        huntBhunte.setWalk(walking)
                    }
                }
                .ignoresSafeArea()

                // Aiming reticle + center dot (for precise color / object targeting)
                let reticleSize = min(geo.size.width * 0.58, 230)
                ZStack {
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(
                            ar.liveHint != nil && !(ar.liveHint?.hasPrefix("🙈") ?? false)
                                ? Color.green.opacity(0.92)
                                : Color.white.opacity(isAnalyzing ? 0.95 : 0.50),
                            style: StrokeStyle(lineWidth: 2.5, dash: [10, 8])
                        )
                    Circle()
                        .fill(Color.white.opacity(0.85))
                        .frame(width: 8, height: 8)
                }
                .frame(width: reticleSize, height: reticleSize)
                .overlay(alignment: .top) {
                    if let liveHint = ar.liveHint {
                        Text(liveHint)
                            .font(.caption.weight(.heavy))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(liveHint.hasPrefix("🙈") ? Color.orange.opacity(0.9) : Color.green.opacity(0.85))
                            .clipShape(Capsule())
                            .offset(y: -30)
                    }
                }
                .position(x: geo.size.width / 2, y: geo.size.height * 0.50)
                .allowsHitTesting(false)

                // Floor-pinned (or docked) live 3D Rive Bhunte
                let pinned = ar.bhuntePoint
                let dogX = pinned?.x ?? (geo.size.width / 2)
                let dogY = pinned != nil ? (pinned!.y - 54 * ar.bhunteScale) : (geo.size.height - 210)
                let dogSize = 148 * (pinned != nil ? ar.bhunteScale : 1.0)

                ZStack(alignment: .bottom) {
                    Ellipse()
                        .fill(Color.black.opacity(0.28))
                        .frame(width: dogSize * 0.62, height: dogSize * 0.14)
                        .blur(radius: 5)
                        .offset(y: -6)

                    RiveBhunteView(stage: dogStage, driver: huntBhunte) {
                        DogBark.play()
                    }
                    .scaleEffect(x: ar.facingRight ? 1 : -1, y: 1)
                    .frame(width: dogSize, height: dogSize)
                }
                .id(dogStage)
                .position(x: dogX, y: dogY)
                .animation(.spring(response: 0.55, dampingFraction: 0.78), value: dogX)
                .animation(.spring(response: 0.55, dampingFraction: 0.78), value: dogY)

                VStack(spacing: 10) {
                    topBar(inDemo: false)
                    if mode == .hunt {
                        huntChallengeCard
                    }
                    statusPill
                    Spacer()
                    feedbackStack
                    shutterBar
                }
                .padding(.top, 12)
                .padding(.bottom, 22)

                if showConfetti {
                    ConfettiBurst().allowsHitTesting(false)
                }
            }
        }
    }

    private var statusPill: some View {
        let text: String = {
            if !isUnlocked {
                let left = remainingFreeScansToday
                return left > 0
                    ? "✨ \(left)/\(Self.dailyFreeScanLimit) free scans today · 100% on-device"
                    : "🔒 0 free scans left today · Tap to unlock unlimited"
            }
            if ar.trackingLimited && !ar.floorDetected {
                return "Point the center dot at an object or color · 100% on-device"
            }
            if ar.floorDetected {
                return "✨ Tap the floor to call \(dogName) · 100% on-device"
            }
            return "Aim the center dot at any object or color · 100% on-device"
        }()
        return Button {
            if !isUnlocked && remainingFreeScansToday == 0 {
                showingPaywall = true
            }
        } label: {
            Text(text)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background((!isUnlocked && remainingFreeScansToday == 0) ? Color.orange.opacity(0.92) : Color.black.opacity(0.50))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Reviewer & Simulator Demo Room ("Try without camera")

    private var demoRoomView: some View {
        GeometryReader { geo in
            ZStack {
                Group {
                    if let bg = myGharSprite("room_bg") {
                        bg.resizable().scaledToFill()
                    } else {
                        Color(red: 0.96, green: 0.90, blue: 0.80)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .ignoresSafeArea()
                .overlay(Color.black.opacity(0.18).ignoresSafeArea())

                ForEach(demoRoomObjects) { obj in
                    Button {
                        tapDemoObject(obj)
                    } label: {
                        VStack(spacing: 3) {
                            Text(obj.emoji)
                                .font(.system(size: 34))
                            Text(obj.label)
                                .font(.caption2.weight(.heavy))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(.ultraThickMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .shadow(color: .black.opacity(0.18), radius: 5, x: 0, y: 2)
                    }
                    .buttonStyle(.plain)
                    .position(x: geo.size.width * obj.xFrac, y: geo.size.height * obj.yFrac)
                }

                ZStack(alignment: .bottom) {
                    Ellipse()
                        .fill(Color.black.opacity(0.24))
                        .frame(width: 90, height: 20)
                        .blur(radius: 4)
                        .offset(y: -6)
                    RiveBhunteView(stage: dogStage, driver: huntBhunte) {
                        DogBark.play()
                    }
                    .scaleEffect(x: demoFacingRight ? 1 : -1, y: 1)
                    .frame(width: 146, height: 146)
                }
                .id(dogStage)
                .position(x: geo.size.width * demoDogXFrac, y: geo.size.height * 0.76)
                .animation(.spring(response: 0.55, dampingFraction: 0.78), value: demoDogXFrac)

                VStack(spacing: 10) {
                    topBar(inDemo: true)
                    if mode == .hunt {
                        huntChallengeCard
                    }
                    Text("🏠 Demo Room (no camera) — tap any object for \(dogName) to name in Nepali!")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.55))
                        .clipShape(Capsule())
                        .padding(.horizontal)

                    Spacer()
                    feedbackStack
                }
                .padding(.top, 12)
                .padding(.bottom, 26)

                if showConfetti {
                    ConfettiBurst().allowsHitTesting(false)
                }
            }
        }
    }

    // MARK: - Shared HUD Components

    private func topBar(inDemo: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.55))
                    .clipShape(Circle())
            }

            Spacer(minLength: 4)

            Picker("Mode", selection: $mode) {
                ForEach(HouseHuntMode.allCases, id: \.self) { m in
                    Text(m.label).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 168)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 9))
            .onChange(of: mode) { _, newMode in
                outcome = nil
                if newMode == .hunt {
                    speakWord(currentTarget)
                }
            }

            Spacer(minLength: 4)

            Button {
                showingWordbook = true
            } label: {
                Text("📖 \(discoveredIDs.count)/\(closedHouseVocab.count)")
                    .font(.caption.weight(.heavy))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(Color.orange.opacity(0.88))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            if inDemo && isCameraSupported && parentApproved && cameraAuthStatus == .authorized {
                Button("Cam") {
                    demoRoomActive = false
                    outcome = nil
                }
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(.black.opacity(0.55))
                .clipShape(Capsule())
            } else if !inDemo {
                Button("Demo") {
                    demoRoomActive = true
                    outcome = nil
                }
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(.black.opacity(0.55))
                .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 12)
    }

    private var huntChallengeCard: some View {
        let t = currentTarget
        let targets = activeTargets
        let alreadyFound = foundIDs.contains(t.id)
        return VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(HouseHuntPack.allCases) { pack in
                        let locked = pack.requiresPremium && !isUnlocked
                        let active = selectedPack == pack
                        Button {
                            if locked {
                                showingPaywall = true
                            } else {
                                selectPack(pack)
                            }
                        } label: {
                            Text(locked ? "🔒 \(pack.label)" : pack.label)
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(active ? .white : .primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(active ? Color.orange : Color(.systemBackground).opacity(0.88))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
            }

            HStack(spacing: 12) {
                Text(t.emoji).font(.system(size: 32))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Find: \(t.english) (\(activeFoundCount)/\(targets.count))")
                        .font(.subheadline.weight(.heavy))
                    Text("\(t.devanagari) (\(t.romanized))")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.orange)
                }
                Spacer(minLength: 4)
                Button {
                    speakWord(t)
                } label: {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.subheadline)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(alreadyFound ? "Next →" : "Skip") {
                    huntIndex = (huntIndex + 1) % max(targets.count, 1)
                    outcome = nil
                    speakWord(currentTarget)
                }
                .font(.caption.weight(.bold))
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThickMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 14)
        }
    }

    private func selectPack(_ pack: HouseHuntPack) {
        selectedPack = pack
        if pack == .random {
            let saved = (try? JSONDecoder().decode([String].self, from: randomTargetsData)) ?? []
            if !saved.isEmpty {
                randomTargetIDs = saved
            } else if randomTargetIDs.isEmpty {
                persistRandomTargetIDs(Self.makeRandomTargetIDs())
            }
        }
        outcome = nil
        huntIndex = 0
        advanceToNextUnfoundTarget()
        speakWord(currentTarget)
    }

    @ViewBuilder
    private var feedbackStack: some View {
        if let xpToast {
            Text(xpToast)
                .font(.subheadline.weight(.heavy))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color.green)
                .clipShape(Capsule())
                .transition(.scale.combined(with: .opacity))
        }

        if let outcome {
            outcomeBubble(outcome)
        }
    }

    @ViewBuilder
    private func outcomeBubble(_ o: OnDeviceOutcome) -> some View {
        switch o {
        case let .recognized(word, _, messageNe, messageEn):
            HStack(spacing: 12) {
                Text(word.emoji).font(.system(size: 34))
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(word.devanagari)  ·  \(word.romanized) (\(word.english))")
                        .font(.headline.weight(.heavy))
                    Text(messageNe)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(messageEn)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button {
                    speakWord(word)
                } label: {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.title3)
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.bordered)
            }
            .padding(14)
            .background(.ultraThickMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .shadow(color: .black.opacity(0.22), radius: 10, x: 0, y: 4)
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))

        case .personPaused:
            infoCard(
                icon: "🙈",
                title: "Point at an object, not a person!",
                subtitle: "ओहो! मान्छे होइन, कोठाको सामान देखाऊ न! \(dogName) paused to protect privacy."
            )

        case .lowLight:
            infoCard(
                icon: "💡",
                title: "A little too dark!",
                subtitle: "अलि उज्यालो ठाउँमा देखाऊ न! Move to a brighter spot so \(dogName) can see."
            )

        case .unknown:
            infoCard(
                icon: "🐶",
                title: "I don't know that one yet!",
                subtitle: "Try pointing at a laptop, TV, chair, book, bottle, cup, phone, fruit, or a bright color!"
            )
        }
    }

    private func infoCard(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            Text(icon).font(.system(size: 32))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.heavy))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(.ultraThickMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.20), radius: 8, x: 0, y: 4)
        .padding(.horizontal, 16)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var shutterBar: some View {
        Button {
            analyzeCurrentFrame()
        } label: {
            HStack(spacing: 10) {
                if isAnalyzing {
                    ProgressView().tint(.white)
                    Text("\(dogName) is looking…")
                        .font(.headline.weight(.heavy))
                } else {
                    Image(systemName: mode == .hunt ? "checkmark.circle.fill" : "camera.fill")
                        .font(.title3)
                    Text(mode == .hunt ? "Check \(currentTarget.romanized)!" : "Ask \(dogName): यो के हो?")
                        .font(.headline.weight(.heavy))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 26)
            .padding(.vertical, 15)
            .background(
                LinearGradient(
                    colors: mode == .hunt ? [.green, .teal] : [.orange, Color(red: 0.90, green: 0.36, blue: 0.14)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .clipShape(Capsule())
            .shadow(color: .black.opacity(0.32), radius: 10, x: 0, y: 4)
        }
        .disabled(isAnalyzing)
    }

    // MARK: - Parental Gate Intro & Fallbacks

    private var parentIntroView: some View {
        ScrollView {
            VStack(spacing: 18) {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
                }
                RiveBhunteView(stage: dogStage, driver: huntBhunte, onTap: { DogBark.play() })
                    .frame(width: 148, height: 148)
                Text("\(dogName)'s House Hunt")
                    .font(.title2.weight(.bold))
                Text("Point at everyday objects and colors in your room to hear their Nepali names!")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                VStack(alignment: .leading, spacing: 10) {
                    Label("100% on-device CoreML recognition — no photos or videos are ever saved or sent off this iPhone.", systemImage: "lock.shield.fill")
                    Label("Person Pause: if a person enters the frame, \(dogName) pauses automatically.", systemImage: "person.fill.viewfinder")
                    Label("Safety tip: watch where you walk and stay away from stairs.", systemImage: "figure.walk")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                if isCameraSupported {
                    Button {
                        showingParentalGate = true
                    } label: {
                        Label("Grown-up: Enable Camera", systemImage: "camera.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }

                Button {
                    demoRoomActive = true
                } label: {
                    Label("Try Without Camera (Demo Room)", systemImage: "house.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
            }
            .padding(24)
        }
    }

    private var unsupportedDeviceView: some View {
        VStack(spacing: 18) {
            RiveBhunteView(stage: dogStage, driver: huntBhunte, onTap: { DogBark.play() })
                .frame(width: 140, height: 140)
            Text("AR Camera Not Available Here")
                .font(.title3.weight(.bold))
            Text("This device doesn't support live AR floor tracking, but you can explore \(dogName)'s Demo Room without a camera!")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Button("Try Without Camera (Demo Room)") {
                demoRoomActive = true
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            Button("Close") { dismiss() }
                .foregroundStyle(.secondary)
        }
        .padding(24)
    }

    private var cameraDeniedView: some View {
        VStack(spacing: 18) {
            Text("📸").font(.system(size: 56))
            Text("Camera Access is Off")
                .font(.title3.weight(.bold))
            Text("The rest of Ghar works great without camera access — or you can try the Demo Room right now, or enable Camera in Settings.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Button("Try Without Camera (Demo Room)") {
                demoRoomActive = true
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            Button("Grown-up: Open Settings") {
                showingSettingsGate = true
            }
            .buttonStyle(.bordered)
            Button("Close") { dismiss() }
                .foregroundStyle(.secondary)
        }
        .padding(24)
    }

    // MARK: - On-Device Actions

    private func requestCameraAndApprove() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    self.cameraAuthStatus = granted ? .authorized : .denied
                    self.parentApproved = true
                }
            }
        } else {
            cameraAuthStatus = status
            parentApproved = true
        }
    }

    private func advanceToNextUnfoundTarget() {
        let list = activeTargets
        if let idx = list.firstIndex(where: { !foundIDs.contains($0.id) }) {
            huntIndex = idx
        }
    }

    private func analyzeCurrentFrame() {
        guard !isAnalyzing else { return }
        guard hasLiveScanAllowance() else { return }
        guard let cgImage = ar.currentDetachedImage() else {
            withAnimation { outcome = .lowLight }
            return
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        isAnalyzing = true
        huntBhunte.pet()

        let activeMode = mode
        let target = activeMode == .hunt ? currentTarget : nil

        Task {
            let result = await OnDeviceNepaliRecognizer.analyze(
                cgImage: cgImage,
                mode: activeMode,
                target: target
            )
            await MainActor.run {
                self.isAnalyzing = false
                // Only burn a daily free scan on real object/unknown classifications
                // — never on camera warm-up, low light, or Person Pause.
                switch result {
                case .lowLight, .personPaused:
                    break
                case .recognized, .unknown:
                    self.recordLiveScanUsed()
                }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    self.outcome = result
                }
                self.celebrateIfNeeded(result, mode: activeMode, target: target, isDemo: false)
            }
        }
    }

    private func tapDemoObject(_ obj: DemoRoomObject) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        demoFacingRight = obj.xFrac >= demoDogXFrac
        huntBhunte.setWalk(true)
        demoDogXFrac = min(max(obj.xFrac, 0.22), 0.78)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            self.huntBhunte.setWalk(false)
        }

        guard let wordId = obj.wordId,
              let word = closedHouseVocab.first(where: { $0.id == wordId }) else {
            withAnimation(.spring()) { outcome = .unknown }
            return
        }

        let result: OnDeviceOutcome
        if mode == .hunt {
            let target = currentTarget
            if word.id == target.id {
                result = .recognized(
                    word: word,
                    matchedTarget: true,
                    messageNe: "स्याबास! तिमीले \(word.devanagari) भेटायौ!",
                    messageEn: "Awesome! You found \(word.english.lowercased())!"
                )
            } else {
                result = .recognized(
                    word: word,
                    matchedTarget: false,
                    messageNe: "त्यो त \(word.devanagari) हो! अब \(target.devanagari) खोज है!",
                    messageEn: "That's \(word.english.lowercased())! Keep looking for \(target.english.lowercased())!"
                )
            }
        } else {
            result = .recognized(
                word: word,
                matchedTarget: true,
                messageNe: "वाह! यो \(word.devanagari) हो!",
                messageEn: "Whoa! That's a \(word.english.lowercased())!"
            )
        }

        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            outcome = result
        }
        celebrateIfNeeded(result, mode: mode, target: mode == .hunt ? currentTarget : nil, isDemo: true)
    }

    private func celebrateIfNeeded(_ result: OnDeviceOutcome, mode: HouseHuntMode, target: HouseHuntWord?, isDemo: Bool) {
        guard case let .recognized(word, matchedTarget, _, _) = result else { return }
        speakWord(word)
        if isDemo {
            huntBhunte.celebrate()
            if mode == .hunt && matchedTarget {
                DogBark.play()
                showConfetti = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { showConfetti = false }
                showXP("Demo match! 🎉")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    let list = self.activeTargets
                    self.huntIndex = (self.huntIndex + 1) % max(list.count, 1)
                }
            } else if mode == .identify {
                showXP("Demo preview ✨")
            }
            return
        }
        let wasNewDiscovery = !discoveredIDs.contains(word.id)
        recordDiscovery(word.id)
        if mode == .hunt && matchedTarget {
            huntBhunte.celebrate()
            DogBark.play()
            showConfetti = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { showConfetti = false }
            var newlyCompletedAll = false
            let validIDs = Set(activeTargets.map(\.id))
            let totalTargets = validIDs.count
            if let t = target {
                var ids = foundIDs.intersection(validIDs)
                let wasIncomplete = ids.count < totalTargets
                ids.insert(t.id)
                saveFoundIDs(ids)
                if wasIncomplete && ids.count >= totalTargets {
                    newlyCompletedAll = true
                }
            }
            let earned = SoloGameRewards.award(game: "househunt", xp: 10, maxPaidGames: 10)
            if newlyCompletedAll {
                claimGrandHuntReward()
            } else {
                if earned > 0 { showXP("+\(earned) XP · Found it! 🎉") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                    self.advanceToNextUnfoundTarget()
                }
            }
        } else if mode == .identify {
            huntBhunte.celebrate()
            let earned = SoloGameRewards.award(game: "househunt", xp: 5, maxPaidGames: 10)
            if wasNewDiscovery {
                showXP(earned > 0 ? "+\(earned) XP · Added to Wordbook! 📖" : "Added to Wordbook! 📖")
            } else if earned > 0 {
                showXP("+\(earned) XP · Nice find! 🦴")
            }
        }
    }

    private func claimGrandHuntReward() {
        completedHunts += 1
        trophyUnlocked = true
        totalXP += 100
        // Advance bonesSyncedXP alongside the +100 XP bonus so MyGharView.syncBones()
        // doesn't double-award an extra +100 bones on top of the explicit +20 bone bonus.
        let d = UserDefaults.standard
        if d.bool(forKey: "ghar.dog.bonesInit") {
            d.set(d.integer(forKey: "ghar.dog.bonesSyncedXP") + 100, forKey: "ghar.dog.bonesSyncedXP")
        }
        dogBones += 20
        lastWin = "🏆 \(selectedPack.nepaliName) Complete (10/10)!"
        LeaderboardSync.shared.syncSoon()
        Task { await SyncEngine.shared.syncNow() }
        WinFanfare.play()
        showConfetti = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) {
                self.showingGrandReward = true
            }
        }
    }

    private func resetHuntForNewRound() {
        saveFoundIDs([])
        if selectedPack == .random {
            persistRandomTargetIDs(Self.makeRandomTargetIDs())
        }
        huntIndex = 0
        outcome = nil
        withAnimation(.easeOut(duration: 0.25)) {
            showingGrandReward = false
        }
        speakWord(currentTarget)
    }

    private var grandRewardOverlay: some View {
        ZStack {
            Color.black.opacity(0.72).ignoresSafeArea()
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Group {
                        if let trophy = myGharSprite("explorer_trophy") {
                            trophy.resizable().scaledToFit()
                        } else {
                            Text("🏆").font(.system(size: 56))
                        }
                    }
                    .frame(width: 82, height: 82)
                    RiveBhunteView(stage: dogStage, driver: rewardBhunte, autoCelebrateOnAppear: true, onTap: { DogBark.play() })
                        .frame(width: 118, height: 118)
                }
                VStack(spacing: 4) {
                    Text("घर खोज विजेता!")
                        .font(.title.weight(.bold))
                        .foregroundStyle(.orange)
                    Text("\(selectedPack.label) Complete · 10/10!")
                        .font(.headline)
                }
                Text("\(dogName) is so proud! Your golden Explorer Trophy is now displayed in My Ghar.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                HStack(spacing: 10) {
                    Label("+100 XP", systemImage: "star.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.orange.opacity(0.14))
                        .clipShape(Capsule())
                    Label("+20 🦴", systemImage: "pawprint.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.brown)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.brown.opacity(0.14))
                        .clipShape(Capsule())
                    Label("Trophy", systemImage: "trophy.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.yellow)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.yellow.opacity(0.18))
                        .clipShape(Capsule())
                }

                VStack(spacing: 10) {
                    Button {
                        if isUnlocked && selectedPack == .starter {
                            selectedPack = .kitchen
                        } else if isUnlocked && selectedPack != .random {
                            selectedPack = .random
                        }
                        resetHuntForNewRound()
                    } label: {
                        Label(isUnlocked ? "Play Another Hunt 🎲" : "Play Again (New Hunt)", systemImage: "arrow.clockwise")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)

                    Button {
                        showingGrandReward = false
                        dismiss()
                    } label: {
                        Text("🏠 See Trophy in My Ghar")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
            .padding(24)
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 24))
            .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
            .padding(.horizontal, 24)
        }
    }

    private func showXP(_ text: String) {
        withAnimation(.spring()) { xpToast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            withAnimation(.easeOut) { xpToast = nil }
        }
    }

    private func speakWord(_ word: HouseHuntWord) {
        if let rawPath = word.audioPath, !rawPath.isEmpty {
            let normalized = rawPath.hasPrefix("/") ? rawPath : "/" + rawPath
            if let url = URL(string: GharAPI.baseURLString + normalized) {
                if !url.isFileURL || FileManager.default.fileExists(atPath: url.path) {
                    audioPlayer?.pause()
                    audioPlayer = AVPlayer(url: url)
                    audioPlayer?.play()
                    return
                }
            }
        }
        NepaliSpeaker.say(nepali: word.devanagari, romanized: word.romanized)
    }
}

// MARK: - My House Wordbook Sheet (X / 127 Discovered Collection)

private struct HouseHuntWordbookSheet: View {
    let discoveredIDs: Set<String>
    let onSpeak: (HouseHuntWord) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var filter: WordbookCategory = .all

    private var filteredWords: [HouseHuntWord] {
        let base: [HouseHuntWord]
        switch filter {
        case .all:
            base = closedHouseVocab
        case .found:
            base = closedHouseVocab.filter { discoveredIDs.contains($0.id) }
        default:
            base = closedHouseVocab.filter { WordbookCategory.category(for: $0) == filter }
        }
        // Always sort discovered words to the top so progress feels rewarding!
        return base.sorted { lhs, rhs in
            let lFound = discoveredIDs.contains(lhs.id)
            let rFound = discoveredIDs.contains(rhs.id)
            if lFound != rFound { return lFound }
            return lhs.english < rhs.english
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    VStack(spacing: 6) {
                        HStack {
                            Text("📖 My House Wordbook")
                                .font(.headline)
                            Spacer()
                            Text("\(discoveredIDs.count) / \(closedHouseVocab.count)")
                                .font(.subheadline.weight(.heavy))
                                .foregroundStyle(.orange)
                        }
                        ProgressView(value: Double(discoveredIDs.count), total: Double(max(closedHouseVocab.count, 1)))
                            .tint(.orange)
                        Text("Tap any found card to hear its Nepali word · Find more around your house!")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(14)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(WordbookCategory.allCases) { cat in
                                let active = filter == cat
                                Button(cat.rawValue) {
                                    filter = cat
                                }
                                .font(.caption.weight(.bold))
                                .foregroundStyle(active ? .white : .primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(active ? Color.orange : Color(.secondarySystemBackground))
                                .clipShape(Capsule())
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if filteredWords.isEmpty {
                        VStack(spacing: 10) {
                            Text("🔍").font(.system(size: 44))
                            Text("No words found in this category yet!")
                                .font(.subheadline.weight(.semibold))
                            Text("Point your camera at objects around your house to start filling your wordbook.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(.vertical, 40)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 102), spacing: 10)], spacing: 10) {
                            ForEach(filteredWords) { word in
                                let found = discoveredIDs.contains(word.id)
                                Button {
                                    if found {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        onSpeak(word)
                                    }
                                } label: {
                                    VStack(spacing: 4) {
                                        Text(found ? word.emoji : "❓")
                                            .font(.system(size: 32))
                                        Text(found ? word.devanagari : "???")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(found ? .primary : .secondary)
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.75)
                                        Text(found ? word.romanized : word.english)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(found ? .orange : .secondary)
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.8)
                                        if found {
                                            Text(word.english)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.8)
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .padding(.horizontal, 6)
                                    .background(found ? Color.orange.opacity(0.11) : Color(.secondarySystemBackground).opacity(0.7))
                                    .clipShape(RoundedRectangle(cornerRadius: 14))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14)
                                            .stroke(found ? Color.orange.opacity(0.45) : Color.clear, lineWidth: 1.5)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("House Wordbook")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
