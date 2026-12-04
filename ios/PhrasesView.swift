import SwiftUI

/// Everyday Phrases — real sentences to say to your family, copied
/// from the website's Sentences page (Phase 6, 2026-12-03).
/// Five groups, 25 phrases: greetings, about me, at home, polite
/// words, feelings. Each shows the Devanagari, the romanization,
/// and the English — the same three lines as the website's cards.
///
/// Tap a phrase to hear it. There is no recording for these on the
/// website either (the page says "read them out loud together"),
/// so the app reads it aloud with the phone's Nepali voice
/// (NepaliSpeaker) — the same fallback the sentence lessons use
/// for words without a clip.
///
/// No XP, no game — this is a reference to browse and say out
/// loud, like the website. Premium-gated at the call site (Quiz
/// tab, Intermediate), the same rule as the Sentences lessons.
struct PhrasesView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("Real sentences to say to your family — read them out loud together. Tap a phrase to hear it.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                ForEach(PhraseData.groups) { group in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(group.title)
                            .font(.title3)
                            .bold()
                            .padding(.horizontal)
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                            ForEach(group.phrases) { phrase in
                                PhraseCard(phrase: phrase)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }
            .padding(.vertical)
        }
        .navigationTitle("Everyday Phrases")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One phrase card: Devanagari big, romanization under it, English
/// under that. Tapping it speaks the Devanagari aloud.
private struct PhraseCard: View {
    let phrase: Phrase

    var body: some View {
        Button {
            NepaliSpeaker.say(nepali: phrase.deva, romanized: phrase.rom)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(phrase.deva)
                    .font(.title3)
                    .bold()
                    .lineLimit(2)
                Text(phrase.rom)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(phrase.en)
                    .font(.subheadline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.06), radius: 3, x: 0, y: 2)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Data (the website's PHRASES, verbatim)

struct Phrase: Identifiable {
    let id: String
    let deva: String
    let rom: String
    let en: String
}

struct PhraseGroup: Identifiable {
    let id: String
    let title: String
    let phrases: [Phrase]
}

enum PhraseData {
    static let groups: [PhraseGroup] = [
        PhraseGroup(id: "greeting", title: "👋 Meeting & greeting", phrases: [
            Phrase(id: "namaste", deva: "नमस्ते", rom: "Namaste", en: "Hello"),
            Phrase(id: "shubha-prabhat", deva: "शुभ प्रभात", rom: "Shubha prabhat", en: "Good morning"),
            Phrase(id: "shubha-ratri", deva: "शुभ रात्रि", rom: "Shubha ratri", en: "Good night"),
            Phrase(id: "tapai-kasto", deva: "तपाईंलाई कस्तो छ?", rom: "Tapailai kasto chha?", en: "How are you?"),
            Phrase(id: "malai-thik", deva: "मलाई ठिक छ", rom: "Malai thik chha", en: "I am fine"),
            Phrase(id: "pheri-bhetaula", deva: "फेरि भेटौंला", rom: "Pheri bhetaula", en: "See you again"),
        ]),
        PhraseGroup(id: "about-me", title: "🙋 About me", phrases: [
            Phrase(id: "mero-naam", deva: "मेरो नाम ___ हो", rom: "Mero naam ___ ho", en: "My name is ___"),
            Phrase(id: "america-baschhu", deva: "म अमेरिकामा बस्छु", rom: "Ma America-ma baschhu", en: "I live in America"),
            Phrase(id: "nepali-sikdai", deva: "म नेपाली सिक्दै छु", rom: "Ma Nepali sikdai chhu", en: "I am learning Nepali"),
            Phrase(id: "nepali-man-parchha", deva: "मलाई नेपाली मन पर्छ", rom: "Malai Nepali man parchha", en: "I like Nepali"),
        ]),
        PhraseGroup(id: "at-home", title: "🏠 At home", phrases: [
            Phrase(id: "bhok-lagyo", deva: "मलाई भोक लाग्यो", rom: "Malai bhok lagyo", en: "I am hungry"),
            Phrase(id: "tirkha-lagyo", deva: "मलाई तिर्खा लाग्यो", rom: "Malai tirkha lagyo", en: "I am thirsty"),
            Phrase(id: "pani-chahiyo", deva: "मलाई पानी चाहियो", rom: "Malai pani chahiyo", en: "I need water"),
            Phrase(id: "bhat-khana", deva: "मलाई भात खान मन छ", rom: "Malai bhat khana man chha", en: "I want to eat rice"),
            Phrase(id: "sutna-janchhu", deva: "म सुत्न जान्छु", rom: "Ma sutna janchhu", en: "I am going to sleep"),
            Phrase(id: "ek-chhin", deva: "एक छिन पर्खनुहोस्", rom: "Ek chhin parkhanuhos", en: "Please wait a moment"),
        ]),
        PhraseGroup(id: "polite", title: "💛 Polite words", phrases: [
            Phrase(id: "dhanyabad", deva: "धन्यवाद", rom: "Dhanyabad", en: "Thank you"),
            Phrase(id: "hajuraama-dhanyabad", deva: "हजुरआमालाई धन्यवाद", rom: "Hajuraamalai dhanyabad", en: "Thank you, grandmother"),
            Phrase(id: "kripaya", deva: "कृपया", rom: "Kripaya", en: "Please"),
            Phrase(id: "maaf-garnuhos", deva: "माफ गर्नुहोस्", rom: "Maaf garnuhos", en: "Excuse me / sorry"),
            Phrase(id: "hunchha", deva: "हुन्छ", rom: "Hunchha", en: "Okay"),
        ]),
        PhraseGroup(id: "feelings", title: "😊 Feelings", phrases: [
            Phrase(id: "khushi-chhu", deva: "म खुशी छु", rom: "Ma khushi chhu", en: "I am happy"),
            Phrase(id: "dukha-lagyo", deva: "मलाई दुःख लाग्यो", rom: "Malai dukha lagyo", en: "I am sad"),
            Phrase(id: "tapai-man-parchha", deva: "मलाई तपाईं मन पर्छ", rom: "Malai tapai man parchha", en: "I like you"),
            Phrase(id: "maya-garchhu", deva: "म तपाईंलाई माया गर्छु", rom: "Ma tapailai maya garchhu", en: "I love you"),
        ]),
    ]
}

// MARK: - Quiz tab entry card
//
// Drop this into QuizMenuView under Intermediate, next to the
// Sentences lesson cards:
//   NavigationLink { if isUnlocked { PhrasesView() } else { PaywallView() } } label: { PhrasesEntryCard() }
struct PhrasesEntryCard: View {
    var body: some View {
        HStack(spacing: 12) {
            Text("🗣️")
                .font(.largeTitle)
                .frame(width: 58, height: 58)
                .background(Color.green.opacity(0.15))
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text("Everyday Phrases")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text("Real sentences to say to your family · 25 phrases")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .foregroundStyle(.tertiary)
        }
        .padding()
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.06), radius: 4, x: 0, y: 2)
    }
}
