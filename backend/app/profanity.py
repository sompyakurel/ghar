"""Profanity screen v2 for kid-visible names — leaderboard nicknames
and group names (Som's direction, 2026-11-12: "no profanity doesn't
mean only fuck and some simple" — v1's short list let "asshole" pass).

How matching works:
  * Text is normalized: lowercased, leetspeak undone (0/1/3/4/5/7/@/$/!),
    and "ph" read as "f" ("phuck" -> "fuck").
  * _STRONG roots match as substrings of the squeezed name (letters
    only), so separators and spacing tricks ("f.u.c.k", "f u c k")
    and compounds ("fuckface", "shithead") are caught. Every root here
    was chosen to be a SAFE substring — it does not occur inside
    ordinary innocent words.
  * _TOKEN words match only as whole tokens (or the whole squeezed
    name): shorter or ambiguous words that DO occur inside innocent
    ones ("ass" in class/grass, "cock" in peacock, "tit" in titanic).
  * Repeated letters are collapsed per token for a second pass, so
    "fuuuck" and "shiiit" are caught; tokens on the _ALLOW list
    (shiitake, pussycat) are exempt from that pass so innocent words
    with doubled letters survive.
  * Romanized Nepali/Hindi vulgarities are included — those are the
    ones actually tried on this site. Kinship/common words that double
    as mild insults (sala, kukur) are deliberately NOT blocked.

Known accepted trade-off: a name that merely CONTAINS a strong root is
blocked even if innocent (a child named Mujibur contains "muji"; the
town Scunthorpe contains "cunt"). The 422 message invites another
spelling; for a kids' leaderboard the false positive is cheaper than
the miss.
"""
import re

_LEET = str.maketrans({
    "0": "o", "1": "i", "3": "e", "4": "a",
    "5": "s", "7": "t", "@": "a", "$": "s", "!": "i",
})

_STRONG = (
    # Core obscenities and their compounds.
    "fuck", "shit", "bitch", "cunt", "whore", "slut", "bastard",
    "asshole", "arsehole", "dumbass", "jackass", "asshat", "asswipe",
    "dickhead", "shithead", "fuckface", "motherfucker", "clusterfuck",
    "biatch", "piss", "twat", "wanker", "bollocks", "ballsack", "nutsack",
    "butthole", "hardon", "handjob", "blowjob", "rimjob", "porn",
    "masturbat", "dildo", "molest", "pedophil", "incest", "bestiality",
    "necrophil", "goddamn", "killyourself", "sexy",
    # Slurs.
    "nigger", "nigga", "faggot", "retard", "wetback", "beaner",
    "chink", "gook", "kike", "spic", "darkie", "paki", "raghead",
    "zipperhead",
    # Romanized Nepali / Hindi vulgarities — the ones actually tried.
    "muji", "randi", "puti", "lado", "madarchod", "bhenchod", "chutiya",
    "gandu", "harami",
    # Devanagari forms of the same.
    "मुजी", "रंडी", "पुती", "लाडो", "गाँडु",
)

_TOKEN = (
    "ass", "arse", "sex", "cock", "dick", "cum", "tit", "tits",
    "boob", "boobs", "anal", "rape", "porno", "penis", "vagina", "boner",
    "orgasm", "hooker", "pussy", "prick", "dong", "fag", "dyke", "tranny",
    "coon", "honky", "nazi", "hitler", "kkk", "kys", "damn", "hell",
    "condom", "vibrator", "erection", "semen", "weed", "cocaine",
    "heroin", "meth",
)

# Innocent words whose letters would otherwise trip the collapsed pass.
_ALLOW = ("shiitake", "pussycat")

_LETTERS = r"a-z\u0900-\u097F"


def _normalize(text: str) -> str:
    return text.lower().translate(_LEET).replace("ph", "f")


def _collapse(word: str) -> str:
    return re.sub(r"(.)\1+", r"\1", word)


def is_blocked(text: str) -> bool:
    if not text:
        return False
    norm = _normalize(text)
    squeezed = re.sub(rf"[^{_LETTERS}]", "", norm)
    if any(w in squeezed for w in _STRONG):
        return True
    if squeezed in _TOKEN:
        return True
    tokens = [t for t in re.split(rf"[^{_LETTERS}]+", norm) if t]
    shielded = any(t in _ALLOW for t in tokens)
    for t in tokens:
        if t in _ALLOW:
            continue
        ct = _collapse(t)
        if t in _TOKEN or ct in _TOKEN:
            return True
        if any(w in t or w in ct for w in _STRONG):
            return True
    if not shielded and any(w in _collapse(squeezed) for w in _STRONG):
        return True
    return False
